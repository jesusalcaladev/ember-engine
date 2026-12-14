//! `project.create` — scaffold a new Ember project on disk (the engine half
//! of File ▸ New Project…, Godot/Unity-style; plan F8 in
//! `PLAN_EDITOR_SHADERS_BLUEPRINTS.md`).
//!
//! `scaffold` writes, under `<base>/<name>/`:
//!
//! ```
//! project.config          canonical defaults, project+application named
//! scenes/main.zson        camera + player + floor (validates as shipped)
//! scripts/player.lua      a starter behavior with the lifecycle spelled out
//! data/  materials/  shaders/  blueprints/    (each with a .gitkeep)
//! ```
//!
//! Refusals are explicit errors, never overwrites: an existing
//! `project.config` at the target is `error.ProjectExists`, an unsafe name
//! is `error.InvalidName`. The editor's dialog surfaces both verbatim.
//!
//! `findProjects` is the Open Project half: it walks a base directory two
//! levels deep (the depth of `projects/<name>` and `samples/<name>`) and
//! returns every directory holding a `project.config`, sorted. Disk reads
//! happen in the caller (the editor queues them outside the frame, like
//! the asset scanner); this function only walks.

const std = @import("std");
const config_mod = @import("config.zig");

pub const max_path = 512;
pub const max_projects = 64;

pub const Created = struct {
    root: [max_path:0]u8 = @splat(0),
    root_len: usize = 0,
    config: [max_path:0]u8 = @splat(0),
    config_len: usize = 0,
    scene: [max_path:0]u8 = @splat(0),
    scene_len: usize = 0,

    pub fn dirSlice(self: *const Created) []const u8 {
        return self.root[0..self.root_len];
    }
    pub fn configSlice(self: *const Created) []const u8 {
        return self.config[0..self.config_len];
    }
    pub fn sceneSlice(self: *const Created) []const u8 {
        return self.scene[0..self.scene_len];
    }
};

/// A project name becomes one path segment and the config's `project`
/// string: non-empty, ≤ 64 chars, no separators or traversal, and only
/// `[A-Za-z0-9 _-]` — the same set a folder name survives on every OS.
pub fn isValidName(name: []const u8) bool {
    if (name.len == 0 or name.len > 64) return false;
    if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) return false;
    for (name) |c| {
        if (!(std.ascii.isAlphanumeric(c) or c == ' ' or c == '_' or c == '-')) return false;
    }
    return true;
}

fn fileExists(io: std.Io, path: []const u8) bool {
    const f = std.Io.Dir.cwd().openFile(io, path, .{}) catch return false;
    f.close(io);
    return true;
}

fn joinPath(buf: []u8, a: []const u8, b: []const u8) ![]const u8 {
    if (a.len == 0 or std.mem.eql(u8, a, ".")) return bufPrint(buf, "{s}", .{b});
    return bufPrint(buf, "{s}/{s}", .{ a, b });
}

fn bufPrint(buf: []u8, comptime fmt: []const u8, args: anytype) ![]const u8 {
    return std.fmt.bufPrint(buf, fmt, args) catch error.PathTooLong;
}

fn setFixed(dst: *[max_path:0]u8, len: *usize, src: []const u8) !void {
    if (src.len >= max_path) return error.PathTooLong;
    @memcpy(dst[0..src.len], src);
    dst[src.len] = 0;
    len.* = src.len;
}

const starter_scene =
    \\zson 1
    \\
    \\entity 1 {
    \\  Name "camera"
    \\  Transform {position: {x: 640, y: 360}, rotation: 0, scale: {x: 1, y: 1}}
    \\  Camera2D {_offset: {x: 640, y: 360}}
    \\}
    \\
    \\entity 2 {
    \\  Name "player"
    \\  Transform {position: {x: 640, y: 360}, rotation: 0, scale: {x: 1, y: 1}}
    \\  Sprite {atlas: 0, layer: 0, size: {x: 32, y: 32}, tint: [0.2, 0.6, 1, 1], blend: alpha, visible: true}
    \\  Script {script: 1}
    \\}
    \\
    \\entity 3 {
    \\  Name "floor"
    \\  Transform {position: {x: 640, y: 700}, rotation: 0, scale: {x: 1, y: 1}}
    \\  Sprite {atlas: 0, layer: 1, size: {x: 1280, y: 40}, tint: [0.2, 0.2, 0.25, 1], blend: alpha, visible: true}
    \\}
    \\
;

const starter_script =
    \\-- player.lua — your first behavior. Script id 1 in project.config.
    \\local M = {}
    \\
    \\function M:start()
    \\    -- runs once, when Play begins (or the scene loads)
    \\end
    \\
    \\function M:update(dt)
    \\    -- dt is the fixed-step delta in seconds.
    \\    -- actor.move_by(self, 60 * dt, 0)  -- uncomment to drift right
    \\end
    \\
    \\return M
    \\
