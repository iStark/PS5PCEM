// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Artur Strazewicz

/* Thin C ABI for Windows COM interfaces. Rendering policy remains in Zig;
 * this file owns native objects and preserves D3D12 queue/resource ordering. */
#define COBJMACROS
#define WIDL_C_INLINE_WRAPPERS
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <initguid.h>
#include <dxgi1_6.h>
#include <d3d12.h>
#include <d3d12sdklayers.h>
#include <d3dcompiler.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <limits.h>
#include <math.h>
#include <spirv_cross_c.h>
#include "native.h"
#include "dxc.h"

/* rdna2.spirv.gds_descriptor_binding; backend.zig asserts the same value. */
#define PS5_GDS_BINDING 38u
#define PS5_UINT_2D_BINDING 41u
#define SAMPLED_BANK_COUNT 5u
#define PS5_SHADER_LOOP_BUDGET_EXCEEDED ((HRESULT)0x80040201u)

extern int ps5_d3d12_equal_bytes(const uint8_t *a, const uint8_t *b, size_t size);

typedef HRESULT (WINAPI *CreateFactoryFn)(REFIID, void **);
typedef HRESULT (WINAPI *CreateDeviceFn)(IUnknown *, D3D_FEATURE_LEVEL, REFIID, void **);
typedef HRESULT (WINAPI *GetDebugFn)(REFIID, void **);
typedef HRESULT (WINAPI *SerializeRootFn)(const D3D12_ROOT_SIGNATURE_DESC *, D3D_ROOT_SIGNATURE_VERSION, ID3DBlob **, ID3DBlob **);
typedef HRESULT (WINAPI *CompileFn)(LPCVOID, SIZE_T, LPCSTR, const D3D_SHADER_MACRO *, ID3DInclude *, LPCSTR, LPCSTR, UINT, UINT, ID3DBlob **, ID3DBlob **);
typedef HRESULT (WINAPI *CreateBlobFn)(SIZE_T, ID3DBlob **);

enum { BACK_BUFFERS = 3, OFFSCREEN_RTV = 3 };
enum { SHADER_CACHE_CAPACITY = 256, PIPELINE_CACHE_CAPACITY = 512, SHADER_CACHE_BYTES = 32 * 1024 * 1024 };
enum { RESOURCE_POOL_CAPACITY = 2048 };
/* Large sprite atlases (4096x4096 RGBA8 is 64 MiB) must stay resident. */
#define RESOURCE_POOL_BYTES (UINT64_C(1024) * 1024 * 1024)
/* PS5_D3D12_RESOURCE_POOL_MIB may raise the budget up to this bound. */
#define RESOURCE_POOL_MAX_BYTES (UINT64_C(4096) * 1024 * 1024)
enum { UPLOAD_CACHE_BYTES = 128 * 1024 * 1024 };
typedef struct ResourceEntry {
    ID3D12Resource *resource;
    D3D12_RESOURCE_DESC desc;
    D3D12_HEAP_TYPE heap;
    D3D12_RESOURCE_STATES initial_state;
    uint64_t bytes, used;
    int busy;
    uint8_t *snapshot;
    size_t snapshot_capacity, snapshot_size;
    int snapshot_valid;
    /* Symmetric, non-owning pair inside the fixed pool: texture and its latest
     * completed readback. Reuse/eviction of either member breaks both links. */
    struct ResourceEntry *attachment_peer;
    /* A completed upload of the immutable snapshot with this ID. Generic
     * reuse clears it; a failed draw evicts the resource with it. */
    uint64_t content_id;
} ResourceEntry;
typedef struct ShaderEntry {
    uint32_t *words;
    size_t word_count, bytes;
    uint64_t hash, id, used;
    SpvExecutionModel stage;
    uint32_t buffers, images, scalars, storage_images;
    ID3DBlob *code;
} ShaderEntry;
/* Fixed-size words, not a native descriptor with pointers/padding. All other
 * PSO state is fixed by graphics_desc; dynamic constants/resources are rebound
 * on every draw and are deliberately absent from this key. */
typedef struct PipelineKey { uint64_t words[102]; } PipelineKey;
typedef struct PipelineEntry {
    PipelineKey key;
    uint64_t used;
    ID3D12RootSignature *root;
    ID3D12PipelineState *pipeline;
} PipelineEntry;
typedef struct RetiredObject { void *object; struct RetiredObject *next; } RetiredObject;
struct Ps5D3D12 {
    HMODULE dxgi_lib, d3d12_lib, compiler_lib;
    SerializeRootFn serialize;
    CompileFn compile;
    CreateBlobFn create_blob;
    Ps5Dxc *dxc;
    uint32_t shader_model, wave_ops, float_depth_bias;
    IDXGIFactory4 *factory;
    ID3D12Device *device;
    ID3D12CommandQueue *queue;
    ID3D12CommandAllocator *allocator;
    ID3D12GraphicsCommandList *commands;
    ID3D12Fence *fence;
    ID3D12InfoQueue *messages;
    HANDLE event;
    uint64_t submitted;
    int pending, poisoned;
    RetiredObject *retired;
    ID3D12DescriptorHeap *rtv_heap, *dsv_heap;
    ID3D12DescriptorHeap *draw_views, *draw_samplers;
    UINT rtv_stride;
    ID3D12RootSignature *compute_root, *graphics_root;
    ID3D12PipelineState *compute_pipeline, *graphics_pipeline, *present_pipeline;
    IDXGISwapChain3 *swapchain;
    ID3D12Resource *back_buffers[BACK_BUFFERS];
    UINT width, height;
    HWND hwnd;
    ShaderEntry shader_cache[SHADER_CACHE_CAPACITY];
    PipelineEntry pipeline_cache[PIPELINE_CACHE_CAPACITY];
    uint32_t shader_limit, pipeline_limit;
    uint64_t cache_clock, next_shader_id;
    Ps5D3D12CacheStats cache_stats;
    ResourceEntry resource_pool[RESOURCE_POOL_CAPACITY];
    Ps5D3D12ResourceStats resource_stats;
    Ps5D3D12UploadStats upload_stats;
    Ps5D3D12AttachmentStats attachment_stats;
    uint64_t resource_clock;
    char error[1024];
};

static void release(void *object) {
    if (object) IUnknown_Release((IUnknown *)object);
}
static HRESULT failure(Ps5D3D12 *c, HRESULT hr, const char *operation) {
    snprintf(c->error, sizeof(c->error), "%s failed (HRESULT 0x%08lx)", operation, (unsigned long)hr);
    return hr;
}
#define TRY(expr) do { c->error[0] = 0; hr = (expr); if (FAILED(hr)) { if (!c->error[0]) failure(c, hr, #expr); goto done; } } while (0)

static HRESULT wait_idle(Ps5D3D12 *c) {
    if (!c->fence || !c->queue) return S_OK;
    UINT64 completed = ID3D12Fence_GetCompletedValue(c->fence);
    if (completed == UINT64_MAX) return failure(c, DXGI_ERROR_DEVICE_REMOVED, "fence completion");
    if (completed >= c->submitted) { c->pending = 0; return S_OK; }
    HRESULT hr = ID3D12Fence_SetEventOnCompletion(c->fence, c->submitted, c->event);
    if (FAILED(hr)) return failure(c, hr, "SetEventOnCompletion");
    DWORD waited = WaitForSingleObject(c->event, 30000);
    if (waited != WAIT_OBJECT_0) return failure(c, waited == WAIT_TIMEOUT ? HRESULT_FROM_WIN32(ERROR_TIMEOUT) : HRESULT_FROM_WIN32(GetLastError()), "GPU fence wait");
    if (ID3D12Fence_GetCompletedValue(c->fence) == UINT64_MAX) return failure(c, DXGI_ERROR_DEVICE_REMOVED, "fence completion");
    c->pending = 0;
    return S_OK;
}
static void retire(Ps5D3D12 *c, void *object) {
    if (!object) return;
    if (!c->pending || FAILED(ID3D12Device_GetDeviceRemovedReason(c->device))) { release(object); return; }
    RetiredObject *node = malloc(sizeof(*node));
    /* On allocation failure retain the COM reference. Releasing storage still
     * in use by a timed-out GPU is never an acceptable recovery strategy. */
    if (!node) return;
    node->object = object; node->next = c->retired; c->retired = node;
}
static void discard_snapshot(Ps5D3D12 *c, ResourceEntry *entry) {
    if (!entry->snapshot) return;
    c->upload_stats.bytes -= entry->snapshot_capacity;
    ++c->upload_stats.evictions;
    free(entry->snapshot);
    entry->snapshot = NULL;
    entry->snapshot_capacity = entry->snapshot_size = 0;
    entry->snapshot_valid = 0;
}
static void invalidate_attachment(ResourceEntry *entry) {
    if (!entry->attachment_peer) return;
    entry->attachment_peer->attachment_peer = NULL;
    entry->attachment_peer = NULL;
}
static void evict_resource(Ps5D3D12 *c, ResourceEntry *entry) {
    if (!entry->resource) return;
    invalidate_attachment(entry);
    discard_snapshot(c, entry);
    c->resource_stats.bytes -= entry->bytes;
    --c->resource_stats.entries;
    ++c->resource_stats.evictions;
    retire(c, entry->resource);
    memset(entry, 0, sizeof(*entry));
}
void ps5_d3d12_resource_stats(Ps5D3D12 *c, Ps5D3D12ResourceStats *stats) {
    if (c && stats) *stats = c->resource_stats;
}
void ps5_d3d12_upload_stats(Ps5D3D12 *c, Ps5D3D12UploadStats *stats) {
    if (c && stats) *stats = c->upload_stats;
}
void ps5_d3d12_attachment_stats(Ps5D3D12 *c, Ps5D3D12AttachmentStats *stats) {
    if (!c || !stats) return;
    *stats = c->attachment_stats;
    stats->pairs = 0;
    for (UINT i = 0; i < RESOURCE_POOL_CAPACITY; ++i)
        if (c->resource_pool[i].attachment_peer && c->resource_pool[i].desc.Dimension == D3D12_RESOURCE_DIMENSION_TEXTURE2D) ++stats->pairs;
}
int32_t ps5_d3d12_attachment_cache(Ps5D3D12 *c, int enabled) {
    if (!c || (enabled != 0 && enabled != 1)) return E_INVALIDARG;
    HRESULT hr = wait_idle(c);
    if (FAILED(hr)) return hr;
    for (UINT i = 0; i < RESOURCE_POOL_CAPACITY; ++i) invalidate_attachment(&c->resource_pool[i]);
    c->attachment_stats.enabled = enabled;
    return S_OK;
}
int32_t ps5_d3d12_upload_cache_limit(Ps5D3D12 *c, uint64_t bytes) {
    if (!c || bytes > UPLOAD_CACHE_BYTES) return E_INVALIDARG;
    HRESULT hr = wait_idle(c);
    if (FAILED(hr)) return hr;
    for (UINT i = 0; i < RESOURCE_POOL_CAPACITY; ++i) discard_snapshot(c, &c->resource_pool[i]);
    c->upload_stats.limit = bytes;
    return S_OK;
}
int32_t ps5_d3d12_resource_pool_limit(Ps5D3D12 *c, uint64_t bytes) {
    if (!c || bytes > RESOURCE_POOL_MAX_BYTES) return E_INVALIDARG;
    HRESULT hr = wait_idle(c);
    if (FAILED(hr)) return hr;
    for (UINT i = 0; i < RESOURCE_POOL_CAPACITY; ++i) evict_resource(c, &c->resource_pool[i]);
    c->resource_stats.limit = bytes;
    return S_OK;
}
static int same_resource(const D3D12_RESOURCE_DESC *a, const D3D12_RESOURCE_DESC *b) {
    return a->Dimension == b->Dimension && a->Alignment == b->Alignment && a->Width == b->Width &&
        a->Height == b->Height && a->DepthOrArraySize == b->DepthOrArraySize && a->MipLevels == b->MipLevels &&
        a->Format == b->Format && a->SampleDesc.Count == b->SampleDesc.Count && a->SampleDesc.Quality == b->SampleDesc.Quality &&
        a->Layout == b->Layout && a->Flags == b->Flags;
}
/* Only completed storage is reusable. The pool owns an extra reference while
 * the caller holds a lease; busy entries cannot be reused or evicted. Generic
 * leases invalidate content proofs: only acquire_snapshot_resource can preserve
 * a completed read-only buffer/texture's exact contents. */
static HRESULT acquire_resource(Ps5D3D12 *c, const D3D12_RESOURCE_DESC *desc,
    D3D12_HEAP_TYPE type, D3D12_RESOURCE_STATES initial_state, int preserve_snapshots, ID3D12Resource **out) {
    if (c->pending || c->poisoned) return failure(c, E_FAIL, "resource reuse after incomplete GPU work");
    ResourceEntry *reusable = NULL;
    for (UINT i = 0; i < RESOURCE_POOL_CAPACITY; ++i) {
        ResourceEntry *entry = &c->resource_pool[i];
        if (!entry->resource || entry->busy || entry->heap != type || entry->initial_state != initial_state ||
            !same_resource(&entry->desc, desc)) continue;
        const int proven = entry->snapshot_valid || entry->content_id;
        if (!proven || !preserve_snapshots) { reusable = entry; break; }
        if (!reusable || entry->used < reusable->used) reusable = entry;
    }
    // Spare GPU/CPU capacity can retain different sampled images with the same
    // shape. Do not evict other resources just to admit another content version.
    // Raw buffers use ordinary reuse to avoid accumulating changing small uniforms.
    if (reusable && preserve_snapshots && (reusable->snapshot_valid || reusable->content_id) &&
        c->resource_stats.entries < RESOURCE_POOL_CAPACITY &&
        reusable->bytes <= c->resource_stats.limit - c->resource_stats.bytes) reusable = NULL;
    if (reusable) {
        invalidate_attachment(reusable);
        reusable->busy = 1;
        reusable->snapshot_valid = 0;
        reusable->content_id = 0;
        *out = reusable->resource;
        IUnknown_AddRef((IUnknown *)*out);
        ++c->resource_stats.hits;
        return S_OK;
    }
    ++c->resource_stats.misses;
    ResourceEntry *slot = NULL;
    uint64_t allocation_bytes = 0;
    if (c->resource_stats.limit) {
        const D3D12_RESOURCE_ALLOCATION_INFO info = ID3D12Device_GetResourceAllocationInfo(c->device, 0, 1, desc);
        allocation_bytes = info.SizeInBytes;
        if (allocation_bytes && allocation_bytes <= c->resource_stats.limit) {
            for (;;) {
                ResourceEntry *victim = NULL;
                slot = NULL;
                for (UINT i = 0; i < RESOURCE_POOL_CAPACITY; ++i) {
                    ResourceEntry *entry = &c->resource_pool[i];
                    if (!entry->resource) { if (!slot) slot = entry; }
                    else if (!entry->busy && (!victim || entry->used < victim->used)) victim = entry;
                }
                if (slot && allocation_bytes <= c->resource_stats.limit - c->resource_stats.bytes) break;
                slot = NULL;
                if (!victim) break;
                evict_resource(c, victim);
            }
        }
    }
    D3D12_HEAP_PROPERTIES heap = {0}; heap.Type = type;
    const ULONGLONG started = GetTickCount64();
    HRESULT hr = ID3D12Device_CreateCommittedResource(c->device, &heap, 0, desc, initial_state, NULL, &IID_ID3D12Resource, (void **)out);
    c->resource_stats.create_ms += GetTickCount64() - started;
    if (FAILED(hr)) return hr;
    if (slot) {
        *slot = (ResourceEntry){.resource = *out, .desc = *desc, .heap = type, .initial_state = initial_state,
            .bytes = allocation_bytes, .used = ++c->resource_clock, .busy = 1};
        IUnknown_AddRef((IUnknown *)*out);
        c->resource_stats.bytes += allocation_bytes;
        ++c->resource_stats.entries;
    } else ++c->resource_stats.bypasses;
    return hr;
}
/* A proof is tentative while its resource is busy. A failed draw evicts it;
 * successful completion returns it in the declared initial state. Attachments
 * and generic storage never consume this proof, and invalidate it on acquisition. */
static HRESULT acquire_snapshot_resource(Ps5D3D12 *c, const D3D12_RESOURCE_DESC *desc,
    D3D12_RESOURCE_STATES initial_state, const uint8_t *bytes, size_t size, uint64_t content_id,
    ID3D12Resource **out, int *reused) {
    if (c->pending || c->poisoned) return failure(c, E_FAIL, "upload reuse after incomplete GPU work");
    *reused = 0;
    if (content_id && c->resource_stats.limit) {
        /* An immutable snapshot ID proves the contents without a CPU copy or
         * comparison; this works even when the byte-proven cache is off. */
        for (UINT i = 0; i < RESOURCE_POOL_CAPACITY; ++i) {
            ResourceEntry *entry = &c->resource_pool[i];
            if (!entry->resource || entry->busy || entry->content_id != content_id ||
                entry->heap != D3D12_HEAP_TYPE_DEFAULT || entry->initial_state != initial_state ||
                !same_resource(&entry->desc, desc)) continue;
            entry->busy = 1;
            entry->used = ++c->resource_clock;
            *out = entry->resource;
            IUnknown_AddRef((IUnknown *)*out);
            ++c->resource_stats.hits;
            ++c->upload_stats.content_hits;
            c->upload_stats.avoided_bytes += size;
            *reused = 1;
            return S_OK;
        }
        ++c->upload_stats.misses;
        HRESULT hr = acquire_resource(c, desc, D3D12_HEAP_TYPE_DEFAULT, initial_state, 1, out);
        if (FAILED(hr)) return hr;
        for (UINT i = 0; i < RESOURCE_POOL_CAPACITY; ++i)
            if (c->resource_pool[i].resource == *out) { c->resource_pool[i].content_id = content_id; break; }
        return S_OK;
    }
    if (!c->upload_stats.limit || size > c->upload_stats.limit) {
        ++c->upload_stats.misses;
        ++c->upload_stats.bypasses;
        return acquire_resource(c, desc, D3D12_HEAP_TYPE_DEFAULT, initial_state, 0, out);
    }
    for (UINT i = 0; i < RESOURCE_POOL_CAPACITY; ++i) {
        ResourceEntry *entry = &c->resource_pool[i];
        if (!entry->resource || entry->busy || !entry->snapshot_valid || entry->snapshot_size != size ||
            entry->heap != D3D12_HEAP_TYPE_DEFAULT || entry->initial_state != initial_state ||
            !same_resource(&entry->desc, desc) || memcmp(entry->snapshot, bytes, size)) continue;
        entry->busy = 1;
        *out = entry->resource;
        IUnknown_AddRef((IUnknown *)*out);
        ++c->resource_stats.hits;
        if (desc->Dimension == D3D12_RESOURCE_DIMENSION_BUFFER) ++c->upload_stats.buffer_hits;
        else ++c->upload_stats.image_hits;
        c->upload_stats.avoided_bytes += size;
        *reused = 1;
        return S_OK;
    }
    ++c->upload_stats.misses;
    const int preserve = desc->Dimension == D3D12_RESOURCE_DIMENSION_TEXTURE2D &&
        size <= c->upload_stats.limit && c->upload_stats.bytes <= c->upload_stats.limit - size;
    HRESULT hr = acquire_resource(c, desc, D3D12_HEAP_TYPE_DEFAULT, initial_state, preserve, out);
    if (FAILED(hr)) return hr;
    ResourceEntry *entry = NULL;
    for (UINT i = 0; i < RESOURCE_POOL_CAPACITY; ++i)
        if (c->resource_pool[i].resource == *out) { entry = &c->resource_pool[i]; break; }
    if (!entry || !size || size > c->upload_stats.limit) { ++c->upload_stats.bypasses; return S_OK; }
    if (entry->snapshot_capacity < size) {
        discard_snapshot(c, entry);
        while (size > c->upload_stats.limit - c->upload_stats.bytes) {
            ResourceEntry *victim = NULL;
            for (UINT i = 0; i < RESOURCE_POOL_CAPACITY; ++i) {
                ResourceEntry *candidate = &c->resource_pool[i];
                if (candidate->snapshot && !candidate->busy && (!victim || candidate->used < victim->used)) victim = candidate;
            }
            if (!victim) { ++c->upload_stats.bypasses; return S_OK; }
            discard_snapshot(c, victim);
        }
        entry->snapshot = malloc(size);
        if (!entry->snapshot) { ++c->upload_stats.bypasses; return S_OK; }
        entry->snapshot_capacity = size;
        c->upload_stats.bytes += size;
    }
    memcpy(entry->snapshot, bytes, size);
    entry->snapshot_size = size;
    entry->snapshot_valid = 1;
    return S_OK;
}
/* Compare fresh tight guest pixels against a completed readback, including
 * every logical byte but excluding native row padding. No new CPU shadow is
 * allocated. Both members are leased together before other preparation can
 * reuse their storage. Texture states still begin/end at COPY_DEST. */
