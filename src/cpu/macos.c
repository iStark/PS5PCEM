// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Artur Strazewicz

// Darwin x86-64 System V entry. A guest call has its own recovery point,
// including callbacks made from inside a firmware call. Darwin owns GS and
// does not provide the Linux user-mode FS-base switch.
#include <setjmp.h>
#include <signal.h>
#include <stdint.h>
#include <stddef.h>
#include <string.h>
#include <sys/ucontext.h>

// Matches GuestRegisters and FaultInfo in root.zig.
struct fault {
    uint32_t kind, access, code, padding;
    uint64_t instruction, address;
    uint64_t registers[18];
};
_Static_assert(sizeof(struct fault) == 176, "incorrect fault layout");

struct call {
    sigjmp_buf host;
    uint64_t fs, tls, size;
    struct fault *fault;
};
static _Thread_local struct call *current;
static int (*emulate_illegal)(uint64_t *, void *);
static const int signals[] = { SIGSEGV, SIGBUS, SIGILL, SIGFPE };
static struct sigaction previous[sizeof(signals) / sizeof(*signals)];

// Darwin leaves FS zero based. Common console TLS loads fault on the
// unaddressable low page or the negative displacement. Emulate only absolute
// 32/64-bit MOVs inside this thread's validated guest TLS mapping.
static int tls_move(struct call *call, mcontext_t mc) {
    _STRUCT_X86_THREAD_STATE64 *s = &mc->__ss;
    const uint8_t *ip = (const uint8_t *)s->__rip;
    // Linkers pad a relaxed TLS sequence with operand-size prefixes. REX.W
    // overrides those prefixes. Respect the 15-byte instruction limit and
    // never read the following page while handling a fault.
    const unsigned remaining = 4096 - (s->__rip & 4095);
    const unsigned limit = remaining < 15 ? remaining : 15;
    if (!call->size || limit < 8) return 0;
    unsigned pos = 0;
    while (pos + 9 <= limit && ip[pos] == 0x66) ++pos;
    if (ip[pos++] != 0x64) return 0;
    const int padded = pos > 1;
    const unsigned rex = (ip[pos] & 0xf0) == 0x40 ? ip[pos++] : 0;
    if (pos + 7 > limit || (padded && !(rex & 8))) return 0;
    const unsigned op = ip[pos++], modrm = ip[pos++];
    if ((op != 0x8b && op != 0x89) || (rex & 3) || (modrm & 0xc7) != 4 || ip[pos++] != 0x25) return 0;
    int32_t displacement;
    memcpy(&displacement, ip + pos, sizeof(displacement));
    const uint64_t address = call->fs + (int64_t)displacement;
    const unsigned width = rex & 8 ? 8 : 4;
    if (call->size < width || address - call->tls > call->size - width) return 0;
    uint64_t *regs[] = {
        &s->__rax, &s->__rcx, &s->__rdx, &s->__rbx, &s->__rsp, &s->__rbp, &s->__rsi, &s->__rdi,
        &s->__r8, &s->__r9, &s->__r10, &s->__r11, &s->__r12, &s->__r13, &s->__r14, &s->__r15
    };
    uint64_t *reg = regs[((modrm >> 3) & 7) | ((rex & 4) << 1)];
    if (op == 0x8b) {
        *reg = 0;
        memcpy(reg, (const void *)address, width);
    } else {
        memcpy((void *)address, reg, width);
    }
    s->__rip += pos + 4;
    return 1;
}

static uint32_t rol32(uint32_t value, unsigned n) {
    return (value << n) | (value >> (32 - n));
}

