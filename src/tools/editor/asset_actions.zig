//! Filesystem side of the content browser's tile actions.
//!
//! The browser itself never touches the disk inside a frame: a click fills a
//! fixed buffer and `main` drains it before the allocation guard. This module
//! is that drain — rename, delete and import — kept std-only so it can run
//! against a temporary tree in `zig build test`.
//!
//! Import deliberately never overwrites: a name collision is reported instead
//! of silently replacing an asset, and a rename onto an existing file is
//! refused for the same reason.

const std = @import("std");
const asset_scan = @import("asset_scan.zig");

pub const Error = error{
    /// The destination already exists; the caller reports it and changes nothing.
    DestinationExists,
};

fn exists(io: std.Io, path: []const u8) bool {
    const file = std.Io.Dir.cwd().openFile(io, path, .{}) catch return false;
    file.close(io);
    return true;
}

/// Rename a project-relative asset. The caller validated both names; the only
/// safety this adds is refusing to clobber a different asset.
pub fn rename(io: std.Io, from: []const u8, to: []const u8) !void {
    if (exists(io, to)) return Error.DestinationExists;
    try std.Io.Dir.cwd().rename(from, std.Io.Dir.cwd(), to, io);
}

/// Delete a project-relative asset. The UI asks for confirmation first.
pub fn remove(io: std.Io, path: []const u8) !void {
    try std.Io.Dir.cwd().deleteFile(io, path);
}

/// Copy an outside file into the project under `dest` (project-relative).
pub fn import(io: std.Io, source: []const u8, dest: []const u8) !void {
    if (exists(io, dest)) return Error.DestinationExists;
    try std.Io.Dir.cwd().copyFile(source, std.Io.Dir.cwd(), dest, io, .{});
}

/// Remove one project directory and everything under it. The UI asks for
/// confirmation first and never targets the root (an empty path is refused
/// here as the last line of defence).
pub fn removeFolder(io: std.Io, path: []const u8) !void {
    if (path.len == 0) return error.PathTooLong;
    try std.Io.Dir.cwd().deleteTree(io, path);
}

/// Create one directory inside an existing project folder. The caller
/// validated the name (no separators), so this cannot create a tree.
pub fn createFolder(io: std.Io, path: []const u8) !void {
    if (exists(io, path)) return Error.DestinationExists;
    try std.Io.Dir.cwd().createDir(io, path, .default_dir);
}

/// Rewrite `.ember/folders` from the live tree rows, so the boot scan can
/// replay the folders the editor knows about (see `asset_scan.manifest_rel`).
/// Listing every row keeps the manifest in step with a create or a rename
/// without a second bookkeeping structure; the root ("") is never a row to
/// restore because `scan` seeds it itself.
pub fn rememberFolders(io: std.Io, root: []const u8, folders: []const [asset_scan.max_folder_name:0]u8) !void {
    var path_buf: [128]u8 = undefined;
    const manifest = asset_scan.manifestPath(&path_buf, root) orelse return error.PathTooLong;
    const dir = std.fs.path.dirname(manifest) orelse return error.PathTooLong;
    std.Io.Dir.cwd().createDirPath(io, dir) catch |err| switch (err) {
        error.PathAlreadyExists => {},
        else => return err,
    };
    // One line per folder, each up to max_folder_name bytes: the manifest
    // buffer must hold the whole list the tree can show.
    var text_buf: [asset_scan.max_folders * (asset_scan.max_folder_name + 1)]u8 = undefined;
    var len: usize = 0;
    for (folders) |folder| {
        const path = std.mem.sliceTo(&folder, 0);
        if (path.len == 0) continue;
        const line = std.fmt.bufPrint(text_buf[len..], "{s}\n", .{path}) catch return error.ManifestFull;
        len += line.len;
    }
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = manifest, .data = text_buf[0..len] });
}

/// Rename one project directory. Its contents move with it, so the caller then
/// rewrites every path it holds with `remapPrefix`. A missing source or an
/// existing destination is an error and touches nothing.
pub fn renameFolder(io: std.Io, from: []const u8, to: []const u8) !void {
    if (from.len == 0) return error.PathTooLong;
    if (exists(io, to)) return Error.DestinationExists;
    try std.Io.Dir.cwd().rename(from, std.Io.Dir.cwd(), to, io);
}

