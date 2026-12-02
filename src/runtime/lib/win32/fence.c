// SPDX-License-Identifier: MIT OR Apache-2.0
// Windows x86_64 __faststorefence: the MSVC intrinsic behind MemoryBarrier(), as a real function.

// A locked read-modify-write that leaves memory unchanged is a full barrier
// on x86_64: all earlier loads and stores become globally visible before any
// later one. The "memory" clobber (and the call itself) stop the compiler
// from moving memory accesses across it.
void __faststorefence(void)
{
    __asm__ __volatile__("lock; orq $0, (%%rsp)" ::: "memory");
}