static HRESULT acquire_attachment(Ps5D3D12 *c, const D3D12_RESOURCE_DESC *desc,
    const D3D12_PLACED_SUBRESOURCE_FOOTPRINT *footprint, UINT64 copy_bytes,
    const uint8_t *pixels, UINT row_bytes, ID3D12Resource **texture, ID3D12Resource **readback, int *reused) {
    if (c->pending || c->poisoned) return failure(c, E_FAIL, "attachment reuse after incomplete GPU work");
    *reused = 0;
    if (c->attachment_stats.enabled) for (UINT i = 0; i < RESOURCE_POOL_CAPACITY; ++i) {
        ResourceEntry *entry = &c->resource_pool[i], *proof = entry->attachment_peer;
        if (!proof || entry->busy || proof->busy || !same_resource(&entry->desc, desc)) continue;
        if (entry->heap != D3D12_HEAP_TYPE_DEFAULT || entry->initial_state != D3D12_RESOURCE_STATE_COPY_DEST ||
            proof->heap != D3D12_HEAP_TYPE_READBACK || proof->desc.Width < copy_bytes) continue;
        D3D12_RANGE range = {0, (SIZE_T)copy_bytes}, empty = {0, 0};
        void *mapped;
        HRESULT hr = ID3D12Resource_Map(proof->resource, 0, &range, &mapped);
        if (FAILED(hr)) return failure(c, hr, "map retained attachment readback");
        int equal = 1;
        const size_t rows = (size_t)desc->Height * footprint->Footprint.Depth;
        if (footprint->Footprint.RowPitch == row_bytes) {
            equal = ps5_d3d12_equal_bytes(pixels, (uint8_t *)mapped + footprint->Offset, (size_t)row_bytes * rows);
        } else for (size_t y = 0; y < rows; ++y) if (!ps5_d3d12_equal_bytes(pixels + y * row_bytes,
            (uint8_t *)mapped + footprint->Offset + (size_t)y * footprint->Footprint.RowPitch, row_bytes)) { equal = 0; break; }
        ID3D12Resource_Unmap(proof->resource, 0, &empty);
        if (!equal) continue;
        entry->busy = proof->busy = 1;
        *texture = entry->resource; *readback = proof->resource;
        IUnknown_AddRef((IUnknown *)*texture); IUnknown_AddRef((IUnknown *)*readback);
        c->resource_stats.hits += 2;
        if (desc->Flags & D3D12_RESOURCE_FLAG_ALLOW_DEPTH_STENCIL) ++c->attachment_stats.depth_hits;
        else ++c->attachment_stats.color_hits;
        c->attachment_stats.avoided_bytes += (uint64_t)row_bytes * rows;
        *reused = 1;
        return S_OK;
    }
    ++c->attachment_stats.misses;
    return acquire_resource(c, desc, D3D12_HEAP_TYPE_DEFAULT, D3D12_RESOURCE_STATE_COPY_DEST, 0, texture);
}
static void remember_attachment(Ps5D3D12 *c, ID3D12Resource *texture, ID3D12Resource *readback) {
    if (!c->attachment_stats.enabled || !texture || !readback || c->pending || c->poisoned) return;
    ResourceEntry *a = NULL, *b = NULL;
    for (UINT i = 0; i < RESOURCE_POOL_CAPACITY; ++i) {
        ResourceEntry *entry = &c->resource_pool[i];
        if (entry->resource == texture) a = entry;
        if (entry->resource == readback) b = entry;
    }
    if (!a || !b) return; // Temporary/unpooled storage has no retained proof.
    invalidate_attachment(a); invalidate_attachment(b);
    a->attachment_peer = b; b->attachment_peer = a;
}
static void return_resource(Ps5D3D12 *c, ID3D12Resource *resource, int completed) {
    if (!resource) return;
    for (UINT i = 0; i < RESOURCE_POOL_CAPACITY; ++i) {
        ResourceEntry *entry = &c->resource_pool[i];
        if (entry->resource != resource) continue;
        if (completed && !c->pending && !c->poisoned) {
            entry->busy = 0;
            entry->used = ++c->resource_clock;
        } else evict_resource(c, entry); // Unknown state is never returned to the idle pool.
        break;
    }
    retire(c, resource);
}
static D3D12_RESOURCE_DESC graphics_buffer_desc(UINT64 size) {
    // Power-of-two capacity classes share storage across nearby logical sizes.
    // Views/copies still use the original, validated byte count.
    UINT64 capacity = 256;
    while (capacity < size) capacity <<= 1;
    D3D12_RESOURCE_DESC desc = {0};
    desc.Dimension = D3D12_RESOURCE_DIMENSION_BUFFER;
    desc.Width = capacity; desc.Height = desc.DepthOrArraySize = desc.MipLevels = desc.SampleDesc.Count = 1;
    desc.Layout = D3D12_TEXTURE_LAYOUT_ROW_MAJOR;
    return desc;
}
static HRESULT graphics_buffer(Ps5D3D12 *c, UINT64 size, D3D12_HEAP_TYPE type, ID3D12Resource **out) {
    if (!size || size > (UINT64_C(1) << 63)) return E_INVALIDARG;
    const D3D12_RESOURCE_DESC desc = graphics_buffer_desc(size);
    // Default buffers decay to COMMON after ExecuteCommandLists completes.
    const D3D12_RESOURCE_STATES state = type == D3D12_HEAP_TYPE_UPLOAD ? D3D12_RESOURCE_STATE_GENERIC_READ :
        type == D3D12_HEAP_TYPE_READBACK ? D3D12_RESOURCE_STATE_COPY_DEST : D3D12_RESOURCE_STATE_COMMON;
    return acquire_resource(c, &desc, type, state, 0, out);
}
static void evict_shader(Ps5D3D12 *c, ShaderEntry *entry) {
    if (!entry->code) return;
    c->cache_stats.shader_bytes -= entry->bytes;
    --c->cache_stats.shader_entries;
    ++c->cache_stats.shader_evictions;
    release(entry->code);
    free(entry->words);
    memset(entry, 0, sizeof(*entry));
}
static void evict_pipeline(Ps5D3D12 *c, PipelineEntry *entry) {
    if (!entry->pipeline) return;
    --c->cache_stats.pipeline_entries;
    ++c->cache_stats.pipeline_evictions;
    retire(c, entry->pipeline);
    retire(c, entry->root);
    memset(entry, 0, sizeof(*entry));
}
void ps5_d3d12_cache_stats(Ps5D3D12 *c, Ps5D3D12CacheStats *stats) {
    if (c && stats) *stats = c->cache_stats;
}
int32_t ps5_d3d12_cache_limits(Ps5D3D12 *c, uint32_t shaders, uint32_t pipelines) {
    if (!c || shaders > SHADER_CACHE_CAPACITY || pipelines > PIPELINE_CACHE_CAPACITY) return E_INVALIDARG;
    HRESULT hr = wait_idle(c);
    if (FAILED(hr)) return hr;
    for (UINT i = 0; i < PIPELINE_CACHE_CAPACITY; ++i) evict_pipeline(c, &c->pipeline_cache[i]);
    for (UINT i = 0; i < SHADER_CACHE_CAPACITY; ++i) evict_shader(c, &c->shader_cache[i]);
    c->shader_limit = shaders;
    c->pipeline_limit = pipelines;
    c->cache_stats.enabled = shaders != 0 || pipelines != 0;
    return S_OK;
}
static int cached_pipeline(Ps5D3D12 *c, const PipelineKey *key, ID3D12RootSignature **root, ID3D12PipelineState **pipeline) {
    for (UINT i = 0; i < c->pipeline_limit; ++i) {
        PipelineEntry *entry = &c->pipeline_cache[i];
        if (!entry->pipeline || memcmp(&entry->key, key, sizeof(*key))) continue;
        entry->used = ++c->cache_clock;
        ++c->cache_stats.pipeline_hits;
        *root = entry->root; *pipeline = entry->pipeline;
        IUnknown_AddRef((IUnknown *)*root); IUnknown_AddRef((IUnknown *)*pipeline);
        return 1;
    }
    ++c->cache_stats.pipeline_misses;
    return 0;
}
static void remember_pipeline(Ps5D3D12 *c, const PipelineKey *key, ID3D12RootSignature *root, ID3D12PipelineState *pipeline) {
    if (!c->pipeline_limit) return;
    PipelineEntry *victim = &c->pipeline_cache[0];
    for (UINT i = 0; i < c->pipeline_limit; ++i) {
        PipelineEntry *entry = &c->pipeline_cache[i];
        if (!entry->pipeline) { victim = entry; break; }
        if (entry->used < victim->used) victim = entry;
    }
    evict_pipeline(c, victim);
    victim->key = *key; victim->root = root; victim->pipeline = pipeline;
    victim->used = ++c->cache_clock;
    IUnknown_AddRef((IUnknown *)root); IUnknown_AddRef((IUnknown *)pipeline);
    ++c->cache_stats.pipeline_entries;
}
static HRESULT begin(Ps5D3D12 *c) {
    if (c->poisoned) return failure(c, E_FAIL, "submission after an incomplete GPU operation");
    HRESULT hr = wait_idle(c);
    if (FAILED(hr)) return hr;
    hr = ID3D12CommandAllocator_Reset(c->allocator);
    if (FAILED(hr)) return failure(c, hr, "Reset command allocator");
    hr = ID3D12GraphicsCommandList_Reset(c->commands, c->allocator, NULL);
    return FAILED(hr) ? failure(c, hr, "Reset command list") : hr;
}
static HRESULT submit(Ps5D3D12 *c) {
    HRESULT hr = ID3D12GraphicsCommandList_Close(c->commands);
    if (FAILED(hr)) return failure(c, hr, "Close command list");
    ID3D12CommandList *lists[] = { (ID3D12CommandList *)c->commands };
    c->pending = 1;
    ID3D12CommandQueue_ExecuteCommandLists(c->queue, 1, lists);
    const UINT64 next = c->submitted + 1;
    c->submitted = next;
    hr = ID3D12CommandQueue_Signal(c->queue, c->fence, next);
    if (FAILED(hr)) { c->poisoned = 1; return failure(c, hr, "Signal fence"); }
    hr = wait_idle(c);
    if (FAILED(hr)) c->poisoned = 1;
    return hr;
}
static void transition(Ps5D3D12 *c, ID3D12Resource *resource, D3D12_RESOURCE_STATES before, D3D12_RESOURCE_STATES after) {
    if (before == after) return;
    D3D12_RESOURCE_BARRIER barrier = {0};
    barrier.Type = D3D12_RESOURCE_BARRIER_TYPE_TRANSITION;
    barrier.Transition.pResource = resource;
    barrier.Transition.StateBefore = before;
    barrier.Transition.StateAfter = after;
    barrier.Transition.Subresource = D3D12_RESOURCE_BARRIER_ALL_SUBRESOURCES;
    ID3D12GraphicsCommandList_ResourceBarrier(c->commands, 1, &barrier);
}
static D3D12_CPU_DESCRIPTOR_HANDLE rtv(Ps5D3D12 *c, UINT index) {
    D3D12_CPU_DESCRIPTOR_HANDLE h = ID3D12DescriptorHeap_GetCPUDescriptorHandleForHeapStart(c->rtv_heap);
    h.ptr += (SIZE_T)index * c->rtv_stride;
    return h;
}
static HRESULT buffer(Ps5D3D12 *c, UINT64 size, D3D12_HEAP_TYPE type, D3D12_RESOURCE_STATES state, D3D12_RESOURCE_FLAGS flags, ID3D12Resource **out) {
    D3D12_HEAP_PROPERTIES heap = {0};
    heap.Type = type;
    D3D12_RESOURCE_DESC desc = {0};
    desc.Dimension = D3D12_RESOURCE_DIMENSION_BUFFER;
    desc.Width = size;
    desc.Height = 1;
    desc.DepthOrArraySize = 1;
    desc.MipLevels = 1;
    desc.SampleDesc.Count = 1;
    desc.Layout = D3D12_TEXTURE_LAYOUT_ROW_MAJOR;
    desc.Flags = flags;
    return ID3D12Device_CreateCommittedResource(c->device, &heap, D3D12_HEAP_FLAG_NONE, &desc, state, NULL, &IID_ID3D12Resource, (void **)out);
}

int32_t ps5_d3d12_create(Ps5D3D12 **out, Ps5D3D12Info *info, int debug, char *error, size_t error_size) {
    if (!out || !info || !error || !error_size) return E_INVALIDARG;
    *out = NULL;
    memset(info, 0, sizeof(*info));
    error[0] = 0;
    Ps5D3D12 *c = calloc(1, sizeof(*c));
    if (!c) return E_OUTOFMEMORY;
    c->resource_stats.limit = RESOURCE_POOL_BYTES;
    // Exact upload reuse is opt-in until full-frame measurements establish a
    // gain: snapshot comparisons can cost more than the copies they avoid.
    char pool_option[8] = {0};
    if (GetEnvironmentVariableA("PS5_D3D12_RESOURCE_POOL", pool_option, sizeof(pool_option)) == 1 && pool_option[0] == '0')
        c->resource_stats.limit = 0;
    char pool_mib[16] = {0};
    const DWORD pool_mib_length = GetEnvironmentVariableA("PS5_D3D12_RESOURCE_POOL_MIB", pool_mib, sizeof(pool_mib));
    if (pool_mib_length && pool_mib_length < sizeof(pool_mib) && c->resource_stats.limit) {
        const uint64_t mib = strtoull(pool_mib, NULL, 10);
        if (mib) c->resource_stats.limit = mib * 1024 * 1024 < RESOURCE_POOL_MAX_BYTES ? mib * 1024 * 1024 : RESOURCE_POOL_MAX_BYTES;
    }
    char upload_option[8] = {0};
    if (GetEnvironmentVariableA("PS5_D3D12_UPLOAD_CACHE", upload_option, sizeof(upload_option)) == 1 && upload_option[0] == '1')
        c->upload_stats.limit = UPLOAD_CACHE_BYTES;
    char attachment_option[8] = {0};
    if (GetEnvironmentVariableA("PS5_D3D12_ATTACHMENT_CACHE", attachment_option, sizeof(attachment_option)) == 1 && attachment_option[0] == '1')
        c->attachment_stats.enabled = 1;
    char cache_option[8] = {0};
    const DWORD option_length = GetEnvironmentVariableA("PS5_D3D12_CACHE", cache_option, sizeof(cache_option));
    if (option_length != 1 || cache_option[0] != '0') {
        c->shader_limit = SHADER_CACHE_CAPACITY;
        c->pipeline_limit = PIPELINE_CACHE_CAPACITY;
        c->cache_stats.enabled = 1;
    }
    HRESULT hr = S_OK;
    IDXGIAdapter1 *selected = NULL;
    ID3D12Debug *debugger = NULL;
    SIZE_T largest = 0;
    DXGI_ADAPTER_DESC1 selected_desc = {0};
    c->dxgi_lib = LoadLibraryExW(L"dxgi.dll", NULL, LOAD_LIBRARY_SEARCH_SYSTEM32);
    c->d3d12_lib = LoadLibraryExW(L"d3d12.dll", NULL, LOAD_LIBRARY_SEARCH_SYSTEM32);
    if (!c->dxgi_lib || !c->d3d12_lib) { hr = failure(c, HRESULT_FROM_WIN32(ERROR_MOD_NOT_FOUND), "DirectX 12 system libraries"); goto done; }
    CreateFactoryFn factory_fn = (CreateFactoryFn)GetProcAddress(c->dxgi_lib, "CreateDXGIFactory1");
    CreateDeviceFn device_fn = (CreateDeviceFn)GetProcAddress(c->d3d12_lib, "D3D12CreateDevice");
    c->serialize = (SerializeRootFn)GetProcAddress(c->d3d12_lib, "D3D12SerializeRootSignature");
    if (!factory_fn || !device_fn || !c->serialize) { hr = failure(c, E_NOINTERFACE, "DirectX 12 entry points"); goto done; }
    if (debug) {
        GetDebugFn get_debug = (GetDebugFn)GetProcAddress(c->d3d12_lib, "D3D12GetDebugInterface");
        if (!get_debug) { hr = failure(c, E_NOINTERFACE, "D3D12 debug interface"); goto done; }
        TRY(get_debug(&IID_ID3D12Debug, (void **)&debugger));
        ID3D12Debug_EnableDebugLayer(debugger);
        info->debug_enabled = 1;
    }
    TRY(factory_fn(&IID_IDXGIFactory4, (void **)&c->factory));
    for (UINT index = 0;; ++index) {
        IDXGIAdapter1 *adapter = NULL;
        hr = IDXGIFactory4_EnumAdapters1(c->factory, index, &adapter);
        if (hr == DXGI_ERROR_NOT_FOUND) { hr = S_OK; break; }
        if (FAILED(hr)) { failure(c, hr, "EnumAdapters1"); goto done; }
        DXGI_ADAPTER_DESC1 desc = {0};
        HRESULT result = IDXGIAdapter1_GetDesc1(adapter, &desc);
        if (SUCCEEDED(result) && !(desc.Flags & DXGI_ADAPTER_FLAG_SOFTWARE) &&
            SUCCEEDED(device_fn((IUnknown *)adapter, D3D_FEATURE_LEVEL_11_0, &IID_ID3D12Device, NULL)) &&
            (!selected || desc.DedicatedVideoMemory > largest)) {
            release(selected);
            selected = adapter;
            selected_desc = desc;
            largest = desc.DedicatedVideoMemory;
        } else release(adapter);
    }
    if (!selected) { hr = failure(c, DXGI_ERROR_UNSUPPORTED, "hardware D3D12 adapter selection"); goto done; }
    TRY(device_fn((IUnknown *)selected, D3D_FEATURE_LEVEL_11_0, &IID_ID3D12Device, (void **)&c->device));
    WideCharToMultiByte(CP_UTF8, 0, selected_desc.Description, -1, info->adapter, sizeof(info->adapter), NULL, NULL);
    info->dedicated_bytes = largest;
    info->vendor_id = selected_desc.VendorId;
    info->device_id = selected_desc.DeviceId;
    // Request only the model used by this backend, including on older runtimes
    // which reject queries for shader models they do not recognize.
    D3D12_FEATURE_DATA_SHADER_MODEL model = { D3D_SHADER_MODEL_6_0 };
    c->shader_model = SUCCEEDED(ID3D12Device_CheckFeatureSupport(c->device, D3D12_FEATURE_SHADER_MODEL, &model, sizeof(model))) ? model.HighestShaderModel : D3D_SHADER_MODEL_5_1;
    D3D12_FEATURE_DATA_D3D12_OPTIONS1 wave = {0};
    if (SUCCEEDED(ID3D12Device_CheckFeatureSupport(c->device, D3D12_FEATURE_D3D12_OPTIONS1, &wave, sizeof(wave)))) {
        c->wave_ops = wave.WaveOps;
        info->wave_lane_min = wave.WaveLaneCountMin;
        info->wave_lane_max = wave.WaveLaneCountMax;
    }
    info->shader_model = c->shader_model;
    info->wave_ops = c->wave_ops;
    D3D12_FEATURE_DATA_D3D12_OPTIONS16 bias_options = {0};
    if (SUCCEEDED(ID3D12Device_CheckFeatureSupport(c->device, D3D12_FEATURE_D3D12_OPTIONS16, &bias_options, sizeof(bias_options))))
        c->float_depth_bias = bias_options.DynamicDepthBiasSupported;
    if (debug) TRY(ID3D12Device_QueryInterface(c->device, &IID_ID3D12InfoQueue, (void **)&c->messages));
    D3D12_COMMAND_QUEUE_DESC queue = {0};
    queue.Type = D3D12_COMMAND_LIST_TYPE_DIRECT;
    TRY(ID3D12Device_CreateCommandQueue(c->device, &queue, &IID_ID3D12CommandQueue, (void **)&c->queue));
    TRY(ID3D12Device_CreateCommandAllocator(c->device, D3D12_COMMAND_LIST_TYPE_DIRECT, &IID_ID3D12CommandAllocator, (void **)&c->allocator));
    TRY(ID3D12Device_CreateCommandList(c->device, 0, D3D12_COMMAND_LIST_TYPE_DIRECT, c->allocator, NULL, &IID_ID3D12GraphicsCommandList, (void **)&c->commands));
    TRY(ID3D12GraphicsCommandList_Close(c->commands));
    TRY(ID3D12Device_CreateFence(c->device, 0, D3D12_FENCE_FLAG_NONE, &IID_ID3D12Fence, (void **)&c->fence));
    c->event = CreateEventW(NULL, FALSE, FALSE, NULL);
    if (!c->event) { hr = failure(c, HRESULT_FROM_WIN32(GetLastError()), "CreateEventW"); goto done; }
    D3D12_DESCRIPTOR_HEAP_DESC heap = {0};
    heap.Type = D3D12_DESCRIPTOR_HEAP_TYPE_RTV;
    heap.NumDescriptors = BACK_BUFFERS + 8;
    TRY(ID3D12Device_CreateDescriptorHeap(c->device, &heap, &IID_ID3D12DescriptorHeap, (void **)&c->rtv_heap));
    c->rtv_stride = ID3D12Device_GetDescriptorHandleIncrementSize(c->device, heap.Type);
    heap.Type = D3D12_DESCRIPTOR_HEAP_TYPE_DSV;
    heap.NumDescriptors = 1;
    TRY(ID3D12Device_CreateDescriptorHeap(c->device, &heap, &IID_ID3D12DescriptorHeap, (void **)&c->dsv_heap));
done:
    release(debugger);
    release(selected);
    if (FAILED(hr)) {
        snprintf(error, error_size, "%s", c->error);
        ps5_d3d12_destroy(c);
    } else *out = c;
    return hr;
}

void ps5_d3d12_destroy(Ps5D3D12 *c) {
    if (!c) return;
    wait_idle(c);
    if (c->pending && c->device && SUCCEEDED(ID3D12Device_GetDeviceRemovedReason(c->device))) {
        fprintf(stderr, "[d3d12] GPU did not finish; retaining in-flight objects until process exit\n");
        return;
    }
    while (c->retired) {
        RetiredObject *node = c->retired;
        c->retired = node->next;
        release(node->object); free(node);
    }
    for (UINT i = 0; i < PIPELINE_CACHE_CAPACITY; ++i) evict_pipeline(c, &c->pipeline_cache[i]);
    for (UINT i = 0; i < SHADER_CACHE_CAPACITY; ++i) evict_shader(c, &c->shader_cache[i]);
    for (UINT i = 0; i < BACK_BUFFERS; ++i) release(c->back_buffers[i]);
    for (UINT i = 0; i < RESOURCE_POOL_CAPACITY; ++i) evict_resource(c, &c->resource_pool[i]);
    release(c->swapchain);
    release(c->present_pipeline);
    release(c->graphics_pipeline);
    release(c->compute_pipeline);
    release(c->graphics_root);
    release(c->compute_root);
    release(c->rtv_heap);
    release(c->dsv_heap);
    release(c->draw_views);
    release(c->draw_samplers);
    release(c->commands);
    release(c->allocator);
    release(c->fence);
    release(c->queue);
    release(c->messages);
    release(c->device);
    release(c->factory);
    if (c->event) CloseHandle(c->event);
    ps5_dxc_destroy(c->dxc);
    if (c->compiler_lib) FreeLibrary(c->compiler_lib);
    if (c->d3d12_lib) FreeLibrary(c->d3d12_lib);
    if (c->dxgi_lib) FreeLibrary(c->dxgi_lib);
    free(c);
}
const char *ps5_d3d12_error(Ps5D3D12 *c) { return c->error; }

int32_t ps5_d3d12_buffer_roundtrip(Ps5D3D12 *c, const uint8_t *source, uint8_t *destination, size_t size) {
    if (!c || !source || !destination || !size) return E_INVALIDARG;
    HRESULT hr;
    ID3D12Resource *upload = NULL, *gpu = NULL, *readback = NULL;
    void *mapped = NULL;
    D3D12_RANGE empty = {0, 0}, entire = {0, size};
    TRY(buffer(c, size, D3D12_HEAP_TYPE_UPLOAD, D3D12_RESOURCE_STATE_GENERIC_READ, 0, &upload));
    TRY(buffer(c, size, D3D12_HEAP_TYPE_DEFAULT, D3D12_RESOURCE_STATE_COPY_DEST, 0, &gpu));
    TRY(buffer(c, size, D3D12_HEAP_TYPE_READBACK, D3D12_RESOURCE_STATE_COPY_DEST, 0, &readback));
    TRY(ID3D12Resource_Map(upload, 0, &empty, &mapped));
    memcpy(mapped, source, size);
    ID3D12Resource_Unmap(upload, 0, &entire);
    TRY(begin(c));
    ID3D12GraphicsCommandList_CopyBufferRegion(c->commands, gpu, 0, upload, 0, size);
    transition(c, gpu, D3D12_RESOURCE_STATE_COPY_DEST, D3D12_RESOURCE_STATE_COPY_SOURCE);
    ID3D12GraphicsCommandList_CopyBufferRegion(c->commands, readback, 0, gpu, 0, size);
    TRY(submit(c));
    TRY(ID3D12Resource_Map(readback, 0, &entire, &mapped));
    memcpy(destination, mapped, size);
    ID3D12Resource_Unmap(readback, 0, &empty);
done:
    retire(c, readback); retire(c, gpu); retire(c, upload);
    return hr;
}

static HRESULT load_compiler(Ps5D3D12 *c) {
    if (!c->compiler_lib) {
        c->compiler_lib = LoadLibraryExW(L"d3dcompiler_47.dll", NULL, LOAD_LIBRARY_SEARCH_SYSTEM32);
        if (!c->compiler_lib) return failure(c, HRESULT_FROM_WIN32(GetLastError()), "D3DCompiler_47");
        c->compile = (CompileFn)GetProcAddress(c->compiler_lib, "D3DCompile");
        c->create_blob = (CreateBlobFn)GetProcAddress(c->compiler_lib, "D3DCreateBlob");
    }
    if (!c->compile) return failure(c, E_NOINTERFACE, "D3DCompile");
    if (!c->create_blob) return failure(c, E_NOINTERFACE, "D3DCreateBlob");
    return S_OK;
}
static HRESULT compile(Ps5D3D12 *c, const char *source, const char *entry, const char *profile, ID3DBlob **blob) {
    HRESULT hr = load_compiler(c);
    if (FAILED(hr)) return hr;
    ID3DBlob *errors = NULL;
    hr = c->compile(source, strlen(source), "PS5PCEM native D3D12", NULL, NULL, entry, profile, D3DCOMPILE_ENABLE_STRICTNESS | D3DCOMPILE_OPTIMIZATION_LEVEL3, 0, blob, &errors);
    if (FAILED(hr)) snprintf(c->error, sizeof(c->error), "HLSL %s/%s: %.*s", entry, profile, errors ? (int)ID3D10Blob_GetBufferSize(errors) : 0, errors ? (char *)ID3D10Blob_GetBufferPointer(errors) : "");
    release(errors);
    return hr;
}
static HRESULT compile_dxil(Ps5D3D12 *c, const char *source, const char *profile, ID3DBlob **blob) {
    HRESULT hr = load_compiler(c);
    if (FAILED(hr)) return hr;
    if (!c->dxc) {
        hr = ps5_dxc_create(&c->dxc, c->error, sizeof(c->error));
        if (FAILED(hr)) return hr;
    }
    Ps5DxcCode result = {0};
    hr = ps5_dxc_compile(c->dxc, source, profile, &result, c->error, sizeof(c->error));
    if (SUCCEEDED(hr)) {
        hr = c->create_blob(result.size, blob);
        if (SUCCEEDED(hr)) memcpy(ID3D10Blob_GetBufferPointer(*blob), result.bytes, result.size);
        else failure(c, hr, "create DXIL cache blob");
    }
    ps5_dxc_release(&result);
    return hr;
}
static HRESULT root_signature(Ps5D3D12 *c, int compute, ID3D12RootSignature **out) {
    D3D12_ROOT_PARAMETER params[2] = {0};
    params[0].ParameterType = D3D12_ROOT_PARAMETER_TYPE_32BIT_CONSTANTS;
    params[0].Constants.Num32BitValues = 8;
    params[0].ShaderVisibility = D3D12_SHADER_VISIBILITY_ALL;
    params[1].ParameterType = D3D12_ROOT_PARAMETER_TYPE_UAV;
    params[1].ShaderVisibility = D3D12_SHADER_VISIBILITY_ALL;
    D3D12_ROOT_SIGNATURE_DESC desc = {0};
    desc.NumParameters = compute ? 2 : 1;
    desc.pParameters = params;
    desc.Flags = compute ? 0 : D3D12_ROOT_SIGNATURE_FLAG_ALLOW_INPUT_ASSEMBLER_INPUT_LAYOUT;
    ID3DBlob *blob = NULL, *errors = NULL;
    HRESULT hr = c->serialize(&desc, D3D_ROOT_SIGNATURE_VERSION_1, &blob, &errors);
    if (SUCCEEDED(hr)) hr = ID3D12Device_CreateRootSignature(c->device, 0, ID3D10Blob_GetBufferPointer(blob), ID3D10Blob_GetBufferSize(blob), &IID_ID3D12RootSignature, (void **)out);
    release(blob); release(errors);
    return hr;
}

