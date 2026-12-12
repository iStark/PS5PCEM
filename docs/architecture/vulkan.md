# `vulkan` — host renderer foundation

[← Documentation index](../README.md) · [Project status](../project-status.md)

[`vulkan.Renderer`](../../src/vulkan/backend.zig) loads the platform Vulkan loader at
runtime, so building and testing the emulator does not require Vulkan SDK
headers or a link-time loader library. Initialization requires Vulkan 1.2 — the
minimum core version that accepts the translator's SPIR-V 1.5 modules — and
prefers a discrete device with one queue family supporting both graphics and
compute. Validation is requested for debug builds when
`VK_LAYER_KHRONOS_validation` is installed and otherwise disabled cleanly.

The renderer owns instance/device lifetime, the selected queue, a transient
command pool with reusable frame command buffers and one lifetime timeline semaphore,
host/device memory-type selection, one descriptor layout with 64 storage
buffers, separate 64-entry 2D and 3D combined sampled-image arrays, typed
storage images, a 512-set descriptor/scalar ring, a persistently mapped 128 MiB
read-only/index upload arena, its pool, persistent guest render targets, and
image/view/sampler/render-pass/framebuffer creation. It also owns bounded
LRU compute and graphics-pipeline caches plus a 1,024-entry sampled-image LRU.
Graphics SPIR-V translations have a lazy 256 MiB, 1,024-entry LRU. A captured
streaming 3D scene exceeded 100 MiB of reused modules; the former 64 MiB budget
caused roughly 200 repeated translations per frame. Its key
includes decoded instructions, pipeline options and all translation bindings;
dynamic scalar values are supplied through the per-draw SSBO. Keys serialize
fields rather than padding or pointers and are compared in full after hashing.
This avoids repeating translation just to discover an existing Vulkan pipeline.
Compute, fragment and unchanged vertex programs reuse the immutable analysis
key prefix, avoiding repeated serialization of decoded instructions. Inlined
vertex fetch programs and changed lowering options rebuild the complete key.
`game-run` enables [`vulkan.pipeline_compiler`](../../src/vulkan/pipeline_compiler.zig)
by default with two workers. `PS5_GPU_COMPILER_WORKERS=1..4` sets the bound;
`PS5_GPU_ASYNC_PIPELINES=0` restores synchronous compilation and disables warmup.
`PS5_GPU_COMPUTE_WARMUP=0` disables only optional catalog warmup, retaining
foreground compilation on the worker pool. This is useful when concurrent
driver compilations exhaust host memory; it does not skip guest pipelines.
Workers sleep when idle, prioritize current-frame jobs over queued background
work, and are joined before device destruction. A failed worker start preserves
the job using an existing worker or inline execution. Vulkan's ordinary driver
cache provides internal synchronization for concurrent pipeline creation.

[`pipeline_warmup`](../../src/vulkan/pipeline_warmup.zig) records successfully
compiled compute SPIR-V under `out/shader-cache/<PPSA title>/compute-v1/`, with a
subdirectory for the GPU vendor, device and driver pipeline-cache UUID. On the
next launch, independent jobs load, validate and compile these modules into the
driver cache. They never dispatch cached code and immediately destroy their
temporary pipelines and shader modules. Queued warmups retain only metadata;
each worker loads at most 16 MiB, pending catalog writes are capped at 32 MiB,
and the catalog admits at most 512 MiB / 2048 jobs. Shutdown cancels warmups
that have not started and drains accepted writes. Runtime compute shader modules
are also destroyed after pipeline creation; executable pipelines remain in the
ordinary LRU until eviction and GPU retirement.

First-use pipelines absent from the catalog still block until available. The
pool supplies actual parallel work through replay of known compute variants;
it does not skip draws or speculate across guest resource dependencies.
`vulkan-smoke --pipeline-warmup <catalog>` verifies concurrent driver calls and
zero retained warmup pipelines; `--pipeline-warmup-serial` provides a one-worker
comparison on the same catalog.

The Vulkan-driver cache is persisted as
`vulkan_pipeline_cache.bin` between runs, with a 4 GiB size limit. Invalid,
unreadable, or oversized data falls back to an empty driver cache, so it can only affect
startup compilation time, never correctness.

Raiden IV (PPSA08832) uses its own driver file under
`out/shader-cache/PPSA08832/` so periodic snapshots avoid serializing a
large shared cache during gameplay. Other games keep the shared file.
After a successful shared save, `vulkan_pipeline_titles.bin` records which
PPSA titles contributed to that snapshot. Its file identity, length and
modification time must still match. The launcher checks this index, the
private driver file or saved compute modules for the visible games on
activation. A green check indicates cache data on disk. A gray dash means
no per-game data was detected, including older shared caches without an index.

