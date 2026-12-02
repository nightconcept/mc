// SPDX-License-Identifier: MIT OR Apache-2.0
// __store_test_coverage: writes/merges the gcov-like "<output>.tcov" report for programs built with -ftest-coverage.
//
// The compiler gives each instrumented module a byte string (all integers
// little-endian):
//   u32 name_offset, then FILE records, then a 0 byte, then the report
//   file name (NUL-terminated) at name_offset.
//   FILE  = source path (NUL-terminated), FUNC records, 0 byte.
//   FUNC  = function name (NUL-terminated), zero padding up to a multiple of
//           8 (offset from the start of the data), u64 start line, BLOCKs,
//           0 byte.
//   BLOCK = u64 descriptor (bits 0-7 = 0xFF, 8-35 first line, 36-63 last
//           line), u64 execution count.
// A generated destructor calls __store_test_coverage(data) once per module.
// The report is locked while it is merged with the previous run's counts and
// rewritten (then truncated to its new length).

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#ifdef _WIN32
#include <fcntl.h>
#include <io.h>
#include <sys/stat.h>
#include <windows.h>
#else
#include <errno.h>
#include <fcntl.h>
#include <unistd.h>
#endif

typedef unsigned long long mc_u64;

struct mc_cov_block {
    unsigned long first, last; // last is exclusive: the line the next block starts on
    mc_u64 count;
};

struct mc_cov_func {
    const char *name;
    unsigned long start_line;
    struct mc_cov_block *blocks;
    size_t nblocks, cap;
};

struct mc_cov_file {
    const char *path;
    struct mc_cov_func *funcs;
    size_t nfuncs, cap;
};

struct mc_cov {
    struct mc_cov_file *files;
    size_t nfiles, cap;
    int oom;
};

// What the previous report showed for one source line.
struct mc_prev_line {
    mc_u64 count;
    int partial;
};

// ---- small helpers -------------------------------------------------------

static mc_u64 mc_le64(const unsigned char *p)
{
    mc_u64 v = 0;
    int i;
    for (i = 7; i >= 0; --i)
        v = (v << 8) | p[i];
    return v;
}

static unsigned long mc_le32(const unsigned char *p)
{
    return (unsigned long)p[0] | (unsigned long)p[1] << 8 | (unsigned long)p[2] << 16 |
           (unsigned long)p[3] << 24;
}

// Grow *arr (elements of `size` bytes) so that one more fits.
static int mc_reserve(void **arr, size_t *cap, size_t used, size_t size)
{
    void *grown;
    size_t ncap;
    if (used < *cap)
        return 1;
    ncap = *cap ? *cap * 2 : 8;
    grown = realloc(*arr, ncap * size);
    if (!grown)
        return 0;
    *arr = grown;
    *cap = ncap;
    return 1;
}

// Unsigned decimal, independent of the C library's long long printf support.
static const char *mc_udec(mc_u64 v, char *buf, size_t size)
{
    char *p = buf + size - 1;
    *p = 0;
    do {
        *--p = (char)('0' + v % 10);
        v /= 10;
    } while (v);
    return p;
}

static double mc_percent(size_t hit, size_t total)
{
    return 100.0 * (double)hit / (double)(total ? total : 1);
}

// ---- parsing the compiler's data -------------------------------------------

static struct mc_cov_file *mc_find_file(struct mc_cov *cov, const char *path)
{
    size_t i;
    struct mc_cov_file *f;
    for (i = 0; i < cov->nfiles; ++i)
        if (strcmp(cov->files[i].path, path) == 0)
            return &cov->files[i];
    if (!mc_reserve((void **)&cov->files, &cov->cap, cov->nfiles, sizeof *f))
        return 0;
    f = &cov->files[cov->nfiles++];
    memset(f, 0, sizeof *f);
    f->path = path;
    return f;
}

static struct mc_cov_func *mc_find_func(struct mc_cov_file *file, const char *name,
                                        unsigned long start)
{
    size_t i;
    struct mc_cov_func *fn;
    for (i = 0; i < file->nfuncs; ++i)
        if (strcmp(file->funcs[i].name, name) == 0)
            return &file->funcs[i];
    if (!mc_reserve((void **)&file->funcs, &file->cap, file->nfuncs, sizeof *fn))
        return 0;
    fn = &file->funcs[file->nfuncs++];
    memset(fn, 0, sizeof *fn);
    fn->name = name;
    fn->start_line = start;
    return fn;
}

