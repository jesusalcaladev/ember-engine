//! `data` — gameplay data resources for Lua (F8 of
//! `PLAN_EDITOR_SHADERS_BLUEPRINTS.md`): `.ember` `Data` documents (animal
//! stats, mission definitions, item tables) loaded by path and handed to
//! scripts as plain Lua tables.
//!
//! ```lua
//! local fox = data.get("data/animals/fox.ember")
//! print(fox.stats.speed, fox.diet[1])
//! local quest = data.get("data/missions/first_steps.ember")
//! for _, step in ipairs(quest.steps) do print(step.kind) end
//! ```
//!
//! The registry is load-time only: `get` parses on first use and caches the
//! parsed resource for the process; converting to a Lua table happens per
//! call (scripts call this in `start`/setup, not per frame — the conversion
//! allocates Lua values, and the bindings' zero-alloc rule is about the
//! frame-hot actor surface, which this deliberately is not).
//!
//! Loading is a replaceable function (the `rmlui_hooks` pattern): the
//! default reads from the filesystem relative to the working directory
//! (`res://` prefixes are stripped), and a host with a mounted `.pak` can
//! install a VFS loader instead. Until a registry is installed,
//! `data.get` returns nil rather than failing — headless tests need no files.

const std = @import("std");
const assets = @import("assets");
const resource = assets.resource;

pub const LoadFn = *const fn (ctx: ?*anyopaque, allocator: std.mem.Allocator, path: []const u8) ?[]u8;

pub fn fsLoad(_: ?*anyopaque, allocator: std.mem.Allocator, path: []const u8) ?[]u8 {
    const clean = stripResPrefix(path);
    const io = std.Io.Threaded.global_single_threaded.io();
    return std.Io.Dir.cwd().readFileAlloc(io, clean, allocator, .limited(4 << 20)) catch null;
}

pub fn stripResPrefix(path: []const u8) []const u8 {
    return if (std.mem.startsWith(u8, path, "res://")) path["res://".len..] else path;
}

pub const Registry = struct {
    allocator: std.mem.Allocator,
    loader: LoadFn,
    loader_ctx: ?*anyopaque = null,
    cache: std.StringHashMap(*resource.Resource),

    pub fn init(allocator: std.mem.Allocator, loader: LoadFn, loader_ctx: ?*anyopaque) Registry {
        return .{
            .allocator = allocator,
            .loader = loader,
            .loader_ctx = loader_ctx,
            .cache = std.StringHashMap(*resource.Resource).init(allocator),
        };
    }

    pub fn deinit(self: *Registry) void {
        var it = self.cache.iterator();
        while (it.next()) |entry| {
            entry.value_ptr.*.deinit(self.allocator);
            self.allocator.destroy(entry.value_ptr.*);
            self.allocator.free(entry.key_ptr.*);
        }
        self.cache.deinit();
    }

    /// Parses (once) and caches the resource at `path`. `error.InvalidResource`
    /// when the bytes are not a valid `.ember`; null when the loader cannot
    /// find the file at all — the distinction a script needs between
    /// "missing" and "broken".
    pub fn get(self: *Registry, path: []const u8) !?*resource.Resource {
        const clean = stripResPrefix(path);
        if (self.cache.get(clean)) |hit| return hit;
        const bytes = self.loader(self.loader_ctx, self.allocator, clean) orelse return null;
        defer self.allocator.free(bytes);
        var diag: resource.Diag = .{};
        const parsed = try resource.parse(self.allocator, bytes, &diag);
        const boxed = try self.allocator.create(resource.Resource);
        errdefer self.allocator.destroy(boxed);
        boxed.* = parsed;
        const key = try self.allocator.dupe(u8, clean);
        errdefer self.allocator.free(key);
        try self.cache.put(key, boxed);
        return boxed;
    }
};

/// The installed registry, set by the host (runtime/editor) at boot.
pub var active: ?*Registry = null;

pub fn install(registry: ?*Registry) void {
    active = registry;
}

pub const sentinel_buf_len = 256;

/// Copies a borrowed Lua string into a sentinel buffer for the duration of
/// the call (the `rmlui_hooks.sentinel` pattern, kept local so this module
/// needs no cross-imports beyond assets).
pub fn sentinel(text: []const u8, buf: []u8) ?[*:0]const u8 {
    if (text.len >= buf.len) return null;
    @memcpy(buf[0..text.len], text);
    buf[text.len] = 0;
    return @ptrCast(buf.ptr);
}

const testing = std.testing;

fn memoryLoad(_: ?*anyopaque, allocator: std.mem.Allocator, path: []const u8) ?[]u8 {
    if (!std.mem.endsWith(u8, path, "fox.ember")) return null;
    return allocator.dupe(u8, ctx_bytes) catch null;
}

const ctx_bytes =
    \\; Ember Resource 1
    \\uid = "asset_00000000000000fa"
    \\type = "Data"
    \\version = 1
    \\stats = { speed = 6.5, diet = ["berries", "voles"] }
    \\steps = [ { kind = "talk", who = "fox" }, { kind = "gather", count = 3 } ]
    \\
;

test "registry loads and caches a Data resource through the loader" {
    var reg = Registry.init(testing.allocator, memoryLoad, null);
    defer reg.deinit();
    const a = (try reg.get("data/animals/fox.ember")).?;
    const b = (try reg.get("res://data/animals/fox.ember")).?;
    try testing.expect(a == b);
    try testing.expectEqualStrings("Data", a.type_name);
    try testing.expectEqual(@as(f64, 6.5), a.field("stats").?.asTable().?.fields[0].value.float);
    try testing.expect((try reg.get("data/missing.ember")) == null);
}