Compute dispatches check the device's per-axis and total workgroup limits.
An oversized axis is reshaped without changing the number or linear order of
invocations; SPIR-V reconstructs the guest X/Y/Z coordinates before seeding
VGPRs. Guest wave indexing, LDS and group-size values retain that same linear
order. The physical shape participates in the translation cache key.
`--compute-workgroup-shape` verifies coordinates and group sizes on the GPU.
Yotei's visibility shader used Z=256 on a device limited to Z=64. Shape
remapping removes that invalid dispatch, but `yotei_visibility_gpu` remains
false pending native validation. The full original shader matches independent
CPU reference masks on three depth fixtures; its conservative visibility
fallback is still the default.

`yotei_gds_culling_gpu` similarly enables the original screen-space GDS cull.
It filters tiles against depth bands and appends packed X/Y coordinates using
the real GDS counters. The legacy CPU fallback instead emits dense linear
indices. The original shader's output sets and three counters match an
independent depth reference on four fixtures under Vulkan validation: mixed
depth bands, empty bands, EXEC restoration after an empty band, and coordinate
offsets. Over-dispatch checks empty and partial workgroups; output tails and
unrelated GDS words remain untouched. This flag is false pending native validation.

`stageGuestStorageBuffer` keys coherent allocations by exact guest address and
size, with 64 slots and a 128 MiB per-range cap. Large writable ranges remain
GPU-authoritative across descriptor-slot rebinding; a real guest consumer reads
back only the requested prefix, while eviction materializes the complete dirty
range. Small buffers retain eager visibility. This removes the former
multi-megabyte upload/readback cycle from every dispatch while keeping cache and
descriptor-set growth bounded.

Changing a storage view's size at the same guest address publishes the previous
GPU writer before uploading the new view. The complete old range is published,
so a later eviction cannot restore an obsolete prefix over a newer narrow
write. Exact-size resident hits remain on the GPU. The `--buffer-view-coherence`
probe checks both cache modes, small deferred writes and large buffers, including
preservation of the larger view's tail.

Sampled views of raw storage buffers track content changes separately from
cache usage. Rebinding unchanged bytes preserves the sampled texture, while
GPU writes and uploads of changed CPU bytes advance its content epoch. Full
GPU publications retain a fingerprint of the resident bytes, avoiding redundant
uploads on subsequent reads. The `--sampled-storage-refresh` probe verifies
updates outside the sparse texture probe, including a native CPU write observed
by SSBO staging, alongside unchanged bindings, image writers and sampler changes.

Without page tracking, clean storage buffers of at least 64 bytes use a
full-range content fingerprint. Unchanged small constant buffers can therefore
keep their queued GPU readers and reuse the existing upload. Changed contents
still wait for those readers before replacement; GPU writes invalidate the
fingerprint. The `--buffer-content-cache` probe checks both 256-byte and
multi-megabyte ranges, including direct CPU edits and queued consumers.

`PS5_GPU_HOST_IMPORT=1` enables an experimental Windows path using
`VK_EXT_external_memory_host` when page tracking is disabled. Storage ranges
of at least 64 KiB can directly reference coherent guest RAM through an
independent shared-section view. The renderer checks the physical identity on
each binding, so remapping a guest address cannot redirect pending GPU writes
into its replacement pages. A bounded pool retains up to 128 imported
allocations and 512 MiB of views; buffers sharing a physical range reuse the
allocation, and GPU retirement controls its lifetime. Unsupported ranges and
allocation failures use ordinary staging. This is disabled by default:
reduced copying has not yet produced a net FPS gain in the Yotei menu test.

GDS counters use one persistent 64 KiB buffer shared by successive compute
dispatches. GPU barriers preserve their ordering; DMA, emulated CPU kernels,
and diagnostic reads synchronize the host shadow when needed. Partial CPU
writes preserve preceding GPU updates. The buffer prefers coherent cached
host memory and has a fixed binding in every descriptor-ring slot.

Guest-memory cache identity is generation-based when the embedding enables
`PS5_GPU_PAGE_TRACKER=1`. The first GPU observation then arms each writable
16 KiB guest page as
host-read-only. A native guest write fault or checked HLE write restores its
logical protection and advances the page generation, so a stable buffer or
texture reuses its resident Vulkan copy without a complete byte hash. Uploads
verify the generation again after copying; a range modified concurrently is
accepted only as a snapshot and is not cached as current.
When page tracking is unavailable, dynamic 1024×1024 single-channel Unity font
atlases retain full-payload hashing instead of the normal bounded texture
probe. This lets glyph uploads at unchanged guest addresses invalidate their
sampled-image cache entries without weakening the bounded path for large game
textures.

