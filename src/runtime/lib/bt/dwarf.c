// SPDX-License-Identifier: MIT OR Apache-2.0
// DWARF 2-5 line-program lookup for the bt-exe.o engine (included by bt-exe.c; not compiled on its own).
//
// Reference: DWARF Debugging Information Format, versions 2, 4 and 5,
// section 6.2 (line number information) and section 7 (encodings). Only
// .debug_line is read. Function names come from tcc's vendor extended
// opcode 0xfe (operand: NUL-terminated name), emitted with -bt at the first
// address of every function.
//
// Every unit's program is run as the standard state machine. Each emitted
// row covers [row address, next row address); the row that covers the
// wanted address supplies file, line and function. File names are looked up
// in the unit header only once a row matches. Every read is bounded by the
// unit (and the section); nothing is allocated.

// Standard opcodes (DWARF 5 section 7.22).
enum {
    MCBT_LNS_COPY = 1,
    MCBT_LNS_ADVANCE_PC = 2,
    MCBT_LNS_ADVANCE_LINE = 3,
    MCBT_LNS_SET_FILE = 4,
    MCBT_LNS_CONST_ADD_PC = 8,
    MCBT_LNS_FIXED_ADVANCE_PC = 9,
};

// Extended opcodes.
enum {
    MCBT_LNE_END_SEQUENCE = 1,
    MCBT_LNE_SET_ADDRESS = 2,
    MCBT_LNE_DEFINE_FILE = 3,
    MCBT_LNE_TCC_FUNCTION = 0xfe,
};

// Attribute forms that can appear in v5 directory/file entry formats.
enum {
    MCBT_FORM_BLOCK2 = 0x03,
    MCBT_FORM_BLOCK4 = 0x04,
    MCBT_FORM_DATA2 = 0x05,
    MCBT_FORM_DATA4 = 0x06,
    MCBT_FORM_DATA8 = 0x07,
    MCBT_FORM_STRING = 0x08,
    MCBT_FORM_BLOCK = 0x09,
    MCBT_FORM_BLOCK1 = 0x0a,
    MCBT_FORM_DATA1 = 0x0b,
    MCBT_FORM_FLAG = 0x0c,
    MCBT_FORM_SDATA = 0x0d,
    MCBT_FORM_STRP = 0x0e,
    MCBT_FORM_UDATA = 0x0f,
    MCBT_FORM_DATA16 = 0x1e,
    MCBT_FORM_LINE_STRP = 0x1f,
};

#define MCBT_LNCT_PATH 1

// DW_LNE_define_file entries remembered per unit (DWARF 2-4).
#define MCBT_DW_EXTRA_FILES 16

struct mcbt_dw_unit {
    const struct mcbt_module *mod;
    int version;
    unsigned offset_size;           // 4 (32-bit DWARF) or 8 (64-bit DWARF)
    const unsigned char *end;       // end of this unit
    const unsigned char *program;   // first opcode
    unsigned min_length;            // minimum_instruction_length
    unsigned max_ops;               // maximum_operations_per_instruction
    int line_base;
    unsigned line_range;
    unsigned opcode_base;
    const unsigned char *arg_counts; // standard_opcode_lengths
    const unsigned char *formats;   // v5: file entry format pairs
    unsigned format_count;
    const unsigned char *files;     // first file entry
    uint64_t file_count;            // entries in the header table
    const char *extra[MCBT_DW_EXTRA_FILES]; // DW_LNE_define_file names
    unsigned extra_count;
};

// Skip one attribute value of `form`; 0 if the form is not understood.
static int mcbt_dw_skip_form(struct mcbt_reader *r, uint64_t form, unsigned offset_size)
{
    switch (form) {
    case MCBT_FORM_DATA1:
    case MCBT_FORM_FLAG:
        mcbt_skip(r, 1);
        break;
    case MCBT_FORM_DATA2:
        mcbt_skip(r, 2);
        break;
    case MCBT_FORM_DATA4:
        mcbt_skip(r, 4);
        break;
    case MCBT_FORM_DATA8:
        mcbt_skip(r, 8);
        break;
    case MCBT_FORM_DATA16:
        mcbt_skip(r, 16);
        break;
    case MCBT_FORM_UDATA:
        mcbt_uleb(r);
        break;
    case MCBT_FORM_SDATA:
        mcbt_sleb(r);
        break;
    case MCBT_FORM_STRING:
        mcbt_inline_string(r);
        break;
    case MCBT_FORM_STRP:
    case MCBT_FORM_LINE_STRP:
        mcbt_skip(r, offset_size);
        break;
    case MCBT_FORM_BLOCK1:
        mcbt_skip(r, mcbt_take(r, 1));
        break;
    case MCBT_FORM_BLOCK2:
        mcbt_skip(r, mcbt_take(r, 2));
        break;
    case MCBT_FORM_BLOCK4:
        mcbt_skip(r, mcbt_take(r, 4));
        break;
    case MCBT_FORM_BLOCK:
        mcbt_skip(r, mcbt_uleb(r));
        break;
    default:
        return 0;
    }
    return !r->bad;
}