// Register forms of the Intel SHA-1 instructions, for x86 hosts without
// SHA-NI. The high dword is the first word in the Intel instruction layout.
// Snapshot both operands before writing back, including when src == dst.
static int sha1_instruction(mcontext_t mc) {
    const uint8_t *ip = (const uint8_t *)mc->__ss.__rip;
    const unsigned rex = (ip[0] & 0xf0) == 0x40 ? *ip++ : 0;
    if (ip[0] != 0x0f || (ip[3] & 0xc0) != 0xc0) return 0;
    const int rounds = ip[1] == 0x3a && ip[2] == 0xcc;
    if (!rounds && (ip[1] != 0x38 || ip[2] < 0xc8 || ip[2] > 0xca)) return 0;

    uint8_t *xmm = (uint8_t *)&mc->__fs + offsetof(_STRUCT_X86_FLOAT_STATE64, __fpu_xmm0);
    uint8_t *dst = xmm + 16 * (((ip[3] >> 3) & 7) | ((rex & 4) << 1));
    const uint8_t *src = xmm + 16 * ((ip[3] & 7) | ((rex & 1) << 3));
    uint32_t x[4], y[4], out[4];
    memcpy(x, dst, sizeof(x));
    memcpy(y, src, sizeof(y));
    if (rounds) { // SHA1RNDS4, with E already added to the first message word.
        static const uint32_t k[] = {0x5a827999, 0x6ed9eba1, 0x8f1bbcdc, 0xca62c1d6};
        const unsigned group = ip[4] & 3;
        uint32_t a = x[3], b = x[2], c = x[1], d = x[0], e = 0;
        for (int i = 3; i >= 0; --i) {
            const uint32_t f = group == 0 ? ((b & c) | (~b & d)) :
                group == 2 ? ((b & c) | (d & (b | c))) : (b ^ c ^ d);
            const uint32_t next = rol32(a, 5) + f + e + y[i] + k[group];
            e = d; d = c; c = rol32(b, 30); b = a; a = next;
        }
        out[3] = a; out[2] = b; out[1] = c; out[0] = d;
    } else if (ip[2] == 0xc8) { // SHA1NEXTE
        memcpy(out, y, sizeof(out));
        out[3] += rol32(x[3], 30);
    } else if (ip[2] == 0xc9) { // SHA1MSG1
        out[3] = x[3] ^ x[1]; out[2] = x[2] ^ x[0];
        out[1] = x[1] ^ y[3]; out[0] = x[0] ^ y[2];
    } else { // SHA1MSG2
        for (int i = 3; i > 0; --i) out[i] = rol32(x[i] ^ y[i - 1], 1);
        out[0] = rol32(x[0] ^ out[3], 1);
    }
    memcpy(dst, out, sizeof(out));
    mc->__ss.__rip = (uintptr_t)(ip + (rounds ? 5 : 4));
    return 1;
}

// An INSERTQ can fit in the last six bytes of a page. Give both decoders a
// bounded window there and commit only instructions wholly inside the page.
static int illegal_instruction(mcontext_t mc) {
    const uint64_t ip = mc->__ss.__rip;
    const unsigned remaining = 4096 - (ip & 4095);
    uint8_t window[15] = {0};
    if (remaining < sizeof(window)) {
        memcpy(window, (const void *)ip, remaining);
        mc->__ss.__rip = (uintptr_t)window;
    }
    const uint64_t start = mc->__ss.__rip;
    const int decoded = sha1_instruction(mc) || emulate_illegal(&mc->__ss.__rip, &mc->__fs.__fpu_xmm0);
    const uint64_t length = mc->__ss.__rip - start;
    const int ok = decoded && length <= remaining;
    mc->__ss.__rip = ok ? ip + length : ip;
    return ok;
}