Uploaded textures share one Vulkan allocation across channel swizzles and
byte-identical linear/sRGB views (RGBA8 and BC1/2/3/7). Each view preserves its
format, sampler and complete mip range. Replacing or evicting the image retires
all of its views with the existing submission fence. Explicit guest writes
invalidate overlapping sampled copies even when the sparse content probe only
sees unchanged padding; canonical image tracking also advances their epoch.

The uploaded-texture cache also has a 2 GiB soft budget measured from Vulkan's
actual image allocation requirements. It retires the oldest unused images and,
by default, completes their queued consumers before allocating replacements.
The diagnostic `sampled_retirement_slack_bytes` export allows a bounded amount
of retired image memory to remain pending while replacements are allocated.
The allowance is capped at one eighth of the cache budget. Completed resources
are reclaimed without submitting more work; when the allowance is exceeded,
only the earliest retirement tick needed to reduce it is awaited. Device-memory
allocation failure drains pending sampled images and retries once. This is a
fallback, not the memory-pressure policy: the driver can page memory before
reporting allocation failure. The `[gpu sampled cache]` profile separates image
creation, allocation, eviction CPU work and retirement fence waits. The export
defaults to zero so native comparisons can retain the previous behavior.
Images already
selected for the current descriptor batch stay protected, even when publishing
an intermediate colour target advances the frame counter. The
`--sampled-cache-budget` smoke probe checks this lifetime and memory accounting
in both modes, including queued consumers whose images have been evicted.

The diagnostic `sampled_backing_reuse` export, disabled by default, can reuse
the ordinary LRU victim's image and memory when a new upload has identical
Vulkan creation parameters and would exceed the cache budget or entry limit.
It preserves the image's tracked usage so transfer barriers order prior queued
readers before the new upload. Old primary and alternate views retire with
their consumers; new views preserve the requested swizzle and sampler.
The previous alias remains registered until its replacement inherits the
content epoch, including CPU updates to the same guest texture under pressure.
No idle pool or extra memory allowance is introduced, and an incompatible
oldest image follows the existing allocation and retirement path. The
`reuses` counter distinguishes this path from fresh allocations. The budget
probe checks queued original and swizzled reads before and after reuse, rejects
different extents, preserves same-source update epochs, and runs with both
fence and timeline scheduling. Native
FPS and visual comparisons are still required before enabling this by default.

The decoded shader cache holds 1,024 programs. Yotei's opening cinematic
exceeds the former 512-entry limit and otherwise repeatedly rebuilds shader
analysis and resource checkpoints within each frame.

The exported `native_tessellation` switch enables the in-progress native
LS/HS path. It remains `false` by default; development launch controls may
enable it explicitly. [`gpu.tessellation`](../../src/gpu/tessellation.zig)
merges the local and hull programs into a compute prepass, preserves the
graphics register state, and supplies offchip data and generated factors to
the domain stage. Supported layouts are nonindexed four-control-point quads
and indexed three-control-point triangles, with at most 256 control points
per group. Indexed draws currently require a single instance, preserve the
base vertex and instance ID, and accept either 16-bit or 32-bit indices.
Triangle LDS size comes from the HS register; unsupported layouts fail
explicitly. Local programs end at their hardware continuation before trailing
allocation metadata. Guest 64-lane masks use the same wave base in both halves
of a 32-wide host subgroup pair.

Eight merged LS/HS analyses are retained across alternating pairs. Reuse checks
the complete local/hull code, layout, index format and lowering options;
guest code replacement cannot reuse an older analysis by address alone.
The ring-table pointer is recovered from the reaching scalar definitions of
the HS factor/offchip stores. Triangle programs load it from root+16, whereas
the captured quad program uses root+8. Ambiguous definitions, partial pointer
clobbers and inconsistent tables fail explicitly instead of binding another
root-table entry as the tessellation factors.

`vulkan-smoke --indexed-tessellation` checks the merged LS/HS path for both
layouts, including partial groups, high user SGPRs and 20 KiB triangle LDS.
`--tessellation-inputs` checks fractional triangle and quad factors, domain
inputs, offchip offsets and zero/out-of-bounds patch culling. Live-title
rendering remains a separate validation step.