/* SPIR-V is the shared shader IR, not a host graphics API here. SPIRV-Cross
 * emits HLSL, which the Windows compiler turns into native D3D bytecode.
 * Reflection rejects resources not yet bound by this backend. */
static HRESULT compile_spirv_uncached(Ps5D3D12 *c, const uint32_t *words, size_t word_count,
    SpvExecutionModel stage, uint32_t buffer_count, uint32_t image_count, uint32_t scalars, uint32_t storage_count, ID3DBlob **code) {
    spvc_context context = NULL;
    spvc_parsed_ir ir = NULL;
    spvc_compiler compiler = NULL;
    spvc_compiler_options options = NULL;
    spvc_resources resources = NULL;
    spvc_set active = NULL;
    HRESULT hr = E_FAIL;
    const char *source = NULL;
    int needs_wave = 0, needs_layer = 0;
    if (spvc_context_create(&context) != SPVC_SUCCESS) return E_OUTOFMEMORY;
#define CROSS(expr) do { if ((expr) != SPVC_SUCCESS) { snprintf(c->error, sizeof(c->error), "SPIRV-Cross %s: %s", #expr, spvc_context_get_last_error_string(context)); goto done; } } while (0)
    CROSS(spvc_context_parse_spirv(context, words, word_count, &ir));
    CROSS(spvc_context_create_compiler(context, SPVC_BACKEND_HLSL, ir, SPVC_CAPTURE_MODE_TAKE_OWNERSHIP, &compiler));
    // Capabilities, not compiler error strings, select the bytecode format.
    // The complete SPIR-V remains the cache key, so DXIL and DXBC cannot alias.
    const SpvCapability *capabilities = NULL;
    size_t capability_count = 0;
    CROSS(spvc_compiler_get_declared_capabilities(compiler, &capabilities, &capability_count));
    for (size_t i = 0; i < capability_count; ++i) {
        if (capabilities[i] >= SpvCapabilityGroupNonUniform && capabilities[i] <= SpvCapabilityGroupNonUniformQuad) needs_wave = 1;
        if (capabilities[i] == SpvCapabilityShaderViewportIndexLayerEXT || capabilities[i] == SpvCapabilityShaderLayer) needs_layer = 1;
    }
    if (needs_wave && (c->shader_model < D3D_SHADER_MODEL_6_0 || !c->wave_ops)) {
        hr = failure(c, DXGI_ERROR_UNSUPPORTED, "shader requires Shader Model 6.0 and hardware WaveOps");
        goto done;
    }
    if (needs_layer && stage == SpvExecutionModelVertex) {
        D3D12_FEATURE_DATA_D3D12_OPTIONS support = {0};
        if (FAILED(ID3D12Device_CheckFeatureSupport(c->device, D3D12_FEATURE_D3D12_OPTIONS, &support, sizeof(support))) ||
            !support.VPAndRTArrayIndexFromAnyShaderFeedingRasterizerSupportedWithoutGSEmulation) {
            hr = failure(c, DXGI_ERROR_UNSUPPORTED, "vertex render-target layer output is unsupported by this device"); goto done;
        }
    }
    CROSS(spvc_compiler_set_entry_point(compiler, "main", stage));
    CROSS(spvc_compiler_create_compiler_options(compiler, &options));
    CROSS(spvc_compiler_options_set_uint(options, SPVC_COMPILER_OPTION_HLSL_SHADER_MODEL, needs_wave ? 60 : 51));
    CROSS(spvc_compiler_options_set_bool(options, SPVC_COMPILER_OPTION_HLSL_FORCE_STORAGE_BUFFER_AS_UAV, stage == SpvExecutionModelGLCompute));
    if (stage == SpvExecutionModelVertex)
        CROSS(spvc_compiler_options_set_bool(options, SPVC_COMPILER_OPTION_HLSL_SUPPORT_NONZERO_BASE_VERTEX_BASE_INSTANCE, SPVC_TRUE));
    CROSS(spvc_compiler_install_compiler_options(compiler, options));
    CROSS(spvc_compiler_get_active_interface_variables(compiler, &active));
    CROSS(spvc_compiler_set_enabled_interface_variables(compiler, active));
    CROSS(spvc_compiler_create_shader_resources_for_active_variables(compiler, &resources, active));
    for (spvc_resource_type kind = SPVC_RESOURCE_TYPE_UNIFORM_BUFFER; kind <= SPVC_RESOURCE_TYPE_SHADER_RECORD_BUFFER; ++kind) {
        if (kind == SPVC_RESOURCE_TYPE_STAGE_INPUT || kind == SPVC_RESOURCE_TYPE_STAGE_OUTPUT || kind == SPVC_RESOURCE_TYPE_RAY_QUERY) continue;
        const spvc_reflected_resource *list = NULL;
        size_t count = 0;
        CROSS(spvc_resources_get_resource_list_for_type(resources, kind, &list, &count));
        if (!count) continue;
        const int storage = kind == SPVC_RESOURCE_TYPE_STORAGE_BUFFER;
        const int sampled = kind == SPVC_RESOURCE_TYPE_SAMPLED_IMAGE;
        const int typed = kind == SPVC_RESOURCE_TYPE_STORAGE_IMAGE && stage == SpvExecutionModelGLCompute;
        const uint32_t expected_count = storage ? buffer_count : sampled ? image_count : 0;
        // For compute, `scalars` instead selects the persistent GDS block,
        // bound as one UAV immediately after the guest storage array.
        if ((!storage && !sampled && !typed) || count > (typed ? storage_count : storage ? 1u + (scalars != 0) + (stage != SpvExecutionModelVertex) : SAMPLED_BANK_COUNT)) {
            snprintf(c->error, sizeof(c->error), "D3D12 shader resource kind %u/count %zu is not supported by this pipeline", kind, count);
            goto done;
        }
        for (size_t resource = 0; resource < count; ++resource) {
            const unsigned set = spvc_compiler_get_decoration(compiler, list[resource].id, SpvDecorationDescriptorSet);
            const unsigned binding = spvc_compiler_get_decoration(compiler, list[resource].id, SpvDecorationBinding);
            spvc_type type = spvc_compiler_get_type_handle(compiler, list[resource].type_id);
            if (typed) {
                if (set != 0 || binding < 2 || binding - 2 >= storage_count || spvc_type_get_num_array_dimensions(type) ||
                    spvc_type_get_image_multisampled(type) || spvc_type_get_image_is_depth(type) ||
                    (spvc_type_get_image_dimension(type) != SpvDim2D && spvc_type_get_image_dimension(type) != SpvDim3D)) {
                    hr = failure(c, E_INVALIDARG, "compute storage image descriptor mismatch"); goto done;
                }
                spvc_hlsl_resource_binding remap;
                spvc_hlsl_resource_binding_init(&remap);
                remap.stage = stage; remap.desc_set = set; remap.binding = binding;
                remap.uav.register_space = 1; remap.uav.register_binding = binding - 2;
                CROSS(spvc_compiler_hlsl_add_resource_binding(compiler, &remap));
                continue;
            }
            const int scalar = storage && scalars && binding == 10 && stage != SpvExecutionModelGLCompute;
            const int global = storage && scalars && binding == PS5_GDS_BINDING && stage == SpvExecutionModelGLCompute;
            const int status = storage && (stage == SpvExecutionModelFragment || stage == SpvExecutionModelGLCompute) && set == 1 && binding == 0;
            // Shared SPIR-V banks: 2D=1, CubeArray=36, 2DArray=37, 3D=35, uint 2D=41.
            // Give each a distinct HLSL register range. The root signature
            // aliases those SRV ranges onto the same proven snapshot slots.
            const int image_bank = binding == 1 ? 0 : binding == 36 ? 1 : binding == 37 ? 2 : binding == 35 ? 3 : binding == PS5_UINT_2D_BINDING ? 4 : -1;
            if ((!status && set != 0) || (scalar || global || status ? spvc_type_get_num_array_dimensions(type) != 0 :
                (!expected_count || (storage ? binding != 0 : image_bank < 0) || spvc_type_get_num_array_dimensions(type) != 1 ||
                !spvc_type_array_dimension_is_literal(type, 0) || spvc_type_get_array_dimension(type, 0) != expected_count))) {
                snprintf(c->error, sizeof(c->error), "D3D12 descriptor array mismatch: kind %u, binding %u, expected %u elements", kind, binding, expected_count);
                goto done;
            }
            if (sampled && (spvc_type_get_image_dimension(type) != (image_bank == 1 ? SpvDimCube : image_bank == 3 ? SpvDim3D : SpvDim2D) ||
                !!spvc_type_get_image_arrayed(type) != (image_bank == 1 || image_bank == 2) ||
                spvc_type_get_image_multisampled(type) || spvc_type_get_image_is_depth(type))) {
                snprintf(c->error, sizeof(c->error), "D3D12 sampled image requires a matching non-depth, single-sample 2D/cube/array/3D bank");
                goto done;
            }
            spvc_hlsl_resource_binding remap;
            spvc_hlsl_resource_binding_init(&remap);
            remap.stage = stage; remap.desc_set = set; remap.binding = binding;
            remap.uav.register_space = remap.srv.register_space = remap.sampler.register_space = 0;
            remap.uav.register_binding = remap.srv.register_binding = remap.sampler.register_binding = 0;
            // Graphics capture rejects writes before translation. Expose those
            // snapshots as read-only raw SRVs, including in the vertex stage.
            // Compute retains writable UAVs and its existing writeback path.
            if (storage && !status && stage != SpvExecutionModelGLCompute)
                spvc_compiler_set_decoration(compiler, list[resource].id, SpvDecorationNonWritable, 0);
            if (sampled) {
                remap.srv.register_binding = buffer_count + image_bank * image_count;
                remap.sampler.register_binding = image_bank * image_count;
            }
            if (scalar) remap.srv.register_space = 1;
            if (global) remap.uav.register_binding = buffer_count;
            if (status) remap.uav.register_space = 2;
            CROSS(spvc_compiler_hlsl_add_resource_binding(compiler, &remap));
        }
    }
    CROSS(spvc_compiler_compile(compiler, &source));
    // Opt-in, bounded diagnostics: keep only the most recent program of each
    // stage. Useful when a driver/compiler fails after resource preparation.
    const char *dump_prefix = getenv("PS5_D3D12_SHADER_DUMP");
    if (dump_prefix && dump_prefix[0]) {
        char path[32768];
        const char *suffix = stage == SpvExecutionModelVertex ? "vs" : stage == SpvExecutionModelFragment ? "ps" : "cs";
        int count = snprintf(path, sizeof(path), "%s.%s.hlsl", dump_prefix, suffix);
        if (count > 0 && (size_t)count < sizeof(path)) {
            FILE *dump = fopen(path, "wb");
            if (dump) { fwrite(source, 1, strlen(source), dump); fclose(dump); }
        }
    }
    if (needs_wave)
        hr = compile_dxil(c, source, stage == SpvExecutionModelGLCompute ? "cs_6_0" : stage == SpvExecutionModelVertex ? "vs_6_0" : "ps_6_0", code);
    else
        hr = compile(c, source, "main", stage == SpvExecutionModelGLCompute ? "cs_5_1" : stage == SpvExecutionModelVertex ? "vs_5_1" : "ps_5_1", code);
done:
    spvc_context_destroy(context);
    return hr;
#undef CROSS
}

static HRESULT compile_spirv(Ps5D3D12 *c, const uint32_t *words, size_t word_count,
    SpvExecutionModel stage, uint32_t buffer_count, uint32_t image_count, uint32_t scalars, uint32_t storage_count, ID3DBlob **code, uint64_t *id) {
    if (word_count > SIZE_MAX / sizeof(*words)) return E_INVALIDARG;
    const size_t word_bytes = word_count * sizeof(*words);
    uint64_t hash = UINT64_C(14695981039346656037);
    for (size_t i = 0; i < word_count; ++i) { hash ^= words[i]; hash *= UINT64_C(1099511628211); }
    for (UINT i = 0; i < c->shader_limit; ++i) {
        ShaderEntry *entry = &c->shader_cache[i];
        if (!entry->code || entry->hash != hash || entry->word_count != word_count || entry->stage != stage ||
            entry->buffers != buffer_count || entry->images != image_count || entry->scalars != scalars || entry->storage_images != storage_count || memcmp(entry->words, words, word_bytes)) continue;
        ++c->cache_stats.shader_hits;
        entry->used = ++c->cache_clock;
        *code = entry->code; *id = entry->id;
        IUnknown_AddRef((IUnknown *)*code);
        return S_OK;
    }
    ++c->cache_stats.shader_misses;
    const ULONGLONG started = GetTickCount64();
    HRESULT hr = compile_spirv_uncached(c, words, word_count, stage, buffer_count, image_count, scalars, storage_count, code);
    c->cache_stats.compile_ms += GetTickCount64() - started;
    if (FAILED(hr)) return hr; // Failed validation/compilation is never cached.
    *id = ++c->next_shader_id; // Never reuse an ID when an LRU slot is replaced.
    const size_t code_bytes = ID3D10Blob_GetBufferSize(*code);
    if (!c->shader_limit || word_bytes > SHADER_CACHE_BYTES || code_bytes > SHADER_CACHE_BYTES - word_bytes) return S_OK;
    uint32_t *copy = malloc(word_bytes);
    if (!copy) return S_OK; // Caching is optional; retain the valid compiled result.
    memcpy(copy, words, word_bytes);
    const size_t bytes = word_bytes + code_bytes;
    ShaderEntry *victim;
    do {
        victim = &c->shader_cache[0];
        for (UINT i = 0; i < c->shader_limit; ++i) {
            ShaderEntry *entry = &c->shader_cache[i];
            if (!entry->code) {
                if (c->cache_stats.shader_bytes + bytes <= SHADER_CACHE_BYTES) { victim = entry; break; }
                continue;
            }
            if (!victim->code || entry->used < victim->used) victim = entry;
        }
        evict_shader(c, victim);
    } while (c->cache_stats.shader_bytes + bytes > SHADER_CACHE_BYTES);
    *victim = (ShaderEntry){.words = copy, .word_count = word_count, .bytes = bytes, .hash = hash, .id = *id,
        .used = ++c->cache_clock, .stage = stage, .buffers = buffer_count, .images = image_count, .scalars = scalars, .storage_images = storage_count, .code = *code};
    IUnknown_AddRef((IUnknown *)*code);
    ++c->cache_stats.shader_entries;
    c->cache_stats.shader_bytes += bytes;
    return S_OK;
}

static HRESULT storage_root(Ps5D3D12 *c, uint32_t count, uint32_t images, uint32_t sampled, uint32_t storage_buffers, uint32_t status, ID3D12RootSignature **root) {
    D3D12_DESCRIPTOR_RANGE ranges[2] = {0};
    UINT range_count = 0;
    if (count) {
        ranges[range_count].RangeType = D3D12_DESCRIPTOR_RANGE_TYPE_UAV;
        ranges[range_count++].NumDescriptors = count;
    }
    if (images) {
        ranges[range_count].RangeType = D3D12_DESCRIPTOR_RANGE_TYPE_UAV;
        ranges[range_count].NumDescriptors = images;
        ranges[range_count].RegisterSpace = 1;
        ranges[range_count++].OffsetInDescriptorsFromTableStart = count;
    }
    D3D12_ROOT_PARAMETER parameters[4] = {0};
    D3D12_DESCRIPTOR_RANGE sampled_ranges[2][SAMPLED_BANK_COUNT] = {0};
    UINT parameter_count = 0;
    if (range_count) {
        parameters[parameter_count].ParameterType = D3D12_ROOT_PARAMETER_TYPE_DESCRIPTOR_TABLE;
        parameters[parameter_count].DescriptorTable.NumDescriptorRanges = range_count;
        parameters[parameter_count++].DescriptorTable.pDescriptorRanges = ranges;
    }
    if (sampled) for (UINT table = 0; table < 2; ++table) {
        for (UINT bank = 0; bank < SAMPLED_BANK_COUNT; ++bank) {
            sampled_ranges[table][bank].RangeType = table ? D3D12_DESCRIPTOR_RANGE_TYPE_SAMPLER : D3D12_DESCRIPTOR_RANGE_TYPE_SRV;
            sampled_ranges[table][bank].NumDescriptors = sampled;
            sampled_ranges[table][bank].BaseShaderRegister = (table ? 0 : storage_buffers) + bank * sampled;
            sampled_ranges[table][bank].OffsetInDescriptorsFromTableStart = 0;
        }
        parameters[parameter_count].ParameterType = D3D12_ROOT_PARAMETER_TYPE_DESCRIPTOR_TABLE;
        parameters[parameter_count].DescriptorTable.NumDescriptorRanges = SAMPLED_BANK_COUNT;
        parameters[parameter_count++].DescriptorTable.pDescriptorRanges = sampled_ranges[table];
    }
    if (status) {
        parameters[parameter_count].ParameterType = D3D12_ROOT_PARAMETER_TYPE_UAV;
        parameters[parameter_count++].Descriptor.RegisterSpace = 2;
    }
    D3D12_ROOT_SIGNATURE_DESC desc = {0};
    desc.NumParameters = parameter_count;
    desc.pParameters = parameters;
    ID3DBlob *blob = NULL, *errors = NULL;
    HRESULT hr = c->serialize(&desc, D3D_ROOT_SIGNATURE_VERSION_1, &blob, &errors);
    if (SUCCEEDED(hr)) hr = ID3D12Device_CreateRootSignature(c->device, 0, ID3D10Blob_GetBufferPointer(blob), ID3D10Blob_GetBufferSize(blob), &IID_ID3D12RootSignature, (void **)root);
    release(blob); release(errors);
    return hr;
}

static HRESULT guest_graphics_root(Ps5D3D12 *c, uint32_t buffers, uint32_t images, uint32_t scalars, uint32_t status, ID3D12RootSignature **root) {
    // VertexInfo occupies b0. Guest snapshots start at t0, followed by
    // sampled images; samplers start at s0. Both stages share these indices.
    // D3D's SV_VertexID/InstanceID exclude the draw's base values; Vulkan's
    // VertexIndex/InstanceIndex (used by the shared translator) include them.
    D3D12_ROOT_PARAMETER parameters[6] = {0};
    D3D12_DESCRIPTOR_RANGE ranges[3][SAMPLED_BANK_COUNT] = {0};
    parameters[0].ParameterType = D3D12_ROOT_PARAMETER_TYPE_32BIT_CONSTANTS;
    parameters[0].Constants.Num32BitValues = 2;
    parameters[0].ShaderVisibility = D3D12_SHADER_VISIBILITY_VERTEX;
    const UINT counts[3] = {buffers, images, images};
    const D3D12_DESCRIPTOR_RANGE_TYPE kinds[3] = {D3D12_DESCRIPTOR_RANGE_TYPE_SRV, D3D12_DESCRIPTOR_RANGE_TYPE_SRV, D3D12_DESCRIPTOR_RANGE_TYPE_SAMPLER};
    UINT parameter_count = 1;
    for (UINT i = 0; i < 3; ++i) if (counts[i]) {
        const UINT banks = i == 0 ? 1 : SAMPLED_BANK_COUNT;
        for (UINT bank = 0; bank < banks; ++bank) {
            ranges[i][bank].RangeType = kinds[i]; ranges[i][bank].NumDescriptors = counts[i];
            ranges[i][bank].BaseShaderRegister = (i == 1 ? buffers : 0) + bank * counts[i];
            // Same RangeType, distinct shader registers, shared heap slots.
            ranges[i][bank].OffsetInDescriptorsFromTableStart = 0;
        }
        parameters[parameter_count].ParameterType = D3D12_ROOT_PARAMETER_TYPE_DESCRIPTOR_TABLE;
        parameters[parameter_count].DescriptorTable.NumDescriptorRanges = banks;
        parameters[parameter_count].DescriptorTable.pDescriptorRanges = ranges[i];
        ++parameter_count;
    }
    if (scalars) {
        parameters[parameter_count].ParameterType = D3D12_ROOT_PARAMETER_TYPE_SRV;
        parameters[parameter_count].Descriptor.RegisterSpace = 1;
        ++parameter_count;
    }
    if (status) {
        parameters[parameter_count].ParameterType = D3D12_ROOT_PARAMETER_TYPE_UAV;
        parameters[parameter_count].Descriptor.RegisterSpace = 2;
        parameters[parameter_count].ShaderVisibility = D3D12_SHADER_VISIBILITY_PIXEL;
        ++parameter_count;
    }
    D3D12_ROOT_SIGNATURE_DESC desc = {0};
    desc.NumParameters = parameter_count;
    desc.pParameters = parameters;
    ID3DBlob *blob = NULL, *errors = NULL;
    HRESULT hr = c->serialize(&desc, D3D_ROOT_SIGNATURE_VERSION_1, &blob, &errors);
    if (SUCCEEDED(hr)) hr = ID3D12Device_CreateRootSignature(c->device, 0, ID3D10Blob_GetBufferPointer(blob), ID3D10Blob_GetBufferSize(blob), &IID_ID3D12RootSignature, (void **)root);
    release(blob); release(errors);
    return hr;
}

typedef struct ComputeImage {
    ID3D12Resource *texture, *upload, *readback;
    D3D12_PLACED_SUBRESOURCE_FOOTPRINT footprints[64];
    UINT rows[64], subresources;
    UINT64 row_bytes[64], bytes;
} ComputeImage;

