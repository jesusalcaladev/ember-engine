//! The content browser's project scan.
//!
//! The explorer walks the real project tree once, at boot, and hands the
//! browser a fixed list of project-relative paths:
//!
//! - every regular file under the root, in every folder the walk descends
//!   into (not just `.lua`/`.zson`: an image or a sound is content too),
//! - every folder the walk opened, so the tree can navigate to it,
//! - alphabetical order, so the grid reads like a file manager and not like
//!   the order the filesystem happened to return.
//!
//! It runs once at boot because the frame must never allocate: the result is
//! fixed-size arrays owned by the editor, and a click only indexes them.
//!
//! The walk skips what is not content: hidden entries (`.git`, `.zig-cache`,
//! `.tools`, `.ember`), build outputs (`zig-out`, `zig-pkg`), vendored
//! dependencies (`libs`) and the engine's own source/docs (`src`, `docs`,
//! `meta`), which in this repository would otherwise fill every slot before
//! the browser reached `assets/`.
//!
//! Folders the editor created itself are remembered in `.ember/folders` (one
//! project-relative path per line) and replayed by the boot scan: an EMPTY
//! folder has no file for the walk to find, so without that record it would
//! vanish on restart.

const std = @import("std");

/// How many files the grid can hold. One slot per file; the RML document
/// preallocates exactly this many tile rows.
pub const max_entries = 128;
/// The longest stored path, in bytes. A path that does not fit is dropped: a
/// file that cannot be named could neither be shown nor opened.
pub const max_name = 160;
pub const Names = [max_entries][max_name:0]u8;

/// What the details footer shows beside a name: the size and the last
/// modification time, captured by the same boot walk that lists the file
/// (a stat per file, once, never in a frame). Both stay parallel to `Names`
/// through the sort.
pub const Meta = struct {
    size: u64 = 0,
    mtime_ns: i96 = 0,
};
pub const Metas = [max_entries]Meta;

/// The project folders the tree can show, root included ("" is the project
/// root, labelled "Assets" by the UI).
pub const max_folders = 64;
pub const max_folder_name = max_name;
pub const Folders = [max_folders][max_folder_name:0]u8;

/// How deep the walk descends below the project root. A game project keeps
/// its content within a handful of levels; the cap is what keeps a
/// pathological tree from consuming the whole folder list on one branch.
pub const max_depth = 5;

fn fileExists(path: []const u8) bool {
    const io = std.Io.Threaded.global_single_threaded.io();
    const file = std.Io.Dir.cwd().openFile(io, path, .{}) catch return false;
    file.close(io);
    return true;
}

/// The folder the content browser shows: the directory the editor was started
/// in when it holds a `project.config`, else the bundled sample, else the
/// working directory. Having no `project.config` anywhere is a normal way to
/// start an empty project, so the fallback is silent.
pub fn projectRoot() []const u8 {
    if (fileExists("project.config")) return "";
    if (fileExists("samples/first-game/project.config")) return "samples/first-game";
    return "";
}

/// A name the editor can OPEN in one of its views: a Lua behaviour script,
/// a `.zson` document (a scene, or a prefab when it lives in `prefabs/`), or
/// an `.ember` resource (opened as text in the script workspace, F8).
pub fn isAssetName(name: []const u8) bool {
    return std.mem.endsWith(u8, name, ".lua") or std.mem.endsWith(u8, name, ".zson") or std.mem.endsWith(u8, name, ".ember");
}

/// A name the browser LISTS: any regular file that is not hidden (a dotfile
/// or an editor backup). Listing is wider than opening: an image or a sound
/// has no editor view yet, but it is still project content and the browser is
/// where a person expects to find it.
pub fn isListableName(name: []const u8) bool {
    if (name.len == 0 or name[0] == '.') return false;
    if (std.mem.endsWith(u8, name, "~")) return false;
    return true;
}

/// Directories the browser never descends into. `name` is one path segment.
fn skipDir(name: []const u8) bool {
    if (name.len == 0 or name[0] == '.') return true; // .git, .zig-cache, .tools, .ember
    const skipped = [_][]const u8{ "zig-out", "zig-pkg", "libs", "src", "docs", "meta" };
    for (skipped) |s| if (std.mem.eql(u8, name, s)) return true;
    return false;
}