Developer capture controls also default to zero: `capture_storage_program`
and `capture_storage_flip` select compute snapshots; `capture_vertex_program`
and `capture_vertex_flip` select a vertex snapshot. Storage address/byte-count
and image-address controls narrow the capture. They write state, shader data
and bounded resource readbacks under `out/`; the directory must exist.
`capture_fragment_program` optionally restricts a vertex capture to one pixel
shader. `capture_graphics_target` selects the primary color attachment for raw
before/after snapshots, preserving NaNs and infinities for shader diagnosis.
Draw captures also include fragment constants, buffers and sampled-image
descriptors. Slots inherited from vertex preparation use the already saved
vertex buffer files: the intervening attachment readback clears the upload
lookup without invalidating those pinned bindings. Capturing them again as
fragment buffers could reject the draw with `GuestBufferNotStaged` and produce
identical before/after images of a draw that never ran. A `.capture-error`
file marks a captured draw that returns an error; its after image must not be
treated as evidence of a completed draw. `--draw-capture-resources` exercises
the two capture phases around a submit and verifies the queued GPU inputs.
Buffer snapshots use each live descriptor's buffer and byte offset, including
ring offsets whose upload lookup was cleared during resource preparation.
The capture regression covers that earlier submit as well as the submit
between vertex and fragment snapshots. `capture_graphics_buffers=false`
skips graphics buffer dumps when only attachment images are needed; it does
not affect compute captures or shader execution.
The attachment snapshots leave guest memory and resource
generations unchanged and restore its color-attachment usage after copying.
Readbacks preserve guest resource generations but add synchronization, so
captures must be disabled when measuring FPS. The separate
`graphics_uniform_specialization` experiment remains disabled by default.

`vulkan-smoke --flat-pointers` checks signed offsets, carry across 4 GiB,
divergent lanes, overlapping snapshots (last match wins), unaligned reads,
relocation and per-word vector bounds/faults, including BVH-enabled options.

Captured fragment shadow tables use root+64, a signed byte index with an
optional cube face, and 116-byte records. The recognized material variants
include the later cinematic reads at PCs 0x3474 and 0x369c, which previously
rejected entire draws. `--fragment-shadow-pointers` renders known colors
through all three probe variants, relocates the table between draws and
checks both the last valid record and an unmapped negative index. This
validates table access; character geometry and hair still require native
scene validation.

The Raiden IV Vulkan profile can reuse prepared draws across changes to
the interleaved vertex table. [The replay plan](../../src/vulkan/vertex_stream.zig)
recognizes two shader pairs by code hash and verifies their four descriptor
loads and storage bindings. Each replay checks the current indices, table
entries, resource reads and tracking epoch. It copies the overlapping vertex
ranges from one read into four aligned views, or reuses a ring snapshot when
all bytes and offsets match. Unsupported layouts and exhausted ring space
return to full draw preparation. `PS5_GPU_REUSE_GRAPHICS_RESOURCES=0`
disables this path along with ordinary draw reuse.

Graphics draws record until a real guest ordering packet, compute/readback
dependency, or VideoOut flip closes the batch. Each draw binds
an immutable descriptor set and scalar slice; read-only guest buffers and index
data receive aligned snapshots in the mapped frame arena. Smaller views at
the same guest address reuse an already staged prefix,
with an exact descriptor range. These snapshots retain the existing batch,
submission and upload-ring invalidation boundaries. Vulkan objects used
by recorded commands carry the batch's retirement tick. A submit signals the
timeline semaphore once for every command-buffer prefix in that batch.
An upload-ring rollover must also preserve snapshots of the draw currently
being prepared: waiting for submitted work cannot protect an unrecorded draw.
Once that draw allocates or binds a ring slice, further uploads that do not fit
use temporary buffers. The next descriptor batch retires those buffers against
their submitted/queued timeline tick and can wrap the ring normally. Index,
lookup, fault-record and captured-buffer access all map the actual backing.
`--draw-upload-rollover` checks new and rebound inputs across queued batches in
both host mapping modes; `[gpu uploads]` reports wraps and spill allocations.
Compatibility mode immediately waits for the submitted tick;
`PS5_GPU_TIMELINE_SCHEDULER=1` instead reuses command buffers, descriptor sets,
storage-image leases, and deferred objects only after their owning tick has
completed, waiting for the oldest tick when a bounded ring fills.

