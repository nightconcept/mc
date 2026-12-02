# Windows: `__chkstk` frame allocator (replaces `win32/lib/chkstk.S`)

Target: windows x86_64. (The original also has i386 and Windows-arm64
variants; mc builds neither target. Section 6 documents the arm64 contract in
case that target is added.)

## 1. Purpose and when it is used

Windows commits stack memory lazily behind a single guard page, so a function
that lowers the stack pointer by more than one page (4096 bytes) at once must
touch every intervening page in order, from high to low addresses, or it can
fault past the guard page. (Microsoft Learn: "x64 stack usage", section on
`__chkstk`/stack probes.)

TinyCC's Windows x86_64 back end (`gfunc_epilog` in x86_64-gen.c, PE branch)
emits, for every function whose final frame size `N` (locals plus outgoing
argument scratch area, a multiple of 16) is **at least 4096**, this 11-byte
prologue in place of the usual "push rbp; mov rbp,rsp; sub rsp,N":

1. `mov eax, N` (32-bit immediate),
2. `call __chkstk` (rel32 call through the symbol `__chkstk`),
3. one `nop` byte.

**This differs from Microsoft's `__chkstk` contract.** Microsoft's helper only
probes and leaves RSP unchanged. TinyCC's helper must build the whole frame:
it performs the equivalent of "push rbp; mov rbp, rsp; sub rsp, N" for the
calling function, with page probing. The function's epilogue is the usual
`leave; ret`, and the function's unwind data describes the frame as if
"push rbp; mov rbp,rsp; sub rsp,N" had been executed.

Hard-coded: symbol name `__chkstk` (no leading underscore on x64), size passed
in EAX, invoked by a normal near call from the first bytes of the function.

## 2. Interface (exact register contract)

On entry:

- `EAX` = N, the frame size in bytes, as a signed 32-bit value (always
  >= 4096 and a multiple of 16 in practice). Sign-extend it to 64 bits.
- `[RSP]` = return address into the calling function (the instruction after
  the call, i.e. the `nop`).
- `RBP` = the calling function's caller's frame pointer, not yet saved.
- `RCX`, `RDX`, `R8`, `R9`, `XMM0`-`XMM3` hold the calling function's incoming
  register arguments (the function stores them to its frame only after the
  prologue). Stack arguments and the 32-byte home area of the calling
  function are above the return address that the calling function itself
  received.

Let `E` be the value of RSP on entry to `__chkstk` (so `E` points at the
return address into the calling function).

On exit (control transfers to the saved return address):

- `[E]` contains the old RBP value (as if the calling function had executed
  `push rbp` as its first instruction).
- `RBP = E`.
- `RSP = E - N`.
- Every 4096-byte page in the range `[E - N, E)` has been touched (read or
  written) in strictly descending address order, with consecutive touches no
  more than 4096 bytes apart, starting no lower than `E - 4096`, and the final
  `RSP` value itself touched. A read-type access that does not change memory
  (for example a `test`/`or` with a memory operand, or a load) is suitable;
  the guard-page mechanism only needs an access.
- All registers other than `RAX`, `RSP`, `RBP` and the flags are preserved;
  in particular `RCX`, `RDX`, `R8`, `R9`, `R10`, `R11` and all XMM registers
  must be unchanged. `RAX` may be clobbered.
- Return is by an indirect jump to the saved return address (a plain `ret`
  is impossible because RSP has moved).

The helper must not use stack below the final `RSP` after it has been set,
must not require the 32-byte home area, and must not call other functions.
It can use the slot at `[E]` (the return-address slot) and up to two extra
8-byte slots just below `E` as temporary storage before moving RSP, because
that memory belongs to the frame being created.

## 3. Required behavior (functional description)

1. Sign-extend EAX to 64 bits (N).
2. Save the return address and the incoming RBP; place the incoming RBP at
   address `E`; set RBP to `E`.
3. Starting at `E`, step down one page (4096 bytes) at a time while at least
   one full page of the requested size remains, touching each new address;
   then step down by the remainder and touch the final address `E - N`.
4. Set RSP to `E - N`, restore any scratch register used other than RAX, and
   jump to the return address.

## 4. Edge cases

- N exactly 4096: one touch at `E - 4096`, which is also the final RSP.
- N not a multiple of 4096 (common): pages at `E-4096`, `E-8192`, ... then
  the remainder.
- Very large N (megabytes): must not overflow; RSP may end below the
  committed stack, and the touches drive the guard page down; if the
  reservation is exhausted Windows raises `EXCEPTION_STACK_OVERFLOW`, which is
  expected.

## 5. Test ideas

- Function with `char buf[64*1024]` that writes `buf[0]` and
  `buf[sizeof buf - 1]`, called from `main`: no crash (without probing this
  faults). Repeat with sizes 4096, 4100, 8192, 100000, 1 MiB - 64 KiB.
- Same function with 4 integer and 4 double parameters (first four in
  registers): verify all parameter values inside the function (registers
  preserved).
- Recursion depth test: recursive function with a 5000-byte frame, 100
  levels deep, returning the sum of a value stored in each frame.
- `__builtin_frame_address(0)` inside the large-frame function equals the
  address just below the return address (`[rbp+8]` holds the return address;
  `__builtin_return_address(0)` is correct).
- Exceptions and backtraces through such a frame: `mc run` with `-bt` and a
  null dereference inside the large-frame function prints a backtrace that
  includes the caller (frame pointer chain intact).
- Debugger/unwinder check (optional): `RtlVirtualUnwind`/`CaptureStackBackTrace`
  from inside the large-frame function returns the correct caller.

## 6. Windows arm64 contract (only if that target is ever added)

`arm64_sub_sp` (arm64-gen.c, PE branch) handles stack adjustments of 4096
bytes or more by loading `X15 = size / 16`, calling `__chkstk` with `BL`, then
itself executing `sub sp, sp, x15, lsl #4`. So on arm64 the helper follows
Microsoft's contract: probe every page below SP down to `SP - 16*X15`, leave
SP unchanged, preserve all registers except X16, X17 and flags (per the
Microsoft arm64 ABI for `__chkstk`), return with `RET`.