static HRESULT compute_image(Ps5D3D12 *c, const Ps5D3D12StorageImage *image, ComputeImage *out,
    D3D12_CPU_DESCRIPTOR_HANDLE handle) {
    HRESULT hr;
    if (!image->pixels || !image->width || !image->height || !image->layers || image->width > 16384 ||
        image->height > 16384 || image->dimension > 2 || (image->dimension == 0 && image->layers != 1) ||
        (image->dimension == 1 && image->layers > 64) || (image->dimension == 2 &&
        (image->width > 2048 || image->height > 2048 || image->layers > 2048)) ||
        !image->size || image->size > 256 * 1024 * 1024 || image->writable > 1)
        return failure(c, E_INVALIDARG, "compute image bounds");
    D3D12_FEATURE_DATA_FORMAT_SUPPORT support = {0};
    support.Format = image->format;
    TRY(ID3D12Device_CheckFeatureSupport(c->device, D3D12_FEATURE_FORMAT_SUPPORT, &support, sizeof(support)));
    const UINT flags = D3D12_FORMAT_SUPPORT2_UAV_TYPED_LOAD | (image->writable ? D3D12_FORMAT_SUPPORT2_UAV_TYPED_STORE : 0);
    if ((support.Support2 & flags) != flags) { hr = failure(c, DXGI_ERROR_UNSUPPORTED, "typed compute image load/store format"); goto done; }
    D3D12_RESOURCE_DESC desc = {0};
    desc.Dimension = image->dimension == 2 ? D3D12_RESOURCE_DIMENSION_TEXTURE3D : D3D12_RESOURCE_DIMENSION_TEXTURE2D;
    desc.Width = image->width; desc.Height = image->height; desc.DepthOrArraySize = (UINT16)image->layers;
    desc.MipLevels = 1; desc.Format = image->format; desc.SampleDesc.Count = 1;
    desc.Flags = D3D12_RESOURCE_FLAG_ALLOW_UNORDERED_ACCESS;
    out->subresources = image->dimension == 1 ? image->layers : 1;
    ID3D12Device_GetCopyableFootprints(c->device, &desc, 0, out->subresources, 0, out->footprints, out->rows, out->row_bytes, &out->bytes);
    UINT64 tight = 0;
    for (UINT i = 0; i < out->subresources; ++i) tight += out->row_bytes[i] * out->rows[i] * out->footprints[i].Footprint.Depth;
    if (out->bytes > 512 * UINT64_C(1024) * 1024 || tight != image->size) { hr = failure(c, E_INVALIDARG, "compute image footprint"); goto done; }
    D3D12_HEAP_PROPERTIES heap = {0}; heap.Type = D3D12_HEAP_TYPE_DEFAULT;
    TRY(ID3D12Device_CreateCommittedResource(c->device, &heap, 0, &desc, D3D12_RESOURCE_STATE_COPY_DEST, NULL, &IID_ID3D12Resource, (void **)&out->texture));
    TRY(buffer(c, out->bytes, D3D12_HEAP_TYPE_UPLOAD, D3D12_RESOURCE_STATE_GENERIC_READ, 0, &out->upload));
    if (image->writable) TRY(buffer(c, out->bytes, D3D12_HEAP_TYPE_READBACK, D3D12_RESOURCE_STATE_COPY_DEST, 0, &out->readback));
    void *mapped;
    D3D12_RANGE empty = {0, 0}, entire = {0, (SIZE_T)out->bytes};
    TRY(ID3D12Resource_Map(out->upload, 0, &empty, &mapped));
    size_t cursor = 0;
    for (UINT i = 0; i < out->subresources; ++i) {
        const D3D12_PLACED_SUBRESOURCE_FOOTPRINT *fp = &out->footprints[i];
        for (UINT z = 0; z < fp->Footprint.Depth; ++z) for (UINT y = 0; y < out->rows[i]; ++y) {
            memcpy((uint8_t *)mapped + fp->Offset + ((size_t)z * out->rows[i] + y) * fp->Footprint.RowPitch,
                image->pixels + cursor, (size_t)out->row_bytes[i]);
            cursor += (size_t)out->row_bytes[i];
        }
    }
    ID3D12Resource_Unmap(out->upload, 0, &entire);
    D3D12_UNORDERED_ACCESS_VIEW_DESC view = {0}; view.Format = desc.Format;
    if (image->dimension == 2) { view.ViewDimension = D3D12_UAV_DIMENSION_TEXTURE3D; view.Texture3D.WSize = image->layers; }
    else if (image->dimension == 1) { view.ViewDimension = D3D12_UAV_DIMENSION_TEXTURE2DARRAY; view.Texture2DArray.ArraySize = image->layers; }
    else view.ViewDimension = D3D12_UAV_DIMENSION_TEXTURE2D;
    ID3D12Device_CreateUnorderedAccessView(c->device, out->texture, NULL, &view, handle);
done:
    return hr;
}

static void copy_compute_image(Ps5D3D12 *c, const ComputeImage *image, int readback) {
    for (UINT i = 0; i < image->subresources; ++i) {
        D3D12_TEXTURE_COPY_LOCATION texture = {0}, linear = {0};
        texture.pResource = image->texture; texture.Type = D3D12_TEXTURE_COPY_TYPE_SUBRESOURCE_INDEX; texture.SubresourceIndex = i;
        linear.pResource = readback ? image->readback : image->upload; linear.Type = D3D12_TEXTURE_COPY_TYPE_PLACED_FOOTPRINT;
        linear.PlacedFootprint = image->footprints[i];
        ID3D12GraphicsCommandList_CopyTextureRegion(c->commands, readback ? &linear : &texture, 0, 0, 0, readback ? &texture : &linear, NULL);
    }
}

typedef struct GraphicsResources {
    ID3D12DescriptorHeap *views, *samplers;
    UINT view_offset, sampler_offset;
    ID3D12Resource *buffers[64], *buffer_uploads[64], *images[32], *image_uploads[32];
    D3D12_PLACED_SUBRESOURCE_FOOTPRINT footprints[32];
    UINT image_layers[32], image_mips[32];
    UINT64 image_layer_stride[32];
    uint8_t buffer_shared[64];
} GraphicsResources;
typedef struct DrawBatch DrawBatch;
static ID3D12Resource *batch_buffer(DrawBatch *batch, const Ps5D3D12Buffer *buffer);
static ID3D12Resource *batch_image(DrawBatch *batch, const Ps5D3D12Image *image);
static HRESULT batch_heaps(Ps5D3D12 *c, DrawBatch *batch, GraphicsResources *r, UINT views, UINT samplers);

static HRESULT prepare_graphics_resources(Ps5D3D12 *, DrawBatch *, GraphicsResources *, const Ps5D3D12Buffer *, UINT, const Ps5D3D12Image *, UINT);
static void upload_graphics_resources(Ps5D3D12 *, GraphicsResources *, const Ps5D3D12Buffer *, UINT, UINT);
static int valid_sampled_image(const Ps5D3D12Image *);

int32_t ps5_d3d12_dispatch_spirv(Ps5D3D12 *c, const uint32_t *words, size_t word_count,
    const Ps5D3D12Buffer *buffers, uint32_t count, const uint32_t groups[3], uint32_t gds,
    const Ps5D3D12StorageImage *images, uint32_t image_count, uint32_t check_dispatcher,
    const Ps5D3D12Image *sampled, uint32_t sampled_count) {
    // With `gds`, the final buffer is the GDS block at u(array_count); the
    // guest storage array keeps u0..u(array_count - 1).
    if (!c || !words || word_count < 5 || gds > 1 || count > 64 + gds || (gds && !count) || (count && !buffers) || !groups) return E_INVALIDARG;
    if (image_count > 32 || (image_count && !images) || check_dispatcher > 1) return E_INVALIDARG;
    if (sampled_count > 32 || (sampled_count && !sampled)) return E_INVALIDARG;
    for (UINT i = 0; i < sampled_count; ++i) if (!valid_sampled_image(&sampled[i])) return E_INVALIDARG;
    for (UINT axis = 0; axis < 3; ++axis) if (!groups[axis] || groups[axis] > 65535) return E_INVALIDARG;
    for (UINT i = 0; i < count; ++i) if (!buffers[i].bytes || !buffers[i].size || buffers[i].size % 4 || buffers[i].size > 256 * 1024 * 1024) return E_INVALIDARG;
    HRESULT hr;
    ID3DBlob *code = NULL;
    ID3D12RootSignature *root = NULL;
    ID3D12PipelineState *pipeline = NULL;
    ID3D12DescriptorHeap *heap = NULL;
    ID3D12Resource *gpu[65] = {0}, *upload[65] = {0}, *readback[65] = {0};
    ID3D12Resource *status = NULL, *status_upload = NULL, *status_readback = NULL;
    ComputeImage typed[32] = {0};
    GraphicsResources textures = {0};
    uint64_t shader_id;
    TRY(compile_spirv(c, words, word_count, SpvExecutionModelGLCompute, count - gds, sampled_count, gds, image_count, &code, &shader_id));
    const PipelineKey key = {{1, shader_id, image_count, count, check_dispatcher, sampled_count}};
    if (!cached_pipeline(c, &key, &root, &pipeline)) {
        const ULONGLONG started = GetTickCount64();
        TRY(storage_root(c, count, image_count, sampled_count, count - gds, check_dispatcher, &root));
        D3D12_COMPUTE_PIPELINE_STATE_DESC desc = {0};
        desc.pRootSignature = root;
        desc.CS.pShaderBytecode = ID3D10Blob_GetBufferPointer(code);
        desc.CS.BytecodeLength = ID3D10Blob_GetBufferSize(code);
        TRY(ID3D12Device_CreateComputePipelineState(c->device, &desc, &IID_ID3D12PipelineState, (void **)&pipeline));
        c->cache_stats.pipeline_ms += GetTickCount64() - started;
        remember_pipeline(c, &key, root, pipeline);
    }
    if (count || image_count || sampled_count) {
        D3D12_DESCRIPTOR_HEAP_DESC descriptors = {0};
        descriptors.Type = D3D12_DESCRIPTOR_HEAP_TYPE_CBV_SRV_UAV;
        descriptors.NumDescriptors = count + image_count + sampled_count;
        descriptors.Flags = D3D12_DESCRIPTOR_HEAP_FLAG_SHADER_VISIBLE;
        TRY(ID3D12Device_CreateDescriptorHeap(c->device, &descriptors, &IID_ID3D12DescriptorHeap, (void **)&heap));
        D3D12_CPU_DESCRIPTOR_HANDLE handle = ID3D12DescriptorHeap_GetCPUDescriptorHandleForHeapStart(heap);
        UINT stride = ID3D12Device_GetDescriptorHandleIncrementSize(c->device, descriptors.Type);
        for (UINT i = 0; i < count; ++i) {
            TRY(buffer(c, buffers[i].size, D3D12_HEAP_TYPE_DEFAULT, D3D12_RESOURCE_STATE_COPY_DEST, D3D12_RESOURCE_FLAG_ALLOW_UNORDERED_ACCESS, &gpu[i]));
            TRY(buffer(c, buffers[i].size, D3D12_HEAP_TYPE_UPLOAD, D3D12_RESOURCE_STATE_GENERIC_READ, 0, &upload[i]));
            TRY(buffer(c, buffers[i].size, D3D12_HEAP_TYPE_READBACK, D3D12_RESOURCE_STATE_COPY_DEST, 0, &readback[i]));
            void *mapped;
            D3D12_RANGE empty = {0, 0}, entire = {0, buffers[i].size};
            TRY(ID3D12Resource_Map(upload[i], 0, &empty, &mapped));
            memcpy(mapped, buffers[i].bytes, buffers[i].size);
            ID3D12Resource_Unmap(upload[i], 0, &entire);
            D3D12_UNORDERED_ACCESS_VIEW_DESC view = {0};
            view.Format = DXGI_FORMAT_R32_TYPELESS;
            view.ViewDimension = D3D12_UAV_DIMENSION_BUFFER;
            view.Buffer.NumElements = (UINT)(buffers[i].size / 4);
            view.Buffer.Flags = D3D12_BUFFER_UAV_FLAG_RAW;
            ID3D12Device_CreateUnorderedAccessView(c->device, gpu[i], NULL, &view, handle);
            handle.ptr += stride;
        }
        for (UINT i = 0; i < image_count; ++i) {
            TRY(compute_image(c, &images[i], &typed[i], handle));
            handle.ptr += stride;
        }
    }
    if (sampled_count) {
        textures.views = heap; ID3D12DescriptorHeap_AddRef(heap);
        textures.view_offset = count + image_count;
        TRY(prepare_graphics_resources(c, NULL, &textures, NULL, 0, sampled, sampled_count));
    }
    if (check_dispatcher) {
        TRY(buffer(c, 4, D3D12_HEAP_TYPE_DEFAULT, D3D12_RESOURCE_STATE_COPY_DEST, D3D12_RESOURCE_FLAG_ALLOW_UNORDERED_ACCESS, &status));
        TRY(buffer(c, 4, D3D12_HEAP_TYPE_UPLOAD, D3D12_RESOURCE_STATE_GENERIC_READ, 0, &status_upload));
        TRY(buffer(c, 4, D3D12_HEAP_TYPE_READBACK, D3D12_RESOURCE_STATE_COPY_DEST, 0, &status_readback));
        void *mapped;
        D3D12_RANGE empty = {0, 0}, entire = {0, 4};
        TRY(ID3D12Resource_Map(status_upload, 0, &empty, &mapped));
        memset(mapped, 0, 4);
        ID3D12Resource_Unmap(status_upload, 0, &entire);
    }
    TRY(begin(c));
    if (status) {
        ID3D12GraphicsCommandList_CopyBufferRegion(c->commands, status, 0, status_upload, 0, 4);
        transition(c, status, D3D12_RESOURCE_STATE_COPY_DEST, D3D12_RESOURCE_STATE_UNORDERED_ACCESS);
    }
    for (UINT i = 0; i < count; ++i) {
        ID3D12GraphicsCommandList_CopyBufferRegion(c->commands, gpu[i], 0, upload[i], 0, buffers[i].size);
        transition(c, gpu[i], D3D12_RESOURCE_STATE_COPY_DEST, D3D12_RESOURCE_STATE_UNORDERED_ACCESS);
    }
    for (UINT i = 0; i < image_count; ++i) {
        copy_compute_image(c, &typed[i], 0);
        transition(c, typed[i].texture, D3D12_RESOURCE_STATE_COPY_DEST, D3D12_RESOURCE_STATE_UNORDERED_ACCESS);
    }
    if (sampled_count) upload_graphics_resources(c, &textures, NULL, 0, sampled_count);
    ID3D12GraphicsCommandList_SetPipelineState(c->commands, pipeline);
    ID3D12GraphicsCommandList_SetComputeRootSignature(c->commands, root);
    UINT parameter = 0;
    if (heap) {
        ID3D12DescriptorHeap *heaps[2] = {heap, textures.samplers};
        ID3D12GraphicsCommandList_SetDescriptorHeaps(c->commands, sampled_count ? 2 : 1, heaps);
        D3D12_GPU_DESCRIPTOR_HANDLE view = ID3D12DescriptorHeap_GetGPUDescriptorHandleForHeapStart(heap);
        if (count || image_count) ID3D12GraphicsCommandList_SetComputeRootDescriptorTable(c->commands, parameter++, view);
        if (sampled_count) {
            view.ptr += (UINT64)(count + image_count) * ID3D12Device_GetDescriptorHandleIncrementSize(c->device, D3D12_DESCRIPTOR_HEAP_TYPE_CBV_SRV_UAV);
            ID3D12GraphicsCommandList_SetComputeRootDescriptorTable(c->commands, parameter++, view);
            ID3D12GraphicsCommandList_SetComputeRootDescriptorTable(c->commands, parameter++, ID3D12DescriptorHeap_GetGPUDescriptorHandleForHeapStart(textures.samplers));
        }
    }
    if (status) ID3D12GraphicsCommandList_SetComputeRootUnorderedAccessView(c->commands,
        parameter, ID3D12Resource_GetGPUVirtualAddress(status));
    ID3D12GraphicsCommandList_Dispatch(c->commands, groups[0], groups[1], groups[2]);
    for (UINT i = 0; i < sampled_count; ++i) transition(c, textures.images[i],
        D3D12_RESOURCE_STATE_PIXEL_SHADER_RESOURCE | D3D12_RESOURCE_STATE_NON_PIXEL_SHADER_RESOURCE, D3D12_RESOURCE_STATE_COPY_DEST);
    for (UINT i = 0; i < image_count; ++i) if (images[i].writable) {
        transition(c, typed[i].texture, D3D12_RESOURCE_STATE_UNORDERED_ACCESS, D3D12_RESOURCE_STATE_COPY_SOURCE);
        copy_compute_image(c, &typed[i], 1);
    }
    for (UINT i = 0; i < count; ++i) {
        transition(c, gpu[i], D3D12_RESOURCE_STATE_UNORDERED_ACCESS, D3D12_RESOURCE_STATE_COPY_SOURCE);
        ID3D12GraphicsCommandList_CopyBufferRegion(c->commands, readback[i], 0, gpu[i], 0, buffers[i].size);
    }
    if (status) {
        transition(c, status, D3D12_RESOURCE_STATE_UNORDERED_ACCESS, D3D12_RESOURCE_STATE_COPY_SOURCE);
        ID3D12GraphicsCommandList_CopyBufferRegion(c->commands, status_readback, 0, status, 0, 4);
    }
    TRY(submit(c));
    // No guest buffer, image or GDS bytes may escape a truncated dispatch.
    if (status) {
        uint32_t *mapped;
        D3D12_RANGE entire = {0, 4}, empty = {0, 0};
        TRY(ID3D12Resource_Map(status_readback, 0, &entire, (void **)&mapped));
        const uint32_t exhausted = *mapped;
        ID3D12Resource_Unmap(status_readback, 0, &empty);
        if (exhausted) { hr = failure(c, PS5_SHADER_LOOP_BUDGET_EXCEEDED, "compute loop budget exhausted; buffer/image/GDS writes rejected"); goto done; }
    }
    for (UINT i = 0; i < image_count; ++i) if (images[i].writable) {
        ComputeImage *image = &typed[i];
        void *mapped;
        D3D12_RANGE entire = {0, (SIZE_T)image->bytes}, empty = {0, 0};
        TRY(ID3D12Resource_Map(image->readback, 0, &entire, &mapped));
        size_t cursor = 0;
        for (UINT sub = 0; sub < image->subresources; ++sub) {
            const D3D12_PLACED_SUBRESOURCE_FOOTPRINT *fp = &image->footprints[sub];
            for (UINT z = 0; z < fp->Footprint.Depth; ++z) for (UINT y = 0; y < image->rows[sub]; ++y) {
                memcpy(images[i].pixels + cursor, (uint8_t *)mapped + fp->Offset + ((size_t)z * image->rows[sub] + y) * fp->Footprint.RowPitch, (size_t)image->row_bytes[sub]);
                cursor += (size_t)image->row_bytes[sub];
            }
        }
        ID3D12Resource_Unmap(image->readback, 0, &empty);
    }
    for (UINT i = 0; i < count; ++i) {
        void *mapped;
        D3D12_RANGE entire = {0, buffers[i].size}, empty = {0, 0};
        TRY(ID3D12Resource_Map(readback[i], 0, &entire, &mapped));
        memcpy(buffers[i].bytes, mapped, buffers[i].size);
        ID3D12Resource_Unmap(readback[i], 0, &empty);
    }
done:
    for (UINT i = 0; i < sampled_count; ++i) { return_resource(c, textures.images[i], SUCCEEDED(hr)); return_resource(c, textures.image_uploads[i], SUCCEEDED(hr)); }
    retire(c, textures.views); retire(c, textures.samplers);
    for (UINT i = 0; i < image_count; ++i) { retire(c, typed[i].texture); retire(c, typed[i].upload); retire(c, typed[i].readback); }
    for (UINT i = 0; i < count; ++i) { retire(c, readback[i]); retire(c, upload[i]); retire(c, gpu[i]); }
    retire(c, status); retire(c, status_upload); retire(c, status_readback);
    retire(c, heap); retire(c, pipeline); retire(c, root); release(code);
    return hr;
}

int32_t ps5_d3d12_compute(Ps5D3D12 *c, uint32_t *destination, uint32_t count, uint32_t multiplier, uint32_t addend) {
    if (!c || !destination || !count || count > 65535u * 64u) return E_INVALIDARG;
    HRESULT hr;
    ID3D12Resource *gpu = NULL, *readback = NULL;
    ID3DBlob *code = NULL;
    const size_t bytes = (size_t)count * 4;
    if (!c->compute_root) TRY(root_signature(c, 1, &c->compute_root));
    if (!c->compute_pipeline) {
        TRY(compile(c, "cbuffer C:register(b0){uint n;uint mul;uint add;} RWStructuredBuffer<uint> output:register(u0); [numthreads(64,1,1)] void main(uint3 id:SV_DispatchThreadID){if(id.x<n)output[id.x]=id.x*mul+add;}", "main", "cs_5_1", &code));
        D3D12_COMPUTE_PIPELINE_STATE_DESC desc = {0};
        desc.pRootSignature = c->compute_root;
        desc.CS.pShaderBytecode = ID3D10Blob_GetBufferPointer(code);
        desc.CS.BytecodeLength = ID3D10Blob_GetBufferSize(code);
        TRY(ID3D12Device_CreateComputePipelineState(c->device, &desc, &IID_ID3D12PipelineState, (void **)&c->compute_pipeline));
    }
    TRY(buffer(c, bytes, D3D12_HEAP_TYPE_DEFAULT, D3D12_RESOURCE_STATE_UNORDERED_ACCESS, D3D12_RESOURCE_FLAG_ALLOW_UNORDERED_ACCESS, &gpu));
    TRY(buffer(c, bytes, D3D12_HEAP_TYPE_READBACK, D3D12_RESOURCE_STATE_COPY_DEST, 0, &readback));
    TRY(begin(c));
    uint32_t constants[] = {count, multiplier, addend};
    ID3D12GraphicsCommandList_SetPipelineState(c->commands, c->compute_pipeline);
    ID3D12GraphicsCommandList_SetComputeRootSignature(c->commands, c->compute_root);
    ID3D12GraphicsCommandList_SetComputeRoot32BitConstants(c->commands, 0, 3, constants, 0);
    ID3D12GraphicsCommandList_SetComputeRootUnorderedAccessView(c->commands, 1, ID3D12Resource_GetGPUVirtualAddress(gpu));
    ID3D12GraphicsCommandList_Dispatch(c->commands, (count + 63) / 64, 1, 1);
    transition(c, gpu, D3D12_RESOURCE_STATE_UNORDERED_ACCESS, D3D12_RESOURCE_STATE_COPY_SOURCE);
    ID3D12GraphicsCommandList_CopyBufferRegion(c->commands, readback, 0, gpu, 0, bytes);
    TRY(submit(c));
    void *mapped = NULL;
    D3D12_RANGE range = {0, bytes}, empty = {0, 0};
    TRY(ID3D12Resource_Map(readback, 0, &range, &mapped));
    memcpy(destination, mapped, bytes);
    ID3D12Resource_Unmap(readback, 0, &empty);
done:
    release(code); retire(c, readback); retire(c, gpu);
    return hr;
}

static D3D12_GRAPHICS_PIPELINE_STATE_DESC graphics_desc(ID3D12RootSignature *root, ID3DBlob *vs, ID3DBlob *ps, int depth) {
    D3D12_GRAPHICS_PIPELINE_STATE_DESC desc = {0};
    desc.pRootSignature = root;
    desc.VS.pShaderBytecode = ID3D10Blob_GetBufferPointer(vs);
    desc.VS.BytecodeLength = ID3D10Blob_GetBufferSize(vs);
    desc.PS.pShaderBytecode = ID3D10Blob_GetBufferPointer(ps);
    desc.PS.BytecodeLength = ID3D10Blob_GetBufferSize(ps);
    desc.RasterizerState.FillMode = D3D12_FILL_MODE_SOLID;
    desc.RasterizerState.CullMode = D3D12_CULL_MODE_NONE;
    desc.RasterizerState.DepthClipEnable = TRUE;
    desc.BlendState.RenderTarget[0].RenderTargetWriteMask = D3D12_COLOR_WRITE_ENABLE_ALL;
    desc.BlendState.RenderTarget[0].SrcBlend = D3D12_BLEND_ONE;
    desc.BlendState.RenderTarget[0].DestBlend = D3D12_BLEND_ZERO;
    desc.BlendState.RenderTarget[0].BlendOp = D3D12_BLEND_OP_ADD;
    desc.BlendState.RenderTarget[0].SrcBlendAlpha = D3D12_BLEND_ONE;
    desc.BlendState.RenderTarget[0].DestBlendAlpha = D3D12_BLEND_ZERO;
    desc.BlendState.RenderTarget[0].BlendOpAlpha = D3D12_BLEND_OP_ADD;
    desc.BlendState.RenderTarget[0].LogicOp = D3D12_LOGIC_OP_NOOP;
    desc.DepthStencilState.DepthEnable = depth;
    desc.DepthStencilState.DepthWriteMask = D3D12_DEPTH_WRITE_MASK_ALL;
    desc.DepthStencilState.DepthFunc = D3D12_COMPARISON_FUNC_LESS;
    desc.DepthStencilState.FrontFace.StencilFailOp = D3D12_STENCIL_OP_KEEP;
    desc.DepthStencilState.FrontFace.StencilDepthFailOp = D3D12_STENCIL_OP_KEEP;
    desc.DepthStencilState.FrontFace.StencilPassOp = D3D12_STENCIL_OP_KEEP;
    desc.DepthStencilState.FrontFace.StencilFunc = D3D12_COMPARISON_FUNC_ALWAYS;
    desc.DepthStencilState.BackFace = desc.DepthStencilState.FrontFace;
    desc.SampleMask = UINT_MAX;
    desc.PrimitiveTopologyType = D3D12_PRIMITIVE_TOPOLOGY_TYPE_TRIANGLE;
    desc.NumRenderTargets = 1;
    desc.RTVFormats[0] = DXGI_FORMAT_R8G8B8A8_UNORM;
    desc.DSVFormat = depth ? DXGI_FORMAT_D32_FLOAT : DXGI_FORMAT_UNKNOWN;
    desc.SampleDesc.Count = 1;
    return desc;
}