`dcbBackend` adapts checked guest reads and writes plus synchronization,
draw/dispatch and flip callbacks to [`gpu.executor`](../../src/gpu/executor.zig)
without adding a Vulkan dependency to the command processor. A direct compute
packet resolves `COMPUTE_PGM`, reads
`COMPUTE_NUM_THREAD_X/Y/Z`, incrementally decodes guest code, and emits SPIR-V
1.5 from decoded instructions. `PS5_GPU_SHADER_IR=1` routes emission through
typed validation/legalization; `PS5_GPU_SSA=1` additionally enables SSA. The
backend then creates or reuses its compute pipeline, binds the active storage set and
dispatches the packet's XYZ group counts. Errors remain
visible in diagnostics, but missing compute state and selected resource or
translation gaps skip only that dispatch instead of stopping the complete
command queue. Before general translation, exact compact AGC UAV-clear kernels
execute directly against checked guest memory. They cover `R8_UINT`, `R32_UINT`,
`RGBA8_UNORM`, `RGBA8_UINT`, `RGBA16_FLOAT`, and dual `RGBA32_FLOAT` targets,
apply the inverse descriptor storage swizzle, and use the render-target/depth
tiling layout for each written texel. A separately matched bounds-checked upload
kernel copies `R8_UINT` buffers into `RGBA8_UINT` 3D images and `R16_UINT`
buffers into `R16_UINT` 3D images; linear volumes use aligned rows and
consecutive depth slices through the same texture-layout contract. General
single-sample 2D/3D `image_load`/`image_store` dispatches now stage each T# through
the same texture-layout contract, bind up to eight independently typed Vulkan
storage images, accept consecutive or NSA coordinate VGPRs, and retile writable
results into guest memory after completion.
An exact packed `RGBA8` V# clear shape operates directly on an already resident
color attachment, avoiding a full-frame storage-buffer transfer and stale
aliased image contents.
Mip, array, MSAA, compressed and partial-mask store forms remain explicit
unsupported work rather than taking a narrow fast path. Draw callbacks count
work by default. When both vertex and pixel
program registers are present,
`DRAW_INDEX_AUTO` decodes both guest programs, resolves AGC vertex resources,
lowers matching PARAM/VINTRP stage interfaces, creates or reuses a pipeline
keyed by SPIR-V and decoded graphics state, and records a Vulkan draw into the
active guest color target. Existing target bytes are detiled only when a target
first enters the cache; later draws reuse its Vulkan image. The image is tiled
back before a matching sampled-image upload or display read, at `SetFlip`, and
at CPU-visible PM4 synchronization points. This preserves guest-visible ordering
while avoiding a full-frame readback after every draw. A half-bound graphics
program fails explicitly.

[`vulkan.image_alias`](../../src/vulkan/image_alias.zig) is the common coherency
registry for colour targets, depth targets, storage images, and uploaded sampled
images. Every cached representation has a stable token, guest byte range,
storage signature, required generation, resident generation, and canonical
authority. Writes advance a monotonic generation across all overlapping ranges,
not only exact base-address matches. Compatible equal-range storage can resolve
directly; format reinterpretations and partial overlaps publish the dirty
authority and rebuild from guest memory. Canonical writer selection requires
`PS5_GPU_CANONICAL_ALIASES=1`; compatibility mode materializes all overlapping
dirty writers. Depth and stencil allocations receive
separate alias tokens even when Vulkan packs them into one attachment.

An S8-only guest attachment is also valid when `DB_Z_INFO.FORMAT` is zero.
It uses a packed D32+S8 host image with depth tests and depth transfers disabled;
only the stencil allocation participates in guest import and writeback. A
zero `CB_TARGET_MASK` on a stencil draw suppresses color writes despite the
legacy G-buffer mask recovery. Fullscreen copy shortcuts require a complete
color write mask, so Unity's mask push/pop and stencil-clear passes cannot
erase UI text or overwrite a completed scene with a stale compositor input.
The `--stencil-only-ui` and `--fullscreen-orientation` probes exercise these
paths, including guest S8 transfers and a masked indexed copy.

[`vulkan.image_state`](../../src/vulkan/image_state.zig) tracks layout, access mask,
pipeline stages, aspect, mip, and layer for every persistent host image. Barrier
planning is transactional: an undersized output buffer cannot partially commit
state. Repeated read-only use in one layout is free, while read/write and
write/write reuse preserves a Vulkan memory dependency even without a layout
change. Barrier elision and aspect merging require
`PS5_GPU_IMAGE_STATE_OPT=1`; compatibility mode retains conservative hazards.
Persistent colour/depth targets, sampled textures, and storage images all use
this path; swapchain and short-lived diagnostic images retain their local
presentation barriers.