/// The project-relative path of one entry, or null when it does not fit a
/// slot (a path that cannot be stored could be neither shown nor opened).
fn entryPath(buf: *[max_name]u8, root: []const u8, sub: []const u8, name: []const u8) ?[]const u8 {
    const written = std.fmt.bufPrint(buf, "{s}{s}{s}{s}{s}", .{
        root,
        if (root.len == 0) "" else "/",
        sub,
        if (sub.len == 0) "" else "/",
        name,
    }) catch return null;
    return written;
}

/// Where the editor records the folders it created, relative to the project
/// root. It is read at boot and appended to outside the frame; a hand-edited
/// line is validated like any other path.
pub const manifest_rel = ".ember/folders";

/// The manifest path for `root` (empty for the working directory). `buf` must
/// hold `root` + the manifest name.
pub fn manifestPath(buf: []u8, root: []const u8) ?[]u8 {
    return std.fmt.bufPrint(buf, "{s}{s}{s}", .{
        root, if (root.len == 0) "" else "/", manifest_rel,
    }) catch null;
}

/// A manifest line only names one folder inside the project: no absolute
/// paths, no backslashes, no `.`/`..` segment and nothing that could not fit
/// a tree row.
fn isSafeFolder(path: []const u8) bool {
    if (path.len == 0 or path.len >= max_folder_name) return false;
    if (path[0] == '/') return false;
    if (std.mem.indexOfScalar(u8, path, '\\') != null) return false;
    var segments = std.mem.splitScalar(u8, path, '/');
    while (segments.next()) |segment| {
        if (segment.len == 0) return false;
        if (std.mem.eql(u8, segment, ".") or std.mem.eql(u8, segment, "..")) return false;
    }
    return true;
}

/// Replay `.ember/folders`: each remembered folder is walked from the root, so
/// the row and the assets inside it come back. A folder deleted outside the
/// editor simply fails to open and drops out of the tree; a missing manifest
/// is the normal first run.
fn loadRemembered(out: *Names, count: *usize, metas: *Metas, folders: *Folders, folder_count: *usize, root: []const u8) void {
    const io = std.Io.Threaded.global_single_threaded.io();
    var path_buf: [max_name + manifest_rel.len + 8]u8 = undefined;
    const manifest = manifestPath(&path_buf, root) orelse return;
    var text_buf: [max_folders * (max_folder_name + 1)]u8 = undefined;
    const text = std.Io.Dir.cwd().readFile(io, manifest, &text_buf) catch return;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        const folder = std.mem.trim(u8, line, " \t\r");
        if (!isSafeFolder(folder)) continue;
        // The walk may already have found it (the manifest records every row,
        // not only the created ones); re-walking would duplicate its tiles.
        if (hasFolder(folders.*, folder_count.*, folder)) continue;
        collect(out, count, metas, folders, folder_count, root, folder, max_depth);
    }
}

/// Records one folder for the tree, once. The root ("") is seeded by `scan`
/// itself, so an empty path is not a valid argument here.
fn addFolder(folders: *Folders, folder_count: *usize, path: []const u8) void {
    if (path.len == 0 or path.len >= folders[0].len) return;
    for (folders[0..folder_count.*]) |known| {
        if (std.mem.eql(u8, std.mem.sliceTo(&known, 0), path)) return;
    }
    if (folder_count.* >= folders.len) return;
    @memcpy(folders[folder_count.*][0..path.len], path);
    folders[folder_count.*][path.len] = 0;
    folder_count.* += 1;
}

fn hasFolder(folders: Folders, folder_count: usize, path: []const u8) bool {
    for (folders[0..folder_count]) |known| {
        if (std.mem.eql(u8, std.mem.sliceTo(&known, 0), path)) return true;
    }
    return false;
}

