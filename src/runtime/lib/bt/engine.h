// SPDX-License-Identifier: MIT OR Apache-2.0
// Shared types and byte readers of the bt-exe.o backtrace engine (included by bt-exe.c only).
//
// Everything here is static: bt-exe.c is a single translation unit, so the
// object exports nothing beyond __bt_init, __bt_exit and _tcc_backtrace.

#ifndef MC_BT_ENGINE_H
#define MC_BT_ENGINE_H

#include <stddef.h>
#include <stdint.h>

// Per-module debug context record, laid out by the compiler's linker. Only
// `base`, `top` and `next` are written at run time.
struct mcbt_module {
    const unsigned char *lines;     // .stab entries, or .debug_line
    const unsigned char *lines_end; // one past the end of the same section
    const char *strings;            // .stabstr, .debug_line_str (v5) or .debug_str
    void *elf_symtab;               // used for in-memory runs only
    void *elf_symtab_end;
    void *elf_strtab;
    uintptr_t base;                 // added to 32-bit stabs values / Mach-O DWARF addresses
    void *bounds;                   // global-bounds table with -b, else 0
    void *top;                      // executable only: address of main
    struct mcbt_module *next;       // registry chain, newest module first
    int callers;                    // -bt<N>; 0 = default
    int format;                     // 0 = stabs, otherwise the DWARF version
};

// What a lookup produced for one code address.
struct mcbt_place {
    const char *file;     // NUL-terminated, or 0 when unknown
    const char *func;     // func_len bytes (stabs names end at ':'), or 0
    size_t func_len;
    uintptr_t func_start; // 0 when unknown
    unsigned long line;
};

// Bounded little-endian reader over [p, end). A read past `end` sets `bad`
// and yields 0, so decoders can test once per step instead of per byte.
struct mcbt_reader {
    const unsigned char *p;
    const unsigned char *end;
    int bad;
};

static uint64_t mcbt_take(struct mcbt_reader *r, unsigned size)
{
    uint64_t v = 0;
    unsigned i;

    if (r->bad || (size_t)(r->end - r->p) < size) {
        r->bad = 1;
        return 0;
    }
    for (i = 0; i < size; ++i)
        v |= (uint64_t)r->p[i] << (8 * i);
    r->p += size;
    return v;
}

static uint64_t mcbt_uleb(struct mcbt_reader *r)
{
    uint64_t v = 0;
    unsigned shift = 0;

    for (;;) {
        unsigned b = (unsigned)mcbt_take(r, 1);
        if (r->bad)
            return 0;
        if (shift < 64)
            v |= (uint64_t)(b & 0x7f) << shift;
        shift += 7;
        if (!(b & 0x80))
            return v;
    }
}

static int64_t mcbt_sleb(struct mcbt_reader *r)
{
    uint64_t v = 0;
    unsigned shift = 0, b;

    do {
        b = (unsigned)mcbt_take(r, 1);
        if (r->bad)
            return 0;
        if (shift < 64)
            v |= (uint64_t)(b & 0x7f) << shift;
        shift += 7;
    } while (b & 0x80);
    if (shift < 64 && (b & 0x40))
        v |= ~(uint64_t)0 << shift;
    return (int64_t)v;
}

// A NUL-terminated string stored inline; 0 (and `bad`) if it runs off the end.
static const char *mcbt_inline_string(struct mcbt_reader *r)
{
    const unsigned char *s = r->p;

    while (!r->bad && r->p < r->end) {
        if (*r->p++ == 0)
            return (const char *)s;
    }
    r->bad = 1;
    return 0;
}

static void mcbt_skip(struct mcbt_reader *r, uint64_t n)
{
    if (r->bad || (uint64_t)(r->end - r->p) < n)
        r->bad = 1;
    else
        r->p += n;
}

#endif
