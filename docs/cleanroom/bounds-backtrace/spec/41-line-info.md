# Line-table decoding for `bt-exe.o`

The engine maps a code address to (source file, line, function name,
function start address) using the debug data the compiler emitted and the
debug context record (40 §2). Two formats must be supported: **stabs**
(the default for `-bt`/`-b` in mc) and the **DWARF line-number program**
(with `-gdwarf`). The record's format field selects the decoder per module.

Only line tables are needed. Neither format's type information, DWARF
`.debug_info`, `.debug_abbrev` or `.debug_frame` is consulted.

Public references: "The 'stabs' debug format" (Menapace, Kingdon, MacKenzie;
GNU, 1992-2004; sections on N_SO, N_SOL, N_BINCL/N_EINCL, N_FUN, N_SLINE,
and the a.out `struct nlist` layout); DWARF Debugging Information Format
Version 5 (2017), section 6.2 "Line Number Information" and section 7.22
(line number opcodes encoding), and DWARF Version 4 / Version 2 section 6.2
for the older header layouts.

## 1. Stabs

### 1.1 Data

The line-table start/end fields bound an array of 12-byte entries (the
standard stab layout: 32-bit string offset, 8-bit type, 8-bit "other",
16-bit description, 32-bit value; little-endian). The string-table field
points at the string table; an entry's string is at string-table + offset,
offset 0 meaning "no string". Entry 0 is a header and is not a stab; start
at entry 1.

Stab types tcc emits and that matter (standard values):

| Type | Value | As emitted by tcc |
| --- | --- | --- |
| N_SO | 0x64 | At the start of each translation unit: first an entry whose string is the compilation directory (ends with `/`), then one whose string is the source file name as passed to the compiler. Value: absolute address of the unit's first code byte (low 32 bits). At the end of the unit: an N_SO with no string. |
| N_BINCL | 0x82 | Start of an included file (string = its name); also emitted once at the start of the unit for the command-line pseudo file. Value 0. |
| N_EINCL | 0xA2 | End of the innermost included file. Value 0. |
| N_SOL | 0x84 | The current file name changes (after `#line`, or when returning to a file); string = new name; value = absolute address (low 32 bits). |
| N_FUN | 0x24 | Function start: string `name:F<type>` (global) or `name:f<type>` (static); description = line; value = absolute start address (low 32 bits). tcc does not emit the GNU end-of-function N_FUN (empty string), but the decoder should accept it: value = function size relative to the start. |
| N_SLINE | 0x44 | Line boundary: description = line number; value = offset from the start of the enclosing function, or (for code assembled outside any function) an absolute address (low 32 bits). |

Everything else (N_LSYM, N_GSYM, N_STSYM, N_LCSYM, N_PSYM, N_RSYM, N_LBRAC,
N_RBRAC, ...) is ignored.

### 1.2 Address reconstruction

An absolute stab value v is the low 32 bits of the address; the run-time
address is the 64-bit sum v + base, where base is the record's base-address
field (after the Windows fix-up, 40 §2.1). For ELF executables base is 0, for
shared objects the load base, for Mach-O executables 2^32. A relative
N_SLINE value is added to the current function's reconstructed start.

The implementer must confirm with real binaries on every target (60) that
this gives correct addresses, especially for PIE/ASLR cases; the formula is
what the compiler and the original runtime agree on.

### 1.3 Semantics

Process entries in order, maintaining:

- a stack of file names (at least 32 deep; tcc's include depth limit is 32):
  N_SO with a non-empty string that does not end in `/` resets the stack to
  that one name; N_SO ending in `/` (the directory) is not pushed and does
  not reset; N_BINCL pushes; N_EINCL pops but never removes the unit's main
  file; N_SOL replaces the innermost name;
- the current function (name and start), set by N_FUN, cleared by an empty
  N_FUN and by N_SO;
- the previous line boundary: its address, its line number and the file
  that was innermost at that time.

The address being looked up belongs to the previous line boundary when it
lies between that boundary's address and the next address-bearing entry's
address (N_SLINE, N_FUN, N_SO, N_SOL), **both ends inclusive**. That inclusive
upper end is what makes a return address that equals the next line's first
instruction resolve to the line of the call (40 §4.3). The answer is: file =
the innermost file recorded with that boundary, line = its line number,
function = current function name (the part of the N_FUN string before the
first `:`), function start = current function's start. If the address is in
a function but before its first line boundary, or in no function, the module
does not resolve it.

File names are reported as stored: the path given on the command line
(so `sub/dir/x.c` or an absolute path), or the include name as found by the
preprocessor. The directory N_SO is never prepended.

Complexity: one linear pass per lookup over a module's stabs is what the
original does and is acceptable (backtraces are rare and short). Building a
sorted index at registration time is allowed but must not allocate from the
program's heap in a way that disturbs the bounds checker (use the C library
allocator before `bcheck.o` interposes it only if that is safe; simplest is
no allocation at all).

## 2. DWARF line-number program

### 2.1 Data

The line-table fields bound `.debug_line`; the string-table field is
`.debug_line_str` for DWARF 5 and `.debug_str` for DWARF 2-4. The section
contains one line-number program per translation unit, back to back. The
decoder must walk all units of the module.

### 2.2 Header (what tcc emits; decoders must follow the spec in general)