// Skip `count` v5 entries described by `npairs` (content, form) pairs.
static int mcbt_dw_skip_entries(struct mcbt_reader *r, const unsigned char *pairs, unsigned npairs,
                                uint64_t count, unsigned offset_size)
{
    uint64_t n;

    for (n = 0; n < count; ++n) {
        struct mcbt_reader f = { pairs, r->end, 0 };
        unsigned k;
        for (k = 0; k < npairs; ++k) {
            mcbt_uleb(&f); // content type
            if (!mcbt_dw_skip_form(r, mcbt_uleb(&f), offset_size) || f.bad)
                return 0;
        }
        if (r->bad)
            return 0;
    }
    return 1;
}

// Read the unit header at r (positioned just after unit_length). Returns 0
// when the unit cannot be decoded; the caller then moves on to the next one.
static int mcbt_dw_header(struct mcbt_reader *r, struct mcbt_dw_unit *u)
{
    uint64_t header_length;
    unsigned i;

    u->version = (int)mcbt_take(r, 2);
    if (u->version < 2 || u->version > 5)
        return 0;
    if (u->version >= 5)
        mcbt_skip(r, 2); // address_size, segment_selector_size
    header_length = mcbt_take(r, u->offset_size);
    if (r->bad || header_length > (uint64_t)(u->end - r->p))
        return 0;
    u->program = r->p + header_length;
    u->min_length = (unsigned)mcbt_take(r, 1);
    u->max_ops = u->version >= 4 ? (unsigned)mcbt_take(r, 1) : 1;
    if (u->max_ops == 0)
        u->max_ops = 1;
    mcbt_skip(r, 1); // default_is_stmt
    u->line_base = (signed char)mcbt_take(r, 1);
    u->line_range = (unsigned)mcbt_take(r, 1);
    u->opcode_base = (unsigned)mcbt_take(r, 1);
    if (r->bad || u->line_range == 0 || u->opcode_base == 0)
        return 0;
    u->arg_counts = r->p;
    mcbt_skip(r, u->opcode_base - 1);

    if (u->version >= 5) {
        const unsigned char *dir_pairs;
        unsigned dir_npairs = (unsigned)mcbt_take(r, 1);
        dir_pairs = r->p;
        for (i = 0; i < dir_npairs; ++i) {
            mcbt_uleb(r);
            mcbt_uleb(r);
        }
        if (r->bad || !mcbt_dw_skip_entries(r, dir_pairs, dir_npairs, mcbt_uleb(r), u->offset_size))
            return 0;
        u->format_count = (unsigned)mcbt_take(r, 1);
        u->formats = r->p;
        for (i = 0; i < u->format_count; ++i) {
            mcbt_uleb(r);
            mcbt_uleb(r);
        }
        u->file_count = mcbt_uleb(r);
        u->files = r->p;
        if (r->bad || !mcbt_dw_skip_entries(r, u->formats, u->format_count, u->file_count, u->offset_size))
            return 0;
    } else {
        // include_directories: strings up to an empty one.
        for (;;) {
            const char *dir = mcbt_inline_string(r);
            if (!dir || !*dir)
                break;
        }
        u->files = r->p;
        u->file_count = 0;
        for (;;) {
            const char *name = mcbt_inline_string(r);
            if (!name || !*name)
                break;
            mcbt_uleb(r); // directory index
            mcbt_uleb(r); // modification time
            mcbt_uleb(r); // length
            ++u->file_count;
        }
    }
    return !r->bad && r->p <= u->program;
}

