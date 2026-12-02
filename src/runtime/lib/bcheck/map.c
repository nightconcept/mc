// SPDX-License-Identifier: MIT OR Apache-2.0
// Region map of the bounds checker: an AVL tree keyed by start address, and its record pool (included by bcheck.c only).
//
// Live regions never overlap, so the region holding an address is the one
// with the greatest start not above it (bc_floor). The tree is a textbook
// height-balanced binary search tree (Adelson-Velsky and Landis, 1962; see
// e.g. Knuth, TAOCP vol. 3, 6.2.3), so every operation is O(log n) worst
// case; rebalancing stops at the first subtree whose height is unchanged.
// The records are also chained in address order, and bc_floor starts from
// the record it found last: programs tend to touch neighbouring objects one
// after another (walking a list or array of blocks, freeing them in order),
// and those lookups then cost a step or two instead of a descent.
// Records come from slabs taken from the real allocator and are recycled
// through a free list, so lookups never allocate.
//
// Every function here expects the caller to hold the checker lock.

struct bc_region {
    uintptr_t lo;                // first byte
    size_t len;                  // size in bytes (may be 0)
    struct bc_region *kid[2];    // subtrees with lower / higher starts
    struct bc_region *prev;      // neighbours in address order
    struct bc_region *next;
    uintptr_t frame;             // BC_BLOCK: frame pointer of the owning function
    unsigned char height;        // of the subtree rooted here (leaf = 1)
    unsigned char kind;          // BC_GLOBAL ...
    unsigned char freed;         // heap block waiting in the quarantine
};

#define BC_SLAB_RECORDS 1024

struct bc_slab {
    struct bc_slab *next;
    struct bc_region records[BC_SLAB_RECORDS];
};

static struct bc_region *bc_root;
static struct bc_region *bc_lowest; // first record in address order
static struct bc_region *bc_hint;   // last bc_floor result (a live record) or 0
static struct bc_region *bc_spare; // recycled records, chained through kid[0]
static struct bc_slab *bc_slabs;

// Bumped whenever a region disappears or changes state, which invalidates
// every thread's lookup cache (bcheck.c). Additions need no bump: a cached
// region keeps its meaning until it is removed or freed.
static volatile unsigned long bc_epoch = 1;

static struct bc_region *bc_record_new(void)
{
    struct bc_region *r;

    if (!bc_spare) {
        struct bc_slab *slab = (struct bc_slab *)bc_real_malloc(sizeof *slab);
        unsigned i;
        if (!slab)
            bc_die("out of memory for region records");
        slab->next = bc_slabs;
        bc_slabs = slab;
        for (i = 0; i < BC_SLAB_RECORDS; ++i) {
            slab->records[i].kid[0] = bc_spare;
            bc_spare = &slab->records[i];
        }
    }
    r = bc_spare;
    bc_spare = r->kid[0];
    memset(r, 0, sizeof *r);
    return r;
}

static void bc_record_drop(struct bc_region *r)
{
    r->kid[0] = bc_spare;
    bc_spare = r;
}

// Forget every region and give the slabs back (end of the program).
static void bc_map_clear(void)
{
    while (bc_slabs) {
        struct bc_slab *next = bc_slabs->next;
        bc_real_free(bc_slabs);
        bc_slabs = next;
    }
    bc_root = 0;
    bc_lowest = 0;
    bc_hint = 0;
    bc_spare = 0;
    ++bc_epoch;
}

// Macros, not functions: tcc does not inline and these run on every level.
#define bc_height(r) ((r) ? (int)(r)->height : 0)

#define bc_measure(r)                                                                               \
    do {                                                                                            \
        int bc_a_ = bc_height((r)->kid[0]), bc_b_ = bc_height((r)->kid[1]);                         \
        (r)->height = (unsigned char)(1 + (bc_a_ > bc_b_ ? bc_a_ : bc_b_));                         \
    } while (0)

// Rotation: r moves down to side `down`, its child on the other side takes
// its place. Returns the new subtree root.
static struct bc_region *bc_rotate(struct bc_region *r, int down)
{
    struct bc_region *up = r->kid[!down];

    r->kid[!down] = up->kid[down];
    up->kid[down] = r;
    bc_measure(r);
    bc_measure(up);
    return up;
}

