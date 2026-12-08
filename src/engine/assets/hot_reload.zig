//! Asset hot reload (M6): an on-disk edit becomes a decoded asset in < 250 ms.
//!
//! ## Event-driven on purpose
//!
//! The old draft called `fileSize()` on every watched path **every frame**. That
//! is a `stat` syscall per asset per frame — blocking I/O inside the frame,
//! which spec §3.4 forbids outright, and it did not even compare the right thing
//! (file *size* is not a modification signal).
//!
//! This version separates the two jobs:
//!
//! - **Change detection is a `stat`**, and the recommended driver is a
//!   directory watcher (the platform layer already ships inotify): when the
//!   watcher says a name changed, call `reloadPath(name)`. No syscalls on the
//!   frames without an event.
//! - **`scanAll()`** is the O(watched) fallback: one `stat` per path, for a
//!   thumbs-up tool, a test, or a platform with no watcher. It is named for
//!   what it costs and is documented as *not* a per-frame call.
//!
//! A change is only reported when the **content hash** moves, so a `touch` that
//! rewrites no bytes updates the recorded mtime and emits nothing — a text
//! editor's save-then-format dance does not reload the world twice.

const std = @import("std");
const registry = @import("registry.zig");
const image_mod = @import("image.zig");
const import = @import("import.zig");
const Image = @import("asset_types.zig").Image;
const AssetGUID = registry.AssetGUID;
const VFS = @import("vfs.zig").VFS;

/// One asset that changed, as handed to the callback. The `image`, when
/// present, is borrowed and only valid for the duration of the call — and so is
/// `bytes`, which is the same file's contents. A non-image consumer (the font
/// layer, a future text-asset layer) gets the new bytes here instead of having
/// to re-read the path, which would be a second syscall and a race against the
/// next save.
pub const Change = struct {
    path: []const u8,
    guid: AssetGUID,
    format: import.Format,
    content_hash: u64,
    image: ?*const Image = null,
    /// The file's bytes as read for this change. Borrowed, call-duration only.
    bytes: ?[]const u8 = null,
};

/// What `reloadPath`/`scanAll` report, without owning anything.
pub const Outcome = struct {
    path: []const u8,
    guid: AssetGUID,
    format: import.Format,
    content_hash: u64,
    width: u32 = 0,
    height: u32 = 0,
};

pub const Callback = *const fn (ctx: ?*anyopaque, change: Change) void;

const Watched = struct {
    /// Owned.
    path: []u8,
    mtime_ns: i96,
    size: u64,
    content_hash: u64,
};

