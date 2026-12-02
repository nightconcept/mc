//! Portable polling file watcher shared by `mc test --watch` and
//! `mc run --watch`. No inotify/ReadDirectoryChangesW/kqueue: each poll
//! stats the watched files and compares their paths, sizes, and
//! modification times with the previous snapshot. A project of a few
//! hundred files costs a millisecond or two per poll.

const std = @import("std");
const Io = std.Io;
const cli = @import("mc.zig");

/// How often callers poll, and how long the tree has to stay still before
/// a change counts (editors often write a file in several steps).
pub const poll_interval: Io.Duration = .fromMilliseconds(300);
pub const settle_interval: Io.Duration = .fromMilliseconds(150);

/// What to watch.
pub const Spec = struct {
    /// Walked recursively for `.c`/`.h` files (skipping hidden directories,
    /// `node_modules`, and its own `bin/`), plus `mc.toml`/`mc.lock` at its
    /// top. Paths are shown relative to it, with `/`.
    project_root: ?[]const u8 = null,
    /// More directories walked recursively for `.c`/`.h` files, such as
    /// include dirs outside the project. Paths are shown in full.
    dirs: []const []const u8 = &.{},
    /// Single files, shown as given. A missing file is simply absent from
    /// the snapshot, so creating it later counts as a change.
    files: []const []const u8 = &.{},
};

pub const Entry = struct {
    /// Display path: what `[mc] restarting (<path> changed)` shows.
    path: []const u8,
    size: u64,
    mtime: i96,
};

/// Every watched file at one moment, sorted by path.
pub const Snapshot = struct {
    arena: std.heap.ArenaAllocator,
    entries: []const Entry,

    pub fn take(gpa: std.mem.Allocator, io: Io, spec: Spec) !Snapshot {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        errdefer arena.deinit();
        const a = arena.allocator();
        var list: std.ArrayList(Entry) = .empty;
        if (spec.project_root) |root| try walk(a, io, root, null, &list);
        for (spec.dirs) |dir| try walk(a, io, dir, dir, &list);
        for (spec.files) |file| {
            const st = Io.Dir.cwd().statFile(io, file, .{}) catch continue;
            if (st.kind != .file) continue;
            try list.append(a, .{ .path = file, .size = st.size, .mtime = st.mtime.nanoseconds });
        }
        std.mem.sort(Entry, list.items, {}, lessThan);
        return .{ .arena = arena, .entries = dedupe(list.items) };
    }

    pub fn deinit(self: *Snapshot) void {
        self.arena.deinit();
    }
};

/// Whether a file is one a watch reacts to: C sources and headers anywhere,
/// and the manifest and lock at the top of the project.
pub fn isWatchedFile(basename: []const u8, at_project_top: bool) bool {
    if (std.mem.endsWith(u8, basename, ".c") or std.mem.endsWith(u8, basename, ".h")) return true;
    return at_project_top and (std.mem.eql(u8, basename, "mc.toml") or std.mem.eql(u8, basename, "mc.lock"));
}

/// Walk `dir` for watched files. `shown_prefix` null: show paths relative
/// to `dir` (the project root); otherwise join them onto it.
fn walk(a: std.mem.Allocator, io: Io, dir_path: []const u8, shown_prefix: ?[]const u8, out: *std.ArrayList(Entry)) !void {
    var dir = Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true }) catch return;
    defer dir.close(io);
    var walker = try dir.walkSelectively(a);
    defer walker.deinit();
    const is_project = shown_prefix == null;
    while (walker.next(io) catch null) |entry| {
        switch (entry.kind) {
            .directory => if (!cli.skipSourceDir(entry.basename, is_project and entry.depth() == 1)) try walker.enter(io, entry),
            .file => {
                if (!isWatchedFile(entry.basename, is_project and entry.depth() == 1)) continue;
                const st = entry.dir.statFile(io, entry.basename, .{}) catch continue;
                const path = if (shown_prefix) |p|
                    try std.fs.path.join(a, &.{ p, entry.path })
                else blk: {
                    const rel = try a.dupe(u8, entry.path);
                    std.mem.replaceScalar(u8, rel, '\\', '/');
                    break :blk rel;
                };
                try out.append(a, .{ .path = path, .size = st.size, .mtime = st.mtime.nanoseconds });
            },
            else => {},
        }
    }
}