static void handle(int sig, siginfo_t *info, void *context) {
    struct call *call = current;
    // Darwin may place the signal frame at 4-byte alignment on sigaltstack.
    // Access the saved state through a properly aligned local copy.
    mcontext_t saved;
    memcpy(&saved, (char *)context + offsetof(ucontext_t, uc_mcontext), sizeof(saved));
    struct __darwin_mcontext64 state;
    memcpy(&state, saved, sizeof(state));
    mcontext_t mc = &state;
    const uint64_t ip = mc->__ss.__rip;
    const int access = sig == SIGSEGV || sig == SIGBUS;
    const unsigned error = mc->__es.__err;
    // The main Mach-O image and system libraries live outside the ranges
    // reserved for modules. Never reinterpret faults inside host firmware.
    if (!call || (ip && (ip < 0x200000000ULL || ip >= 0xfc0000000ULL))) {
        for (size_t i = 0; i < sizeof(signals) / sizeof(*signals); ++i) {
            if (sig == signals[i]) sigaction(sig, &previous[i], NULL);
        }
        raise(sig);
        return;
    }
    if ((access && ip && !(error & 16) && tls_move(call, mc)) ||
        (sig == SIGILL && ip && illegal_instruction(mc))) {
        memcpy(saved, mc, sizeof(state));
        return;
    }
    struct fault *f = call->fault;
    f->kind = access ? 1 : 2;
    f->access = !access ? 0 : (error & 16) ? 3 : (error & 2) ? 2 : 1;
    // Match the exception codes used by both Win32 and the Linux bridge.
    f->code = access ? 0xc0000005 : sig == SIGILL ? 0xc000001d : 0xc0000094;
    f->instruction = ip;
    memcpy(&f->address, (char *)info + offsetof(siginfo_t, si_addr), sizeof(f->address));
    // The Darwin thread state orders RDI before RSI. GuestRegisters reverses them.
    memcpy(f->registers, &mc->__ss, sizeof(f->registers));
    f->registers[4] = mc->__ss.__rsi;
    f->registers[5] = mc->__ss.__rdi;
    siglongjmp(call->host, 1);
}

int ps5DarwinInstall(int (*emulate)(uint64_t *, void *)) {
    emulate_illegal = emulate;
    struct sigaction action = {0};
    action.sa_sigaction = handle;
    action.sa_flags = SA_SIGINFO | SA_ONSTACK;
    sigemptyset(&action.sa_mask);
    for (size_t i = 0; i < sizeof(signals) / sizeof(*signals); ++i) {
        if (sigaction(signals[i], &action, &previous[i]) == 0) continue;
        while (i) { --i; sigaction(signals[i], &previous[i], NULL); }
        return 0;
    }
    return 1;
}

void ps5DarwinRemove(void) {
    for (size_t i = 0; i < sizeof(signals) / sizeof(*signals); ++i)
        sigaction(signals[i], &previous[i], NULL);
}

// r15 is preserved by System V callees. Keep the host stack there, separate
// from the guest arguments and return address. A zero stack means a callback.
extern uint64_t ps5DarwinEnter(uint64_t entry, uint64_t stack, const uint64_t *args);
__asm__(
    ".text\n.p2align 4\n"
    "_ps5DarwinEnter:\n"
    "pushq %r15\n"
    "movq %rsp, %r15\n"
    "testq %rsi, %rsi\n"
    "jz 1f\n"
    "movq %rsi, %rsp\n"
    "1: movq %rdi, %r11\n"
    "movq 0(%rdx), %rdi\n"
    "movq 8(%rdx), %rsi\n"
    "movq 24(%rdx), %rcx\n"
    "movq 32(%rdx), %r8\n"
    "movq 40(%rdx), %r9\n"
    "movq 16(%rdx), %rdx\n"
    "xorl %eax, %eax\n"
    "callq *%r11\n"
    "movq %r15, %rsp\n"
    "popq %r15\n"
    "retq\n"
);

uint64_t ps5DarwinCall(uint64_t entry, uint64_t stack, const uint64_t *args,
                       uint64_t fs, uint64_t tls, uint64_t size, struct fault *fault) {
    struct call *parent = current;
    struct call call = {.fs = fs, .tls = tls, .size = size, .fault = fault};
    uint32_t mxcsr;
    uint16_t x87;
    __asm__ volatile ("stmxcsr %0; fnstcw %1" : "=m"(mxcsr), "=m"(x87));
    uint64_t result = 0;
    if (sigsetjmp(call.host, 1) == 0) {
        current = &call;
        result = ps5DarwinEnter(entry, stack, args);
    }
    current = parent;
    __asm__ volatile ("ldmxcsr %0; fldcw %1" :: "m"(mxcsr), "m"(x87));
    return result;
}

_Noreturn void ps5DarwinEscape(void) {
    siglongjmp(current->host, 1);
}