static void mc_parse(struct mc_cov *cov, const unsigned char *data)
{
    size_t pos = 4;
    while (data[pos]) {
        const char *path = (const char *)data + pos;
        struct mc_cov_file *file = mc_find_file(cov, path);
        if (!file) {
            cov->oom = 1;
            return;
        }
        pos += strlen(path) + 1;
        while (data[pos]) {
            const char *name = (const char *)data + pos;
            struct mc_cov_func *fn;
            unsigned long start;
            pos += strlen(name) + 1;
            pos = (pos + 7) & ~(size_t)7;
            start = (unsigned long)mc_le64(data + pos);
            pos += 8;
            fn = mc_find_func(file, name, start);
            if (!fn) {
                cov->oom = 1;
                return;
            }
            if (start < fn->start_line)
                fn->start_line = start;
            while (data[pos]) {
                mc_u64 desc = mc_le64(data + pos);
                struct mc_cov_block *b;
                if (!mc_reserve((void **)&fn->blocks, &fn->cap, fn->nblocks, sizeof *b)) {
                    cov->oom = 1;
                    return;
                }
                b = &fn->blocks[fn->nblocks++];
                b->first = (unsigned long)((desc >> 8) & 0xfffffffull);
                b->last = (unsigned long)((desc >> 36) & 0xfffffffull);
                b->count = mc_le64(data + pos + 8);
                pos += 16;
            }
            ++pos; // end of blocks
        }
        ++pos; // end of functions
    }
}

static int mc_cmp_func(const void *a, const void *b)
{
    const struct mc_cov_func *x = a, *y = b;
    return x->start_line < y->start_line ? -1 : x->start_line > y->start_line;
}

static int mc_cmp_block(const void *a, const void *b)
{
    const struct mc_cov_block *x = a, *y = b;
    if (x->first != y->first)
        return x->first < y->first ? -1 : 1;
    // Same first line: larger counts first.
    return x->count > y->count ? -1 : x->count < y->count;
}

static void mc_sort(struct mc_cov *cov)
{
    size_t i, j;
    for (i = 0; i < cov->nfiles; ++i) {
        struct mc_cov_file *f = &cov->files[i];
        qsort(f->funcs, f->nfuncs, sizeof *f->funcs, mc_cmp_func);
        for (j = 0; j < f->nfuncs; ++j)
            qsort(f->funcs[j].blocks, f->funcs[j].nblocks, sizeof(struct mc_cov_block),
                  mc_cmp_block);
    }
}

// ---- the previous report ---------------------------------------------------

// Splits text into lines in place (newline -> 0, carriage return dropped).
// Returns the start of the next line or 0 at the end.
static char *mc_next_line(char **cursor)
{
    char *line = *cursor, *nl;
    size_t len;
    if (!line || !*line)
        return 0;
    nl = strchr(line, '\n');
    if (nl) {
        *nl = 0;
        *cursor = nl + 1;
    } else {
        *cursor = line + strlen(line);
    }
    len = strlen(line);
    if (len && line[len - 1] == '\r')
        line[len - 1] = 0;
    return line;
}

// Parses "<count>:<line>:<text>"; returns the text, or 0 for a malformed line.
static char *mc_split_report_line(char *line, char **count, long *lineno)
{
    char *c1 = strchr(line, ':'), *c2;
    if (!c1)
        return 0;
    c2 = strchr(c1 + 1, ':');
    if (!c2)
        return 0;
    *c1 = 0;
    *c2 = 0;
    while (*line == ' ')
        ++line;
    *count = line;
    *lineno = strtol(c1 + 1, 0, 10);
    return c2 + 1;
}

// The previous report's text and its run count (0: none usable).
struct mc_prev {
    char *text;
    unsigned long runs;
};

static void mc_prev_load(struct mc_prev *prev, FILE *fp)
{
    long size;
    char *nl, *runs;

    prev->text = 0;
    prev->runs = 0;
    if (fseek(fp, 0, SEEK_END) != 0 || (size = ftell(fp)) <= 0 || fseek(fp, 0, SEEK_SET) != 0)
        return;
    prev->text = malloc((size_t)size + 1);
    if (!prev->text)
        return;
    size = (long)fread(prev->text, 1, (size_t)size, fp);
    prev->text[size] = 0;
    // The first line is "        -:    0:Runs:<n>".
    nl = strchr(prev->text, '\n');
    runs = strstr(prev->text, ":Runs:");
    if (runs && (!nl || runs < nl))
        prev->runs = strtoul(runs + 6, 0, 10);
    if (!prev->runs) {
        free(prev->text);
        prev->text = 0;
    }
}