fn lessThan(_: void, x: Entry, y: Entry) bool {
    return std.mem.lessThan(u8, x.path, y.path);
}

/// Drop repeated paths from a sorted list (a file reached two ways).
fn dedupe(entries: []Entry) []Entry {
    if (entries.len == 0) return entries;
    var n: usize = 1;
    for (entries[1..]) |item| {
        if (std.mem.eql(u8, item.path, entries[n - 1].path)) continue;
        entries[n] = item;
        n += 1;
    }
    return entries[0..n];
}

/// The first path, in sorted order, that was added, removed, or modified
/// between two snapshots' entries; null when they match.
pub fn firstChange(old: []const Entry, new: []const Entry) ?[]const u8 {
    var i: usize = 0;
    var j: usize = 0;
    while (i < old.len and j < new.len) {
        switch (std.mem.order(u8, old[i].path, new[j].path)) {
            .lt => return old[i].path,
            .gt => return new[j].path,
            .eq => {
                if (old[i].size != new[j].size or old[i].mtime != new[j].mtime) return new[j].path;
                i += 1;
                j += 1;
            },
        }
    }
    if (i < old.len) return old[i].path;
    if (j < new.len) return new[j].path;
    return null;
}

/// A baseline snapshot plus the polling logic around it.
pub const Watcher = struct {
    gpa: std.mem.Allocator,
    spec: Spec,
    baseline: Snapshot,
    /// The path the last `poll` reported, owned until the next one.
    changed: ?[]u8 = null,

    pub fn init(gpa: std.mem.Allocator, io: Io, spec: Spec) !Watcher {
        return .{ .gpa = gpa, .spec = spec, .baseline = try .take(gpa, io, spec) };
    }

    pub fn deinit(self: *Watcher) void {
        self.baseline.deinit();
        if (self.changed) |c| self.gpa.free(c);
    }

    /// Watch a new set of files from now on (the spec's memory must outlive
    /// the watcher's use of it).
    pub fn reset(self: *Watcher, io: Io, spec: Spec) !void {
        const next: Snapshot = try .take(self.gpa, io, spec);
        self.baseline.deinit();
        self.baseline = next;
        self.spec = spec;
    }

    /// One poll. When something differs from the baseline, waits until the
    /// tree has been still for `settle_interval`, makes that state the new
    /// baseline, and returns the first changed path (valid until the next
    /// `poll` that reports a change). Null when nothing changed.
    pub fn poll(self: *Watcher, io: Io) !?[]const u8 {
        var now: Snapshot = try .take(self.gpa, io, self.spec);
        const first = firstChange(self.baseline.entries, now.entries) orelse {
            now.deinit();
            return null;
        };
        const path = try self.gpa.dupe(u8, first);
        errdefer self.gpa.free(path);
        while (true) {
            try io.sleep(settle_interval, .awake);
            const settled = Snapshot.take(self.gpa, io, self.spec) catch |err| {
                now.deinit();
                return err;
            };
            const still = firstChange(now.entries, settled.entries) == null;
            now.deinit();
            now = settled;
            if (still) break;
        }
        self.baseline.deinit();
        self.baseline = now;
        if (self.changed) |c| self.gpa.free(c);
        self.changed = path;
        return path;
    }

    /// Block until `poll` reports a change; returns the changed path.
    pub fn wait(self: *Watcher, io: Io) ![]const u8 {
        while (true) {
            if (try self.poll(io)) |path| return path;
            try io.sleep(poll_interval, .awake);
        }
    }
};

// ---------------------------------------------------------------- tests

fn e(path: []const u8, size: u64, mtime: i96) Entry {
    return .{ .path = path, .size = size, .mtime = mtime };
}

