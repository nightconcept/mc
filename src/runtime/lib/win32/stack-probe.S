// SPDX-License-Identifier: MIT OR Apache-2.0
// Windows x86_64 __chkstk: builds a large stack frame for tcc-compiled functions, probing each page.
//
// tcc's contract (not Microsoft's): a function whose frame size N is at
// least one page starts with "mov eax, N; call __chkstk; nop" instead of
// "push rbp; mov rbp, rsp; sub rsp, N". This helper performs that whole
// prologue. With E = RSP on entry ([E] = return address into the function):
//   on exit [E] = caller's RBP, RBP = E, RSP = E - N, and every page in
//   [E - N, E) has been touched from high to low addresses (Windows commits
//   stack lazily behind one guard page; see Microsoft Learn, "x64 stack usage").
// Only RAX, RBP, RSP and the flags change: the function's register
// arguments (RCX, RDX, R8, R9, XMM0-3) and R10/R11 are still live. The two
// 8-byte slots just below E belong to the new frame and serve as scratch.

    .text
    .globl __chkstk
__chkstk:
    movslq  %eax, %rax              // N, sign-extended
    movq    %rax, -16(%rsp)         // keep N while RAX moves the return address
    movq    (%rsp), %rax
    movq    %rax, -8(%rsp)          // return address, read back at the end
    movq    %rbp, (%rsp)            // the function's "push rbp"
    movq    -16(%rsp), %rax
    negq    %rax
    addq    %rsp, %rax              // RAX = E - N, the final stack pointer
    movq    %rsp, %rbp              // RBP walks down from E one page at a time
1:
    subq    $4096, %rbp
    cmpq    %rax, %rbp
    jbe     2f                      // reached the final page
    testq   %rbp, (%rbp)            // touch (read-only access)
    jmp     1b
2:
    testq   %rax, (%rax)            // touch the new stack top itself
    movq    %rsp, %rbp              // RBP = E
    movq    %rax, %rsp              // RSP = E - N
    jmp     *-8(%rbp)               // back into the function, after the call
