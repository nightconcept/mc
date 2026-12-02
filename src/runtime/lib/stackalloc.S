// SPDX-License-Identifier: MIT OR Apache-2.0
// alloca(size): lowers the caller's stack pointer by size rounded up to 16 and returns the new stack top.
//
// tcc calls alloca as a real function (and, on Windows x86_64, for every
// variable-length array). The caller always has a frame pointer and restores
// its stack pointer from it on return, which frees the block. The helper
// removes its own return address, moves the stack pointer, and jumps back,
// so after return the caller's stack pointer equals the returned block.
// A zero size leaves the stack pointer unchanged and returns it.

#ifdef __leading_underscore
#define MC_SYM(name) _##name
#else
#define MC_SYM(name) name
#endif

    .text
    .globl MC_SYM(alloca)
#ifdef __linux__
    .type MC_SYM(alloca), %function
#endif

#if defined(__x86_64__) && defined(_WIN32)

// Microsoft x64: size in RCX. Probes each page from high to low (Windows
// grows the stack through a single guard page). Changes only RAX, R10, R11
// and the flags: RCX must survive (tcc's -b sequence reads it afterwards),
// and RDX, R8, R9 are left alone too.
MC_SYM(alloca):
    popq    %r10                    // return address
    leaq    15(%rcx), %rax
    andq    $-16, %rax              // bytes still to allocate
1:
    cmpq    $4096, %rax
    jb      2f
    leaq    -4096(%rsp), %r11
    testq   %r11, (%r11)            // touch the next page before moving onto it
    movq    %r11, %rsp
    subq    $4096, %rax
    jmp     1b
2:
    subq    %rax, %rsp              // remainder, within one page of the last touch
    movq    %rsp, %rax
    jmp     *%r10

#elif defined(__x86_64__)

// System V AMD64: size in RDI. No probing needed on Linux/macOS.
MC_SYM(alloca):
    popq    %r11                    // return address
    leaq    15(%rdi), %rax
    andq    $-16, %rax
    subq    %rax, %rsp
    movq    %rsp, %rax
    jmp     *%r11

#elif defined(__aarch64__)

// AAPCS64: size in X0, return address stays in X30. Only X0 and SP change.
// "sub sp, sp, x0" needs the extended-register form of SUB (register 31 is
// SP there, XZR in the shifted-register form tcc's assembler picks), so it
// is written as its A64 encoding: sf=1 op=1 S=0 01011 00 1 Rm=0
// option=011 (UXTX) imm3=0 Rn=31 Rd=31.
MC_SYM(alloca):
    add     x0, x0, #15
    and     x0, x0, #-16
    .int    0xcb2063ff              // sub sp, sp, x0
    mov     x0, sp
    ret

#else
#error "alloca: unsupported target"
#endif