// Restore the AVL invariant at r (its subtrees already satisfy it and differ
// in height by at most 2).
static struct bc_region *bc_rebalance(struct bc_region *r)
{
    int lean = bc_height(r->kid[0]) - bc_height(r->kid[1]);

    if (lean > 1) {
        struct bc_region *l = r->kid[0];
        if (bc_height(l->kid[1]) > bc_height(l->kid[0]))
            r->kid[0] = bc_rotate(l, 0);
        return bc_rotate(r, 1);
    }
    if (lean < -1) {
        struct bc_region *h = r->kid[1];
        if (bc_height(h->kid[0]) > bc_height(h->kid[1]))
            r->kid[1] = bc_rotate(h, 1);
        return bc_rotate(r, 0);
    }
    bc_measure(r);
    return r;
}

// Insert a record whose start is not in the tree yet. Iterative: the links
// walked down are kept, then rebalanced upwards until a subtree keeps its
// height (an AVL tree of 2^64 records is under 96 levels deep).
static void bc_tree_insert(struct bc_region *r)
{
    struct bc_region **path[96], **link = &bc_root;
    int n = 0;

    while (*link) {
        path[n++] = link;
        link = &(*link)->kid[r->lo >= (*link)->lo];
    }
    r->kid[0] = r->kid[1] = 0;
    r->height = 1;
    *link = r;
    while (n > 0) {
        struct bc_region **up = path[--n];
        int before = (*up)->height;
        *up = bc_rebalance(*up);
        if ((*up)->height == before)
            break;
    }
}

// Unhook the leftmost record of t into *least; returns the remaining tree.
static struct bc_region *bc_tree_take_least(struct bc_region *t, struct bc_region **least)
{
    int before;

    if (!t->kid[0]) {
        *least = t;
        return t->kid[1];
    }
    before = bc_height(t->kid[0]);
    t->kid[0] = bc_tree_take_least(t->kid[0], least);
    if (bc_height(t->kid[0]) == before)
        return t;
    return bc_rebalance(t);
}

// Unhook the record that starts at lo (if any) into *gone.
static struct bc_region *bc_tree_remove(struct bc_region *t, uintptr_t lo, struct bc_region **gone)
{
    struct bc_region *heir, *rest;

    if (!t)
        return 0;
    if (lo != t->lo) {
        int side = lo > t->lo, before = bc_height(t->kid[side]);
        t->kid[side] = bc_tree_remove(t->kid[side], lo, gone);
        if (bc_height(t->kid[side]) == before)
            return t;
        return bc_rebalance(t);
    }
    *gone = t;
    if (!t->kid[0])
        return t->kid[1];
    if (!t->kid[1])
        return t->kid[0];
    rest = bc_tree_take_least(t->kid[1], &heir);
    heir->kid[0] = t->kid[0];
    heir->kid[1] = rest;
    return bc_rebalance(heir);
}

// The region with the greatest start <= a, or 0: first within two steps
// of the last answer, else down the tree.
static struct bc_region *bc_floor(uintptr_t a)
{
    struct bc_region *t = bc_hint, *best = 0;

    if (t) {
        if (t->lo <= a) {
            if (!t->next || t->next->lo > a)
                return t;
            t = t->next;
            if (!t->next || t->next->lo > a)
                return bc_hint = t;
        } else {
            t = t->prev;
            if (!t || t->lo <= a)
                return t ? (bc_hint = t) : 0; // no prev: a is below every region
            t = t->prev;
            if (!t || t->lo <= a)
                return t ? (bc_hint = t) : 0;
        }
    }
    t = bc_root;
    while (t) {
        if (t->lo <= a) {
            best = t;
            t = t->kid[1];
        } else {
            t = t->kid[0];
        }
    }
    if (best)
        bc_hint = best;
    return best;
}

// The region that starts exactly at a, or 0.
static struct bc_region *bc_at(uintptr_t a)
{
    struct bc_region *r = bc_floor(a);
    return r && r->lo == a ? r : 0;
}

static void bc_remove(struct bc_region *r)
{
    struct bc_region *gone = 0;

    bc_root = bc_tree_remove(bc_root, r->lo, &gone);
    if (gone) {
        if (gone->prev)
            gone->prev->next = gone->next;
        else
            bc_lowest = gone->next;
        if (gone->next)
            gone->next->prev = gone->prev;
        if (bc_hint == gone)
            bc_hint = gone->prev ? gone->prev : gone->next;
        bc_record_drop(gone);
    }
    ++bc_epoch;
}

