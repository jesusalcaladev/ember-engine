//! `ember-pak` — the `.pak` tool: build a game archive from project files,
//! list it or extract it.
//!
//!   ember-pak build <out.pak> <path>...
//!   ember-pak list <in.pak>
//!   ember-pak extract <in.pak> <out-dir>
//!
//! Paths inside the archive are exactly the arguments' paths:
//! `ember-pak build game.pak assets scripts samples/scene.zson` stores
//! `assets/...`, `scripts/...` and `samples/scene.zson`, which is what the
//! runtime's VFS asks for by the same names. Directories are walked
//! recursively; hidden entries (`.git`, `.zig-cache`, `.ember`) are skipped.
//!
//! One encoder and one decoder, both in `assets.pack`: this tool never writes
//! the format itself, so it cannot disagree with the reader the runtime uses.

const std = @import("std");
const assets = @import("assets");
const pack = assets.pack;

const USAGE =
    \\usage: ember-pak <command> [args]
    \\
    \\  build <out.pak> <path>...   pack files and directories
    \\  list <in.pak>              print every entry
    \\  extract <in.pak> <dir>      write the entries under <dir>
    \\
;

fn fail(comptime fmt: []const u8, args: anytype) noreturn {
    std.debug.print("ember-pak: " ++ fmt ++ "\n", args);
    std.debug.print("{s}", .{USAGE});
    std.process.exit(2);
}

pub fn main(init: std.process.Init.Minimal) !void {
    const allocator = std.heap.page_allocator;
    const io = std.Io.Threaded.global_single_threaded.io();

    var arg_it = std.process.Args.Iterator.init(init.args);
    _ = arg_it.next(); // program name
    const cmd = arg_it.next() orelse fail("missing command", .{});

    if (std.mem.eql(u8, cmd, "build")) {
        const out = arg_it.next() orelse fail("build needs an output path", .{});
        try build(io, allocator, out, &arg_it);
    } else if (std.mem.eql(u8, cmd, "list")) {
        const path = arg_it.next() orelse fail("list needs a .pak", .{});
        try list(io, allocator, path);
    } else if (std.mem.eql(u8, cmd, "extract")) {
        const path = arg_it.next() orelse fail("extract needs a .pak", .{});
        const out_dir = arg_it.next() orelse fail("extract needs an output directory", .{});
        try extract(io, allocator, path, out_dir);
    } else if (std.mem.eql(u8, cmd, "--help") or std.mem.eql(u8, cmd, "-h")) {
        std.debug.print("{s}", .{USAGE});
    } else {
        fail("unknown command '{s}'", .{cmd});
    }
}

fn build(io: std.Io, allocator: std.mem.Allocator, out_path: []const u8, it: *std.process.Args.Iterator) !void {
    var sources: std.ArrayList(pack.Source) = .empty;
    defer sources.deinit(allocator);
    // Every path string and file body the sources borrow; freed together.
    var owned: std.ArrayList([]u8) = .empty;
    defer {
        for (owned.items) |bytes| allocator.free(bytes);
        owned.deinit(allocator);
    }

    var any = false;
    while (it.next()) |arg| {
        any = true;
        try collect(io, allocator, &sources, &owned, arg, "");
    }
    if (!any) fail("build needs at least one input path", .{});

    if (std.fs.path.dirname(out_path)) |dir| {
        std.Io.Dir.cwd().createDirPath(io, dir) catch |err| switch (err) {
            error.PathAlreadyExists => {},
            else => return err,
        };
    }
    const size = try pack.writeFile(io, allocator, out_path, sources.items, .{ .compression = .deflate });
    std.debug.print("ember-pak: wrote {s} ({d} entries, {d} bytes)\n", .{ out_path, sources.items.len, size });
}

fn collect(
    io: std.Io,
    allocator: std.mem.Allocator,
    sources: *std.ArrayList(pack.Source),
    owned: *std.ArrayList([]u8),
    root: []const u8,
    sub: []const u8,
) !void {
    var rel_buf: [std.fs.max_path_bytes]u8 = undefined;
    const rel = if (sub.len == 0)
        root
    else
        try std.fmt.bufPrint(&rel_buf, "{s}/{s}", .{ root, sub });

    const st = std.Io.Dir.cwd().statFile(io, rel, .{}) catch |err| {
        std.debug.print("ember-pak: skipping {s}: {s}\n", .{ rel, @errorName(err) });
        return;
    };
    if (st.kind == .directory) {
        var dir = try std.Io.Dir.cwd().openDir(io, rel, .{ .iterate = true });
        defer dir.close(io);
        var entries = dir.iterate();
        while (try entries.next(io)) |entry| {
            if (entry.name.len == 0 or entry.name[0] == '.') continue;
            var child_buf: [std.fs.max_path_bytes]u8 = undefined;
            const child = if (sub.len == 0)
                try std.fmt.bufPrint(&child_buf, "{s}", .{entry.name})
            else
                try std.fmt.bufPrint(&child_buf, "{s}/{s}", .{ sub, entry.name });
            try collect(io, allocator, sources, owned, root, child);
        }
        return;
    }
    if (st.kind != .file) return;

    const path_copy = try allocator.dupe(u8, rel);
    errdefer allocator.free(path_copy);
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, rel, allocator, .limited(256 << 20));
    errdefer allocator.free(bytes);
    try owned.append(allocator, path_copy);
    try owned.append(allocator, bytes);
    try sources.append(allocator, .{ .path = path_copy, .data = bytes });
}

fn list(io: std.Io, allocator: std.mem.Allocator, path: []const u8) !void {
    const bytes = try pack.readFileAlloc(io, allocator, path);
    defer allocator.free(bytes);
    var archive = try pack.Archive.init(allocator, bytes);
    defer archive.deinit();
    for (archive.entries) |e| {
        std.debug.print("{s}  raw {d}  stored {d}  {s}\n", .{
            e.path,
            e.raw_size,
            e.stored_size,
            if (e.isCompressed()) "deflate" else "store",
        });
    }
    std.debug.print("ember-pak: {d} entries, {d} bytes\n", .{ archive.count(), bytes.len });
}

fn extract(io: std.Io, allocator: std.mem.Allocator, path: []const u8, out_dir: []const u8) !void {
    const bytes = try pack.readFileAlloc(io, allocator, path);
    defer allocator.free(bytes);
    var archive = try pack.Archive.init(allocator, bytes);
    defer archive.deinit();

    std.Io.Dir.cwd().createDirPath(io, out_dir) catch |err| switch (err) {
        error.PathAlreadyExists => {},
        else => return err,
    };
    for (archive.entries) |*e| {
        const data = try archive.extractAlloc(allocator, e);
        defer allocator.free(data);
        var full_buf: [std.fs.max_path_bytes]u8 = undefined;
        const full = try std.fmt.bufPrint(&full_buf, "{s}/{s}", .{ out_dir, e.path });
        if (std.fs.path.dirname(full)) |dir| {
            std.Io.Dir.cwd().createDirPath(io, dir) catch |err| switch (err) {
                error.PathAlreadyExists => {},
                else => return err,
            };
        }
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = full, .data = data });
    }
    std.debug.print("ember-pak: extracted {d} entries into {s}\n", .{ archive.count(), out_dir });
}