pub const HotReload = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    /// The VFS every stat/read goes through: the single file access point.
    vfs: *VFS,
    /// The registry to keep in step; may be a live pointer or a detached one.
    registry: *registry.AssetRegistry,
    callback: ?Callback = null,
    ctx: ?*anyopaque = null,
    watched: std.ArrayList(Watched) = .empty,

    pub fn init(
        allocator: std.mem.Allocator,
        io: std.Io,
        vfs: *VFS,
        reg: *registry.AssetRegistry,
    ) HotReload {
        return .{ .allocator = allocator, .io = io, .vfs = vfs, .registry = reg };
    }

    pub fn deinit(self: *HotReload) void {
        for (self.watched.items) |w| self.allocator.free(w.path);
        self.watched.deinit(self.allocator);
        self.* = undefined;
    }

    /// Starts watching `path` (relative to cwd). Reads it once to seed the
    /// content hash, so nothing fires until the file actually changes.
    ///
    /// Re-watching a path already on the list is a no-op, which is what lets two
    /// sprites draw the same image (`sprite.set_image("hero.png")` twice) without
    /// the second registration growing the list, costing a second read, or
    /// leaving a duplicate for `reloadPath` to skip past.
    pub fn watch(self: *HotReload, path: []const u8) !void {
        for (self.watched.items) |w| {
            if (std.mem.eql(u8, w.path, path)) return;
        }
        const stat = (try self.statOf(path)) orelse return error.FileNotFound;

        // Trust the FILE, never the registry's memory of it. The registry can
        // be populated by an importer from a different revision of the file;
        // seeding from that stale hash makes the first real edit compare equal
        // to the seed and silently emit no change. One read at registration
        // is cheap — the event-driven path still does zero I/O per frame.
        // An unreadable file seeds 0: its first successful read counts as a
        // change, which is the safe direction for a reload.
        const seeded_hash: u64 = self.readHash(path) catch 0;

        const path_copy = try self.allocator.dupe(u8, path);
        errdefer self.allocator.free(path_copy);
        try self.watched.append(self.allocator, .{
            .path = path_copy,
            .mtime_ns = stat.mtime_ns,
            .size = stat.size,
            .content_hash = seeded_hash,
        });
    }

    /// Re-checks one path. Returns the change when the bytes moved, else null.
    /// This is the call a directory watcher drives.
    pub fn reloadPath(self: *HotReload, path: []const u8) !?Outcome {
        for (self.watched.items) |*w| {
            if (std.mem.eql(u8, w.path, path)) return self.checkOne(w);
        }
        return null;
    }

    /// Force a content check of one path, IGNORING the mtime/size prefilter.
    /// Filesystems with coarse timestamps (or a copy that preserves them) can
    /// replace bytes without moving either stat field; `reloadPath` would then
    /// never look at the file. A directory watcher that fired but saw no
    /// change, or a tool that suspects a stale texture, calls this instead.
    /// The publish path is shared with `reloadPath`, so the callback and the
    /// registry update cannot disagree between the two entry points.
    pub fn verify(self: *HotReload, path: []const u8) !?Outcome {
        for (self.watched.items) |*w| {
            if (!std.mem.eql(u8, w.path, path)) continue;
            const bytes = self.vfs.readFileAlloc(self.allocator, w.path) catch |err| switch (err) {
                error.FileNotFound => return null,
                else => return err,
            };
            defer self.allocator.free(bytes);
            const stat = self.statOf(w.path) catch null;
            return self.publish(w, bytes, stat);
        }
        return null;
    }

    /// One `stat` per watched path. See the module docs: this is the fallback,
    /// not the per-frame path. Returns the number of assets that changed.
    pub fn scanAll(self: *HotReload) !usize {
        var changes: usize = 0;
        for (self.watched.items) |*w| {
            if (try self.checkOne(w)) |_| changes += 1;
        }
        return changes;
    }

    pub fn watchedCount(self: *const HotReload) usize {
        return self.watched.items.len;
    }

    fn checkOne(self: *HotReload, w: *Watched) !?Outcome {
        // One stat through the VFS: a missing path is "deleted out from under
        // us", not a reload.
        const stat = (try self.statOf(w.path)) orelse return null;
        if (stat.mtime_ns == w.mtime_ns and stat.size == w.size) return null;

        const bytes = self.vfs.readFileAlloc(self.allocator, w.path) catch |err| switch (err) {
            error.FileNotFound => return null,
            else => return err,
        };
        defer self.allocator.free(bytes);

        return self.publish(w, bytes, stat);
    }

    /// The one place a changed file becomes an observable change: hash, update
    /// the watch record, refresh the registry and notify the consumer.
    fn publish(self: *HotReload, w: *Watched, bytes: []const u8, stat: ?@import("vfs.zig").FileStat) !?Outcome {
        if (stat) |now| {
            w.mtime_ns = now.mtime_ns;
            w.size = now.size;
        }

        const hash = registry.hashBytes(bytes);
        if (hash == w.content_hash) return null; // touched, not edited
        w.content_hash = hash;

        const format = import.detect(w.path, bytes) orelse return null;

        var outcome = Outcome{
            .path = w.path,
            .guid = AssetGUID.fromPath(w.path),
            .format = format,
            .content_hash = hash,
        };

        // Decode images so the callback can upload them. Everything else
        // receives its raw bytes on the `Change` (see `Change.bytes`): the font
        // layer re-inits from them, and a consumer that only wants the format
        // ignores them.
        var decoded: ?Image = null;
        if (format.kind() == .image) {
            decoded = image_mod.decodeMemory(self.allocator, bytes) catch null;
            if (decoded) |img| {
                outcome.width = img.width;
                outcome.height = img.height;
            }
        }
        defer if (decoded) |img| self.allocator.free(img.pixels);

        // Keep the registry's record current for anything that asks it next.
        if (self.registry.getByPath(w.path)) |guid| {
            if (self.registry.get(guid)) |entry| {
                self.registry.updateAfterReload(guid, entry.handle, hash);
            }
        }

        if (self.callback) |cb| {
            cb(self.ctx, .{
                .path = w.path,
                .guid = outcome.guid,
                .format = format,
                .content_hash = hash,
                .image = if (decoded) |*img| img else null,
                .bytes = bytes,
            });
        }

        return outcome;
    }

    /// One stat through the VFS, or null when the path does not exist.
    fn statOf(self: *HotReload, path: []const u8) !?@import("vfs.zig").FileStat {
        return self.vfs.stat(path);
    }

    fn readHash(self: *HotReload, path: []const u8) !u64 {
        const bytes = try self.vfs.readFileAlloc(self.allocator, path);
        defer self.allocator.free(bytes);
        return registry.hashBytes(bytes);
    }
};