/// Rewrite `path` when it is `from` or sits below it: `scripts/ai/x.lua` under
/// `scripts/ai` becomes `enemies/x.lua`. Borrows `out`; null means the path is
/// outside the renamed folder and must be left alone.
pub fn remapPrefix(path: []const u8, from: []const u8, to: []const u8, out: []u8) ?[]u8 {
    if (from.len == 0) return null;
    if (std.mem.eql(u8, path, from)) return std.fmt.bufPrint(out, "{s}", .{to}) catch null;
    if (path.len > from.len and path[from.len] == '/' and std.mem.startsWith(u8, path, from))
        return std.fmt.bufPrint(out, "{s}{s}", .{ to, path[from.len..] }) catch null;
    return null;
}

/// The first free `name copy.ext` (then `name copy 2.ext`…) beside `path`.
/// The result borrows `buf`, so the caller uses it before building the next
/// candidate — which is exactly the copy + install sequence.
pub fn copyName(io: std.Io, path: []const u8, buf: *[asset_scan.max_name]u8) ?[]const u8 {
    const dir = std.fs.path.dirname(path) orelse "";
    const base = std.fs.path.basename(path);
    const ext = std.fs.path.extension(base);
    const stem = base[0 .. base.len - ext.len];
    var prefix_buf: [64]u8 = undefined;
    const prefix = std.fmt.bufPrint(&prefix_buf, "{s}{s}", .{
        dir, if (dir.len == 0) "" else "/",
    }) catch return null;
    var n: usize = 1;
    while (n <= 99) : (n += 1) {
        const full = if (n == 1)
            std.fmt.bufPrint(buf, "{s}{s} copy{s}", .{ prefix, stem, ext })
        else
            std.fmt.bufPrint(buf, "{s}{s} copy {d}{s}", .{ prefix, stem, n, ext });
        const name = full catch return null;
        if (!exists(io, name)) return name;
    }
    return null;
}

const testing = std.testing;

fn touch(io: std.Io, path: []const u8, data: []const u8) !void {
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = data });
}

fn read(io: std.Io, path: []const u8, buf: []u8) ![]const u8 {
    return std.Io.Dir.cwd().readFile(io, path, buf);
}

test "rename moves the bytes and leaves the old name free" {
    const io = std.Io.Threaded.global_single_threaded.io();
    const root = ".zig-cache/tmp-asset-actions";
    std.Io.Dir.cwd().deleteTree(io, root) catch {};
    defer std.Io.Dir.cwd().deleteTree(io, root) catch {};
    try std.Io.Dir.cwd().createDirPath(io, root ++ "/scripts");
    try touch(io, root ++ "/scripts/old.lua", "return 1\n");

    try rename(io, root ++ "/scripts/old.lua", root ++ "/scripts/new.lua");

    var buf: [64]u8 = undefined;
    try testing.expectEqualStrings("return 1\n", try read(io, root ++ "/scripts/new.lua", &buf));
    try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().openFile(io, root ++ "/scripts/old.lua", .{}));
}

test "rename refuses to overwrite an existing asset" {
    const io = std.Io.Threaded.global_single_threaded.io();
    const root = ".zig-cache/tmp-asset-actions-clobber";
    std.Io.Dir.cwd().deleteTree(io, root) catch {};
    defer std.Io.Dir.cwd().deleteTree(io, root) catch {};
    try std.Io.Dir.cwd().createDirPath(io, root);
    try touch(io, root ++ "/a.lua", "a\n");
    try touch(io, root ++ "/b.lua", "b\n");

    try testing.expectError(Error.DestinationExists, rename(io, root ++ "/a.lua", root ++ "/b.lua"));

    var buf: [16]u8 = undefined;
    try testing.expectEqualStrings("b\n", try read(io, root ++ "/b.lua", &buf));
    try testing.expectEqualStrings("a\n", try read(io, root ++ "/a.lua", &buf));
}