test "firstChange reports added, removed, and modified files" {
    const base = [_]Entry{ e("a.c", 1, 10), e("inc/b.h", 2, 20), e("mc.toml", 3, 30) };
    try std.testing.expectEqual(@as(?[]const u8, null), firstChange(&base, &base));
    try std.testing.expectEqual(@as(?[]const u8, null), firstChange(&.{}, &.{}));

    const touched = [_]Entry{ e("a.c", 1, 10), e("inc/b.h", 2, 21), e("mc.toml", 3, 30) };
    try std.testing.expectEqualStrings("inc/b.h", firstChange(&base, &touched).?);
    const grown = [_]Entry{ e("a.c", 5, 10), e("inc/b.h", 2, 20), e("mc.toml", 3, 30) };
    try std.testing.expectEqualStrings("a.c", firstChange(&base, &grown).?);
    const removed = [_]Entry{ e("a.c", 1, 10), e("mc.toml", 3, 30) };
    try std.testing.expectEqualStrings("inc/b.h", firstChange(&base, &removed).?);
    const added = [_]Entry{ e("a.c", 1, 10), e("inc/b.h", 2, 20), e("mc.lock", 9, 90), e("mc.toml", 3, 30) };
    try std.testing.expectEqualStrings("mc.lock", firstChange(&base, &added).?);
    try std.testing.expectEqualStrings("mc.toml", firstChange(&base, base[0..2]).?);
    try std.testing.expectEqualStrings("a.c", firstChange(&.{}, base[0..1]).?);
}

test "isWatchedFile picks C files anywhere and the manifest at the top" {
    try std.testing.expect(isWatchedFile("main.c", false));
    try std.testing.expect(isWatchedFile("util.h", false));
    try std.testing.expect(isWatchedFile("mc.toml", true));
    try std.testing.expect(isWatchedFile("mc.lock", true));
    try std.testing.expect(!isWatchedFile("mc.toml", false));
    try std.testing.expect(!isWatchedFile("notes.txt", true));
    try std.testing.expect(!isWatchedFile("main.cpp", false));
}

test "dedupe drops repeated paths" {
    var list = [_]Entry{ e("a.c", 1, 1), e("a.c", 1, 1), e("b.c", 1, 1), e("b.c", 1, 1), e("c.c", 1, 1) };
    const out = dedupe(&list);
    try std.testing.expectEqual(@as(usize, 3), out.len);
    try std.testing.expectEqualStrings("c.c", out[2].path);
}

test "Watcher reports the first changed file once writes settle" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "src/.hidden");
    try tmp.dir.createDirPath(io, "bin");
    try tmp.dir.createDirPath(io, "inc");
    try tmp.dir.writeFile(io, .{ .sub_path = "mc.toml", .data = "[project]\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/main.c", .data = "int main(void) { return 0; }\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "inc/x.h", .data = "int x;\n" });

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = path_buf[0..try tmp.dir.realPath(io, &path_buf)];
    const inc = try std.fs.path.join(std.testing.allocator, &.{ root, "inc" });
    defer std.testing.allocator.free(inc);
    const single = try std.fs.path.join(std.testing.allocator, &.{ root, "single.c" });
    defer std.testing.allocator.free(single);

    var w: Watcher = try .init(std.testing.allocator, io, .{ .project_root = root, .dirs = &.{inc}, .files = &.{single} });
    defer w.deinit();
    // The include dir is under the root too; the snapshot lists it twice
    // (once relative, once in full) but never the hidden or bin/ files.
    try std.testing.expectEqual(@as(usize, 4), w.baseline.entries.len);
    try std.testing.expectEqual(@as(?[]const u8, null), try w.poll(io));

    // Ignored: hidden directories, the root bin/, and non-C files.
    try tmp.dir.writeFile(io, .{ .sub_path = "src/.hidden/y.c", .data = "" });
    try tmp.dir.writeFile(io, .{ .sub_path = "bin/z.c", .data = "" });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/notes.txt", .data = "" });
    try std.testing.expectEqual(@as(?[]const u8, null), try w.poll(io));

    // Change the size too: on Windows a rewrite right after the baseline can
    // keep the same mtime (coarse timestamp ticks), and the watcher compares
    // only size and mtime.
    try tmp.dir.writeFile(io, .{ .sub_path = "src/main.c", .data = "int main(void) { return 10; }\n" });
    try std.testing.expectEqualStrings("src/main.c", (try w.poll(io)).?);
    try std.testing.expectEqual(@as(?[]const u8, null), try w.poll(io));

    try tmp.dir.writeFile(io, .{ .sub_path = "single.c", .data = "" });
    try std.testing.expectEqualStrings(single, (try w.poll(io)).?);

    try tmp.dir.deleteFile(io, "mc.toml");
    try std.testing.expectEqualStrings("mc.toml", (try w.poll(io)).?);
}