// ── Tests ────────────────────────────────────────────────────────────────────

const testing = std.testing;

fn testIo() std.Io {
    return std.Io.Threaded.global_single_threaded.io();
}

var temp_seq: u32 = 0;
fn tempPath(buf: []u8, name: []const u8) []const u8 {
    temp_seq += 1;
    return std.fmt.bufPrint(buf, "/tmp/opencode/ember-hr-{d}-{s}", .{ temp_seq, name }) catch unreachable;
}

const one_px_png = import.one_px_png;

const Recorder = struct {
    calls: usize = 0,
    last_format: ?import.Format = null,
    last_width: u32 = 0,
    last_height: u32 = 0,

    /// The callback as the API expects it: the recorder rides in `ctx`, because
    /// that is exactly what `ctx` is for.
    fn onChange(ctx: ?*anyopaque, change: Change) void {
        const self: *Recorder = @ptrCast(@alignCast(ctx.?));
        self.calls += 1;
        self.last_format = change.format;
        if (change.image) |img| {
            self.last_width = img.width;
            self.last_height = img.height;
        }
    }
};

test "a touch with no byte change does not fire; an edit does" {
    const io = testIo();
    var path_buf: [160]u8 = undefined;
    const path = tempPath(&path_buf, "edit.png");
    defer std.Io.Dir.cwd().deleteFile(io, path) catch {};

    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = &one_px_png });

    var reg = registry.AssetRegistry.init(testing.allocator);
    defer reg.deinit();

    var vfs = try VFS.init(testing.allocator, io, ".", 4096);
    defer vfs.deinit();
    var hr = HotReload.init(testing.allocator, io, &vfs, &reg);
    defer hr.deinit();
    var rec = Recorder{};
    hr.callback = Recorder.onChange;
    hr.ctx = &rec;

    try hr.watch(path);
    try testing.expectEqual(@as(usize, 1), hr.watchedCount());

    // Nothing changed yet.
    try testing.expect((try hr.reloadPath(path)) == null);
    try testing.expectEqual(@as(usize, 0), rec.calls);

    // Rewrite with DIFFERENT bytes (a bigger PNG) and expect exactly one change,
    // carrying a decoded image.
    var bigger: [256]u8 = undefined;
    @memcpy(bigger[0..one_px_png.len], &one_px_png);
    @memset(bigger[one_px_png.len..], 0);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = &bigger });

    const outcome = (try hr.reloadPath(path)) orelse return error.ExpectedChange;
    try testing.expectEqual(import.Format.png, outcome.format);
    try testing.expectEqual(@as(usize, 1), rec.calls);
    try testing.expectEqual(@as(u32, 1), rec.last_width);

    // A second check with no further write is silent.
    try testing.expect((try hr.reloadPath(path)) == null);
    try testing.expectEqual(@as(usize, 1), rec.calls);
}

test "scanAll reports every changed path and skips un-watched ones" {
    const io = testIo();
    var a_buf: [160]u8 = undefined;
    var b_buf: [160]u8 = undefined;
    const a = tempPath(&a_buf, "a.lua");
    const b = tempPath(&b_buf, "b.lua");
    defer std.Io.Dir.cwd().deleteFile(io, a) catch {};
    defer std.Io.Dir.cwd().deleteFile(io, b) catch {};

    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = a, .data = "function a() end" });
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = b, .data = "function b() end" });

    var reg = registry.AssetRegistry.init(testing.allocator);
    defer reg.deinit();
    var vfs = try VFS.init(testing.allocator, io, ".", 4096);
    defer vfs.deinit();
    var hr = HotReload.init(testing.allocator, io, &vfs, &reg);
    defer hr.deinit();

    try hr.watch(a);
    try hr.watch(b);
    try testing.expectEqual(@as(usize, 0), try hr.scanAll());

    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = a, .data = "function a() return 1 end" });
    try testing.expectEqual(@as(usize, 1), try hr.scanAll());
    try testing.expectEqual(@as(usize, 0), try hr.scanAll());

    // A path that was never watched is not the reload manager's business.
    try testing.expect((try hr.reloadPath("/tmp/opencode/never-watched.lua")) == null);
}