Recovered vertex and fragment SGPR values are read from the mapped scalar buffer
at draw time instead of becoming SPIR-V constants. Storage-buffer shaders query
the descriptor's live word count with `OpArrayLength`, so changing streamed
addresses, values, or batch extents does not create a new shader module or
graphics-pipeline key. Indexed draws retain `INDEX_BASE`, buffer size and index
type; `DRAW_INDEX_OFFSET_2` uploads the exact 16- or 32-bit guest index range.
Graphics-pipeline lookup hashes each module once and searches a bucket of
candidates. A hit still requires byte-for-byte state and shader equality.
Insertion and slot replacement invalidate the buckets; hash collisions cannot
select a different pipeline. Yotei GDS/visibility resource dumps require
`trace_resource_failures`, so normal execution avoids their extra readbacks.
`enable_graphics_probe` retains the fixed-shader diagnostic only for draws with
no guest graphics programs. Compute dispatch captures scalar user data,
optionally resolves
the AGC header through the embedding callback, maps every declared
constant-buffer table entry, and associates each executable MUBUF resource SGPR
with the matching descriptor-array element. Before translation,
`scalar_provenance` executes the straight scalar prefix and checked SMEM reads;
resolved SGPRs specialize that prefix out of SPIR-V while unresolved values
still fail explicitly. The executable memory subset covers signed/unsigned
byte and short, MUBUF dword x1/x2/x3/x4 and SMEM dword up to x16, plus V# stride-based `idxen` and `offen`.
It also covers V# `add_tid` addressing and 32-bit MUBUF exchange, add/subtract,
signed/unsigned min/max and bitwise atomics. A `glc` atomic writes the old value
back to its source VGPR, and atomic target ranges participate in the same DCB
readback as stores. Swizzled descriptors use V# `index_stride` to permute each
dword address, while short loads/stores are split into byte operations so they
remain correct across both linear and swizzle-separated dword boundaries.
Dynamically unresolved SMEM and images remain explicit unsupported semantics.
Tiled sampled images can copy compute-detiler output directly into the Vulkan
image, without reading the packed texels back to the CPU and uploading them
again. Sixty-four detile descriptor sets retain their command-buffer ownership
until completion, allowing uploads to queue without overwriting an in-flight
binding. Verbose diagnostics retain the CPU readback path; the host diagnostic
`direct_detile_uploads` also permits comparison. `vulkan-smoke --queued-detile`
checks 70 distinct textures, updates, four mip levels, rebased views and agreement
with the CPU readback path.

Indirect descriptor tables recover the descriptor load and its byte-offset
producer through control-flow reaching definitions. Writes in sibling branches
cannot hide the actual table load. All requested words must have the same
producer; ambiguous joins and partial clobbers remain unsupported. Candidate
bounds still account for 32-bit multiplication wrap and buffer limits.
Uniform resource words saved with `v_writelane_b32` and restored with
`v_readlane_b32` retain their original scalar-load provenance across branches
and loops. Each constant lane must have one proven save, and all paths must
lead to the same original word. Dynamic lane writes, vector clobbers and
different incoming origins remain unsupported. Only immutable provenance is
cached; descriptor data is reread for each dispatch. The
`vulkan-smoke --spilled-image-descriptor` probe checks RGBA image copies on both
the save/borrow/restore path and the path that retains the original descriptor.
MIMG `R128=1` names a four-word T#, including one coalesced with a preceding
sampler in an eight-word scalar load. Image recovery reads only those four
words and retains the compact descriptor's implicit mip-chain layout. Runtime
texture keys zero their upper half on both CPU and GPU; neighboring SGPRs never
become pitch, metadata, or lookup-key words. `R128=0` still retains all eight
descriptor words. The spill probe covers both sizes, and `--indirect-images`
checks compact table selection, null/OOB entries, aliases and a 128-image lookup.
This follows AMD's [RDNA 2 ISA, sections 8.2.1 and 8.2.6](https://docs.amd.com/api/khub/documents/Et~wpu9g~Ffl7d9q0QZ~Og/content).
Descriptor recovery also evaluates `S_AND_B32` index masks and zero-record
scalar buffers: an empty V# returns zero even when its SOFFSET varies by
workgroup. Nonempty buffers still require a proven offset. The spill probe
also checks image selection through an empty index buffer and a masked offset;
the empty buffer's unmapped base is never read.
For nonempty DWORD index buffers of at most 64 KiB, resource recovery can bound
every possible scalar load from the complete current payload, including OOB
zeroes. It follows a proven lane spill back to that load and rereads the payload
for each dispatch. Material fields masked by `S_AND_B32` then bound the separate
pointer-form T# table, avoiding unrelated data past the reachable descriptors.
A shared sampler is recovered only when every possible material load is in
bounds and all four sampler words agree. The indirect-image probe checks this
chain with 816-byte records, a VCC offset, changing indices, OOB loads and a
conflicting sampler; conflicting values remain unsupported.
Uniform image-loop bounds also recognize `CMP_LT -> CSELECT_B64(value, 0)`
followed by intact 64-bit moves and a VCC/EXEC zero exit. Both initialization
and every recurrence must pass that guard. Pointer and buffer tables use the
recovered limit, including material records with a non-power-of-two stride.
For unresolved loop exits, the scalar resource walk revisits once after
forgetting loop-carried writes. Checkpoints inside the loop therefore cannot
bind its first texture for every iteration, and varying SMEM loads cannot
become first-iteration constants. Loads rebuilt from invariant inputs remain
available. `--uniform-image-loop` checks direct and mask-based exits, changing
limits, relocated tables, BC4 values and poisoned gaps between 440-byte records.
Translation validates large sampled-image tables with exact hash keys for the
T#/S#/instruction site and all eight candidate words. This avoids a quadratic
scan while preserving duplicate rejection, including conflicts between a
whole-site binding and any candidate at that site. Lists of at most 32 images
keep the allocation-free scan. This changes host validation only; emitted
shader code and resource selection stay the same.
For the supported fragment subset, inline 2D/3D image and sampler descriptors are
decoded from user SGPRs. Compute sampling also recovers descriptors from the
exact preceding scalar loads or the dispatch SRT after SGPR reuse. Both paths
detile into a sampled Vulkan image, transition it to shader-read layout, and bind
it through dimension-specific combined-image bindings. Cache identity includes
the guest payload hash; rewriting the same address replaces its stale image,
while descriptor SGPR addresses are excluded from scalar specialization to
avoid recompiling a pipeline for every streamed texture. Non-linear surfaces are
read once into a checked contiguous allocation and detiled in host memory,
avoiding one guest callback per texel for large streamed textures. Legacy
detiling walks macro-block rows and reuses their local offset table instead of
recomputing checked coordinates for every texel. Thick render-target volumes use
the shared 3D texture layout and upload all depth slices into a Vulkan 3D image.
MIMG lowering supports normalized two-coordinate 2D and three-coordinate 3D
sampling, explicit level-zero samples with packed offsets, the observed
four-result gather, and vertex/fragment 2D texel fetches. Compute
`image_sample_lz` retains explicit LOD 0 and NSA coordinates. Array/cube
dimensions, mip chains, compare-gather variants, and the remaining sampling
operands remain incomplete.

