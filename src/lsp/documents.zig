//! In-memory text of the documents the client has open (full-text sync).
//! Keyed by the URI string exactly as the client sent it, so notifications
//! published back (publishDiagnostics) use the client's own spelling.

const std = @import("std");

pub const Document = struct {
    uri: []const u8,
    /// Native filesystem path, or null for non-`file:` URIs (untitled
    /// buffers), which have no on-disk directory to resolve includes against.
    path: ?[]const u8,
    version: i64,
    text: []const u8,
};

pub const Store = struct {
    gpa: std.mem.Allocator,
    map: std.StringArrayHashMapUnmanaged(Document) = .empty,

    pub fn init(gpa: std.mem.Allocator) Store {
        return .{ .gpa = gpa };
    }

    pub fn deinit(self: *Store) void {
        for (self.map.values()) |doc| self.freeDocument(doc);
        self.map.deinit(self.gpa);
    }

    fn freeDocument(self: *Store, doc: Document) void {
        self.gpa.free(doc.uri);
        if (doc.path) |p| self.gpa.free(p);
        self.gpa.free(doc.text);
    }

    /// textDocument/didOpen. Re-opening an already open URI replaces it.
    pub fn open(self: *Store, uri: []const u8, path: ?[]const u8, version: i64, text: []const u8) !*Document {
        const owned_text = try self.gpa.dupe(u8, text);
        errdefer self.gpa.free(owned_text);
        if (self.map.getPtr(uri)) |existing| {
            self.gpa.free(existing.text);
            existing.text = owned_text;
            existing.version = version;
            return existing;
        }
        const owned_uri = try self.gpa.dupe(u8, uri);
        errdefer self.gpa.free(owned_uri);
        const owned_path = if (path) |p| try self.gpa.dupe(u8, p) else null;
        errdefer if (owned_path) |p| self.gpa.free(p);
        const gop = try self.map.getOrPut(self.gpa, owned_uri);
        gop.value_ptr.* = .{ .uri = owned_uri, .path = owned_path, .version = version, .text = owned_text };
        return gop.value_ptr;
    }

    /// textDocument/didChange with full sync: replace the whole text.
    /// Returns null if the URI is not open.
    pub fn replace(self: *Store, uri: []const u8, version: i64, text: []const u8) !?*Document {
        const doc = self.map.getPtr(uri) orelse return null;
        const owned_text = try self.gpa.dupe(u8, text);
        self.gpa.free(doc.text);
        doc.text = owned_text;
        doc.version = version;
        return doc;
    }

    /// textDocument/didClose. Returns false if the URI was not open.
    pub fn close(self: *Store, uri: []const u8) bool {
        const kv = self.map.fetchSwapRemove(uri) orelse return false;
        self.freeDocument(kv.value);
        return true;
    }

    pub fn get(self: *Store, uri: []const u8) ?*Document {
        return self.map.getPtr(uri);
    }
};

test "Store tracks open/change/close" {
    var store = Store.init(std.testing.allocator);
    defer store.deinit();

    _ = try store.open("file:///a.c", "/a.c", 1, "int x;");
    try std.testing.expectEqualStrings("int x;", store.get("file:///a.c").?.text);

    const changed = (try store.replace("file:///a.c", 2, "int y;")).?;
    try std.testing.expectEqual(@as(i64, 2), changed.version);
    try std.testing.expectEqualStrings("int y;", changed.text);
    try std.testing.expectEqual(@as(?*Document, null), try store.replace("file:///missing.c", 1, ""));

    _ = try store.open("untitled:1", null, 1, "");
    try std.testing.expect(store.close("file:///a.c"));
    try std.testing.expect(!store.close("file:///a.c"));
    try std.testing.expect(store.get("untitled:1") != null);
}