test "delete removes the file and is an error on a missing one" {
    const io = std.Io.Threaded.global_single_threaded.io();
    const root = ".zig-cache/tmp-asset-actions-delete";
    std.Io.Dir.cwd().deleteTree(io, root) catch {};
    defer std.Io.Dir.cwd().deleteTree(io, root) catch {};
    try std.Io.Dir.cwd().createDirPath(io, root);
    try touch(io, root ++ "/gone.lua", "x\n");

    try remove(io, root ++ "/gone.lua");
    try testing.expect(!exists(io, root ++ "/gone.lua"));
    try testing.expectError(error.FileNotFound, remove(io, root ++ "/gone.lua"));
}

test "import copies the source into the project and never overwrites" {
    const io = std.Io.Threaded.global_single_threaded.io();
    const root = ".zig-cache/tmp-asset-actions-import";
    std.Io.Dir.cwd().deleteTree(io, root) catch {};
    defer std.Io.Dir.cwd().deleteTree(io, root) catch {};
    try std.Io.Dir.cwd().createDirPath(io, root ++ "/scripts");
    try touch(io, root ++ "/from-elsewhere.lua", "local hp = 10\n");

    try import(io, root ++ "/from-elsewhere.lua", root ++ "/scripts/imported.lua");

    var buf: [64]u8 = undefined;
    try testing.expectEqualStrings("local hp = 10\n", try read(io, root ++ "/scripts/imported.lua", &buf));
    // Importing the same name again is refused, not a silent replace.
    try testing.expectError(
        Error.DestinationExists,
        import(io, root ++ "/from-elsewhere.lua", root ++ "/scripts/imported.lua"),
    );
}

test "createFolder makes one directory and refuses an existing one" {
    const io = std.Io.Threaded.global_single_threaded.io();
    const root = ".zig-cache/tmp-asset-actions-mkdir";
    std.Io.Dir.cwd().deleteTree(io, root) catch {};
    defer std.Io.Dir.cwd().deleteTree(io, root) catch {};
    try std.Io.Dir.cwd().createDirPath(io, root ++ "/scripts");

    try createFolder(io, root ++ "/scripts/enemies");
    var dir = try std.Io.Dir.cwd().openDir(io, root ++ "/scripts/enemies", .{});
    dir.close(io);
    try testing.expectError(Error.DestinationExists, createFolder(io, root ++ "/scripts/enemies"));
}

test "the manifest lists the live rows and skips the root" {
    const io = std.Io.Threaded.global_single_threaded.io();
    const root = ".zig-cache/tmp-asset-actions-manifest";
    std.Io.Dir.cwd().deleteTree(io, root) catch {};
    defer std.Io.Dir.cwd().deleteTree(io, root) catch {};
    try std.Io.Dir.cwd().createDirPath(io, root ++ "/scripts");

    var folders: [3][asset_scan.max_folder_name:0]u8 = @splat(@splat(0));
    @memcpy(folders[1][0..7], "enemies");
    @memcpy(folders[2][0..10], "scripts/ai");
    try rememberFolders(io, root, &folders);

    var buf: [256]u8 = undefined;
    try testing.expectEqualStrings("enemies\nscripts/ai\n", try read(io, root ++ "/.ember/folders", &buf));
    // Rewriting is idempotent: it replaces the file instead of appending.
    try rememberFolders(io, root, &folders);
    try testing.expectEqualStrings("enemies\nscripts/ai\n", try read(io, root ++ "/.ember/folders", &buf));
}