// Collects the line counts of the ordinal-th File: section when its path
// equals `path`. lines[n] (n < nlines) receives line n's previous count.
static int mc_prev_file(const struct mc_prev *prev, size_t ordinal, const char *path,
                        struct mc_prev_line *lines, unsigned long nlines)
{
    char *copy, *cursor, *line, *count, *text;
    long lineno;
    size_t seen = 0;
    int in_section = 0, matched = 0;

    if (!prev->text)
        return 0;
    copy = malloc(strlen(prev->text) + 1);
    if (!copy)
        return 0;
    strcpy(copy, prev->text);
    cursor = copy;
    while ((line = mc_next_line(&cursor)) != 0) {
        text = mc_split_report_line(line, &count, &lineno);
        if (!text)
            continue;
        if (lineno == 0) {
            if (strncmp(text, "File:", 5) == 0) {
                if (in_section)
                    break;
                if (seen++ == ordinal) {
                    char *end = strstr(text + 5, " Functions:");
                    if (end)
                        *end = 0;
                    if (strcmp(text + 5, path) != 0)
                        break;
                    in_section = matched = 1;
                }
            }
            continue;
        }
        if (!in_section || lineno < 0 || (unsigned long)lineno >= nlines)
            continue;
        if (count[0] == '-' || count[0] == '#')
            continue; // contributed nothing
        lines[lineno].count = strtoull(count, 0, 10);
        lines[lineno].partial = strchr(count, '*') != 0;
    }
    free(copy);
    return matched;
}

// Adds the previous run's counts to this run's blocks of one file.
static void mc_merge_file(struct mc_cov_file *file, const struct mc_prev_line *lines,
                          unsigned long nlines)
{
    size_t i, j, k;
    for (i = 0; i < file->nfuncs; ++i) {
        struct mc_cov_func *fn = &file->funcs[i];
        for (j = 0; j < fn->nblocks; j = k) {
            unsigned long first = fn->blocks[j].first;
            size_t best = j;
            // Blocks sharing a first line (sorted: largest count first).
            for (k = j; k < fn->nblocks && fn->blocks[k].first == first; ++k)
                if (fn->blocks[k].count > fn->blocks[best].count)
                    best = k;
            if (first >= nlines || !lines[first].count)
                continue;
            if (lines[first].partial) {
                fn->blocks[best].count += lines[first].count;
            } else {
                size_t m;
                for (m = j; m < k; ++m)
                    fn->blocks[m].count += lines[first].count;
            }
        }
    }
}

// ---- writing the report ----------------------------------------------------

// Reads one line (with its newline, if any) into a growing buffer.
static long mc_read_line(FILE *fp, char **buf, size_t *cap)
{
    size_t len = 0;
    int c;
    while ((c = fgetc(fp)) != EOF) {
        if (len + 2 > *cap) {
            size_t ncap = *cap ? *cap * 2 : 256;
            char *grown = realloc(*buf, ncap);
            if (!grown)
                return -1;
            *buf = grown;
            *cap = ncap;
        }
        (*buf)[len++] = (char)c;
        if (c == '\n')
            break;
    }
    if (len == 0)
        return -1;
    (*buf)[len] = 0;
    return (long)len;
}

static void mc_put_header(FILE *out, const char *text)
{
    fprintf(out, "%9s:%5d:%s\n", "-", 0, text);
}

static void mc_put_source(FILE *out, const char *countfield, unsigned long lineno,
                          const char *text, long len)
{
    fprintf(out, "%9s:%5lu:", countfield, lineno);
    fwrite(text, 1, (size_t)len, out);
    if (len == 0 || text[len - 1] != '\n')
        fputc('\n', out);
}

static size_t mc_hits(const struct mc_cov_func *fn)
{
    size_t i, hit = 0;
    for (i = 0; i < fn->nblocks; ++i)
        if (fn->blocks[i].count)
            ++hit;
    return hit;
}

// Display state of one source line.
struct mc_line_view {
    int covered; // 0 = no block ("-")
    mc_u64 count;
    int partial;
};