test "watching the same path twice keeps one entry, and still reloads" {
    const io = testIo();
    var path_buf: [160]u8 = undefined;
    const path = tempPath(&path_buf, "twice.png");
    defer std.Io.Dir.cwd().deleteFile(io, path) catch {};

    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = &one_px_png });

    var reg = registry.AssetRegistry.init(testing.allocator);
    defer reg.deinit();
    var vfs = try VFS.init(testing.allocator, io, ".", 4096);
    defer vfs.deinit();
    var hr = HotReload.init(testing.allocator, io, &vfs, &reg);
    defer hr.deinit();

    // Two sprites drawing the same image both register it. The second is a no-op
    // rather than a duplicate: `reloadPath` matches the FIRST entry, so a
    // duplicate would leave a stale hash for the unreachable one and would leak
    // the second path copy.
    try hr.watch(path);
    try hr.watch(path);
    try testing.expectEqual(@as(usize, 1), hr.watchedCount());

    var bigger: [256]u8 = undefined;
    @memcpy(bigger[0..one_px_png.len], &one_px_png);
    @memset(bigger[one_px_png.len..], 0);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = &bigger });

    // The single surviving entry still sees the edit.
    try testing.expect((try hr.reloadPath(path)) != null);
    try testing.expect((try hr.reloadPath(path)) == null);
}

// ── Hardening regressions ───────────────────────────────────────────────────

test "verify catches a same-size rewrite that the mtime prefilter misses" {
    const io = testIo();
    var path_buf: [160]u8 = undefined;
    const path = tempPath(&path_buf, "coarse-mtime.lua");
    defer std.Io.Dir.cwd().deleteFile(io, path) catch {};

    const before = "local x = 1\n";
    const after = "local x = 2\n"; // SAME length, different bytes
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = before });

    var reg = registry.AssetRegistry.init(testing.allocator);
    defer reg.deinit();
    var vfs = try VFS.init(testing.allocator, io, ".", 4096);
    defer vfs.deinit();
    var hr = HotReload.init(testing.allocator, io, &vfs, &reg);
    defer hr.deinit();
    var rec = Recorder{};
    hr.callback = Recorder.onChange;
    hr.ctx = &rec;

    try hr.watch(path);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = after });

    // Simulate a filesystem whose mtime granularity is coarser than the edit:
    // the stat fields say "unchanged", so the event-driven fast path is blind.
    const stat = (try hr.statOf(path)).?;
    hr.watched.items[0].mtime_ns = stat.mtime_ns;
    hr.watched.items[0].size = stat.size;
    try testing.expect((try hr.reloadPath(path)) == null);
    try testing.expectEqual(@as(usize, 0), rec.calls);

    // The explicit content check reads the bytes anyway and publishes through
    // the SAME path a normal edit uses.
    const outcome = (try hr.verify(path)) orelse return error.ExpectedChange;
    try testing.expectEqual(registry.hashBytes(after), outcome.content_hash);
    try testing.expectEqual(@as(usize, 1), rec.calls);
    try testing.expect((try hr.verify(path)) == null); // idempotent
    try testing.expectEqual(@as(usize, 1), rec.calls);
}

test "watch seeds from the file, not a stale registry hash" {
    const io = testIo();
    var path_buf: [160]u8 = undefined;
    const path = tempPath(&path_buf, "stale-registry.lua");
    defer std.Io.Dir.cwd().deleteFile(io, path) catch {};

    const old_bytes = "return 1\n";
    const new_bytes = "return 2\n";
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = old_bytes });

    var reg = registry.AssetRegistry.init(testing.allocator);
    defer reg.deinit();
    // The registry claims the NEW content while the file still holds the OLD
    // one — exactly what a save that updated the registry but failed to write
    // (or an importer pointed at an older revision) leaves behind.
    const stale_guid = try reg.register(.script, path, 7, registry.hashBytes(new_bytes));

    var vfs = try VFS.init(testing.allocator, io, ".", 4096);
    defer vfs.deinit();
    var hr = HotReload.init(testing.allocator, io, &vfs, &reg);
    defer hr.deinit();
    var rec = Recorder{};
    hr.callback = Recorder.onChange;
    hr.ctx = &rec;

    try hr.watch(path);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = new_bytes });

    // With the old registry-seeded hash the edit compared EQUAL to the seed
    // and vanished. Now it fires, and the registry's record is corrected.
    const outcome = (try hr.verify(path)) orelse return error.ExpectedChange;
    try testing.expectEqual(@as(usize, 1), rec.calls);
    try testing.expectEqual(stale_guid, outcome.guid);
    try testing.expectEqual(registry.hashBytes(new_bytes), reg.get(stale_guid).?.content_hash);
}