/* Zig's MinGW header has OPTIONS16 but not RASTERIZER_DESC1. Keep the public
 * ABI locally named: FLOAT DepthBias, subobject 27, pointer-aligned stream.
 * https://microsoft.github.io/DirectX-Specs/d3d/VulkanOn12.html */
typedef struct Ps5RasterizerDesc1 {
    D3D12_FILL_MODE FillMode;
    D3D12_CULL_MODE CullMode;
    BOOL FrontCounterClockwise;
    FLOAT DepthBias, DepthBiasClamp, SlopeScaledDepthBias;
    BOOL DepthClipEnable, MultisampleEnable, AntialiasedLineEnable;
    UINT ForcedSampleCount;
    D3D12_CONSERVATIVE_RASTERIZATION_MODE ConservativeRaster;
} Ps5RasterizerDesc1;
#define PS5_PSO_FIELD(T, name) union { struct { D3D12_PIPELINE_STATE_SUBOBJECT_TYPE kind; T data; } value; void *alignment; } name
static HRESULT graphics_pipeline_bias(Ps5D3D12 *c, D3D12_GRAPHICS_PIPELINE_STATE_DESC *desc, float bias, ID3D12PipelineState **pipeline) {
    if ((double)bias >= INT_MIN && (double)bias <= INT_MAX && truncf(bias) == bias) {
        desc->RasterizerState.DepthBias = (INT)bias;
        return ID3D12Device_CreateGraphicsPipelineState(c->device, desc, &IID_ID3D12PipelineState, (void **)pipeline);
    }
    if (!c->float_depth_bias) return failure(c, DXGI_ERROR_UNSUPPORTED, "fractional depth bias requires D3D12 OPTIONS16 DynamicDepthBiasSupported");
    ID3D12Device2 *device2 = NULL;
    HRESULT hr = ID3D12Device_QueryInterface(c->device, &IID_ID3D12Device2, (void **)&device2);
    if (FAILED(hr)) return hr;
    struct {
        PS5_PSO_FIELD(ID3D12RootSignature *, root);
        PS5_PSO_FIELD(D3D12_SHADER_BYTECODE, vs);
        PS5_PSO_FIELD(D3D12_SHADER_BYTECODE, ps);
        PS5_PSO_FIELD(D3D12_SHADER_BYTECODE, gs);
        PS5_PSO_FIELD(D3D12_BLEND_DESC, blend);
        PS5_PSO_FIELD(UINT, mask);
        PS5_PSO_FIELD(Ps5RasterizerDesc1, raster);
        PS5_PSO_FIELD(D3D12_DEPTH_STENCIL_DESC, depth);
        PS5_PSO_FIELD(D3D12_INPUT_LAYOUT_DESC, layout);
        PS5_PSO_FIELD(D3D12_INDEX_BUFFER_STRIP_CUT_VALUE, strip);
        PS5_PSO_FIELD(D3D12_PRIMITIVE_TOPOLOGY_TYPE, topology);
        PS5_PSO_FIELD(struct D3D12_RT_FORMAT_ARRAY, targets);
        PS5_PSO_FIELD(DXGI_FORMAT, dsv);
        PS5_PSO_FIELD(DXGI_SAMPLE_DESC, samples);
    } stream = {0};
#define PS5_PSO_SET(name, tag, source) do { stream.name.value.kind = tag; stream.name.value.data = source; } while (0)
    PS5_PSO_SET(root, D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_ROOT_SIGNATURE, desc->pRootSignature);
    PS5_PSO_SET(vs, D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_VS, desc->VS);
    PS5_PSO_SET(ps, D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_PS, desc->PS);
    PS5_PSO_SET(gs, D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_GS, desc->GS);
    PS5_PSO_SET(blend, D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_BLEND, desc->BlendState);
    PS5_PSO_SET(mask, D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_SAMPLE_MASK, desc->SampleMask);
    stream.raster.value.kind = (D3D12_PIPELINE_STATE_SUBOBJECT_TYPE)27;
    const D3D12_RASTERIZER_DESC *r = &desc->RasterizerState;
    stream.raster.value.data = (Ps5RasterizerDesc1){r->FillMode, r->CullMode, r->FrontCounterClockwise, bias,
        r->DepthBiasClamp, r->SlopeScaledDepthBias, r->DepthClipEnable, r->MultisampleEnable,
        r->AntialiasedLineEnable, r->ForcedSampleCount, r->ConservativeRaster};
    PS5_PSO_SET(depth, D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_DEPTH_STENCIL, desc->DepthStencilState);
    PS5_PSO_SET(layout, D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_INPUT_LAYOUT, desc->InputLayout);
    PS5_PSO_SET(strip, D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_IB_STRIP_CUT_VALUE, desc->IBStripCutValue);
    PS5_PSO_SET(topology, D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_PRIMITIVE_TOPOLOGY, desc->PrimitiveTopologyType);
    stream.targets.value.kind = D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_RENDER_TARGET_FORMATS;
    stream.targets.value.data.NumRenderTargets = desc->NumRenderTargets;
    memcpy(stream.targets.value.data.RTFormats, desc->RTVFormats, sizeof(desc->RTVFormats));
    PS5_PSO_SET(dsv, D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_DEPTH_STENCIL_FORMAT, desc->DSVFormat);
    PS5_PSO_SET(samples, D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_SAMPLE_DESC, desc->SampleDesc);
#undef PS5_PSO_SET
    D3D12_PIPELINE_STATE_STREAM_DESC input = { sizeof(stream), &stream };
    hr = ID3D12Device2_CreatePipelineState(device2, &input, &IID_ID3D12PipelineState, (void **)pipeline);
    release(device2);
    return hr;
}
#undef PS5_PSO_FIELD

static HRESULT graphics_pipeline(Ps5D3D12 *c, int depth) {
    HRESULT hr;
    ID3DBlob *vs = NULL, *ps = NULL;
    ID3D12PipelineState **pipeline = depth ? &c->graphics_pipeline : &c->present_pipeline;
    if (*pipeline) return S_OK;
    if (!c->graphics_root) TRY(root_signature(c, 0, &c->graphics_root));
    const char *source = "cbuffer C:register(b0){float4 tint;float z;} float4 VS(uint id:SV_VertexID):SV_Position{float2 p=float2((id<<1)&2,id&2);return float4(p*float2(2,-2)+float2(-1,1),z,1);} float4 PS():SV_Target{return tint;}";
    TRY(compile(c, source, "VS", "vs_5_1", &vs));
    TRY(compile(c, source, "PS", "ps_5_1", &ps));
    D3D12_GRAPHICS_PIPELINE_STATE_DESC desc = graphics_desc(c->graphics_root, vs, ps, depth);
    TRY(ID3D12Device_CreateGraphicsPipelineState(c->device, &desc, &IID_ID3D12PipelineState, (void **)pipeline));
done:
    release(vs); release(ps);
    return hr;
}
static void draw(Ps5D3D12 *c, UINT width, UINT height, const float color[4], float z) {
    float constants[8] = { color[0], color[1], color[2], color[3], z, 0, 0, 0 };
    D3D12_VIEWPORT viewport = {0, 0, (float)width, (float)height, 0, 1};
    ID3D12GraphicsCommandList_RSSetViewports(c->commands, 1, &viewport);
    ID3D12GraphicsCommandList_SetGraphicsRoot32BitConstants(c->commands, 0, 8, constants, 0);
    ID3D12GraphicsCommandList_IASetPrimitiveTopology(c->commands, D3D_PRIMITIVE_TOPOLOGY_TRIANGLELIST);
    ID3D12GraphicsCommandList_DrawInstanced(c->commands, 3, 1, 0, 0);
}

int32_t ps5_d3d12_render(Ps5D3D12 *c, uint8_t *rgba, uint32_t width, uint32_t height) {
    if (!c || !rgba || !width || !height || width > 16384 || height > 16384) return E_INVALIDARG;
    HRESULT hr;
    ID3D12Resource *color = NULL, *depth = NULL, *readback = NULL;
    TRY(graphics_pipeline(c, 1));
    D3D12_HEAP_PROPERTIES heap = {0}; heap.Type = D3D12_HEAP_TYPE_DEFAULT;
    D3D12_RESOURCE_DESC desc = {0};
    desc.Dimension = D3D12_RESOURCE_DIMENSION_TEXTURE2D;
    desc.Width = width; desc.Height = height;
    desc.DepthOrArraySize = desc.MipLevels = 1;
    desc.Format = DXGI_FORMAT_R8G8B8A8_UNORM;
    desc.SampleDesc.Count = 1;
    desc.Flags = D3D12_RESOURCE_FLAG_ALLOW_RENDER_TARGET;
    TRY(ID3D12Device_CreateCommittedResource(c->device, &heap, 0, &desc, D3D12_RESOURCE_STATE_RENDER_TARGET, NULL, &IID_ID3D12Resource, (void **)&color));
    D3D12_PLACED_SUBRESOURCE_FOOTPRINT footprint;
    UINT64 bytes;
    ID3D12Device_GetCopyableFootprints(c->device, &desc, 0, 1, 0, &footprint, NULL, NULL, &bytes);
    TRY(buffer(c, bytes, D3D12_HEAP_TYPE_READBACK, D3D12_RESOURCE_STATE_COPY_DEST, 0, &readback));
    desc.Format = DXGI_FORMAT_D32_FLOAT;
    desc.Flags = D3D12_RESOURCE_FLAG_ALLOW_DEPTH_STENCIL;
    D3D12_CLEAR_VALUE depth_clear = {0};
    depth_clear.Format = desc.Format; depth_clear.DepthStencil.Depth = 1;
    TRY(ID3D12Device_CreateCommittedResource(c->device, &heap, 0, &desc, D3D12_RESOURCE_STATE_DEPTH_WRITE, &depth_clear, &IID_ID3D12Resource, (void **)&depth));
    D3D12_CPU_DESCRIPTOR_HANDLE color_view = rtv(c, OFFSCREEN_RTV);
    D3D12_CPU_DESCRIPTOR_HANDLE depth_view = ID3D12DescriptorHeap_GetCPUDescriptorHandleForHeapStart(c->dsv_heap);
    ID3D12Device_CreateRenderTargetView(c->device, color, NULL, color_view);
    ID3D12Device_CreateDepthStencilView(c->device, depth, NULL, depth_view);
    TRY(begin(c));
    ID3D12GraphicsCommandList_SetPipelineState(c->commands, c->graphics_pipeline);
    ID3D12GraphicsCommandList_SetGraphicsRootSignature(c->commands, c->graphics_root);
    ID3D12GraphicsCommandList_OMSetRenderTargets(c->commands, 1, &color_view, FALSE, &depth_view);
    const float black[] = {0, 0, 0, 1}, red[] = {1, 0, 0, 1}, blue[] = {0, 0, 1, 1}, green[] = {0, 1, 0, 1};
    ID3D12GraphicsCommandList_ClearRenderTargetView(c->commands, color_view, black, 0, NULL);
    ID3D12GraphicsCommandList_ClearDepthStencilView(c->commands, depth_view, D3D12_CLEAR_FLAG_DEPTH, 1, 0, 0, NULL);
    D3D12_RECT scissor = {0, 0, (LONG)width, (LONG)height};
    ID3D12GraphicsCommandList_RSSetScissorRects(c->commands, 1, &scissor);
    draw(c, width, height, red, 0.25f);
    draw(c, width, height, blue, 0.75f);
    scissor.right = width / 2;
    ID3D12GraphicsCommandList_RSSetScissorRects(c->commands, 1, &scissor);
    draw(c, width, height, green, 0.125f);
    transition(c, color, D3D12_RESOURCE_STATE_RENDER_TARGET, D3D12_RESOURCE_STATE_COPY_SOURCE);
    D3D12_TEXTURE_COPY_LOCATION source = {0}, destination = {0};
    source.pResource = color; source.Type = D3D12_TEXTURE_COPY_TYPE_SUBRESOURCE_INDEX;
    destination.pResource = readback; destination.Type = D3D12_TEXTURE_COPY_TYPE_PLACED_FOOTPRINT; destination.PlacedFootprint = footprint;
    ID3D12GraphicsCommandList_CopyTextureRegion(c->commands, &destination, 0, 0, 0, &source, NULL);
    TRY(submit(c));
    void *mapped = NULL;
    D3D12_RANGE range = {0, (SIZE_T)bytes}, empty = {0, 0};
    TRY(ID3D12Resource_Map(readback, 0, &range, &mapped));
    for (UINT y = 0; y < height; ++y) memcpy(rgba + (size_t)y * width * 4, (uint8_t *)mapped + footprint.Offset + (size_t)y * footprint.Footprint.RowPitch, (size_t)width * 4);
    ID3D12Resource_Unmap(readback, 0, &empty);
done:
    retire(c, readback); retire(c, depth); retire(c, color);
    return hr;
}

int32_t ps5_d3d12_attach_window(Ps5D3D12 *c, void *hwnd, uint32_t width, uint32_t height) {
    if (!c || !hwnd || !width || !height || width > 16384 || height > 16384) return E_INVALIDARG;
    HRESULT hr;
    IDXGISwapChain1 *swap = NULL;
    TRY(wait_idle(c));
    TRY(graphics_pipeline(c, 0));
    if (c->swapchain && c->hwnd != hwnd) return failure(c, E_INVALIDARG, "cannot rebind a swapchain to a different window");
    if (c->swapchain) {
        for (UINT i = 0; i < BACK_BUFFERS; ++i) { release(c->back_buffers[i]); c->back_buffers[i] = NULL; }
        TRY(IDXGISwapChain3_ResizeBuffers(c->swapchain, BACK_BUFFERS, width, height, DXGI_FORMAT_R8G8B8A8_UNORM, 0));
    } else {
        DXGI_SWAP_CHAIN_DESC1 desc = {0};
        desc.Width = width; desc.Height = height;
        desc.Format = DXGI_FORMAT_R8G8B8A8_UNORM; desc.SampleDesc.Count = 1;
        desc.BufferUsage = DXGI_USAGE_RENDER_TARGET_OUTPUT;
        desc.BufferCount = BACK_BUFFERS;
        desc.SwapEffect = DXGI_SWAP_EFFECT_FLIP_DISCARD;
        TRY(IDXGIFactory4_CreateSwapChainForHwnd(c->factory, (IUnknown *)c->queue, hwnd, &desc, NULL, NULL, &swap));
        TRY(IDXGISwapChain1_QueryInterface(swap, &IID_IDXGISwapChain3, (void **)&c->swapchain));
        TRY(IDXGIFactory4_MakeWindowAssociation(c->factory, hwnd, DXGI_MWA_NO_ALT_ENTER));
    }
    for (UINT i = 0; i < BACK_BUFFERS; ++i) {
        TRY(IDXGISwapChain3_GetBuffer(c->swapchain, i, &IID_ID3D12Resource, (void **)&c->back_buffers[i]));
        ID3D12Device_CreateRenderTargetView(c->device, c->back_buffers[i], NULL, rtv(c, i));
    }
    c->width = width; c->height = height;
    c->hwnd = hwnd;
done:
    release(swap);
    return hr;
}

int32_t ps5_d3d12_present(Ps5D3D12 *c, const float rgba[4]) {
    if (!c || !rgba || !c->swapchain) return E_INVALIDARG;
    HRESULT hr;
    UINT index = IDXGISwapChain3_GetCurrentBackBufferIndex(c->swapchain);
    ID3D12Resource *target = c->back_buffers[index];
    if (!target) return failure(c, E_FAIL, "swapchain backing");
    TRY(begin(c));
    transition(c, target, D3D12_RESOURCE_STATE_PRESENT, D3D12_RESOURCE_STATE_RENDER_TARGET);
    D3D12_CPU_DESCRIPTOR_HANDLE view = rtv(c, index);
    ID3D12GraphicsCommandList_OMSetRenderTargets(c->commands, 1, &view, FALSE, NULL);
    ID3D12GraphicsCommandList_SetPipelineState(c->commands, c->present_pipeline);
    ID3D12GraphicsCommandList_SetGraphicsRootSignature(c->commands, c->graphics_root);
    D3D12_RECT scissor = {0, 0, (LONG)c->width, (LONG)c->height};
    ID3D12GraphicsCommandList_RSSetScissorRects(c->commands, 1, &scissor);
    draw(c, c->width, c->height, rgba, 0);
    transition(c, target, D3D12_RESOURCE_STATE_RENDER_TARGET, D3D12_RESOURCE_STATE_PRESENT);
    TRY(submit(c));
    TRY(IDXGISwapChain3_Present(c->swapchain, 1, 0));
done:
    return hr;
}

static HRESULT prepare_graphics_resources(Ps5D3D12 *c, DrawBatch *batch, GraphicsResources *r,
    const Ps5D3D12Buffer *buffers, UINT buffer_count, const Ps5D3D12Image *images, UINT image_count) {
    HRESULT hr = S_OK;
    TRY(batch_heaps(c, batch, r, buffer_count + image_count, image_count));
    D3D12_CPU_DESCRIPTOR_HANDLE view = {0}, sampler_handle = {0};
    if (r->views) view = ID3D12DescriptorHeap_GetCPUDescriptorHandleForHeapStart(r->views);
    if (r->samplers) sampler_handle = ID3D12DescriptorHeap_GetCPUDescriptorHandleForHeapStart(r->samplers);
    const UINT view_stride = ID3D12Device_GetDescriptorHandleIncrementSize(c->device, D3D12_DESCRIPTOR_HEAP_TYPE_CBV_SRV_UAV);
    const UINT sampler_stride = ID3D12Device_GetDescriptorHandleIncrementSize(c->device, D3D12_DESCRIPTOR_HEAP_TYPE_SAMPLER);
    view.ptr += (SIZE_T)r->view_offset * view_stride;
    sampler_handle.ptr += (SIZE_T)r->sampler_offset * sampler_stride;
    D3D12_RANGE empty = {0, 0};
    for (UINT i = 0; i < buffer_count; ++i) {
        const D3D12_RESOURCE_DESC buffer_desc = graphics_buffer_desc(buffers[i].size);
        int reused = 1;
        r->buffers[i] = batch_buffer(batch, &buffers[i]);
        r->buffer_shared[i] = r->buffers[i] != NULL;
        if (!r->buffers[i]) TRY(acquire_snapshot_resource(c, &buffer_desc, D3D12_RESOURCE_STATE_COMMON,
            buffers[i].bytes, buffers[i].size, 0, &r->buffers[i], &reused));
        if (!reused) {
            TRY(graphics_buffer(c, buffers[i].size, D3D12_HEAP_TYPE_UPLOAD, &r->buffer_uploads[i]));
            void *mapped;
            TRY(ID3D12Resource_Map(r->buffer_uploads[i], 0, &empty, &mapped));
            memcpy(mapped, buffers[i].bytes, buffers[i].size);
            D3D12_RANGE written = {0, buffers[i].size};
            ID3D12Resource_Unmap(r->buffer_uploads[i], 0, &written);
        }
        D3D12_SHADER_RESOURCE_VIEW_DESC desc = {0};
        desc.Format = DXGI_FORMAT_R32_TYPELESS; desc.ViewDimension = D3D12_SRV_DIMENSION_BUFFER;
        desc.Shader4ComponentMapping = D3D12_DEFAULT_SHADER_4_COMPONENT_MAPPING;
        desc.Buffer.NumElements = (UINT)(buffers[i].size / 4); desc.Buffer.Flags = D3D12_BUFFER_SRV_FLAG_RAW;
        ID3D12Device_CreateShaderResourceView(c->device, r->buffers[i], &desc, view);
        view.ptr += view_stride;
    }
    for (UINT i = 0; i < image_count; ++i) {
        const Ps5D3D12Image *image = &images[i];
        D3D12_RESOURCE_DESC desc = {0};
        desc.Dimension = image->dimension == 3 ? D3D12_RESOURCE_DIMENSION_TEXTURE3D : D3D12_RESOURCE_DIMENSION_TEXTURE2D;
        desc.Width = image->width; desc.Height = image->height; desc.MipLevels = (UINT16)image->mip_levels; desc.DepthOrArraySize = (UINT16)image->layers;
        desc.SampleDesc.Count = 1; desc.Format = image->format + (image->srgb ? 1 : 0);
        int reused = 1;
        r->images[i] = batch_image(batch, image);
        if (!r->images[i]) TRY(acquire_snapshot_resource(c, &desc, D3D12_RESOURCE_STATE_COPY_DEST,
            image->pixels, image->size, image->content_id, &r->images[i], &reused));
        UINT64 size, row_bytes[15], plane_bytes = 0;
        UINT rows[15];
        D3D12_PLACED_SUBRESOURCE_FOOTPRINT footprints[15];
        ID3D12Device_GetCopyableFootprints(c->device, &desc, 0, image->mip_levels, 0, footprints, rows, row_bytes, &size);
        const UINT array_layers = image->dimension == 3 ? 1 : image->layers;
        for (UINT mip = 0; mip < image->mip_levels; ++mip) plane_bytes += row_bytes[mip] * rows[mip] * footprints[mip].Footprint.Depth;
        if (plane_bytes * array_layers != image->size) { hr = failure(c, E_INVALIDARG, "sampled texture upload footprint"); goto done; }
        r->image_layers[i] = array_layers; r->image_mips[i] = image->mip_levels;
        r->footprints[i] = footprints[0];
        UINT last = image->mip_levels - 1;
        r->image_layer_stride[i] = (footprints[last].Offset + (UINT64)footprints[last].Footprint.RowPitch * rows[last] * footprints[last].Footprint.Depth + D3D12_TEXTURE_DATA_PLACEMENT_ALIGNMENT - 1) & ~(UINT64)(D3D12_TEXTURE_DATA_PLACEMENT_ALIGNMENT - 1);
        size += r->image_layer_stride[i] * (array_layers - 1);
        if (!reused) {
            TRY(graphics_buffer(c, size, D3D12_HEAP_TYPE_UPLOAD, &r->image_uploads[i]));
            void *mapped;
            TRY(ID3D12Resource_Map(r->image_uploads[i], 0, &empty, &mapped));
            size_t input = 0;
            for (UINT layer = 0; layer < array_layers; ++layer) for (UINT mip = 0; mip < image->mip_levels; ++mip) {
                for (UINT z = 0; z < footprints[mip].Footprint.Depth; ++z) for (UINT y = 0; y < rows[mip]; ++y) {
                    memcpy((uint8_t *)mapped + footprints[mip].Offset + layer * r->image_layer_stride[i] + ((size_t)z * rows[mip] + y) * footprints[mip].Footprint.RowPitch,
                        image->pixels + input, (size_t)row_bytes[mip]);
                    input += (size_t)row_bytes[mip];
                }
            }
            D3D12_RANGE written = {0, (SIZE_T)size};
            ID3D12Resource_Unmap(r->image_uploads[i], 0, &written);
        }
        D3D12_SHADER_RESOURCE_VIEW_DESC srv = {0};
        srv.Format = desc.Format; srv.Shader4ComponentMapping = image->components;
        if (image->dimension == 1) {
            srv.ViewDimension = D3D12_SRV_DIMENSION_TEXTURECUBEARRAY;
            srv.TextureCubeArray.MipLevels = image->mip_levels; srv.TextureCubeArray.NumCubes = image->layers / 6;
        } else if (image->dimension == 2) {
            srv.ViewDimension = D3D12_SRV_DIMENSION_TEXTURE2DARRAY;
            srv.Texture2DArray.MipLevels = image->mip_levels; srv.Texture2DArray.ArraySize = image->layers;
        } else if (image->dimension == 3) {
            srv.ViewDimension = D3D12_SRV_DIMENSION_TEXTURE3D; srv.Texture3D.MipLevels = image->mip_levels;
        } else {
            srv.ViewDimension = D3D12_SRV_DIMENSION_TEXTURE2D; srv.Texture2D.MipLevels = image->mip_levels;
        }
        ID3D12Device_CreateShaderResourceView(c->device, r->images[i], &srv, view);
        view.ptr += view_stride;
        D3D12_SAMPLER_DESC sampler = {0};
        sampler.Filter = image->filter; sampler.AddressU = image->address_u; sampler.AddressV = image->address_v; sampler.AddressW = image->address_w;
        sampler.MinLOD = image->min_lod; sampler.MaxLOD = image->max_lod; sampler.MipLODBias = image->lod_bias;
        sampler.MaxAnisotropy = 1; sampler.ComparisonFunc = D3D12_COMPARISON_FUNC_ALWAYS;
        memcpy(sampler.BorderColor, image->border, sizeof(sampler.BorderColor));
        ID3D12Device_CreateSampler(c->device, &sampler, sampler_handle);
        sampler_handle.ptr += sampler_stride;
    }
done:
    return hr;
}