/// Add a folder discovered after boot (the content browser's "New Folder"):
/// a duplicate or a full list is refused, and parents stay before children.
/// Returns true when the row was added.
pub fn addFolderSorted(folders: *Folders, folder_count: *usize, path: []const u8) bool {
    if (path.len == 0 or path.len >= folders[0].len) return false;
    for (folders[0..folder_count.*]) |known| {
        if (std.mem.eql(u8, std.mem.sliceTo(&known, 0), path)) return false;
    }
    if (folder_count.* >= folders.len) return false;
    const before = folder_count.*;
    addFolder(folders, folder_count, path);
    sortFolders(folders, folder_count);
    return folder_count.* > before;
}

/// Lexicographic order puts a parent before its children ("scripts" <
/// "scripts/globals"), so the UI can indent a row by its depth without the
/// scan having to build a real tree.
pub fn sortFolders(folders: *Folders, folder_count: *usize) void {
    var i: usize = 1;
    while (i < folder_count.*) : (i += 1) {
        var j = i;
        while (j > 0 and std.mem.order(
            u8,
            std.mem.sliceTo(&folders[j - 1], 0),
            std.mem.sliceTo(&folders[j], 0),
        ) == .gt) : (j -= 1) {
            const tmp = folders[j];
            folders[j] = folders[j - 1];
            folders[j - 1] = tmp;
        }
    }
}

/// Case-insensitive alphabetical order: `Hero.png` sorts next to `hero.png`,
/// which is what a person reading a file list expects.
fn lessEntry(a: []const u8, b: []const u8) bool {
    return std.ascii.lessThanIgnoreCase(a, b);
}

/// Sorts the collected entries in place. Insertion sort: the list is bounded
/// by `max_entries` and this runs once at boot, so an O(n²) pass over at most
/// a few hundred names is cheaper than pulling in a different structure.
pub fn sortEntries(out: *Names, metas: *Metas, count: usize) void {
    var i: usize = 1;
    while (i < count) : (i += 1) {
        var j = i;
        while (j > 0 and lessEntry(
            std.mem.sliceTo(&out[j], 0),
            std.mem.sliceTo(&out[j - 1], 0),
        )) : (j -= 1) {
            const tmp = out[j];
            out[j] = out[j - 1];
            out[j - 1] = tmp;
            const mtmp = metas[j];
            metas[j] = metas[j - 1];
            metas[j - 1] = mtmp;
        }
    }
}

/// Collects the files of one project folder and descends into its
/// subfolders while `depth` remains. `root` is a prefix for the directory
/// (empty for the working directory itself), which is also what makes this
/// testable against a temporary tree. Every directory the walk actually
/// opens is added to `folders`.
pub fn collect(
    out: *Names,
    count: *usize,
    metas: *Metas,
    folders: *Folders,
    folder_count: *usize,
    root: []const u8,
    sub: []const u8,
    depth: u8,
) void {
    if (count.* >= out.len) return;
    const io = std.Io.Threaded.global_single_threaded.io();
    var dir_path: [512]u8 = undefined;
    const dir_rel = std.fmt.bufPrint(&dir_path, "{s}{s}{s}", .{
        root, if (root.len == 0) "" else "/", sub,
    }) catch return;
    var dir = std.Io.Dir.cwd().openDir(io, dir_rel, .{ .iterate = true }) catch return;
    defer dir.close(io);
    // A directory that opened is a folder the browser can navigate to. The
    // walk is the authority, so a project without `prefabs/` never shows one.
    if (sub.len != 0) addFolder(folders, folder_count, sub);
    var it = dir.iterate();
    while (it.next(io) catch null) |entry| {
        if (count.* >= out.len) return;
        if (entry.kind == .directory) {
            if (depth == 0 or skipDir(entry.name)) continue;
            var child_buf: [max_name]u8 = undefined;
            const child = std.fmt.bufPrint(&child_buf, "{s}{s}{s}", .{
                sub, if (sub.len == 0) "" else "/", entry.name,
            }) catch continue;
            collect(out, count, metas, folders, folder_count, root, child, depth - 1);
            continue;
        }
        if (!isListableName(entry.name)) continue;
        var full: [max_name]u8 = undefined;
        const path = entryPath(&full, root, sub, entry.name) orelse continue;
        @memcpy(out[count.*][0..path.len], full[0..path.len]);
        out[count.*][path.len] = 0;
        // One stat per listed file, at boot: the details footer reads it
        // from memory, so a click never touches the disk.
        metas[count.*] = if (dir.statFile(io, entry.name, .{})) |st|
            .{ .size = st.size, .mtime_ns = st.mtime.nanoseconds }
        else |_|
            .{};
        count.* += 1;
    }
}

