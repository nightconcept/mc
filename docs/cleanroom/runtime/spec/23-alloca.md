# `alloca` and the bounds-checking variant (replaces `lib/alloca.S` and `lib/alloca-bt.S`)

Targets: all (both in COMMON_ARCHIVE). Each must be its own archive member
(`alloca` member; `__bound_alloca` member).

## 1. Purpose and when they are used

`tccdefs.h` (kept) declares `void *alloca(size_t)` (and, with `-b`, renames
the C identifier `alloca` to the object symbol `__bound_alloca`). TinyCC does
not inline `alloca()` calls: every call is a real call to the object-level
symbol `alloca` (`_alloca` on macOS), or `__bound_alloca` under `-b`.

In addition, code generation calls these helpers itself:

- Windows x86_64: every variable-length array allocation calls `alloca`
  (x86_64-gen.c `gen_vla_alloc`, PE branch: "alloca does more than just
  adjust %rsp on Windows"). On Linux x86_64 VLAs are inline unless `-b`, in
  which case `alloca` (renamed `__bound_alloca`) is called.
- Windows x86_64: after **any** call whose callee is the `alloca` identifier,
  the compiler emits code that adds a per-function constant (the size of the
  outgoing-argument scratch area, a multiple of 16, at least 32) to the
  returned pointer in RAX. With `-b`, it then calls `__bound_alloca_nr`
  (section 3.4).
- arm64: VLAs are allocated inline; only explicit `alloca()` calls reach the
  helper.

Hard-coded names: `alloca`, `__bound_alloca`, `__bound_alloca_nr` (Windows
x86_64 only), and the import `__bound_new_region` (defined in `bcheck.o`).

## 2. Common contract

`alloca(size)` lowers the **caller's** stack pointer by `size` rounded up to a
multiple of 16 and returns the new stack pointer value (the lowest address of
the block). The helper therefore cannot be an ordinary C function: it has to
remove its own return address, move the stack pointer, and return by jumping
to (or re-pushing) the return address so that, after return, the caller's
stack pointer equals the value it had immediately before the call instruction
minus the rounded size. The caller always uses a frame pointer and restores
its stack pointer from it on return (`leave` on x86_64, frame-pointer restore
on arm64), so the block is freed automatically when the caller returns.

Stack alignment: the stack pointer at the call site is 16-byte aligned on all
mc targets, so rounding to 16 keeps it aligned.

Size zero (after rounding): must not move the stack pointer. Return value:
the original returned 0 (null) on x86_64 and the unchanged stack pointer on
arm64; the replacement should return the unchanged stack pointer on all
targets (a valid, non-null, zero-size block). On Windows x86_64 the caller adds
the scratch size anyway, so a null return would turn into a small bogus
pointer.

## 3. Per-target register contracts

### 3.1 x86_64 SysV (Linux, macOS x86_64): `alloca`

- In: `RDI` = size (`size_t`). `[RSP]` = return address.
- Out: `RAX` = new stack pointer = (RSP before the call) - round_up(size, 16).
  RSP after return equals RAX.
- No stack probing required (Linux grows the main-thread stack on demand;
  thread stacks are fully mapped). Optional: probing does no harm.
- May clobber only caller-saved registers that are not argument-carrying in
  this context (RAX, RDX, RCX, R8-R11, flags). The original clobbers RDX.

### 3.2 Windows x86_64: `alloca`

- In: `RCX` = size. `[RSP]` = return address.
- Out: `RAX` = new stack pointer (as 3.1). The caller then adds its scratch
  size to RAX itself (the block the program sees starts above the new scratch
  area).
- **Must probe**: while more than (or exactly) one page remains to allocate,
  touch the address one page (4096 bytes) below the current stack pointer,
  then lower the stack pointer by 4096; finally lower it by the remainder
  (less than one page; touching not required because the previous touch is
  within 4096 bytes). Probes in strictly descending order (see
  14-win-chkstk.md for why).
- **Must preserve `RCX`** (the compiler's `-b` sequence in 3.4 reads it after
  `alloca` returns). Must not clobber RDX, R8, R9 either (the safest rule:
  clobber only RAX, R10, R11 and flags).

### 3.3 AArch64 (Linux, macOS): `alloca`

- In: `X0` = size. Return address in `X30` (LR).
- Out: `X0` = new SP = SP at call - round_up(size, 16). SP updated.
- Return with `RET`. No probing (Linux/macOS). May clobber X0 only (plus
  X16/X17 and flags, which are always caller-saved scratch).
- macOS object symbol is `_alloca`.

### 3.4 Bounds-checking variant (`alloca-bt.S`), only used with `-b`

`__bound_new_region(void *p, size_t size)` is provided by `bcheck.o` (kept,
LGPL) and registers a new valid region for the bounds checker.

- x86_64 SysV `__bound_alloca`: In `RDI` = size. If size is 0, return 0
  without allocating (existing behavior) or the unchanged stack pointer.
  Otherwise allocate round_up(size + 1, 16) bytes exactly like `alloca` (the
  extra byte guarantees a gap between adjacent regions), then call
  `__bound_new_region(new_sp, size)` (original size) with the stack properly
  aligned for a call, preserving the return address and the block pointer
  across the call, and return the block pointer in RAX with RSP equal to it.
- Windows x86_64 `__bound_alloca`: In `RCX` = size. Increase RCX by 1 and
  continue as `alloca` (tail-jump into it, so RCX = size + 1 after return).
- Windows x86_64 `__bound_alloca_nr`: called by compiled code right after a
  call to `alloca`/`__bound_alloca` and after the scratch adjustment. In:
  `RAX` = the block pointer the program will use, `RCX` = size + 1 (still
  from the preceding call). Calls `__bound_new_region(RAX, RCX - 1)` using
  the Microsoft x64 convention (32-byte home area, aligned stack), then
  returns with `RAX` unchanged. Must preserve RAX across the call.
- AArch64 `__bound_alloca`: In `X0` = size. Allocate round_up(size + 1, 16)
  (no probing), call `__bound_new_region(new_sp, size)` saving and restoring
  FP/LR around the call (temporarily below the new block is fine), return
  `X0` = new SP.

## 4. Test ideas

- `char *p = alloca(100); memset(p, 0xAB, 100);` then call another function
  that uses stack, then verify the 100 bytes are intact: the block is not
  overwritten by subsequent calls (on Windows this proves the scratch-area
  adjustment and the returned address agree).
- Alignment: `((uintptr_t)alloca(n) & 15) == 0` for n = 1..64.
- Two consecutive allocations do not overlap and the second is below the
  first: `q < p && q + n2 <= p`.
- Many allocations in a loop (1000 x 64 bytes) followed by a function return:
  stack usage goes back to normal (call the function 10^5 times without
  overflow).
- Windows: `alloca(1 << 20)` and write the first and last byte (needs
  probing); VLA `char v[n]` with n = 300000 read/written at both ends.
- VLA in a loop: `for (i...) { char v[i+1]; ... }` correctness on Windows.
- Arguments still intact after alloca: `f(a, b, c, d)` calls alloca then
  uses all four parameters and calls `g(1,2,3,4,5,6)` with stack arguments
  (Windows) / 8 args (SysV).
- `alloca(0)`: no crash, stack pointer unchanged (compare
  `__builtin_frame_address(0)`-relative addresses before and after).
- With `-b` (bounds checking, needs bcheck.o): writing `p[n]` one past an
  alloca'd block is reported by the checker; writing `p[n-1]` is not.