static void upload_graphics_resources(Ps5D3D12 *c, GraphicsResources *r, const Ps5D3D12Buffer *buffers, UINT buffer_count, UINT image_count) {
    for (UINT i = 0; i < buffer_count; ++i) {
        if (r->buffer_uploads[i]) ID3D12GraphicsCommandList_CopyBufferRegion(c->commands, r->buffers[i], 0, r->buffer_uploads[i], 0, buffers[i].size);
        if (!r->buffer_shared[i]) transition(c, r->buffers[i], r->buffer_uploads[i] ? D3D12_RESOURCE_STATE_COPY_DEST : D3D12_RESOURCE_STATE_COMMON,
            D3D12_RESOURCE_STATE_PIXEL_SHADER_RESOURCE | D3D12_RESOURCE_STATE_NON_PIXEL_SHADER_RESOURCE);
    }
    for (UINT i = 0; i < image_count; ++i) {
        int alias = 0;
        for (UINT j = 0; j < i; ++j) if (r->images[j] == r->images[i]) { alias = 1; break; }
        if (alias) continue;
        D3D12_TEXTURE_COPY_LOCATION source = {0}, destination = {0};
        source.pResource = r->image_uploads[i]; source.Type = D3D12_TEXTURE_COPY_TYPE_PLACED_FOOTPRINT; source.PlacedFootprint = r->footprints[i];
        destination.pResource = r->images[i]; destination.Type = D3D12_TEXTURE_COPY_TYPE_SUBRESOURCE_INDEX;
        if (r->image_uploads[i]) {
            D3D12_RESOURCE_DESC desc = ID3D12Resource_GetDesc(r->images[i]);
            D3D12_PLACED_SUBRESOURCE_FOOTPRINT footprints[15];
            ID3D12Device_GetCopyableFootprints(c->device, &desc, 0, r->image_mips[i], 0, footprints, NULL, NULL, NULL);
            for (UINT layer = 0; layer < r->image_layers[i]; ++layer) for (UINT mip = 0; mip < r->image_mips[i]; ++mip) {
                source.PlacedFootprint = footprints[mip];
                source.PlacedFootprint.Offset += layer * r->image_layer_stride[i];
                destination.SubresourceIndex = layer * r->image_mips[i] + mip;
                ID3D12GraphicsCommandList_CopyTextureRegion(c->commands, &destination, 0, 0, 0, &source, NULL);
            }
        }
        transition(c, r->images[i], D3D12_RESOURCE_STATE_COPY_DEST, D3D12_RESOURCE_STATE_PIXEL_SHADER_RESOURCE | D3D12_RESOURCE_STATE_NON_PIXEL_SHADER_RESOURCE);
    }
}

static void bind_graphics_resources(Ps5D3D12 *c, GraphicsResources *r, const Ps5D3D12Buffer *buffers, UINT buffer_count, UINT image_count) {
    upload_graphics_resources(c, r, buffers, buffer_count, image_count);
    if (r->views) {
        ID3D12DescriptorHeap *heaps[2] = {r->views, r->samplers};
        ID3D12GraphicsCommandList_SetDescriptorHeaps(c->commands, image_count ? 2 : 1, heaps);
        D3D12_GPU_DESCRIPTOR_HANDLE view = ID3D12DescriptorHeap_GetGPUDescriptorHandleForHeapStart(r->views);
        view.ptr += (UINT64)r->view_offset * ID3D12Device_GetDescriptorHandleIncrementSize(c->device, D3D12_DESCRIPTOR_HEAP_TYPE_CBV_SRV_UAV);
        UINT parameter = 1;
        if (buffer_count) ID3D12GraphicsCommandList_SetGraphicsRootDescriptorTable(c->commands, parameter++, view);
        view.ptr += (UINT64)buffer_count * ID3D12Device_GetDescriptorHandleIncrementSize(c->device, D3D12_DESCRIPTOR_HEAP_TYPE_CBV_SRV_UAV);
        if (image_count) {
            ID3D12GraphicsCommandList_SetGraphicsRootDescriptorTable(c->commands, parameter++, view);
            D3D12_GPU_DESCRIPTOR_HANDLE sampler = ID3D12DescriptorHeap_GetGPUDescriptorHandleForHeapStart(r->samplers);
            sampler.ptr += (UINT64)r->sampler_offset * ID3D12Device_GetDescriptorHandleIncrementSize(c->device, D3D12_DESCRIPTOR_HEAP_TYPE_SAMPLER);
            ID3D12GraphicsCommandList_SetGraphicsRootDescriptorTable(c->commands, parameter, sampler);
        }
    }
}

static int valid_blend_factor(uint32_t factor, int alpha) {
    switch (factor) {
    case 1: case 2: case 5: case 6: case 7: case 8: case 14: case 15: return 1;
    case 3: case 4: case 9: case 10: case 11: case 20: case 21: return !alpha;
    default: return 0;
    }
}

static UINT color_bytes_per_pixel(uint32_t format) {
    switch (format) {
    case DXGI_FORMAT_R16G16B16A16_FLOAT: case DXGI_FORMAT_R32G32_FLOAT: return 8;
    case DXGI_FORMAT_R32G32B32A32_FLOAT: return 16;
    case DXGI_FORMAT_R8_UNORM: return 1;
    case DXGI_FORMAT_B5G6R5_UNORM: return 2;
    case DXGI_FORMAT_R8G8B8A8_UNORM: case DXGI_FORMAT_R8G8B8A8_UNORM_SRGB:
    case DXGI_FORMAT_R8G8B8A8_SNORM: case DXGI_FORMAT_R16G16_FLOAT:
    case DXGI_FORMAT_R10G10B10A2_UNORM: case DXGI_FORMAT_R11G11B10_FLOAT: return 4;
    default: return 0;
    }
}

static int valid_sampled_image(const Ps5D3D12Image *image) {
    if (!image->pixels || !image->width || !image->height || image->width > 16384 || image->height > 16384 || image->srgb > 1 ||
        !image->layers || image->layers > 2048 || image->dimension > 3 || image->size > 512u * 1024 * 1024 ||
        (image->dimension == 3 && (image->width > 2048 || image->height > 2048)) ||
        !image->mip_levels || image->mip_levels > 15 ||
        (image->dimension == 0 && image->layers != 1) ||
        (image->dimension == 1 && (image->width != image->height || image->layers % 6))) return 0;
    UINT maximum = 1;
    UINT extent = image->width > image->height ? image->width : image->height;
    if (image->dimension == 3 && image->layers > extent) extent = image->layers;
    for (; extent > 1; extent >>= 1) ++maximum;
    if (image->mip_levels > maximum) return 0;
    for (UINT mip = 1; mip < image->mip_levels; ++mip) {
        UINT divisor = 1u << mip;
        UINT w = image->width / divisor, h = image->height / divisor;
        if ((image->width + divisor - 1) / divisor != (w ? w : 1) ||
            (image->height + divisor - 1) / divisor != (h ? h : 1) ||
            (image->dimension == 3 && (image->layers + divisor - 1) / divisor != (image->layers / divisor ? image->layers / divisor : 1))) return 0;
    }
    UINT block = 1, bytes;
    switch (image->format) {
    case DXGI_FORMAT_R8G8B8A8_UNORM: bytes = 4; break;
    case DXGI_FORMAT_R8G8B8A8_SNORM: bytes = 4; if (image->srgb) return 0; break;
    case DXGI_FORMAT_R16G16B16A16_FLOAT: case DXGI_FORMAT_R16G16B16A16_UNORM: case DXGI_FORMAT_R16G16B16A16_SNORM: bytes = 8; if (image->srgb) return 0; break;
    case DXGI_FORMAT_R32G32_FLOAT: bytes = 8; if (image->srgb) return 0; break;
    case DXGI_FORMAT_R32G32B32A32_FLOAT: bytes = 16; if (image->srgb) return 0; break;
    case DXGI_FORMAT_R32_FLOAT: case DXGI_FORMAT_R16G16_FLOAT: case DXGI_FORMAT_R10G10B10A2_UNORM: case DXGI_FORMAT_R11G11B10_FLOAT: case DXGI_FORMAT_R16G16_UNORM: case DXGI_FORMAT_R16G16_SNORM: bytes = 4; if (image->srgb) return 0; break;
    case DXGI_FORMAT_R8_UNORM: case DXGI_FORMAT_R8_UINT: case DXGI_FORMAT_R8_SNORM: bytes = 1; if (image->srgb) return 0; break;
    case DXGI_FORMAT_R16_UNORM: case DXGI_FORMAT_R16_FLOAT: case DXGI_FORMAT_R8G8_UNORM: case DXGI_FORMAT_B5G6R5_UNORM: case DXGI_FORMAT_B4G4R4A4_UNORM: case DXGI_FORMAT_R16_SNORM: case DXGI_FORMAT_R8G8_SNORM: bytes = 2; if (image->srgb) return 0; break;
    case DXGI_FORMAT_BC1_UNORM: block = 4; bytes = 8; break;
    case DXGI_FORMAT_BC6H_UF16: case DXGI_FORMAT_BC6H_SF16: block = 4; bytes = 16; if (image->srgb) return 0; break;
    case DXGI_FORMAT_BC2_UNORM: case DXGI_FORMAT_BC3_UNORM: case DXGI_FORMAT_BC7_UNORM: block = 4; bytes = 16; break;
    default: return 0;
    }
    if (image->width % block || image->height % block) return 0;
    if (image->dimension == 3 && block != 1) return 0;
    uint64_t plane = 0;
    for (UINT mip = 0; mip < image->mip_levels; ++mip) {
        UINT w = image->width >> mip, h = image->height >> mip;
        if (!w) w = 1; if (!h) h = 1;
        UINT depth = image->dimension == 3 ? image->layers >> mip : image->layers;
        if (!depth) depth = 1;
        plane += (uint64_t)((w + block - 1) / block) * ((h + block - 1) / block) * bytes * depth;
    }
    return plane == image->size;
}

enum { DRAW_BATCH_CAPACITY = 128 };
typedef struct DrawLease {
    GraphicsResources resources;
    UINT buffer_count, image_count;
    const Ps5D3D12Buffer *buffer_inputs;
    const Ps5D3D12Image *image_inputs;
    ID3D12Resource *scalar, *indices;
    ID3D12RootSignature *root;
    ID3D12PipelineState *pipeline;
} DrawLease;
struct DrawBatch {
    DrawLease leases[DRAW_BATCH_CAPACITY];
    UINT count, width, height, color_depth, color_bpp, depth_bpp;
    UINT views, samplers;
    int recording, depth_write, needs_depth_readback;
    D3D12_RESOURCE_STATES depth_state;
    ID3D12Resource *color, *upload, *readback, *depth, *depth_upload, *depth_readback;
    D3D12_PLACED_SUBRESOURCE_FOOTPRINT footprint, depth_footprint;
    UINT64 bytes, depth_bytes;
    ID3D12Resource *stencil_upload, *stencil_readback;
    D3D12_PLACED_SUBRESOURCE_FOOTPRINT stencil_footprint;
    UINT64 stencil_copy_bytes;
    uint8_t *stencil_pixels;
    int stencil_write, needs_stencil_readback, has_stencil;
    int needs_status;
    ID3D12Resource *status, *status_upload, *status_readback;
    UINT extra_color_count;
    struct {
        ID3D12Resource *color, *upload, *readback;
        D3D12_PLACED_SUBRESOURCE_FOOTPRINT footprint;
        UINT64 bytes;
        UINT bpp;
        uint8_t *pixels;
    } extra_colors[7];
};

/* Each draw owns a disjoint descriptor range until batch completion. The
 * device's two heaps are reused only by later synchronous batches, never
 * rewritten while a previous submission can still reference them. */
static HRESULT batch_heaps(Ps5D3D12 *c, DrawBatch *batch, GraphicsResources *r, UINT views, UINT samplers) {
    HRESULT hr = S_OK;
    // Compute supplies its combined UAV/SRV heap and uses the same immutable
    // image upload/sampler implementation without retaining a graphics batch.
    if (!batch) {
        if (views && !r->views) return E_INVALIDARG;
        if (samplers) {
            D3D12_DESCRIPTOR_HEAP_DESC desc = {0};
            desc.Type = D3D12_DESCRIPTOR_HEAP_TYPE_SAMPLER; desc.NumDescriptors = samplers;
            desc.Flags = D3D12_DESCRIPTOR_HEAP_FLAG_SHADER_VISIBLE;
            return ID3D12Device_CreateDescriptorHeap(c->device, &desc, &IID_ID3D12DescriptorHeap, (void **)&r->samplers);
        }
        return S_OK;
    }
    if (batch->views + views > DRAW_BATCH_CAPACITY * 96 || batch->samplers + samplers > D3D12_MAX_SHADER_VISIBLE_SAMPLER_HEAP_SIZE)
        return failure(c, E_INVALIDARG, "batch descriptor capacity");
    D3D12_DESCRIPTOR_HEAP_DESC desc = {0};
    desc.Flags = D3D12_DESCRIPTOR_HEAP_FLAG_SHADER_VISIBLE;
    if (views) {
        if (!c->draw_views) {
            desc.Type = D3D12_DESCRIPTOR_HEAP_TYPE_CBV_SRV_UAV; desc.NumDescriptors = DRAW_BATCH_CAPACITY * 96;
            TRY(ID3D12Device_CreateDescriptorHeap(c->device, &desc, &IID_ID3D12DescriptorHeap, (void **)&c->draw_views));
        }
        r->views = c->draw_views; ID3D12DescriptorHeap_AddRef(r->views);
        r->view_offset = batch->views; batch->views += views;
    }
    if (samplers) {
        if (!c->draw_samplers) {
            desc.Type = D3D12_DESCRIPTOR_HEAP_TYPE_SAMPLER; desc.NumDescriptors = D3D12_MAX_SHADER_VISIBLE_SAMPLER_HEAP_SIZE;
            TRY(ID3D12Device_CreateDescriptorHeap(c->device, &desc, &IID_ID3D12DescriptorHeap, (void **)&c->draw_samplers));
        }
        r->samplers = c->draw_samplers; ID3D12DescriptorHeap_AddRef(r->samplers);
        r->sampler_offset = batch->samplers; batch->samplers += samplers;
    }
done:
    return hr;
}

/* Inputs remain immutable and owned by the caller until the whole batch
 * completes. Exact content checks permit shared read-only native resources
 * without retaining another CPU copy or trusting a guest address/hash.
 * Search only earlier draws: images are back in COPY_DEST after each draw;
 * buffers remain in shader-read state until the command list completes. */
static ID3D12Resource *batch_buffer(DrawBatch *batch, const Ps5D3D12Buffer *buffer) {
    if (!batch) return NULL;
    for (UINT n = batch->count; n > 0; --n) {
        DrawLease *l = &batch->leases[n - 1];
        for (UINT i = 0; i < l->buffer_count; ++i) {
            const Ps5D3D12Buffer *previous = &l->buffer_inputs[i];
            if (previous->size == buffer->size &&
                ps5_d3d12_equal_bytes(previous->bytes, buffer->bytes, buffer->size)) {
                ID3D12Resource_AddRef(l->resources.buffers[i]);
                return l->resources.buffers[i];
            }
        }
    }
    return NULL;
}
static ID3D12Resource *batch_image(DrawBatch *batch, const Ps5D3D12Image *image) {
    if (!batch) return NULL;
    for (UINT n = batch->count; n > 0; --n) {
        DrawLease *l = &batch->leases[n - 1];
        for (UINT i = 0; i < l->image_count; ++i) {
            const Ps5D3D12Image *previous = &l->image_inputs[i];
            if (previous->width == image->width && previous->height == image->height &&
                (previous->dimension == 3) == (image->dimension == 3) &&
                previous->format == image->format && previous->srgb == image->srgb &&
                previous->layers == image->layers && previous->mip_levels == image->mip_levels && previous->size == image->size &&
                ((previous->content_id && previous->content_id == image->content_id) || previous->pixels == image->pixels ||
                 ps5_d3d12_equal_bytes(previous->pixels, image->pixels, image->size))) {
                ID3D12Resource_AddRef(l->resources.images[i]);
                return l->resources.images[i];
            }
        }
    }
    return NULL;
}

static void cleanup_batch(Ps5D3D12 *c, DrawBatch *batch, int complete) {
    if (batch->recording) ID3D12GraphicsCommandList_Close(c->commands);
    for (UINT n = 0; n < batch->count; ++n) {
        DrawLease *l = &batch->leases[n]; GraphicsResources *r = &l->resources;
        for (UINT i = 0; i < l->buffer_count; ++i) {
            return_resource(c, r->buffers[i], complete); return_resource(c, r->buffer_uploads[i], complete);
        }
        for (UINT i = 0; i < l->image_count; ++i) {
            return_resource(c, r->images[i], complete); return_resource(c, r->image_uploads[i], complete);
        }
        return_resource(c, l->scalar, complete); return_resource(c, l->indices, complete);
        retire(c, r->views); retire(c, r->samplers); retire(c, l->root); retire(c, l->pipeline);
    }
    return_resource(c, batch->color, complete); return_resource(c, batch->upload, complete); return_resource(c, batch->readback, complete);
    return_resource(c, batch->depth, complete); return_resource(c, batch->depth_upload, complete); return_resource(c, batch->depth_readback, complete);
    return_resource(c, batch->stencil_upload, complete); return_resource(c, batch->stencil_readback, complete);
    return_resource(c, batch->status, complete); return_resource(c, batch->status_upload, complete); return_resource(c, batch->status_readback, complete);
    for (UINT i = 0; i < batch->extra_color_count; ++i) {
        return_resource(c, batch->extra_colors[i].color, complete);
        return_resource(c, batch->extra_colors[i].upload, complete);
        return_resource(c, batch->extra_colors[i].readback, complete);
    }
}

static HRESULT finish_batch(Ps5D3D12 *c, DrawBatch *b, uint8_t *rgba, uint8_t *depth_pixels) {
    HRESULT hr;
    D3D12_TEXTURE_COPY_LOCATION source = {0}, destination = {0};
    source.Type = D3D12_TEXTURE_COPY_TYPE_SUBRESOURCE_INDEX;
    destination.Type = D3D12_TEXTURE_COPY_TYPE_PLACED_FOOTPRINT;
    if (b->color) {
        transition(c, b->color, D3D12_RESOURCE_STATE_RENDER_TARGET, D3D12_RESOURCE_STATE_COPY_SOURCE);
        source.pResource = b->color;
        destination.pResource = b->readback; destination.PlacedFootprint = b->footprint;
        ID3D12GraphicsCommandList_CopyTextureRegion(c->commands, &destination, 0, 0, 0, &source, NULL);
        transition(c, b->color, D3D12_RESOURCE_STATE_COPY_SOURCE, D3D12_RESOURCE_STATE_COPY_DEST);
    }
    for (UINT i = 0; i < b->extra_color_count; ++i) {
        transition(c, b->extra_colors[i].color, D3D12_RESOURCE_STATE_RENDER_TARGET, D3D12_RESOURCE_STATE_COPY_SOURCE);
        source.pResource = b->extra_colors[i].color;
        destination.pResource = b->extra_colors[i].readback;
        destination.PlacedFootprint = b->extra_colors[i].footprint;
        ID3D12GraphicsCommandList_CopyTextureRegion(c->commands, &destination, 0, 0, 0, &source, NULL);
        transition(c, b->extra_colors[i].color, D3D12_RESOURCE_STATE_COPY_SOURCE, D3D12_RESOURCE_STATE_COPY_DEST);
    }
    if (b->depth) {
        if (b->depth_write || b->stencil_write) {
            transition(c, b->depth, b->depth_state, D3D12_RESOURCE_STATE_COPY_SOURCE);
            source.pResource = b->depth;
            if (b->depth_write) {
                destination.pResource = b->depth_readback; destination.PlacedFootprint = b->depth_footprint;
                ID3D12GraphicsCommandList_CopyTextureRegion(c->commands, &destination, 0, 0, 0, &source, NULL);
            }
            if (b->stencil_write) {
                source.SubresourceIndex = 1;
                destination.pResource = b->stencil_readback; destination.PlacedFootprint = b->stencil_footprint;
                ID3D12GraphicsCommandList_CopyTextureRegion(c->commands, &destination, 0, 0, 0, &source, NULL);
            }
        }
        transition(c, b->depth, (b->depth_write || b->stencil_write) ? D3D12_RESOURCE_STATE_COPY_SOURCE : b->depth_state, D3D12_RESOURCE_STATE_COPY_DEST);
    }
    if (b->status) {
        transition(c, b->status, D3D12_RESOURCE_STATE_UNORDERED_ACCESS, D3D12_RESOURCE_STATE_COPY_SOURCE);
        ID3D12GraphicsCommandList_CopyBufferRegion(c->commands, b->status_readback, 0, b->status, 0, 4);
    }
    b->recording = 0;
    TRY(submit(c));
    void *mapped = NULL, *depth_mapped = NULL, *stencil_mapped = NULL;
    D3D12_RANGE entire = {0, (SIZE_T)b->bytes}, empty = {0, 0};
    /* Check completion before publishing ANY color/depth/stencil pixels,
       including earlier draws in this group. An exhausted shader is an error,
       never a partially rendered success. Default buffers decay to COMMON. */
    if (b->status) {
        D3D12_RANGE range = {0, 4};
        uint32_t *status;
        TRY(ID3D12Resource_Map(b->status_readback, 0, &range, (void **)&status));
        const uint32_t exhausted = *status;
        ID3D12Resource_Unmap(b->status_readback, 0, &empty);
        if (exhausted) return failure(c, PS5_SHADER_LOOP_BUDGET_EXCEEDED, "fragment loop budget exhausted; attachment writes rejected");
    }
    /* Map both outputs before modifying caller storage. A second Map failure
     * must not expose a partly completed group to the guest. */
    if (b->readback) TRY(ID3D12Resource_Map(b->readback, 0, &entire, &mapped));
    if (b->depth_write) {
        D3D12_RANGE range = {0, (SIZE_T)b->depth_bytes};
        hr = ID3D12Resource_Map(b->depth_readback, 0, &range, &depth_mapped);
        if (FAILED(hr)) { if (mapped) ID3D12Resource_Unmap(b->readback, 0, &empty); failure(c, hr, "batch depth readback Map"); goto done; }
    }
    if (b->stencil_write) {
        D3D12_RANGE range = {0, (SIZE_T)b->stencil_copy_bytes};
        hr = ID3D12Resource_Map(b->stencil_readback, 0, &range, &stencil_mapped);
        if (FAILED(hr)) {
            if (depth_mapped) ID3D12Resource_Unmap(b->depth_readback, 0, &empty);
            if (mapped) ID3D12Resource_Unmap(b->readback, 0, &empty);
            failure(c, hr, "batch stencil readback Map"); goto done;
        }
    }
    void *extra_mapped[7] = {0};
    for (UINT i = 0; i < b->extra_color_count; ++i) {
        D3D12_RANGE range = {0, (SIZE_T)b->extra_colors[i].bytes};
        hr = ID3D12Resource_Map(b->extra_colors[i].readback, 0, &range, &extra_mapped[i]);
        if (FAILED(hr)) {
            for (UINT j = 0; j < i; ++j) ID3D12Resource_Unmap(b->extra_colors[j].readback, 0, &empty);
            if (stencil_mapped) ID3D12Resource_Unmap(b->stencil_readback, 0, &empty);
            if (depth_mapped) ID3D12Resource_Unmap(b->depth_readback, 0, &empty);
            if (mapped) ID3D12Resource_Unmap(b->readback, 0, &empty);
            failure(c, hr, "MRT readback Map"); goto done;
        }
    }
    if (mapped) for (size_t y = 0; y < (size_t)b->height * b->color_depth; ++y)
        memcpy(rgba + y * b->width * b->color_bpp,
            (uint8_t *)mapped + b->footprint.Offset + y * b->footprint.Footprint.RowPitch, (size_t)b->width * b->color_bpp);
    for (size_t y = 0; y < (size_t)b->height * b->color_depth; ++y)
        for (UINT i = 0; i < b->extra_color_count; ++i) memcpy(b->extra_colors[i].pixels + (size_t)y * b->width * b->extra_colors[i].bpp,
            (uint8_t *)extra_mapped[i] + b->extra_colors[i].footprint.Offset + (size_t)y * b->extra_colors[i].footprint.Footprint.RowPitch, (size_t)b->width * b->extra_colors[i].bpp);
    for (UINT y = 0; y < b->height; ++y) {
        if (depth_mapped) {
            const uint8_t *row = (uint8_t *)depth_mapped + b->depth_footprint.Offset + (size_t)y * b->depth_footprint.Footprint.RowPitch;
            if (b->has_stencil && b->depth_bpp == 2) {
                for (UINT x = 0; x < b->width; ++x) {
                    float value; memcpy(&value, row + x * 4, 4);
                    uint16_t result = (uint16_t)(fminf(1, fmaxf(0, value)) * 65535.0f + 0.5f);
                    memcpy(depth_pixels + ((size_t)y * b->width + x) * 2, &result, 2);
                }
            } else memcpy(depth_pixels + (size_t)y * b->width * b->depth_bpp, row, (size_t)b->width * b->depth_bpp);
        }
        if (stencil_mapped) memcpy(b->stencil_pixels + (size_t)y * b->width,
            (uint8_t *)stencil_mapped + b->stencil_footprint.Offset + (size_t)y * b->stencil_footprint.Footprint.RowPitch, b->width);
    }
    if (mapped) ID3D12Resource_Unmap(b->readback, 0, &empty);
    if (depth_mapped) ID3D12Resource_Unmap(b->depth_readback, 0, &empty);
    if (stencil_mapped) ID3D12Resource_Unmap(b->stencil_readback, 0, &empty);
    if (b->color) remember_attachment(c, b->color, b->readback);
    for (UINT i = 0; i < b->extra_color_count; ++i) {
        ID3D12Resource_Unmap(b->extra_colors[i].readback, 0, &empty);
        remember_attachment(c, b->extra_colors[i].color, b->extra_colors[i].readback);
    }
    if (b->depth_write && !b->has_stencil) remember_attachment(c, b->depth, b->depth_readback);
done:
    return hr;
}