With `PS5_GPU_TIMELINE_SCHEDULER=1`, draw and dispatch batches continue
asynchronously until a PM4 synchronization, readback, cache-reuse, or
presentation dependency needs their timeline tick. Compatibility mode waits
after each ordered batch.
`ACQUIRE_MEM`, `RELEASE_MEM`, `WRITE_DATA`, and events consequently wait for
ordered submitted work without a device-idle drain or materializing unrelated
render targets and storage buffers. Exact-address consumers publish only the
resource range they actually need, while image reconstruction additionally
publishes dirty partial-range aliases. The executor remains responsible
for deciding whether `WAIT_REG_MEM` is satisfied and preserving its
continuation. `RELEASE_MEM` immediate 32/64-bit values and clock/counter
selections publish their exact-width result only after Vulkan work completes;
reserved data selections are rejected. Completed render targets are retained by
guest address. `SetFlip` resolves its registered VideoOut slot and sends the
matching address and dimensions to the presentation path; diagnostic captures
can still request a CPU-visible linear frame explicitly.

When small GPU writes are deferred, host shader-metadata reads first check
conservative address bounds before scanning the buffer cache. Overlapping
reads, including fields inside a buffer, still publish the exact dirty range
before resource discovery. Completion resets the bounds only after all small
writes have been published successfully.

The storage-buffer cache applies its byte budget in both retention modes.
Accounting includes retained allocation capacity and any transfer mirror,
so recycling a large allocation for a small range cannot hide its memory cost.
Trimming publishes pending GPU writes and retires old buffers after their
consumers finish. Bindings already prepared for the current draw or dispatch
remain protected; their required working set may exceed the soft budget.
`vulkan-smoke --buffer-cache-budget` covers these cases with queued GPU writes.

Compact `[gpu frame]` diagnostics report frame time, draw/dispatch/submit counts,
fence wait time, categorized upload/readback volume, GPU-resident storage,
draw/dispatch/materialization time, render-target hits, and current buffer and
texture cache sizes. Progress captures include selected later flips rather
than only the first presented image, which makes missing textures and frame-state
regressions visible during title bring-up.