test "renaming a folder moves it and remaps the paths below it" {
    const io = std.Io.Threaded.global_single_threaded.io();
    const root = ".zig-cache/tmp-asset-actions-folder";
    std.Io.Dir.cwd().deleteTree(io, root) catch {};
    defer std.Io.Dir.cwd().deleteTree(io, root) catch {};
    try std.Io.Dir.cwd().createDirPath(io, root ++ "/scripts/ai");
    try touch(io, root ++ "/scripts/ai/seek.lua", "return 1\n");

    try renameFolder(io, root ++ "/scripts/ai", root ++ "/enemies");

    try testing.expect(exists(io, root ++ "/enemies/seek.lua"));
    try testing.expect(!exists(io, root ++ "/scripts/ai"));
    try testing.expectError(Error.DestinationExists, renameFolder(io, root ++ "/enemies", root ++ "/enemies"));

    var buf: [64]u8 = undefined;
    try testing.expectEqualStrings("enemies/seek.lua", remapPrefix("scripts/ai/seek.lua", "scripts/ai", "enemies", &buf).?);
    try testing.expectEqualStrings("enemies", remapPrefix("scripts/ai", "scripts/ai", "enemies", &buf).?);
    // Only whole segments below the renamed folder follow it.
    try testing.expect(remapPrefix("scripts/aix/seek.lua", "scripts/ai", "enemies", &buf) == null);
    try testing.expect(remapPrefix("scripts/coin.lua", "scripts/ai", "enemies", &buf) == null);
    try testing.expect(remapPrefix("scripts/ai/seek.lua", "", "enemies", &buf) == null);
}

test "copyName walks to the first free duplicate beside the file" {
    const io = std.Io.Threaded.global_single_threaded.io();
    const root = ".zig-cache/tmp-copyname";
    std.Io.Dir.cwd().deleteTree(io, root) catch {};
    defer std.Io.Dir.cwd().deleteTree(io, root) catch {};
    try std.Io.Dir.cwd().createDirPath(io, root ++ "/scripts");
    const path = root ++ "/scripts/player.lua";
    try touch(io, path, "return 1\n");

    var buf: [asset_scan.max_name]u8 = undefined;
    const first = copyName(io, path, &buf).?;
    try testing.expectEqualStrings(root ++ "/scripts/player copy.lua", first);
    try touch(io, first, "return 1\n");

    var buf2: [asset_scan.max_name]u8 = undefined;
    const second = copyName(io, path, &buf2).?;
    try testing.expectEqualStrings(root ++ "/scripts/player copy 2.lua", second);
}

test "removing a folder takes its contents and nothing beside it" {
    const io = std.Io.Threaded.global_single_threaded.io();
    const root = ".zig-cache/tmp-asset-actions-rmdir";
    std.Io.Dir.cwd().deleteTree(io, root) catch {};
    defer std.Io.Dir.cwd().deleteTree(io, root) catch {};
    try std.Io.Dir.cwd().createDirPath(io, root ++ "/scripts/ai");
    try touch(io, root ++ "/scripts/ai/seek.lua", "return 1\n");
    try touch(io, root ++ "/scripts/keep.lua", "return 2\n");

    try removeFolder(io, root ++ "/scripts/ai");

    try testing.expect(!exists(io, root ++ "/scripts/ai"));
    try testing.expect(exists(io, root ++ "/scripts/keep.lua"));
    // The root is never a target.
    try testing.expectError(error.PathTooLong, removeFolder(io, ""));
}

test "a rename keeps the destination folder unchanged" {
    // The UI builds `to` from dirname(from); this pins the invariant the other
    // way: renaming inside a nested folder does not flatten the path.
    const io = std.Io.Threaded.global_single_threaded.io();
    const root = ".zig-cache/tmp-asset-actions-nested";
    std.Io.Dir.cwd().deleteTree(io, root) catch {};
    defer std.Io.Dir.cwd().deleteTree(io, root) catch {};
    try std.Io.Dir.cwd().createDirPath(io, root ++ "/scripts/globals");
    try touch(io, root ++ "/scripts/globals/flow.lua", "return {}\n");

    const dir = std.fs.path.dirname(root ++ "/scripts/globals/flow.lua").?;
    var to_buf: [128]u8 = undefined;
    const to = try std.fmt.bufPrint(&to_buf, "{s}/state.lua", .{dir});
    try rename(io, root ++ "/scripts/globals/flow.lua", to);

    var name_buf: [128]u8 = undefined;
    const dest = try std.fmt.bufPrint(&name_buf, "{s}/state.lua", .{dir});
    try testing.expect(exists(io, dest));
}