/// The boot scan: the whole project tree, then the folders the editor
/// remembered. The root row ("") is seeded first so it is always row 0.
pub fn scan(out: *Names, count: *usize, metas: *Metas, folders: *Folders, folder_count: *usize) void {
    scanAt(out, count, metas, folders, folder_count, projectRoot());
}

/// `scan` against an explicit root, for tests and for tools that browse a
/// project other than the working directory's.
pub fn scanAt(out: *Names, count: *usize, metas: *Metas, folders: *Folders, folder_count: *usize, root: []const u8) void {
    count.* = 0;
    folders[0] = @splat(0);
    folder_count.* = 1;
    collect(out, count, metas, folders, folder_count, root, "", max_depth);
    loadRemembered(out, count, metas, folders, folder_count, root);
    sortFolders(folders, folder_count);
    sortEntries(out, metas, count.*);
}

const testing = std.testing;

fn touch(io: std.Io, path: []const u8) !void {
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = "x" });
}

fn contains(out: Names, count: usize, want: []const u8) bool {
    for (out[0..count]) |entry| {
        const got = std.mem.sliceTo(&entry, 0);
        if (std.mem.eql(u8, got, want)) return true;
    }
    return false;
}

test "the scan lists every file type, nested folders and root files" {
    const io = std.Io.Threaded.global_single_threaded.io();
    const root = ".zig-cache/tmp-asset-scan";
    std.Io.Dir.cwd().deleteTree(io, root) catch {};
    defer std.Io.Dir.cwd().deleteTree(io, root) catch {};

    try std.Io.Dir.cwd().createDirPath(io, root ++ "/scripts/globals");
    try std.Io.Dir.cwd().createDirPath(io, root ++ "/prefabs");
    try std.Io.Dir.cwd().createDirPath(io, root ++ "/assets/sprites");
    try std.Io.Dir.cwd().createDirPath(io, root ++ "/src/engine");
    try touch(io, root ++ "/scripts/player.lua");
    try touch(io, root ++ "/scripts/coin.lua");
    try touch(io, root ++ "/scripts/globals/flow.lua");
    try touch(io, root ++ "/scripts/notes.md");
    try touch(io, root ++ "/prefabs/enemy.zson");
    try touch(io, root ++ "/assets/sprites/hero.png");
    try touch(io, root ++ "/assets/sprites/loop.wav");
    try touch(io, root ++ "/game.zson");
    try touch(io, root ++ "/project.config");
    try touch(io, root ++ "/.hidden.lua");
    // `src` is engine source, not content: the walk does not descend into it.
    try touch(io, root ++ "/src/engine/mod.zig");

    var out: Names = @splat(@splat(0));
    var count: usize = 0;
    var metas: Metas = @splat(.{});
    var folders: Folders = @splat(@splat(0));
    var folder_count: usize = 0;
    scanAt(&out, &count, &metas, &folders, &folder_count, root);

    // The tree is every directory the walk opened, root first, parents before
    // children.
    const expected_folders = [_][]const u8{
        "", "assets", "assets/sprites", "prefabs", "scripts", "scripts/globals",
    };
    for (expected_folders) |want| {
        var found = false;
        for (folders[0..folder_count]) |row| {
            if (std.mem.eql(u8, std.mem.sliceTo(&row, 0), want)) found = true;
        }
        try testing.expect(found);
    }
    var has_src = false;
    for (folders[0..folder_count]) |row| {
        if (std.mem.eql(u8, std.mem.sliceTo(&row, 0), "src")) has_src = true;
    }
    try testing.expect(!has_src);

    // Every non-hidden file is listed, whatever its extension...
    const expected = [_][]const u8{
        "scripts/player.lua", "scripts/coin.lua", "scripts/globals/flow.lua",
        "scripts/notes.md",   "prefabs/enemy.zson", "assets/sprites/hero.png",
        "assets/sprites/loop.wav", "game.zson",     "project.config",
    };
    for (expected) |want| {
        var full_buf: [max_name]u8 = undefined;
        const full = std.fmt.bufPrint(&full_buf, "{s}/{s}", .{ root, want }) catch unreachable;
        try testing.expect(contains(out, count, full));
    }
    // ...and a hidden file is not.
    var hidden_buf: [max_name]u8 = undefined;
    const hidden = std.fmt.bufPrint(&hidden_buf, "{s}/.hidden.lua", .{root}) catch unreachable;
    try testing.expect(!contains(out, count, hidden));
}