When initialized with a native Win32 handle, the renderer enables
`VK_KHR_surface`, `VK_KHR_win32_surface` and `VK_KHR_swapchain`, selects a queue
that can present to that surface, and creates an RGBA8/BGRA8 FIFO swapchain. The
presentation path keeps one persistent upload buffer and acquire fence for the
swapchain lifetime. It aspect-fits the guest RGBA8 frame with nearest-neighbour
scaling. A resident render target is blitted directly to the acquired swapchain
image without a guest-memory round trip; CPU-visible frames retain the persistent
upload fallback. Both paths perform the required transfer/present layout
transitions and call `vkQueuePresentKHR`. Bursts collapse to the latest pending
frame; if no image is immediately available, that stale frame is dropped rather
than stalling guest execution on the display refresh rate.
The exact registered scanout retains its VideoOut pixel format. For BGRA8
scanout backed by an RGBA8 render-target view, a bit-preserving image copy into
a reusable BGRA8 surface precedes the scaling blit. CPU presentation and progress
captures apply the equivalent channel conversion to a scratch copy. Guest
memory, offscreen targets, decoded movie surfaces and HDR paths keep their own
format interpretation. `vulkan-smoke --scanout-channels` checks asymmetric
pixels, scratch reuse and preservation of the source image.
The window owns its Win32 message loop on a dedicated host thread so a flip from
any guest pthread can use the serialized GPU submission boundary safely.

`vulkan-smoke` is an explicit hardware test rather than part of `zig build test`,
so machines without a Vulkan runtime can still build and test every module. The
probe creates a valid compute shader module and pipeline, dispatches it, copies
known words from coherent host staging through a device-local storage buffer
into coherent readback memory, inserts the required host/transfer barriers,
waits on the submitted timeline tick and compares every byte. It then submits
synthetic RDNA2 programs through the real DCB executor. The first program's
`s_load_dwordx8` fetches two V# descriptors from a guest table,
`buffer_load/store_dwordx4`
copies four dwords between descriptor-array elements, subword operations verify
unsigned and signed extension plus byte/short RMW, and a non-zero
`idxen+offen` access uses the decoded V# stride. A second four-invocation
program uses `add_tid` to select one dword per lane, runs all ten supported
`buffer_atomic_* glc` operations, and stores the final returned old value
through another add-thread-id descriptor. A third program checks swizzled load
and store addresses, including an indexed dword at physical byte 36 and a
logical short whose two bytes land at physical bytes 3 and 32. All programs run
twice, checking guest-visible writeback plus allocation and pipeline miss/hit
paths. Finally, the fixed diagnostic draw first proves the render-target path.
Synthetic vertex and fragment RDNA2 programs are then written into guest memory:
the vertex shader converts the DCB-provided vertex index, calculates three
positions and exports `POS0`; fragment variants export an MRT0 color or sample a
4×4 guest texture. Three guest draws pass through the real decoder/translator,
decoded graphics state and exact pipeline cache, render into a 64×64 guest RGBA8
target, validate its tiled writeback, execute the PM4 synchronization packets and
verify that `SetFlip` delivers the completed frame to a presentation sink.

The final image probes run an RDNA2 `image_load`/NSA `image_store` copy over a
4×4 `RGBA8_UINT` surface, including the guest's 256-byte linear row pitch,
Vulkan storage-image transitions, and guest-visible readback. A second compute
kernel samples a 4×4 `RGBA8_UNORM` texture with `image_sample_lz`, explicit LOD 0
and an NSA Y coordinate, then verifies the returned float. They can be isolated
while diagnosing image support with `PS5_IMAGE_SMOKE_ONLY=1`.

```sh
zig build vulkan-smoke
```

Run only the storage and sampled compute image probes from PowerShell:

```powershell
$env:PS5_IMAGE_SMOKE_ONLY='1'; zig build vulkan-smoke
```

```text
Vulkan 1.4.357: NVIDIA GeForce RTX 3070 Ti
device API 1.4.329, queue family 0, validation off
headless smoke passed: 1 compute dispatch, 64 staging bytes copied and verified
translated RDNA2 passed: 8 dispatches, pipelines 5/3 miss/hit, buffers 8/6 miss/hit
graphics DCB probe passed: 1 diagnostic + 3 guest draws, pipelines 3/1 miss/hit
guest RDNA2 frame passed: 1152 colored pixels in 64x64 RGBA8 target
sampled image passed: 1 guest texture upload
storage image passed: 4x4 RGBA8_UINT load/store and guest writeback
PM4 synchronization + SetFlip passed: 1 presented frame
```

The isolated image command above passes both the NSA storage writeback and
compute sampled-image checks on the current Vulkan test host. The complete
probe also passes its translated compute, guest graphics, render-target
writeback, sampled/storage image, PM4 synchronization, and `SetFlip` coverage.

The explicit window probe exercises the same swapchain sink used by live
VideoOut and keeps a generated frame visible for two seconds:

```sh
zig build vulkan-window-smoke
```

```text
Win32 Vulkan presentation passed: NVIDIA GeForce RTX 3070 Ti, 320x180 guest frame -> 960x540 swapchain
```

---