// Whether `index` names a file of this unit (v5: 0-based; v2-4: 1-based,
// header entries followed by DW_LNE_define_file ones).
static int mcbt_dw_file_valid(const struct mcbt_dw_unit *u, uint64_t index)
{
    if (u->version >= 5)
        return index < u->file_count;
    return index >= 1 && index <= u->file_count + u->extra_count;
}

static const char *mcbt_dw_file_name(const struct mcbt_dw_unit *u, uint64_t index)
{
    struct mcbt_reader r = { u->files, u->end, 0 };
    uint64_t n;

    if (!mcbt_dw_file_valid(u, index))
        return 0;
    if (u->version < 5) {
        if (index > u->file_count)
            return u->extra[index - 1 - u->file_count];
        for (n = 1;; ++n) {
            const char *name = mcbt_inline_string(&r);
            if (!name || !*name)
                return 0;
            if (n == index)
                return name;
            mcbt_uleb(&r);
            mcbt_uleb(&r);
            mcbt_uleb(&r);
        }
    }
    for (n = 0; n <= index; ++n) {
        struct mcbt_reader f = { u->formats, u->end, 0 };
        const char *path = 0;
        unsigned k;
        for (k = 0; k < u->format_count; ++k) {
            uint64_t content = mcbt_uleb(&f), form = mcbt_uleb(&f);
            if (n == index && content == MCBT_LNCT_PATH && form == MCBT_FORM_STRING) {
                path = mcbt_inline_string(&r);
            } else if (n == index && content == MCBT_LNCT_PATH && form == MCBT_FORM_LINE_STRP) {
                uint64_t off = mcbt_take(&r, u->offset_size);
                if (!r.bad && u->mod->strings)
                    path = u->mod->strings + off;
            } else if (!mcbt_dw_skip_form(&r, form, u->offset_size)) {
                return 0;
            }
        }
        if (r.bad || f.bad)
            return 0;
        if (n == index)
            return path;
    }
    return 0;
}

// A row of the line table, remembered until the next one shows where it ends.
struct mcbt_dw_row {
    int valid;
    uintptr_t addr;
    uint64_t file;
    int64_t line;
    const char *func;
    uintptr_t func_start;
};

struct mcbt_dw_state {
    uintptr_t addr;
    unsigned op_index;
    uint64_t file;
    int64_t line;
    const char *func;
    uintptr_t func_start;
};

static void mcbt_dw_reset(struct mcbt_dw_state *s)
{
    s->addr = 0;
    s->op_index = 0;
    s->file = 1;
    s->line = 1;
    s->func = 0;
    s->func_start = 0;
}

// Advance by `ops` operations (DWARF 5 section 6.2.5.1; VLIW-aware).
static void mcbt_dw_advance(const struct mcbt_dw_unit *u, struct mcbt_dw_state *s, uint64_t ops)
{
    if (u->max_ops == 1) {
        s->addr += (uintptr_t)(u->min_length * ops);
    } else {
        uint64_t total = s->op_index + ops;
        s->addr += (uintptr_t)(u->min_length * (total / u->max_ops));
        s->op_index = (unsigned)(total % u->max_ops);
    }
}

// Close the pending row at the state's address; 1 if it covers `addr`.
static int mcbt_dw_close_row(const struct mcbt_dw_row *row, const struct mcbt_dw_state *s, uintptr_t addr)
{
    return row->valid && row->addr <= addr && addr < s->addr;
}

static void mcbt_dw_open_row(struct mcbt_dw_row *row, const struct mcbt_dw_state *s)
{
    row->valid = 1;
    row->addr = s->addr;
    row->file = s->file;
    row->line = s->line;
    row->func = s->func;
    row->func_start = s->func_start;
}