static unsigned long mc_max_line(const struct mc_cov_file *file)
{
    unsigned long max = 0;
    size_t i, j;
    for (i = 0; i < file->nfuncs; ++i) {
        if (file->funcs[i].start_line > max)
            max = file->funcs[i].start_line;
        for (j = 0; j < file->funcs[i].nblocks; ++j) {
            if (file->funcs[i].blocks[j].first > max)
                max = file->funcs[i].blocks[j].first;
            if (file->funcs[i].blocks[j].last > max)
                max = file->funcs[i].blocks[j].last;
        }
    }
    return max;
}

// Fills view[1..nlines-1] from the blocks: blocks starting on the same line
// form a group covering first .. max(last)-1 (just `first` when last <= first).
static void mc_build_view(const struct mc_cov_file *file, struct mc_line_view *view,
                          unsigned long nlines)
{
    size_t i, j, k;
    for (i = 0; i < file->nfuncs; ++i) {
        const struct mc_cov_func *fn = &file->funcs[i];
        for (j = 0; j < fn->nblocks; j = k) {
            unsigned long first = fn->blocks[j].first, end = 0, line;
            mc_u64 max = 0;
            int zero = 0;
            for (k = j; k < fn->nblocks && fn->blocks[k].first == first; ++k) {
                if (fn->blocks[k].last > end)
                    end = fn->blocks[k].last;
                if (fn->blocks[k].count > max)
                    max = fn->blocks[k].count;
                if (!fn->blocks[k].count)
                    zero = 1;
            }
            if (end <= first)
                end = first + 1;
            for (line = first; line < end && line < nlines; ++line) {
                view[line].covered = 1;
                view[line].count = max;
                view[line].partial = zero && max;
            }
        }
    }
}

static void mc_write_file(FILE *out, const struct mc_cov_file *file, FILE *src,
                          const struct mc_line_view *view, unsigned long nlines)
{
    char buf[64], field[32], *text = 0;
    size_t cap = 0, i, hit = 0, total = 0, next_fn = 0;
    unsigned long lineno = 0;
    long len;

    for (i = 0; i < file->nfuncs; ++i) {
        hit += mc_hits(&file->funcs[i]);
        total += file->funcs[i].nblocks;
    }
    fprintf(out, "%9s:%5d:File:%s Functions:%lu %.2f%%\n", "-", 0, file->path,
            (unsigned long)file->nfuncs, mc_percent(hit, total));

    while ((len = mc_read_line(src, &text, &cap)) >= 0) {
        ++lineno;
        while (next_fn < file->nfuncs && file->funcs[next_fn].start_line <= lineno) {
            const struct mc_cov_func *fn = &file->funcs[next_fn++];
            fprintf(out, "%9s:%5d:Function:%s %.2f%%\n", "-", 0, fn->name,
                    mc_percent(mc_hits(fn), fn->nblocks));
        }
        if (lineno >= nlines || !view[lineno].covered) {
            strcpy(field, "-");
        } else if (!view[lineno].count) {
            strcpy(field, "#####");
        } else if (view[lineno].partial) {
            sprintf(field, "%8s*", mc_udec(view[lineno].count, buf, sizeof buf));
        } else {
            strcpy(field, mc_udec(view[lineno].count, buf, sizeof buf));
        }
        mc_put_source(out, field, lineno, text, len);
    }
    free(text);
}

// ---- locking ---------------------------------------------------------------

// Opens (creating if needed) and exclusively locks the report file.
static FILE *mc_open_locked(const char *name)
{
#ifdef _WIN32
    OVERLAPPED ov;
    HANDLE h;
    FILE *fp;
    int fd = _open(name, _O_RDWR | _O_CREAT | _O_BINARY, _S_IREAD | _S_IWRITE);
    if (fd < 0)
        return 0;
    h = (HANDLE)_get_osfhandle(fd);
    memset(&ov, 0, sizeof ov);
    if (h == INVALID_HANDLE_VALUE ||
        !LockFileEx(h, LOCKFILE_EXCLUSIVE_LOCK, 0, 0xffffffffu, 0xffffffffu, &ov)) {
        _close(fd);
        return 0;
    }
    fp = _fdopen(fd, "r+b");
    if (!fp)
        _close(fd);
    return fp;
#else
    struct flock lk;
    FILE *fp;
    int fd = open(name, O_RDWR | O_CREAT, 0644);
    if (fd < 0)
        return 0;
    memset(&lk, 0, sizeof lk);
    lk.l_type = F_WRLCK;
    lk.l_whence = SEEK_SET;
    lk.l_start = 0;
    lk.l_len = 0; // whole file
    while (fcntl(fd, F_SETLKW, &lk) == -1) {
        if (errno != EINTR) {
            close(fd);
            return 0;
        }
    }
    fp = fdopen(fd, "r+");
    if (!fp)
        close(fd);
    return fp;
#endif
}