/* Complete each guest RECT_LIST primitive after vertex execution. The fourth
 * position and every interpolant belong to the same affine plane. TEXCOORDn
 * matches SPIRV-Cross's default mapping of Location n. */
static HRESULT rectangle_shader(Ps5D3D12 *c, uint32_t mask, ID3DBlob **code) {
    char source[8192]; size_t used = 0;
    used += snprintf(source + used, sizeof(source) - used, "struct V {");
    for (UINT i = 0; i < 32; ++i) if (mask & (1u << i))
        used += snprintf(source + used, sizeof(source) - used, "float4 a%u : TEXCOORD%u;", i, i);
    used += snprintf(source + used, sizeof(source) - used,
        "float4 p : SV_Position; }; [maxvertexcount(4)] void main(triangle V v[3], inout TriangleStream<V> s) {"
        "s.Append(v[0]); s.Append(v[1]); s.Append(v[2]); V q; q.p=v[0].p+v[1].p-v[2].p;");
    for (UINT i = 0; i < 32; ++i) if (mask & (1u << i))
        used += snprintf(source + used, sizeof(source) - used, "q.a%u=v[0].a%u+v[1].a%u-v[2].a%u;", i, i, i, i);
    snprintf(source + used, sizeof(source) - used, "s.Append(q); s.RestartStrip(); }");
    return compile_dxil(c, source, "gs_6_0", code);
}

static HRESULT record_draw(Ps5D3D12 *c, DrawBatch *batch, const uint32_t *vertex, size_t vertex_count,
    const uint32_t *fragment, size_t fragment_count, const Ps5D3D12Draw *d, const uint8_t *indices, size_t index_bytes,
    const Ps5D3D12Buffer *buffers, uint32_t buffer_count, const Ps5D3D12Image *images, uint32_t image_count, uint8_t *rgba,
    uint8_t *depth_pixels, size_t depth_bytes) {
    if (!c || !vertex || !fragment || vertex_count < 5 || fragment_count < 5 || !d || (d->color_attachment && !rgba) ||
        !d->width || !d->height || d->width > 16384 || d->height > 16384 || (!d->vertex_count && !d->index_count) || !d->instance_count ||
        (d->topology != D3D_PRIMITIVE_TOPOLOGY_TRIANGLELIST && d->topology != D3D_PRIMITIVE_TOPOLOGY_TRIANGLESTRIP) ||
        d->cull_mode < D3D12_CULL_MODE_NONE || d->cull_mode > D3D12_CULL_MODE_BACK || d->write_mask > 15 || d->dynamic_scalars > 1 || d->check_dispatcher > 1 ||
        d->color_attachment > 1 || (!d->color_attachment && (!d->depth_format || d->write_mask || d->blend.enabled))) return E_INVALIDARG;
    const UINT depth_bpp = d->depth_format == DXGI_FORMAT_D16_UNORM ? 2 : 4;
    const UINT color_bpp = color_bytes_per_pixel(d->color_format);
    const int has_stencil = d->stencil_pixels != NULL;
    /* D3D12 has no D16+S8 format. D32+S8 preserves D16 storage during
       stencil-only passes, but general D16 comparisons need fragment-depth
       quantization before the native test and cannot use this conversion. */
    if (has_stencil && d->depth_format == DXGI_FORMAT_D16_UNORM &&
        (d->depth_write || (d->depth_compare != D3D12_COMPARISON_FUNC_ALWAYS && d->depth_compare != D3D12_COMPARISON_FUNC_NEVER)))
        return failure(c, E_NOTIMPL, "D16 stencil with active depth requires fragment-depth quantization");
    const int stencil_write = has_stencil && ((d->stencil.enabled && d->stencil.write_mask) || (d->clear_flags & 2));
    const int depth_write = d->depth_write || (d->clear_flags & 1);
    const int attachment_write = depth_write || stencil_write;
    const DXGI_FORMAT dsv_format = has_stencil ? DXGI_FORMAT_D32_FLOAT_S8X24_UINT : d->depth_format;
    if (d->stencil.enabled > 1 || d->stencil.read_mask > 255 || d->stencil.write_mask > 255 || d->stencil.reference > 255 ||
        d->rectangle_completion > 1 || d->clear_flags > 3 || d->clear_stencil > 255 ||
        (has_stencil ? (!d->depth_format || d->stencil_bytes != (uint64_t)d->width * d->height) :
        (d->stencil.enabled || d->stencil_bytes || (d->clear_flags & 2)))) return E_INVALIDARG;
    for (UINT i = 0; i < 4; ++i) if (d->stencil.front[i] < 1 || d->stencil.front[i] > 8 ||
        d->stencil.back[i] < 1 || d->stencil.back[i] > 8) return E_INVALIDARG;
    if ((d->clear_flags & 1) && (!d->depth_format || !isfinite(d->clear_depth) || d->clear_depth < 0 || d->clear_depth > 1)) return E_INVALIDARG;
    if (!isfinite(d->depth_bias) || !isfinite(d->depth_bias_clamp) || !isfinite(d->depth_bias_slope) ||
        d->depth_write > 1 || d->depth_clip_enabled > 1 || d->depth_compare < 1 || d->depth_compare > 8 ||
        (d->depth_format == 0 ? (depth_bytes != 0 || d->depth_write != 0) :
        ((d->depth_format != DXGI_FORMAT_D16_UNORM && d->depth_format != DXGI_FORMAT_D32_FLOAT) || !depth_pixels ||
        (uint64_t)d->width * d->height * depth_bpp != depth_bytes))) return E_INVALIDARG;
    const Ps5D3D12Blend *blend = &d->blend;
    if (blend->enabled > 1 || !valid_blend_factor(blend->source_color, 0) || !valid_blend_factor(blend->destination_color, 0) ||
        !valid_blend_factor(blend->source_alpha, 1) || !valid_blend_factor(blend->destination_alpha, 1) ||
        blend->color_operation < 1 || blend->color_operation > 5 || blend->alpha_operation < 1 || blend->alpha_operation > 5) return E_INVALIDARG;
    for (UINT i = 0; i < 4; ++i) if (!isfinite(blend->constants[i])) return E_INVALIDARG;
    if (d->extra_color_count > 7 || (d->extra_color_count && !d->color_attachment) ||
        !d->color_depth || d->color_depth > 2048 || (d->color_depth > 1 &&
        (d->width > 2048 || d->height > 2048 || d->depth_format || !d->color_attachment)) ||
        !color_bpp || (uint64_t)d->width * d->height * d->color_depth * color_bpp > 256u * 1024 * 1024) return E_INVALIDARG;
    for (UINT i = 0; i < d->extra_color_count; ++i) {
        const Ps5D3D12ColorAttachment *a = &d->extra_colors[i];
        const Ps5D3D12Blend *b = &a->blend;
        const UINT bpp = color_bytes_per_pixel(a->format);
        if (!a->pixels || !bpp || a->size != (uint64_t)d->width * d->height * d->color_depth * bpp || a->size > 256u * 1024 * 1024 || a->write_mask > 15 ||
            b->enabled > 1 || !valid_blend_factor(b->source_color, 0) || !valid_blend_factor(b->destination_color, 0) ||
            !valid_blend_factor(b->source_alpha, 1) || !valid_blend_factor(b->destination_alpha, 1) ||
            b->color_operation < 1 || b->color_operation > 5 || b->alpha_operation < 1 || b->alpha_operation > 5 ||
            memcmp(b->constants, blend->constants, sizeof(b->constants))) return E_INVALIDARG;
        if (b->enabled && (b->source_color >= 20 || b->destination_color >= 20)) {
            D3D12_FEATURE_DATA_D3D12_OPTIONS13 options = {0};
            if (FAILED(ID3D12Device_CheckFeatureSupport(c->device, D3D12_FEATURE_D3D12_OPTIONS13, &options, sizeof(options))) || !options.AlphaBlendFactorSupported)
                return failure(c, E_NOTIMPL, "MRT alpha blend factor support");
        }
    }
    if (blend->enabled && (blend->source_color >= 20 || blend->destination_color >= 20)) {
        D3D12_FEATURE_DATA_D3D12_OPTIONS13 options = {0};
        if (FAILED(ID3D12Device_CheckFeatureSupport(c->device, D3D12_FEATURE_D3D12_OPTIONS13, &options, sizeof(options))) || !options.AlphaBlendFactorSupported)
            return failure(c, E_NOTIMPL, "mixed RGB/alpha blend constants require D3D12 OPTIONS13 AlphaBlendFactorSupported");
    }
    if (d->index_count) {
        if (!indices || (d->index_element_bytes != 2 && d->index_element_bytes != 4) ||
            (uint64_t)d->index_count * d->index_element_bytes != index_bytes || index_bytes > 64u * 1024u * 1024u) return E_INVALIDARG;
    } else if (index_bytes || d->index_element_bytes || d->primitive_restart) return E_INVALIDARG;
    if (d->primitive_restart > 1 || (d->primitive_restart && d->topology != D3D_PRIMITIVE_TOPOLOGY_TRIANGLESTRIP)) return E_INVALIDARG;
    if (buffer_count > 64 || image_count > 32 || (buffer_count && !buffers) || (image_count && !images)) return E_INVALIDARG;
    for (UINT i = 0; i < buffer_count; ++i) if (!buffers[i].bytes || !buffers[i].size || buffers[i].size % 4 || buffers[i].size > 256u * 1024u * 1024u) return E_INVALIDARG;
    for (UINT i = 0; i < image_count; ++i) if (!valid_sampled_image(&images[i])) return E_INVALIDARG;
    HRESULT hr;
    GraphicsResources resources = {0};
    ID3DBlob *vs = NULL, *ps = NULL, *gs = NULL;
    ID3D12RootSignature *root = NULL;
    ID3D12PipelineState *pipeline = NULL;
    ID3D12Resource *color = NULL, *upload = NULL, *readback = NULL, *index_upload = NULL;
    ID3D12Resource *depth = NULL, *depth_upload = NULL, *depth_readback = NULL;
    ID3D12Resource *scalar_upload = NULL;
    uint64_t vs_id, ps_id;
    TRY(compile_spirv(c, vertex, vertex_count, SpvExecutionModelVertex, buffer_count, image_count, d->dynamic_scalars, 0, &vs, &vs_id));
    TRY(compile_spirv(c, fragment, fragment_count, SpvExecutionModelFragment, buffer_count, image_count, d->dynamic_scalars, 0, &ps, &ps_id));
    const D3D12_INDEX_BUFFER_STRIP_CUT_VALUE strip_cut = !d->primitive_restart ? D3D12_INDEX_BUFFER_STRIP_CUT_VALUE_DISABLED :
        d->index_element_bytes == 2 ? D3D12_INDEX_BUFFER_STRIP_CUT_VALUE_0xFFFF : D3D12_INDEX_BUFFER_STRIP_CUT_VALUE_0xFFFFFFFF;
    uint32_t bias_bits, bias_clamp_bits, bias_slope_bits;
    memcpy(&bias_bits, &d->depth_bias, sizeof(bias_bits));
    memcpy(&bias_clamp_bits, &d->depth_bias_clamp, sizeof(bias_clamp_bits));
    memcpy(&bias_slope_bits, &d->depth_bias_slope, sizeof(bias_slope_bits));
    PipelineKey key = {{2, vs_id, ps_id, buffer_count, image_count, d->cull_mode, d->front_ccw != 0,
        d->write_mask, blend->enabled, blend->source_color, blend->destination_color, blend->color_operation,
        blend->source_alpha, blend->destination_alpha, blend->alpha_operation, strip_cut,
        d->depth_format, d->depth_write, d->depth_compare, d->depth_clip_enabled,
        d->rectangle_completion, d->rectangle_mask, has_stencil, d->stencil.enabled,
        d->stencil.read_mask, d->stencil.write_mask,
        d->stencil.front[0], d->stencil.front[1], d->stencil.front[2], d->stencil.front[3],
        d->stencil.back[0], d->stencil.back[1], d->stencil.back[2], d->stencil.back[3], d->check_dispatcher, d->color_attachment | (d->extra_color_count << 8) | ((uint64_t)d->color_format << 16),
        bias_bits, bias_clamp_bits, bias_slope_bits}};
    for (UINT i = 0; i < d->extra_color_count; ++i) {
        const Ps5D3D12ColorAttachment *a = &d->extra_colors[i];
        const uint64_t words[9] = { a->format, a->write_mask, a->blend.enabled, a->blend.source_color,
            a->blend.destination_color, a->blend.color_operation, a->blend.source_alpha, a->blend.destination_alpha, a->blend.alpha_operation };
        memcpy(&key.words[39 + i * 9], words, sizeof(words));
    }
    if (!cached_pipeline(c, &key, &root, &pipeline)) {
        const ULONGLONG started = GetTickCount64();
        TRY(guest_graphics_root(c, buffer_count, image_count, d->dynamic_scalars, d->check_dispatcher, &root));
        D3D12_GRAPHICS_PIPELINE_STATE_DESC pipeline_desc = graphics_desc(root, vs, ps, 0);
        pipeline_desc.NumRenderTargets = d->color_attachment + d->extra_color_count;
        pipeline_desc.RTVFormats[0] = d->color_attachment ? d->color_format : DXGI_FORMAT_UNKNOWN;
        pipeline_desc.BlendState.IndependentBlendEnable = d->extra_color_count != 0;
        for (UINT i = 0; i < d->extra_color_count; ++i) {
            const Ps5D3D12ColorAttachment *a = &d->extra_colors[i];
            D3D12_RENDER_TARGET_BLEND_DESC *b = &pipeline_desc.BlendState.RenderTarget[i + 1];
            pipeline_desc.RTVFormats[i + 1] = a->format;
            *b = pipeline_desc.BlendState.RenderTarget[0];
            b->RenderTargetWriteMask = (UINT8)a->write_mask; b->BlendEnable = a->blend.enabled;
            b->SrcBlend = a->blend.source_color; b->DestBlend = a->blend.destination_color; b->BlendOp = a->blend.color_operation;
            b->SrcBlendAlpha = a->blend.source_alpha; b->DestBlendAlpha = a->blend.destination_alpha; b->BlendOpAlpha = a->blend.alpha_operation;
        }
        if (d->rectangle_completion) {
            TRY(rectangle_shader(c, d->rectangle_mask, &gs));
            pipeline_desc.GS.pShaderBytecode = ID3D10Blob_GetBufferPointer(gs);
            pipeline_desc.GS.BytecodeLength = ID3D10Blob_GetBufferSize(gs);
        }
        pipeline_desc.DSVFormat = dsv_format;
        pipeline_desc.DepthStencilState.DepthEnable = d->depth_format != 0;
        pipeline_desc.DepthStencilState.DepthWriteMask = d->depth_write ? D3D12_DEPTH_WRITE_MASK_ALL : D3D12_DEPTH_WRITE_MASK_ZERO;
        pipeline_desc.DepthStencilState.DepthFunc = d->depth_compare;
        pipeline_desc.DepthStencilState.StencilEnable = d->stencil.enabled;
        pipeline_desc.DepthStencilState.StencilReadMask = (UINT8)d->stencil.read_mask;
        pipeline_desc.DepthStencilState.StencilWriteMask = (UINT8)d->stencil.write_mask;
        pipeline_desc.DepthStencilState.FrontFace = (D3D12_DEPTH_STENCILOP_DESC){d->stencil.front[0], d->stencil.front[1], d->stencil.front[2], d->stencil.front[3]};
        pipeline_desc.DepthStencilState.BackFace = (D3D12_DEPTH_STENCILOP_DESC){d->stencil.back[0], d->stencil.back[1], d->stencil.back[2], d->stencil.back[3]};
        pipeline_desc.RasterizerState.CullMode = d->cull_mode;
        pipeline_desc.RasterizerState.DepthClipEnable = d->depth_clip_enabled != 0;
        pipeline_desc.RasterizerState.FrontCounterClockwise = d->front_ccw != 0;
        pipeline_desc.RasterizerState.DepthBiasClamp = d->depth_bias_clamp;
        pipeline_desc.RasterizerState.SlopeScaledDepthBias = d->depth_bias_slope;
        pipeline_desc.BlendState.RenderTarget[0].RenderTargetWriteMask = (UINT8)d->write_mask;
        pipeline_desc.BlendState.RenderTarget[0].BlendEnable = blend->enabled != 0;
        pipeline_desc.BlendState.RenderTarget[0].SrcBlend = blend->source_color;
        pipeline_desc.BlendState.RenderTarget[0].DestBlend = blend->destination_color;
        pipeline_desc.BlendState.RenderTarget[0].BlendOp = blend->color_operation;
        pipeline_desc.BlendState.RenderTarget[0].SrcBlendAlpha = blend->source_alpha;
        pipeline_desc.BlendState.RenderTarget[0].DestBlendAlpha = blend->destination_alpha;
        pipeline_desc.BlendState.RenderTarget[0].BlendOpAlpha = blend->alpha_operation;
        pipeline_desc.IBStripCutValue = strip_cut;
        TRY(graphics_pipeline_bias(c, &pipeline_desc, d->depth_bias, &pipeline));
        c->cache_stats.pipeline_ms += GetTickCount64() - started;
        remember_pipeline(c, &key, root, pipeline);
    }
    TRY(prepare_graphics_resources(c, batch, &resources, buffers, buffer_count, images, image_count));
    D3D12_RESOURCE_DESC desc = {0};
    desc.Dimension = d->color_depth > 1 ? D3D12_RESOURCE_DIMENSION_TEXTURE3D : D3D12_RESOURCE_DIMENSION_TEXTURE2D;
    desc.Width = d->width; desc.Height = d->height;
    desc.DepthOrArraySize = (UINT16)d->color_depth; desc.MipLevels = 1;
    desc.Format = d->color_format;
    desc.SampleDesc.Count = 1;
    desc.Flags = D3D12_RESOURCE_FLAG_ALLOW_RENDER_TARGET;
    D3D12_PLACED_SUBRESOURCE_FOOTPRINT footprint = {0};
    UINT64 bytes = 0;
    if (d->color_attachment) ID3D12Device_GetCopyableFootprints(c->device, &desc, 0, 1, 0, &footprint, NULL, NULL, &bytes);
    int color_reused;
    if (d->color_attachment && !batch->count) {
        TRY(acquire_attachment(c, &desc, &footprint, bytes, rgba, d->width * color_bpp, &color, &readback, &color_reused));
        if (!color_reused) TRY(graphics_buffer(c, bytes, D3D12_HEAP_TYPE_UPLOAD, &upload));
        if (!readback) TRY(graphics_buffer(c, bytes, D3D12_HEAP_TYPE_READBACK, &readback));
    } else if (d->color_attachment) {
        color = batch->color; readback = batch->readback;
        IUnknown_AddRef((IUnknown *)color); IUnknown_AddRef((IUnknown *)readback);
    }
    void *mapped;
    D3D12_RANGE empty = {0, 0}, entire = {0, (SIZE_T)bytes};
    if (!batch->count) {
        batch->extra_color_count = d->extra_color_count;
        for (UINT i = 0; i < d->extra_color_count; ++i) {
            desc.Format = d->extra_colors[i].format;
            const UINT bpp = color_bytes_per_pixel(desc.Format);
            batch->extra_colors[i].bpp = bpp;
            ID3D12Device_GetCopyableFootprints(c->device, &desc, 0, 1, 0, &batch->extra_colors[i].footprint, NULL, NULL, &batch->extra_colors[i].bytes);
            int reused;
            TRY(acquire_attachment(c, &desc, &batch->extra_colors[i].footprint, batch->extra_colors[i].bytes, d->extra_colors[i].pixels,
                d->width * bpp, &batch->extra_colors[i].color, &batch->extra_colors[i].readback, &reused));
            if (!batch->extra_colors[i].readback) TRY(graphics_buffer(c, batch->extra_colors[i].bytes, D3D12_HEAP_TYPE_READBACK, &batch->extra_colors[i].readback));
            if (!reused) {
                TRY(graphics_buffer(c, batch->extra_colors[i].bytes, D3D12_HEAP_TYPE_UPLOAD, &batch->extra_colors[i].upload));
                TRY(ID3D12Resource_Map(batch->extra_colors[i].upload, 0, &empty, &mapped));
                for (size_t y = 0; y < (size_t)d->height * d->color_depth; ++y) memcpy((uint8_t *)mapped + batch->extra_colors[i].footprint.Offset + (size_t)y * batch->extra_colors[i].footprint.Footprint.RowPitch,
                    d->extra_colors[i].pixels + (size_t)y * d->width * bpp, (size_t)d->width * bpp);
                D3D12_RANGE written = {0, (SIZE_T)batch->extra_colors[i].bytes};
                ID3D12Resource_Unmap(batch->extra_colors[i].upload, 0, &written);
            }
            batch->extra_colors[i].pixels = d->extra_colors[i].pixels;
        }
    }
    if (d->dynamic_scalars) {
        TRY(graphics_buffer(c, sizeof(d->scalar_values), D3D12_HEAP_TYPE_UPLOAD, &scalar_upload));
        TRY(ID3D12Resource_Map(scalar_upload, 0, &empty, &mapped));
        memcpy(mapped, d->scalar_values, sizeof(d->scalar_values));
        D3D12_RANGE written = {0, sizeof(d->scalar_values)};
        ID3D12Resource_Unmap(scalar_upload, 0, &written);
    }
    if (upload) {
        TRY(ID3D12Resource_Map(upload, 0, &empty, &mapped));
        for (size_t y = 0; y < (size_t)d->height * d->color_depth; ++y) memcpy((uint8_t *)mapped + footprint.Offset + y * footprint.Footprint.RowPitch, rgba + y * d->width * color_bpp, (size_t)d->width * color_bpp);
        ID3D12Resource_Unmap(upload, 0, &entire);
    }
    D3D12_PLACED_SUBRESOURCE_FOOTPRINT depth_footprint = {0};
    D3D12_CPU_DESCRIPTOR_HANDLE depth_view = {0};
    UINT64 depth_copy_bytes = 0;
    if (d->depth_format) {
        D3D12_RESOURCE_DESC depth_desc = desc;
        depth_desc.Format = dsv_format;
        depth_desc.Flags = D3D12_RESOURCE_FLAG_ALLOW_DEPTH_STENCIL;
        ID3D12Device_GetCopyableFootprints(c->device, &depth_desc, 0, 1, 0, &depth_footprint, NULL, NULL, &depth_copy_bytes);
        int depth_reused;
        if (!batch->count) {
            depth_reused = 0;
            if (has_stencil) {
                /* A depth-only retention proof cannot prove the stencil plane. */
                TRY(acquire_resource(c, &depth_desc, D3D12_HEAP_TYPE_DEFAULT, D3D12_RESOURCE_STATE_COPY_DEST, 0, &depth));
            } else TRY(acquire_attachment(c, &depth_desc, &depth_footprint, depth_copy_bytes, depth_pixels, d->width * depth_bpp,
                &depth, &depth_readback, &depth_reused));
            if (!depth_reused) TRY(graphics_buffer(c, depth_copy_bytes, D3D12_HEAP_TYPE_UPLOAD, &depth_upload));
            if (batch->needs_depth_readback && !depth_readback) TRY(graphics_buffer(c, depth_copy_bytes, D3D12_HEAP_TYPE_READBACK, &depth_readback));
            if (depth_upload) {
                TRY(ID3D12Resource_Map(depth_upload, 0, &empty, &mapped));
                for (UINT y = 0; y < d->height; ++y) {
                    uint8_t *row = (uint8_t *)mapped + depth_footprint.Offset + (size_t)y * depth_footprint.Footprint.RowPitch;
                    if (has_stencil && depth_bpp == 2) {
                        for (UINT x = 0; x < d->width; ++x) {
                            uint16_t value; memcpy(&value, depth_pixels + ((size_t)y * d->width + x) * 2, 2);
                            float normalized = value / 65535.0f; memcpy(row + x * 4, &normalized, 4);
                        }
                    } else memcpy(row, depth_pixels + (size_t)y * d->width * depth_bpp, (size_t)d->width * depth_bpp);
                }
                D3D12_RANGE depth_written = {0, (SIZE_T)depth_copy_bytes};
                ID3D12Resource_Unmap(depth_upload, 0, &depth_written);
            }
            if (has_stencil) {
                ID3D12Device_GetCopyableFootprints(c->device, &depth_desc, 1, 1, 0, &batch->stencil_footprint, NULL, NULL, &batch->stencil_copy_bytes);
                TRY(graphics_buffer(c, batch->stencil_copy_bytes, D3D12_HEAP_TYPE_UPLOAD, &batch->stencil_upload));
                if (batch->needs_stencil_readback) TRY(graphics_buffer(c, batch->stencil_copy_bytes, D3D12_HEAP_TYPE_READBACK, &batch->stencil_readback));
                TRY(ID3D12Resource_Map(batch->stencil_upload, 0, &empty, &mapped));
                for (UINT y = 0; y < d->height; ++y) memcpy((uint8_t *)mapped + batch->stencil_footprint.Offset + (size_t)y * batch->stencil_footprint.Footprint.RowPitch,
                    d->stencil_pixels + (size_t)y * d->width, d->width);
                D3D12_RANGE written = {0, (SIZE_T)batch->stencil_copy_bytes};
                ID3D12Resource_Unmap(batch->stencil_upload, 0, &written);
                batch->stencil_pixels = d->stencil_pixels;
                batch->has_stencil = 1;
            }
        } else {
            depth = batch->depth; depth_readback = batch->depth_readback;
            IUnknown_AddRef((IUnknown *)depth); if (depth_readback) IUnknown_AddRef((IUnknown *)depth_readback);
        }
        depth_view = ID3D12DescriptorHeap_GetCPUDescriptorHandleForHeapStart(c->dsv_heap);
        D3D12_DEPTH_STENCIL_VIEW_DESC dsv = {0};
        dsv.Format = dsv_format; dsv.ViewDimension = D3D12_DSV_DIMENSION_TEXTURE2D;
        dsv.Flags = (depth_write ? 0 : D3D12_DSV_FLAG_READ_ONLY_DEPTH) |
            (has_stencil && !stencil_write ? D3D12_DSV_FLAG_READ_ONLY_STENCIL : 0);
        ID3D12Device_CreateDepthStencilView(c->device, depth, &dsv, depth_view);
    }
    if (d->index_count) {
        TRY(graphics_buffer(c, index_bytes, D3D12_HEAP_TYPE_UPLOAD, &index_upload));
        D3D12_RANGE written = {0, index_bytes};
        TRY(ID3D12Resource_Map(index_upload, 0, &empty, &mapped));
        memcpy(mapped, indices, index_bytes);
        ID3D12Resource_Unmap(index_upload, 0, &written);
    }
    D3D12_CPU_DESCRIPTOR_HANDLE view = rtv(c, OFFSCREEN_RTV);
    if (color) {
        D3D12_RENDER_TARGET_VIEW_DESC color_view = {0};
        color_view.Format = d->color_format;
        color_view.ViewDimension = d->color_depth > 1 ? D3D12_RTV_DIMENSION_TEXTURE3D : D3D12_RTV_DIMENSION_TEXTURE2D;
        if (d->color_depth > 1) color_view.Texture3D.WSize = d->color_depth;
        ID3D12Device_CreateRenderTargetView(c->device, color, &color_view, view);
    }
    for (UINT i = 0; i < batch->extra_color_count; ++i) {
        D3D12_RENDER_TARGET_VIEW_DESC extra_view = {0};
        extra_view.Format = d->extra_colors[i].format;
        extra_view.ViewDimension = d->color_depth > 1 ? D3D12_RTV_DIMENSION_TEXTURE3D : D3D12_RTV_DIMENSION_TEXTURE2D;
        if (d->color_depth > 1) extra_view.Texture3D.WSize = d->color_depth;
        ID3D12Device_CreateRenderTargetView(c->device, batch->extra_colors[i].color, &extra_view, rtv(c, OFFSCREEN_RTV + 1 + i));
    }
    if (!batch->count) {
        if (batch->needs_status) {
            D3D12_RESOURCE_DESC status_desc = graphics_buffer_desc(4);
            status_desc.Flags = D3D12_RESOURCE_FLAG_ALLOW_UNORDERED_ACCESS;
            TRY(acquire_resource(c, &status_desc, D3D12_HEAP_TYPE_DEFAULT, D3D12_RESOURCE_STATE_COMMON, 0, &batch->status));
            TRY(graphics_buffer(c, 4, D3D12_HEAP_TYPE_UPLOAD, &batch->status_upload));
            TRY(graphics_buffer(c, 4, D3D12_HEAP_TYPE_READBACK, &batch->status_readback));
            TRY(ID3D12Resource_Map(batch->status_upload, 0, &empty, &mapped));
            memset(mapped, 0, 4);
            D3D12_RANGE written = {0, 4};
            ID3D12Resource_Unmap(batch->status_upload, 0, &written);
        }
        TRY(begin(c)); batch->recording = 1;
        if (batch->status) {
            ID3D12GraphicsCommandList_CopyBufferRegion(c->commands, batch->status, 0, batch->status_upload, 0, 4);
            transition(c, batch->status, D3D12_RESOURCE_STATE_COPY_DEST, D3D12_RESOURCE_STATE_UNORDERED_ACCESS);
        }
    }
    D3D12_TEXTURE_COPY_LOCATION source = {0}, destination = {0};
    source.pResource = upload; source.Type = D3D12_TEXTURE_COPY_TYPE_PLACED_FOOTPRINT; source.PlacedFootprint = footprint;
    destination.pResource = color; destination.Type = D3D12_TEXTURE_COPY_TYPE_SUBRESOURCE_INDEX;
    if (upload) ID3D12GraphicsCommandList_CopyTextureRegion(c->commands, &destination, 0, 0, 0, &source, NULL);
    if (color && !batch->count) transition(c, color, D3D12_RESOURCE_STATE_COPY_DEST, D3D12_RESOURCE_STATE_RENDER_TARGET);
    if (!batch->count) for (UINT i = 0; i < batch->extra_color_count; ++i) {
        D3D12_TEXTURE_COPY_LOCATION src = {0}, dst = {0};
        src.Type = D3D12_TEXTURE_COPY_TYPE_PLACED_FOOTPRINT; src.pResource = batch->extra_colors[i].upload;
        src.PlacedFootprint = batch->extra_colors[i].footprint;
        dst.Type = D3D12_TEXTURE_COPY_TYPE_SUBRESOURCE_INDEX; dst.pResource = batch->extra_colors[i].color;
        if (src.pResource) ID3D12GraphicsCommandList_CopyTextureRegion(c->commands, &dst, 0, 0, 0, &src, NULL);
        transition(c, dst.pResource, D3D12_RESOURCE_STATE_COPY_DEST, D3D12_RESOURCE_STATE_RENDER_TARGET);
    }
    if (depth) {
        D3D12_TEXTURE_COPY_LOCATION depth_source = {0}, depth_destination = {0};
        depth_source.pResource = depth_upload; depth_source.Type = D3D12_TEXTURE_COPY_TYPE_PLACED_FOOTPRINT; depth_source.PlacedFootprint = depth_footprint;
        depth_destination.pResource = depth; depth_destination.Type = D3D12_TEXTURE_COPY_TYPE_SUBRESOURCE_INDEX;
        /* Depth copies must cover the complete subresource, with no box. */
        if (depth_upload) ID3D12GraphicsCommandList_CopyTextureRegion(c->commands, &depth_destination, 0, 0, 0, &depth_source, NULL);
        if (has_stencil && !batch->count) {
            depth_source.pResource = batch->stencil_upload; depth_source.PlacedFootprint = batch->stencil_footprint;
            depth_destination.SubresourceIndex = 1;
            ID3D12GraphicsCommandList_CopyTextureRegion(c->commands, &depth_destination, 0, 0, 0, &depth_source, NULL);
        }
        transition(c, depth, batch->count ? batch->depth_state : D3D12_RESOURCE_STATE_COPY_DEST, attachment_write ? D3D12_RESOURCE_STATE_DEPTH_WRITE : D3D12_RESOURCE_STATE_DEPTH_READ);
        if (d->clear_flags) ID3D12GraphicsCommandList_ClearDepthStencilView(c->commands, depth_view,
            (D3D12_CLEAR_FLAGS)d->clear_flags, d->clear_depth, (UINT8)d->clear_stencil, 0, NULL);
    }
    ID3D12GraphicsCommandList_SetPipelineState(c->commands, pipeline);
    ID3D12GraphicsCommandList_SetGraphicsRootSignature(c->commands, root);
    const uint32_t base_values[2] = {d->index_count ? (uint32_t)d->base_vertex : d->first_vertex, d->first_instance};
    ID3D12GraphicsCommandList_SetGraphicsRoot32BitConstants(c->commands, 0, 2, base_values, 0);
    bind_graphics_resources(c, &resources, buffers, buffer_count, image_count);
    if (scalar_upload) ID3D12GraphicsCommandList_SetGraphicsRootShaderResourceView(c->commands,
        1 + (buffer_count != 0) + 2 * (image_count != 0), ID3D12Resource_GetGPUVirtualAddress(scalar_upload));
    if (d->check_dispatcher) ID3D12GraphicsCommandList_SetGraphicsRootUnorderedAccessView(c->commands,
        1 + (buffer_count != 0) + 2 * (image_count != 0) + (d->dynamic_scalars != 0), ID3D12Resource_GetGPUVirtualAddress(batch->status));
    ID3D12GraphicsCommandList_OMSetBlendFactor(c->commands, blend->constants);
    ID3D12GraphicsCommandList_OMSetStencilRef(c->commands, d->stencil.reference);
    ID3D12GraphicsCommandList_OMSetRenderTargets(c->commands, d->color_attachment + d->extra_color_count, color ? &view : NULL, TRUE, depth ? &depth_view : NULL);
    D3D12_VIEWPORT viewport = {d->viewport[0], d->viewport[1], d->viewport[2], d->viewport[3], d->viewport[4], d->viewport[5]};
    D3D12_RECT scissor = {d->scissor[0], d->scissor[1], d->scissor[2], d->scissor[3]};
    ID3D12GraphicsCommandList_RSSetViewports(c->commands, 1, &viewport);
    ID3D12GraphicsCommandList_RSSetScissorRects(c->commands, 1, &scissor);
    ID3D12GraphicsCommandList_IASetPrimitiveTopology(c->commands, d->topology);
    if (d->index_count) {
        D3D12_INDEX_BUFFER_VIEW index_view = {ID3D12Resource_GetGPUVirtualAddress(index_upload), (UINT)index_bytes,
            d->index_element_bytes == 2 ? DXGI_FORMAT_R16_UINT : DXGI_FORMAT_R32_UINT};
        ID3D12GraphicsCommandList_IASetIndexBuffer(c->commands, &index_view);
        ID3D12GraphicsCommandList_DrawIndexedInstanced(c->commands, d->index_count, d->instance_count, 0, d->base_vertex, d->first_instance);
    } else ID3D12GraphicsCommandList_DrawInstanced(c->commands, d->vertex_count, d->instance_count, d->first_vertex, d->first_instance);
    for (UINT i = 0; i < image_count; ++i) {
        int alias = 0;
        for (UINT j = 0; j < i; ++j) if (resources.images[j] == resources.images[i]) { alias = 1; break; }
        if (!alias) transition(c, resources.images[i],
            D3D12_RESOURCE_STATE_PIXEL_SHADER_RESOURCE | D3D12_RESOURCE_STATE_NON_PIXEL_SHADER_RESOURCE, D3D12_RESOURCE_STATE_COPY_DEST);
    }
    DrawLease *lease = &batch->leases[batch->count++];
    lease->resources = resources; memset(&resources, 0, sizeof(resources));
    lease->buffer_count = buffer_count; lease->image_count = image_count;
    lease->buffer_inputs = buffers; lease->image_inputs = images;
    lease->scalar = scalar_upload; scalar_upload = NULL;
    lease->indices = index_upload; index_upload = NULL;
    lease->root = root; root = NULL; lease->pipeline = pipeline; pipeline = NULL;
    if (batch->count == 1) {
        batch->color = color; color = NULL; batch->upload = upload; upload = NULL;
        batch->readback = readback; readback = NULL;
        batch->depth = depth; depth = NULL; batch->depth_upload = depth_upload; depth_upload = NULL;
        batch->depth_readback = depth_readback; depth_readback = NULL;
        batch->footprint = footprint; batch->bytes = bytes;
        batch->depth_footprint = depth_footprint; batch->depth_bytes = depth_copy_bytes;
        batch->width = d->width; batch->height = d->height; batch->color_depth = d->color_depth; batch->depth_bpp = depth_bpp;
        batch->color_bpp = color_bpp;
    } else {
        /* These are borrowed target references, not completed pool leases. */
        release(color); color = NULL; release(readback); readback = NULL;
        release(depth); depth = NULL; release(depth_readback); depth_readback = NULL;
    }
    batch->depth_state = attachment_write ? D3D12_RESOURCE_STATE_DEPTH_WRITE : D3D12_RESOURCE_STATE_DEPTH_READ;
    batch->depth_write |= depth_write;
    batch->stencil_write |= stencil_write;
    hr = S_OK;
done:
    if (FAILED(hr) && batch->recording) {
        ID3D12GraphicsCommandList_Close(c->commands); batch->recording = 0;
    }
    if (color && color == batch->color) { release(color); color = NULL; }
    if (depth && depth == batch->depth) { release(depth); depth = NULL; }
    if (readback && readback == batch->readback) { release(readback); readback = NULL; }
    if (depth_readback && depth_readback == batch->depth_readback) { release(depth_readback); depth_readback = NULL; }
    for (UINT i = 0; i < buffer_count; ++i) { return_resource(c, resources.buffer_uploads[i], SUCCEEDED(hr)); return_resource(c, resources.buffers[i], SUCCEEDED(hr)); }
    for (UINT i = 0; i < image_count; ++i) { return_resource(c, resources.image_uploads[i], SUCCEEDED(hr)); return_resource(c, resources.images[i], SUCCEEDED(hr)); }
    retire(c, resources.samplers); retire(c, resources.views);
    return_resource(c, depth_readback, SUCCEEDED(hr)); return_resource(c, depth_upload, SUCCEEDED(hr)); return_resource(c, depth, SUCCEEDED(hr));
    return_resource(c, scalar_upload, SUCCEEDED(hr)); return_resource(c, index_upload, SUCCEEDED(hr));
    return_resource(c, readback, SUCCEEDED(hr)); return_resource(c, upload, SUCCEEDED(hr)); return_resource(c, color, SUCCEEDED(hr));
    retire(c, pipeline); retire(c, root); release(gs); release(ps); release(vs);
    return hr;
}

