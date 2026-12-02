// SPDX-License-Identifier: MIT OR Apache-2.0
// Stabs line lookup for the bt-exe.o engine (included by bt-exe.c; not compiled on its own).
//
// Input: the module's .stab array (12-byte entries: string offset u32, type
// u8, other u8, desc u16, value u32, little-endian; entry 0 is a header) and
// .stabstr. Reference: "The 'stabs' debug format" (GNU), for N_SO, N_SOL,
// N_BINCL/N_EINCL, N_FUN and N_SLINE.
//
// The entries are scanned in order, keeping the innermost file name, the
// current function and the most recent line boundary. Each address-bearing
// entry (N_SLINE, N_FUN, N_SO, N_SOL) closes the range that started at the
// last line boundary: an address in [boundary, entry) belongs to that line.
// Nothing is allocated; one pass per lookup.

enum {
    MCBT_N_FUN = 0x24,
    MCBT_N_SLINE = 0x44,
    MCBT_N_SO = 0x64,
    MCBT_N_BINCL = 0x82,
    MCBT_N_SOL = 0x84,
    MCBT_N_EINCL = 0xa2,
};

#define MCBT_STAB_ENTRY 12
// Include nesting kept by name; deeper levels are counted but not named.
#define MCBT_STAB_FILES 64
// Longest name scanned for a ':' or a trailing '/'.
#define MCBT_STAB_SCAN 4096

static uint32_t mcbt_u32(const unsigned char *p)
{
    return (uint32_t)p[0] | (uint32_t)p[1] << 8 | (uint32_t)p[2] << 16 | (uint32_t)p[3] << 24;
}

// Directory entries (N_SO strings ending in '/') name the compilation
// directory, not a source file.
static int mcbt_is_directory(const char *s)
{
    size_t n = 0;

    while (n < MCBT_STAB_SCAN && s[n])
        ++n;
    return n > 0 && n < MCBT_STAB_SCAN && s[n - 1] == '/';
}

// N_FUN strings are "name:F<type>" or "name:f<type>"; the name ends at ':'.
static size_t mcbt_stab_name_length(const char *s)
{
    size_t n = 0;

    while (n < MCBT_STAB_SCAN && s[n] && s[n] != ':')
        ++n;
    return n;
}

static int mcbt_stabs_lookup(const struct mcbt_module *mod, uintptr_t addr, struct mcbt_place *out)
{
    const char *files[MCBT_STAB_FILES];
    unsigned depth = 0;
    const char *func = 0;
    uintptr_t func_start = 0;
    int have_mark = 0;
    uintptr_t mark_addr = 0;
    unsigned long mark_line = 0;
    const char *mark_file = 0;
    const unsigned char *entry;
    size_t count, i;

    if (!mod->lines || mod->lines_end <= mod->lines)
        return 0;
    count = (size_t)(mod->lines_end - mod->lines) / MCBT_STAB_ENTRY;

    for (i = 1; i < count; ++i) {
        uint32_t offset, value;
        unsigned type, desc;
        const char *text;
        uintptr_t at = 0;
        int closes = 1;

        entry = mod->lines + i * MCBT_STAB_ENTRY;
        offset = mcbt_u32(entry);
        type = entry[4];
        desc = (unsigned)entry[6] | (unsigned)entry[7] << 8;
        value = mcbt_u32(entry + 8);
        text = offset && mod->strings ? mod->strings + offset : "";

        switch (type) {
        case MCBT_N_SLINE:
            // Relative to the function inside one, absolute outside.
            at = func ? func_start + value : mod->base + value;
            break;
        case MCBT_N_FUN:
            // An empty N_FUN ends the function; its value is the size.
            at = *text ? mod->base + value : func_start + value;
            break;
        case MCBT_N_SO:
        case MCBT_N_SOL:
            at = mod->base + value;
            break;
        default:
            closes = 0;
            break;
        }

        if (closes && have_mark && mark_addr <= addr && addr < at) {
            // Code outside any function (assembler) is not attributed.
            if (!func)
                return 0;
            out->file = mark_file;
            out->line = mark_line;
            out->func = func;
            out->func_len = mcbt_stab_name_length(func);
            out->func_start = func_start;
            return 1;
        }

        switch (type) {
        case MCBT_N_SO:
            have_mark = 0;
            func = 0;
            if (*text && !mcbt_is_directory(text)) {
                files[0] = text;
                depth = 1;
            }
            break;
        case MCBT_N_BINCL:
            if (depth < MCBT_STAB_FILES)
                files[depth] = text;
            ++depth;
            break;
        case MCBT_N_EINCL:
            if (depth > 1)
                --depth;
            break;
        case MCBT_N_SOL:
            if (depth == 0)
                depth = 1;
            if (depth <= MCBT_STAB_FILES)
                files[depth - 1] = text;
            break;
        case MCBT_N_FUN:
            have_mark = 0;
            func = *text ? text : 0;
            func_start = at;
            break;
        case MCBT_N_SLINE:
            have_mark = 1;
            mark_addr = at;
            mark_line = desc;
            mark_file = depth == 0 ? 0 : files[(depth <= MCBT_STAB_FILES ? depth : MCBT_STAB_FILES) - 1];
            break;
        }
    }
    return 0;
}
