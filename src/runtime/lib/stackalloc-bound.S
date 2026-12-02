// SPDX-License-Identifier: MIT OR Apache-2.0
// __bound_alloca (and Windows __bound_alloca_nr): alloca for -b code that registers the block with the bounds checker.
//
// Blocks get one extra byte before rounding, so adjacent blocks never touch.
// __bound_new_region(ptr, size) lives in bcheck.o, which tcc links with -b.

#ifdef __leading_underscore
#define MC_SYM(name) _##name
#else
#define MC_SYM(name) name
#endif

    .text
    .globl MC_SYM(__bound_alloca)
#ifdef __linux__
    .type MC_SYM(__bound_alloca), %function
#endif

#if defined(__x86_64__) && defined(_WIN32)

// Size in RCX. Add the gap byte and continue in alloca, which preserves RCX,
// so RCX = size + 1 when the compiled code calls __bound_alloca_nr next.
MC_SYM(__bound_alloca):
    incq    %rcx
    jmp     MC_SYM(alloca)

// Called after alloca/__bound_alloca and after the caller added its
// outgoing-argument area: RAX = block the program uses, RCX = size + 1.
// Registers the block and returns with RAX unchanged.
    .globl MC_SYM(__bound_alloca_nr)
MC_SYM(__bound_alloca_nr):
    pushq   %rax                    // keeps RAX; also re-aligns RSP to 16
    subq    $32, %rsp               // home area for the callee
    leaq    -1(%rcx), %rdx          // original size
    movq    %rax, %rcx              // block
    call    MC_SYM(__bound_new_region)
    addq    $32, %rsp
    popq    %rax
    ret

#elif defined(__x86_64__)

// System V AMD64: size in RDI. A zero size allocates nothing and returns 0.
MC_SYM(__bound_alloca):
    testq   %rdi, %rdi
    jz      1f
    popq    %r11                    // return address
    leaq    16(%rdi), %rax          // size + 1, rounded up to 16
    andq    $-16, %rax
    subq    %rax, %rsp              // RSP = block (16-aligned)
    movq    %rsp, %rax
    pushq   %r11                    // below the block: return address,
    pushq   %rax                    // block pointer; RSP stays 16-aligned
    movq    %rdi, %rsi              // size
    movq    %rax, %rdi              // block
    call    MC_SYM(__bound_new_region)
    popq    %rax
    popq    %r11                    // RSP = block again
    jmp     *%r11
1:
    xorl    %eax, %eax
    ret

#elif defined(__aarch64__)

// AAPCS64: size in X0. FP/LR are saved just below the new block around the
// call; afterwards SP is the block again.
MC_SYM(__bound_alloca):
    add     x16, x0, #16            // size + 1, rounded up to 16
    and     x16, x16, #-16
    .int    0xcb3063ff              // sub sp, sp, x16 (extended-register form, see stackalloc.S)
    mov     x1, x0                  // size
    mov     x0, sp                  // block
    stp     x29, x30, [sp, #-16]!
    bl      MC_SYM(__bound_new_region)
    ldp     x29, x30, [sp], #16
    mov     x0, sp
    ret

#else
#error "__bound_alloca: unsupported target"
#endif