test "entries come out in case-insensitive alphabetical order" {
    const io = std.Io.Threaded.global_single_threaded.io();
    const root = ".zig-cache/tmp-asset-scan-sort";
    std.Io.Dir.cwd().deleteTree(io, root) catch {};
    defer std.Io.Dir.cwd().deleteTree(io, root) catch {};
    try std.Io.Dir.cwd().createDirPath(io, root);
    for ([_][]const u8{ "zeta.lua", "Alpha.lua", "beta.lua", "alpha.png" }) |name| {
        var buf: [128]u8 = undefined;
        try touch(io, try std.fmt.bufPrint(&buf, "{s}/{s}", .{ root, name }));
    }

    var out: Names = @splat(@splat(0));
    var count: usize = 0;
    var metas: Metas = @splat(.{});
    var folders: Folders = @splat(@splat(0));
    var folder_count: usize = 0;
    scanAt(&out, &count, &metas, &folders, &folder_count, root);

    try testing.expectEqual(@as(usize, 4), count);
    const order = [_][]const u8{ "Alpha.lua", "alpha.png", "beta.lua", "zeta.lua" };
    for (order, 0..) |want, i| {
        const got = std.mem.sliceTo(&out[i], 0);
        try testing.expect(std.mem.endsWith(u8, got, want));
    }
}

test "a folder created after boot lands in sorted order" {
    var folders: Folders = @splat(@splat(0));
    var count: usize = 0;
    folders[0] = @splat(0); // the project root, as `scan` seeds it
    count = 1;
    try testing.expect(addFolderSorted(&folders, &count, "scripts/enemies"));
    try testing.expect(addFolderSorted(&folders, &count, "prefabs"));
    try testing.expect(!addFolderSorted(&folders, &count, "prefabs"));
    try testing.expectEqual(@as(usize, 3), count);
    try testing.expectEqualStrings("", std.mem.sliceTo(&folders[0], 0));
    try testing.expectEqualStrings("prefabs", std.mem.sliceTo(&folders[1], 0));
    try testing.expectEqualStrings("scripts/enemies", std.mem.sliceTo(&folders[2], 0));
}

test "a folder the editor created comes back with its assets" {
    const io = std.Io.Threaded.global_single_threaded.io();
    const root = ".zig-cache/tmp-asset-scan-remembered";
    std.Io.Dir.cwd().deleteTree(io, root) catch {};
    defer std.Io.Dir.cwd().deleteTree(io, root) catch {};
    try std.Io.Dir.cwd().createDirPath(io, root ++ "/enemies");
    try std.Io.Dir.cwd().createDirPath(io, root ++ "/.ember");
    try touch(io, root ++ "/enemies/hollow.lua");
    // A hand-edited manifest may hold junk; only real project folders load.
    try std.Io.Dir.cwd().writeFile(io, .{
        .sub_path = root ++ "/.ember/folders",
        .data = "enemies\n../escape\n/absolute\n.\nmissing\n",
    });

    var out: Names = @splat(@splat(0));
    var count: usize = 0;
    var metas: Metas = @splat(.{});
    var folders: Folders = @splat(@splat(0));
    var folder_count: usize = 0;
    scanAt(&out, &count, &metas, &folders, &folder_count, root);

    try testing.expectEqual(@as(usize, 2), folder_count);
    try testing.expectEqualStrings("", std.mem.sliceTo(&folders[0], 0));
    try testing.expectEqualStrings("enemies", std.mem.sliceTo(&folders[1], 0));
    try testing.expectEqual(@as(usize, 1), count);
    const got = std.mem.sliceTo(&out[0], 0);
    try testing.expect(std.mem.endsWith(u8, got, "/enemies/hollow.lua"));
}