static int mcbt_dw_run(struct mcbt_dw_unit *u, uintptr_t addr, struct mcbt_place *out)
{
    struct mcbt_reader r = { u->program, u->end, 0 };
    struct mcbt_dw_state s;
    struct mcbt_dw_row row;

    mcbt_dw_reset(&s);
    row.valid = 0;
    while (!r.bad && r.p < r.end) {
        unsigned op = (unsigned)mcbt_take(&r, 1);
        int emits = 0;

        if (op >= u->opcode_base) {
            unsigned adjusted = op - u->opcode_base;
            mcbt_dw_advance(u, &s, adjusted / u->line_range);
            s.line += u->line_base + (int)(adjusted % u->line_range);
            emits = 1;
        } else if (op == 0) {
            uint64_t length = mcbt_uleb(&r);
            struct mcbt_reader ext;
            unsigned sub;
            if (r.bad || length == 0 || length > (uint64_t)(r.end - r.p))
                break;
            ext.p = r.p;
            ext.end = r.p + length;
            ext.bad = 0;
            r.p = ext.end;
            sub = (unsigned)mcbt_take(&ext, 1);
            switch (sub) {
            case MCBT_LNE_END_SEQUENCE:
                if (mcbt_dw_close_row(&row, &s, addr))
                    goto found;
                row.valid = 0;
                mcbt_dw_reset(&s);
                break;
            case MCBT_LNE_SET_ADDRESS: {
                unsigned size = (unsigned)(ext.end - ext.p);
                uintptr_t a = (uintptr_t)mcbt_take(&ext, size <= 8 ? size : 8);
#ifdef __APPLE__
                // Mach-O debug addresses are image-relative.
                a += u->mod->base;
#endif
                s.addr = a;
                s.op_index = 0;
                break;
            }
            case MCBT_LNE_DEFINE_FILE: {
                const char *name = mcbt_inline_string(&ext);
                if (name && u->version < 5 && u->extra_count < MCBT_DW_EXTRA_FILES)
                    u->extra[u->extra_count++] = name;
                break;
            }
            case MCBT_LNE_TCC_FUNCTION: {
                const char *name = mcbt_inline_string(&ext);
                if (name) {
                    s.func = name;
                    s.func_start = s.addr;
                    // tcc emits the function's first row just before the
                    // marker: that row already belongs to the new function.
                    if (row.valid && row.addr == s.addr) {
                        row.func = name;
                        row.func_start = s.addr;
                    }
                }
                break;
            }
            default:
                break;
            }
        } else {
            switch (op) {
            case MCBT_LNS_COPY:
                emits = 1;
                break;
            case MCBT_LNS_ADVANCE_PC:
                mcbt_dw_advance(u, &s, mcbt_uleb(&r));
                break;
            case MCBT_LNS_ADVANCE_LINE:
                s.line += mcbt_sleb(&r);
                break;
            case MCBT_LNS_SET_FILE: {
                uint64_t index = mcbt_uleb(&r);
                if (mcbt_dw_file_valid(u, index))
                    s.file = index;
                break;
            }
            case MCBT_LNS_CONST_ADD_PC:
                mcbt_dw_advance(u, &s, (255 - u->opcode_base) / u->line_range);
                break;
            case MCBT_LNS_FIXED_ADVANCE_PC:
                s.addr += (uintptr_t)mcbt_take(&r, 2);
                s.op_index = 0;
                break;
            default: {
                // Other standard opcodes: skip their ULEB128 operands.
                unsigned n = u->arg_counts[op - 1];
                while (n-- > 0)
                    mcbt_uleb(&r);
                break;
            }
            }
        }
        if (emits) {
            if (mcbt_dw_close_row(&row, &s, addr))
                goto found;
            mcbt_dw_open_row(&row, &s);
        }
    }
    return 0;

found:
    out->file = mcbt_dw_file_name(u, row.file);
    out->line = (unsigned long)row.line;
    out->func = row.func;
    out->func_len = 0;
    if (row.func) {
        while (out->func_len < 4096 && row.func[out->func_len])
            ++out->func_len;
    }
    out->func_start = row.func ? row.func_start : 0;
    return 1;
}

static int mcbt_dwarf_lookup(const struct mcbt_module *mod, uintptr_t addr, struct mcbt_place *out)
{
    const unsigned char *at = mod->lines;

    if (!at || mod->lines_end <= at)
        return 0;
    while (at < mod->lines_end) {
        struct mcbt_reader r = { at, mod->lines_end, 0 };
        struct mcbt_dw_unit u;
        uint64_t length;

        u.mod = mod;
        u.offset_size = 4;
        u.extra_count = 0;
        length = mcbt_take(&r, 4);
        if (length == 0xffffffffu) {
            u.offset_size = 8;
            length = mcbt_take(&r, 8);
        } else if (length >= 0xfffffff0u) {
            return 0; // reserved values: not a line table we can walk
        }
        if (r.bad || length > (uint64_t)(r.end - r.p))
            return 0;
        u.end = r.p + length;
        r.end = u.end;
        if (mcbt_dw_header(&r, &u) && mcbt_dw_run(&u, addr, out))
            return 1;
        at = u.end; // always moves forward: the length field itself was consumed
    }
    return 0;
}