- `unit_length`: 32-bit (tcc emits 32-bit DWARF). Accept the 64-bit escape
  (0xffffffff followed by a 64-bit length) and use 8-byte offsets then.
- `version`: 2, 3, 4 or 5 (the record's format field gives the version tcc
  used; still read it from each header).
- Version 5 only: `address_size` (8), `segment_selector_size` (0).
- `header_length`.
- `minimum_instruction_length`: 1 on x86_64, 4 on AArch64.
- Version >= 4: `maximum_operations_per_instruction` = 1 (support the VLIW
  formula of the spec anyway, it is cheap).
- `default_is_stmt` = 1, `line_base` = -5, `line_range` = 14,
  `opcode_base` = 13, followed by the 12 standard opcode lengths (the
  DWARF 3+ standard values).
- Version 5: directory and file name tables with entry formats. tcc uses
  `DW_LNCT_path` with `DW_FORM_line_strp` for directories, and
  `DW_LNCT_path`/`DW_FORM_line_strp` plus
  `DW_LNCT_directory_index`/`DW_FORM_udata` for files. File index 0 is the
  primary source file; tcc also repeats it as entry 1. Decoders must at
  least skip forms `DW_FORM_data1/2/4/8/16`, `DW_FORM_udata`,
  `DW_FORM_string`, `DW_FORM_line_strp`, `DW_FORM_strp`; on an unsupported
  form give up on that unit (skip to its end) rather than misparse.
- Versions 2-4: `include_directories` and `file_names` as null-terminated
  strings (file entries followed by directory index, modification time and
  length as ULEB128); file numbers are 1-based.

### 2.3 Opcodes

Interpret the state machine of DWARF 5 section 6.2.2 / 6.2.5. tcc emits
special opcodes, `DW_LNS_copy`, `DW_LNS_advance_pc`, `DW_LNS_advance_line`,
`DW_LNS_set_file`, `DW_LNS_const_add_pc`, `DW_LNS_fixed_advance_pc` (possible),
`DW_LNS_set_prologue_end`, `DW_LNS_set_epilogue_begin`, and the extended
opcodes `DW_LNE_set_address` (an 8-byte address) and `DW_LNE_end_sequence`,
plus one vendor extended opcode:

- **Function marker (tcc extension, only when compiling with `-bt`):**
  extended opcode **0xFE** (one less than `DW_LNE_hi_user`, 0xFF). Its
  operand is the function name as a null-terminated string, and it is
  emitted at the function's first address. When decoding, it sets the
  current function name to that string and the current function start to the
  current address register. This is the only source of function names in
  DWARF mode (the engine does not read `.debug_info`).

All other standard opcodes are skipped using `standard_opcode_lengths`
(ULEB128 operands), and unknown extended opcodes using their length.
`DW_LNE_define_file` (DWARF 2-4) should add a file entry.

Address register: `DW_LNE_set_address`'s operand is the run-time address on
ELF and PE (the loader relocated it, since the section is allocated); on
Mach-O, add the record's base-address field. `DW_LNE_end_sequence` resets
the state machine (address 0, line 1, file 1) per the spec.

### 2.4 Semantics

The address being looked up resolves within a unit when, as the program
advances the address register from a previous value p to a new value q
(special opcodes, `DW_LNS_advance_pc`, `DW_LNS_const_add_pc`,
`DW_LNS_fixed_advance_pc`), p <= address <= q (**both ends inclusive**). The
answer is the line register and file register *before* that opcode's own
line advance, and the current function marker's name and start. In row
terms: the address falls inside (or at the end of) the row that starts at p.
This matches the stabs rule and gives call lines for return addresses.

If a unit ends without a match, its state is discarded and the next unit is
tried; if no unit matches, the module does not resolve the address.

Reported file name: the file entry's path string as stored (tcc stores the
base name and the directory separately for the primary file, so a file
compiled as `sub/dir/x.c` is reported as `x.c` in DWARF mode, unlike
stabs). The original does not join the directory; that is the compatible
behavior. With version 2-4 numbering, file register n selects entry n-1
(1-based); with version 5, entry n.

Out-of-range file indexes are ignored (keep the previous name). The
original keeps at most 512 file entries per unit; more is allowed.

## 3. Robustness

The decoder runs inside a fatal-signal handler: it must never read outside
the section bounds given by the record (check every read against the unit
end and the section end), must not loop forever on a zero `unit_length`,
must not allocate memory, and must tolerate garbage (stop decoding that
unit).

## 4. Tests

- Same program with stabs and with `-gdwarf` (and `-gdwarf-4`, `-gdwarf-2`
  where tcc accepts them): identical backtraces except the file-name form.
- A unit containing an `#include`d inline function that crashes: correct
  header name and line in both formats.
- `#line` directives (N_SOL / file switch).
- Two translation units linked together, crash in the second: the decoder
  walks past the first unit.
- Function marker: a static function and a global function; names printed.
- Return address that is the first byte of the next line (call as the last
  instruction of a line followed by another statement): call line reported.
- A module compiled without `-bt` mixed with `-bt` ones: its frames print as
  unknown and the walk continues.
- Fuzz: random bytes as a `.debug_line` / stab section in a hand-built
  record passed to `_tcc_backtrace` must not crash or hang.