test "a manifest path stays inside the project root" {
    var buf: [64]u8 = undefined;
    try testing.expectEqualStrings("proj/.ember/folders", manifestPath(&buf, "proj").?);
    try testing.expectEqualStrings(".ember/folders", manifestPath(&buf, "").?);
}

test "only scripts and zson documents are openable, but every file is listable" {
    try testing.expect(isAssetName("player.lua"));
    try testing.expect(isAssetName("data/animals/fox.ember"));
    try testing.expect(isAssetName("game.zson"));
    try testing.expect(!isAssetName("player.lua.bak"));
    try testing.expect(!isAssetName("check-icons.sh"));
    try testing.expect(!isAssetName("project.config"));

    try testing.expect(isListableName("hero.png"));
    try testing.expect(isListableName("jump.wav"));
    try testing.expect(isListableName("project.config"));
    try testing.expect(!isListableName(".gitignore"));
    try testing.expect(!isListableName("player.lua~"));
    try testing.expect(!isListableName(""));
}

test "a full list stops collecting instead of overflowing" {
    const io = std.Io.Threaded.global_single_threaded.io();
    const root = ".zig-cache/tmp-asset-scan-full";
    std.Io.Dir.cwd().deleteTree(io, root) catch {};
    defer std.Io.Dir.cwd().deleteTree(io, root) catch {};
    try std.Io.Dir.cwd().createDirPath(io, root ++ "/scripts");
    var i: usize = 0;
    var name: [96]u8 = undefined;
    while (i < max_entries + 6) : (i += 1) {
        const rel = try std.fmt.bufPrint(&name, "{s}/scripts/s{d}.lua", .{ root, i });
        try touch(io, rel);
    }
    var out: Names = @splat(@splat(0));
    var count: usize = 0;
    var metas: Metas = @splat(.{});
    var folders: Folders = @splat(@splat(0));
    var folder_count: usize = 0;
    collect(&out, &count, &metas, &folders, &folder_count, root, "scripts", 0);
    try testing.expectEqual(max_entries, count);
    // The folder list has its own cap, and one folder was found.
    try testing.expectEqual(@as(usize, 1), folder_count);
}

test "the walk stops at the depth cap" {
    const io = std.Io.Threaded.global_single_threaded.io();
    const root = ".zig-cache/tmp-asset-scan-depth";
    std.Io.Dir.cwd().deleteTree(io, root) catch {};
    defer std.Io.Dir.cwd().deleteTree(io, root) catch {};
    // Build the path incrementally and only ever append into the buffer:
    // reusing its slice as bufPrint's input would alias read and write.
    var deep: [256]u8 = undefined;
    var len: usize = 0;
    const base = try std.fmt.bufPrint(deep[0..], "{s}", .{root});
    len = base.len;
    for (0..max_depth + 2) |i| {
        const next = try std.fmt.bufPrint(deep[len..], "/d{d}", .{i});
        len += next.len;
        try std.Io.Dir.cwd().createDirPath(io, deep[0..len]);
    }
    const leaf = try std.fmt.bufPrint(deep[len..], "/deep.lua", .{});
    try touch(io, deep[0 .. len + leaf.len]);

    var out: Names = @splat(@splat(0));
    var count: usize = 0;
    var metas: Metas = @splat(.{});
    var folders: Folders = @splat(@splat(0));
    var folder_count: usize = 0;
    scanAt(&out, &count, &metas, &folders, &folder_count, root);
    // The file below the cap is not reached; the folders above it are rows.
    try testing.expectEqual(@as(usize, 0), count);
    try testing.expectEqual(@as(usize, 1 + max_depth), folder_count);
}