static void mc_truncate(FILE *fp)
{
    long end;
    fflush(fp);
    end = ftell(fp);
    if (end < 0)
        return;
#ifdef _WIN32
    _chsize(_fileno(fp), end);
#else
    if (ftruncate(fileno(fp), (off_t)end) != 0) {
        // Stale trailing text is harmless enough; nothing else to do.
    }
#endif
}

// ---- entry point -----------------------------------------------------------

static void mc_free(struct mc_cov *cov)
{
    size_t i, j;
    for (i = 0; i < cov->nfiles; ++i) {
        for (j = 0; j < cov->files[i].nfuncs; ++j)
            free(cov->files[i].funcs[j].blocks);
        free(cov->files[i].funcs);
    }
    free(cov->files);
}

void __store_test_coverage(unsigned char *data)
{
    const char *name = (const char *)data + mc_le32(data);
    struct mc_cov cov;
    struct mc_prev prev;
    FILE *out;
    size_t i, j, hit = 0, total = 0, nfuncs = 0, section = 0;
    char line[64];
    FILE **srcs;

    out = mc_open_locked(name);
    if (!out) {
        fprintf(stderr, "Cannot create coverage file: %s\n", name);
        return;
    }

    memset(&cov, 0, sizeof cov);
    mc_parse(&cov, data);
    if (cov.oom) {
        fprintf(stderr, "tcov: out of memory, %s not written\n", name);
        mc_free(&cov);
        fclose(out);
        return;
    }
    mc_sort(&cov);
    mc_prev_load(&prev, out);

    // Sources that cannot be read are left out of the report; the previous
    // report's File: sections therefore line up with the readable files.
    srcs = calloc(cov.nfiles ? cov.nfiles : 1, sizeof *srcs);
    if (!srcs) {
        fprintf(stderr, "tcov: out of memory, %s not written\n", name);
        free(prev.text);
        mc_free(&cov);
        fclose(out);
        return;
    }
    for (i = 0; i < cov.nfiles; ++i) {
        struct mc_cov_file *file = &cov.files[i];
        unsigned long nlines = mc_max_line(file) + 2;
        struct mc_prev_line *old;
        srcs[i] = fopen(file->path, "rb");
        if (!srcs[i])
            continue;
        old = calloc(nlines, sizeof *old);
        if (old && mc_prev_file(&prev, section, file->path, old, nlines))
            mc_merge_file(file, old, nlines);
        free(old);
        ++section;
    }

    for (i = 0; i < cov.nfiles; ++i) {
        nfuncs += cov.files[i].nfuncs;
        for (j = 0; j < cov.files[i].nfuncs; ++j) {
            hit += mc_hits(&cov.files[i].funcs[j]);
            total += cov.files[i].funcs[j].nblocks;
        }
    }

    rewind(out);
    sprintf(line, "Runs:%lu", prev.runs + 1);
    mc_put_header(out, line);
    fprintf(out, "%9s:%5d:All:%s Files:%lu Functions:%lu %.2f%%\n", "-", 0, name,
            (unsigned long)cov.nfiles, (unsigned long)nfuncs, mc_percent(hit, total));

    for (i = 0; i < cov.nfiles; ++i) {
        struct mc_cov_file *file = &cov.files[i];
        unsigned long nlines = mc_max_line(file) + 2;
        struct mc_line_view *view;
        if (!srcs[i])
            continue;
        view = calloc(nlines, sizeof *view);
        if (!view) {
            fprintf(stderr, "tcov: out of memory writing %s\n", name);
        } else {
            mc_build_view(file, view, nlines);
            mc_write_file(out, file, srcs[i], view, nlines);
            free(view);
        }
        fclose(srcs[i]);
    }
    free(srcs);

    mc_truncate(out);
    fclose(out);
    free(prev.text);
    mc_free(&cov);
}