;

/// Creates `<base>/<name>` (or just `<name>` when `base` is empty/".") as a
/// new project. Paths in the result are cwd-relative, matching how the
/// editor addresses every other file (it never chdirs).
pub fn scaffold(io: std.Io, base: []const u8, name: []const u8) !Created {
    if (!isValidName(name)) return error.InvalidName;
    var root_buf: [max_path]u8 = undefined;
    const root = try joinPath(&root_buf, base, name);

    var created: Created = .{};
    try setFixed(&created.root, &created.root_len, root);

    var path_buf: [max_path]u8 = undefined;
    const config_path = try joinPath(&path_buf, root, "project.config");
    if (fileExists(io, config_path)) return error.ProjectExists;
    try setFixed(&created.config, &created.config_len, config_path);

    const scene_path = try bufPrint(&path_buf, "{s}/scenes/main.zson", .{root});
    try setFixed(&created.scene, &created.scene_len, scene_path);

    const cwd = std.Io.Dir.cwd();
    try cwd.createDirPath(io, root);
    const subdirs = [_][]const u8{ "scenes", "scripts", "data", "materials", "shaders", "blueprints" };
    for (subdirs) |sub| {
        const p = try bufPrint(&path_buf, "{s}/{s}", .{ root, sub });
        try cwd.createDirPath(io, p);
    }
    for (subdirs[2..]) |sub| {
        const p = try bufPrint(&path_buf, "{s}/{s}/.gitkeep", .{ root, sub });
        cwd.writeFile(io, .{ .sub_path = p, .data = "" }) catch return error.WriteFailed;
    }

    var cfg = config_mod.Config{};
    cfg.project = name;
    cfg.application.name = name;
    cfg.scripts.behavior = &.{"scripts/player.lua"};
    try config_mod.save(&cfg, created.configSlice());

    cwd.writeFile(io, .{ .sub_path = created.sceneSlice(), .data = starter_scene }) catch return error.WriteFailed;
    const script_path = try bufPrint(&path_buf, "{s}/scripts/player.lua", .{root});
    cwd.writeFile(io, .{ .sub_path = script_path, .data = starter_script }) catch return error.WriteFailed;
    return created;
}

fn isSkippedDir(name: []const u8) bool {
    if (name.len > 0 and name[0] == '.') return true;
    return std.mem.eql(u8, name, "zig-out") or std.mem.eql(u8, name, "node_modules");
}

/// Collects project roots under `base` (depth ≤ 2, `base` itself included)
/// into `out`, sorted; returns the count. Paths are cwd-relative strings
/// with no trailing slash; the base itself is reported as `base`.
pub fn findProjects(io: std.Io, allocator: std.mem.Allocator, base: []const u8, out: [][max_path:0]u8) !usize {
    var count: usize = 0;
    var path_buf: [max_path]u8 = undefined;
    const self_config = try joinPath(&path_buf, base, "project.config");
    if (fileExists(io, self_config) and count < out.len) {
        var tmp_len: usize = 0;
        try setFixed(&out[count], &tmp_len, base);
        count += 1;
    }
    try scanLevel(io, allocator, base, 2, out, &count);
    const found = out[0..count];
    std.mem.sort([max_path:0]u8, found, {}, struct {
        fn lessThan(_: void, a: [max_path:0]u8, b: [max_path:0]u8) bool {
            return std.mem.lessThan(u8, a[0..std.mem.indexOfScalar(u8, &a, 0) orelse a.len], b[0..std.mem.indexOfScalar(u8, &b, 0) orelse b.len]);
        }
    }.lessThan);
    return count;
}

fn scanLevel(io: std.Io, allocator: std.mem.Allocator, dir_path: []const u8, depth: usize, out: [][max_path:0]u8, count: *usize) !void {
    if (depth == 0 or count.* >= out.len) return;
    var dir = std.Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true }) catch return;
    defer dir.close(io);
    var it = dir.iterate();
    while (it.next(io) catch null) |entry| {
        if (entry.kind != .directory) continue;
        if (isSkippedDir(entry.name)) continue;
        var child_buf: [max_path]u8 = undefined;
        const child = joinPath(&child_buf, dir_path, entry.name) catch continue;
        var cfg_buf: [max_path]u8 = undefined;
        const cfg = joinPath(&cfg_buf, child, "project.config") catch continue;
        if (fileExists(io, cfg) and count.* < out.len) {
            var tmp_len: usize = 0;
            try setFixed(&out[count.*], &tmp_len, child);
            count.* += 1;
        }
        try scanLevel(io, allocator, child, depth - 1, out, count);
    }
}