int32_t ps5_d3d12_draw_batch(Ps5D3D12 *c, const Ps5D3D12DrawJob *jobs, uint32_t count,
    uint8_t *rgba, uint8_t *depth, size_t depth_bytes) {
    if (!c || !jobs || !count || count > DRAW_BATCH_CAPACITY || !jobs[0].draw) return E_INVALIDARG;
    if (c->pending || c->poisoned) return failure(c, E_FAIL, "previous GPU submission has not completed");
    const Ps5D3D12Draw *first = jobs[0].draw;
    for (UINT i = 0; i < count; ++i) {
        const Ps5D3D12Draw *d = jobs[i].draw;
        if (!d || d->width != first->width || d->height != first->height || d->depth_format != first->depth_format || d->color_attachment != first->color_attachment ||
            d->stencil_pixels != first->stencil_pixels || d->stencil_bytes != first->stencil_bytes ||
            d->extra_color_count > 7 || d->extra_color_count != first->extra_color_count || d->color_format != first->color_format || d->color_depth != first->color_depth) return E_INVALIDARG;
        for (UINT j = 0; j < d->extra_color_count; ++j) if (d->extra_colors[j].pixels != first->extra_colors[j].pixels ||
            d->extra_colors[j].size != first->extra_colors[j].size || d->extra_colors[j].format != first->extra_colors[j].format) return E_INVALIDARG;
    }
    DrawBatch batch = {0};
    for (UINT i = 0; i < count; ++i) {
        batch.needs_depth_readback |= jobs[i].draw->depth_write || (jobs[i].draw->clear_flags & 1);
        batch.needs_stencil_readback |= (jobs[i].draw->stencil.enabled && jobs[i].draw->stencil.write_mask) || (jobs[i].draw->clear_flags & 2);
        batch.needs_status |= jobs[i].draw->check_dispatcher;
    }
    HRESULT hr = S_OK;
    for (UINT i = 0; i < count; ++i) {
        const Ps5D3D12DrawJob *j = &jobs[i];
        hr = record_draw(c, &batch, j->vertex, j->vertex_count, j->fragment, j->fragment_count,
            j->draw, j->indices, j->index_bytes, j->buffers, j->buffer_count, j->images, j->image_count, rgba, depth, depth_bytes);
        if (FAILED(hr)) break;
    }
    if (SUCCEEDED(hr)) hr = finish_batch(c, &batch, rgba, depth);
    cleanup_batch(c, &batch, SUCCEEDED(hr));
    return hr;
}

int32_t ps5_d3d12_draw_spirv(Ps5D3D12 *c, const uint32_t *vertex, size_t vertex_count,
    const uint32_t *fragment, size_t fragment_count, const Ps5D3D12Draw *d, const uint8_t *indices, size_t index_bytes,
    const Ps5D3D12Buffer *buffers, uint32_t buffer_count, const Ps5D3D12Image *images, uint32_t image_count, uint8_t *rgba,
    uint8_t *depth_pixels, size_t depth_bytes) {
    const Ps5D3D12DrawJob job = {vertex, vertex_count, fragment, fragment_count, d, indices, index_bytes, buffers, buffer_count, images, image_count};
    return ps5_d3d12_draw_batch(c, &job, 1, rgba, depth_pixels, depth_bytes);
}

int32_t ps5_d3d12_present_rgba(Ps5D3D12 *c, const uint8_t *rgba, uint32_t width, uint32_t height) {
    if (!c || !c->swapchain || !rgba || !width || !height || width > 16384 || height > 16384) return E_INVALIDARG;
    HRESULT hr;
    ID3D12Resource *upload = NULL;
    if (width != c->width || height != c->height) TRY(ps5_d3d12_attach_window(c, c->hwnd, width, height));
    UINT index = IDXGISwapChain3_GetCurrentBackBufferIndex(c->swapchain);
    ID3D12Resource *target = c->back_buffers[index];
    if (!target) return failure(c, E_FAIL, "swapchain backing");
    D3D12_RESOURCE_DESC desc = ID3D12Resource_GetDesc(target);
    D3D12_PLACED_SUBRESOURCE_FOOTPRINT footprint;
    UINT64 bytes;
    ID3D12Device_GetCopyableFootprints(c->device, &desc, 0, 1, 0, &footprint, NULL, NULL, &bytes);
    TRY(buffer(c, bytes, D3D12_HEAP_TYPE_UPLOAD, D3D12_RESOURCE_STATE_GENERIC_READ, 0, &upload));
    void *mapped;
    D3D12_RANGE empty = {0, 0}, entire = {0, (SIZE_T)bytes};
    TRY(ID3D12Resource_Map(upload, 0, &empty, &mapped));
    for (UINT y = 0; y < height; ++y) memcpy((uint8_t *)mapped + footprint.Offset + (size_t)y * footprint.Footprint.RowPitch, rgba + (size_t)y * width * 4, (size_t)width * 4);
    ID3D12Resource_Unmap(upload, 0, &entire);
    TRY(begin(c));
    transition(c, target, D3D12_RESOURCE_STATE_PRESENT, D3D12_RESOURCE_STATE_COPY_DEST);
    D3D12_TEXTURE_COPY_LOCATION source = {0}, destination = {0};
    source.pResource = upload; source.Type = D3D12_TEXTURE_COPY_TYPE_PLACED_FOOTPRINT; source.PlacedFootprint = footprint;
    destination.pResource = target; destination.Type = D3D12_TEXTURE_COPY_TYPE_SUBRESOURCE_INDEX;
    ID3D12GraphicsCommandList_CopyTextureRegion(c->commands, &destination, 0, 0, 0, &source, NULL);
    transition(c, target, D3D12_RESOURCE_STATE_COPY_DEST, D3D12_RESOURCE_STATE_PRESENT);
    TRY(submit(c));
    TRY(IDXGISwapChain3_Present(c->swapchain, 1, 0));
done:
    retire(c, upload);
    return hr;
}

uint64_t ps5_d3d12_validation_errors(Ps5D3D12 *c) {
    if (!c || !c->messages) return 0;
    UINT64 count = ID3D12InfoQueue_GetNumStoredMessages(c->messages), errors = 0;
    for (UINT64 i = 0; i < count; ++i) {
        SIZE_T bytes = 0;
        if (FAILED(ID3D12InfoQueue_GetMessage(c->messages, i, NULL, &bytes))) continue;
        D3D12_MESSAGE *message = malloc(bytes);
        if (!message) return UINT64_MAX;
        if (SUCCEEDED(ID3D12InfoQueue_GetMessage(c->messages, i, message, &bytes)) && message->Severity <= D3D12_MESSAGE_SEVERITY_ERROR) {
            ++errors;
            fprintf(stderr, "[d3d12 validation] %s\n", message->pDescription);
        }
        free(message);
    }
    return errors;
}