static int bc_is_stack_kind(int kind)
{
    return kind == BC_LOCAL || kind == BC_BLOCK;
}

static int bc_is_heap_kind(int kind)
{
    return kind >= BC_MALLOC && kind <= BC_STRDUP;
}

// Stack space an alloca/VLA block of `len` bytes really occupies: the
// helpers allocate len + 1 bytes rounded up to 16 (50 sec. 2.3).
static uintptr_t bc_block_extent(size_t len)
{
    return ((uintptr_t)len + 16) & ~(uintptr_t)15;
}

static uintptr_t bc_span(const struct bc_region *r)
{
    return r->len ? r->len : 1;
}

// Before a stack object is registered at [lo, lo + span): its memory is in
// use again now, so any stack region still covering it belongs to a frame
// that is gone (left by siglongjmp, pthread_exit, ...). Drop those, and, for
// a new alloca/VLA block (`frame` non-zero, `extent` its allocated size),
// the blocks of the same frame whose allocated space it reuses (a VLA
// declared in a loop gets the same stack every iteration, 51 sec. 6.2).
static unsigned bc_sweep_stack(uintptr_t lo, uintptr_t span, uintptr_t frame, uintptr_t extent)
{
    uintptr_t reach = extent > span ? extent : span;
    uintptr_t key = lo + reach - 1;
    unsigned dropped = 0;

    struct bc_region *r = bc_floor(key), *below;

    for (; r; r = below) {
        uintptr_t start;
        int stale = 0;

        // Regions are disjoint and ordered, so once one ends (with a margin
        // for block rounding) below lo, nothing further down can reach it.
        if (r->lo + bc_span(r) + 16 <= lo)
            break;
        below = r->prev;
        start = r->lo;
        if (bc_is_stack_kind(r->kind)) {
            if (start < lo + span && lo < start + bc_span(r))
                stale = 1;
            else if (frame && r->kind == BC_BLOCK && r->frame == frame && start < lo + extent &&
                     lo < start + bc_block_extent(r->len))
                stale = 1;
        }
        if (stale) {
            if (r->kind == BC_BLOCK)
                ++dropped;
            bc_remove(r);
        }
        if (start == 0)
            break;
    }
    return dropped;
}

// Register [lo, lo + len). Returns the record, or 0 when the start lies in
// a region that stays (an existing object keeps its region).
static struct bc_region *bc_add(uintptr_t lo, size_t len, int kind, uintptr_t frame)
{
    struct bc_region *r, *before;

    if (bc_is_stack_kind(kind))
        bc_sweep_stack(lo, len ? len : 1, kind == BC_BLOCK ? frame : 0,
                       kind == BC_BLOCK ? bc_block_extent(len) : 0);
    before = bc_floor(lo);
    if (before && (before->lo == lo || lo - before->lo < before->len))
        return 0;
    r = bc_record_new();
    r->lo = lo;
    r->len = len;
    r->kind = (unsigned char)kind;
    r->frame = frame;
    bc_tree_insert(r);
    // Chain it after the region below it (the floor just found).
    r->prev = before;
    r->next = before ? before->next : bc_lowest;
    if (r->next)
        r->next->prev = r;
    if (before)
        before->next = r;
    else
        bc_lowest = r;
    bc_hint = r;
    return r;
}

// Remove the regions of the given kinds (bit mask of 1 << kind) whose start
// lies in [lo, hi]. Returns how many alloca/VLA blocks went.
static unsigned bc_remove_range(uintptr_t lo, uintptr_t hi, unsigned kinds)
{
    unsigned blocks = 0;
    struct bc_region *r = bc_floor(hi), *below;

    for (; r && r->lo >= lo; r = below) {
        below = r->prev;
        if (kinds & (1u << r->kind)) {
            if (r->kind == BC_BLOCK)
                ++blocks;
            bc_remove(r);
        }
    }
    return blocks;
}

// In-order walk (used at exit for the leak listing).
static void bc_each(struct bc_region *t, void (*visit)(struct bc_region *r))
{
    while (t) {
        bc_each(t->kid[0], visit);
        visit(t);
        t = t->kid[1];
    }
}
