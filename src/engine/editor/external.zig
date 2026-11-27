//! The boundary between the Ember editor and an editor the developer chose.
//!
//! Ember stays authoritative for the PROJECT: it owns the paths, the buffers
//! and the reload decision. This module only (a) launches a process with an
//! explicit argv, (b) answers "did this file change on disk?", and (c) writes
//! the small JSON file an outside LSP-like client reads. There is no UI here,
//! so the same code runs in the editor, in the headless tests and in the
//! `ember-bridge` CLI.
//!
//! ## No shell, ever
//!
//! `$EMBER_EDITOR` is TEXT, not a command line for `/bin/sh`. A value like
//! `code --wait` splits into two argv entries; a value with `;` or `&&` stays
//! a literal argument, so a pasted string cannot run a second program. The
//! only "splitting" that happens is on ASCII whitespace, by `splitCommand`.
//!
//! ## Why the child is reaped on another thread
//!
//! `wait()` on a GUI editor blocks until the user closes it — hours. Waiting
//! on the frame thread would freeze Ember; never waiting leaves a zombie per
//! open. So the caller spawns and returns immediately, and a detached reaper
//! thread owns the `wait()`. The frame never blocks, and the kernel still
//! gets its `wait4`. `Child.init`/`Child.spawn` as methods are a pre-0.17 API;
//! in 0.17 the equivalents are `std.process.spawn(io, .{ .argv = ... })` and
//! `child.wait(io)`, used here.

const std = @import("std");
const builtin = @import("builtin");

pub const max_command = 128;
pub const default_command: []const u8 = if (builtin.os.tag == .windows) "code.cmd" else "code";

/// Where an outside client looks for diagnostics by default. The editor never
/// guesses a second location: the bridge CLI and this module share this one
/// constant.
pub const diagnostics_path = ".ember/diagnostics.json";

fn defaultBuffer() [max_command]u8 {
    var buf: [max_command]u8 = @splat(0);
    @memcpy(buf[0..default_command.len], default_command);
    return buf;
}

/// The configured external editor command. Fixed-size on purpose: it lives on
/// `Editor` and inside the CLI's stack frame, and a command longer than 127
/// bytes is truncated rather than heap-allocated at a click site.
pub const Config = struct {
    command: [max_command]u8 = defaultBuffer(),
    len: usize = default_command.len,

    pub fn default() Config {
        return .{};
    }

    /// Copies a command, leaving room for the NUL the C env uses and keeping
    /// `get()` valid even when the source dies immediately afterwards.
    pub fn set(self: *Config, text: []const u8) void {
        const n = @min(text.len, self.command.len - 1);
        @memcpy(self.command[0..n], text[0..n]);
        self.command[n] = 0;
        self.len = n;
    }

    pub fn get(self: *const Config) []const u8 {
        return self.command[0..self.len];
    }

    /// `$EMBER_EDITOR`, or the default. An EMPTY value falls back too: a
    /// variable that exists but names no program is not a configuration.
    pub fn fromEnv(allocator: std.mem.Allocator) Config {
        var cfg = Config{};
        if (envValue(allocator, "EMBER_EDITOR")) |value| {
            defer allocator.free(value);
            const trimmed = std.mem.trim(u8, value, " \t\r\n");
            if (trimmed.len > 0) cfg.set(trimmed);
        }
        return cfg;
    }

    /// The same rule, for a process that was handed `std.process.Init.Minimal`
    /// (the bridge CLI): use the environ it was given instead of probing.
    pub fn fromEnviron(allocator: std.mem.Allocator, environ: std.process.Environ) Config {
        var cfg = Config{};
        const value = std.process.Environ.getAlloc(environ, allocator, "EMBER_EDITOR") catch return cfg;
        defer allocator.free(value);
        const trimmed = std.mem.trim(u8, value, " \t\r\n");
        if (trimmed.len > 0) cfg.set(trimmed);
        return cfg;
    }
};

/// Reads one variable into caller-owned memory, or null.
///
/// `getenv` is used when libc is linked (it is for both the editor and the
/// bridge). The `/proc` fallback is why this file still compiles in the
/// headless editor-core tests, which do not link libc and therefore cannot
/// call `std.c.getenv`.
fn envValue(allocator: std.mem.Allocator, comptime name: []const u8) ?[]u8 {
    if (builtin.link_libc) {
        // A comptime sentinel array: `std.c.getenv` needs a C string, and a
        // comptime slice cannot be concatenated with `++`.
        const key = comptime blk: {
            var buf: [name.len + 1:0]u8 = undefined;
            @memcpy(buf[0..name.len], name);
            buf[name.len] = 0;
            break :blk buf;
        };
        const raw = std.c.getenv(&key) orelse return null;
        return allocator.dupe(u8, std.mem.span(raw)) catch null;
    }
    if (builtin.os.tag != .linux) return null;
    const io = std.Io.Threaded.global_single_threaded.io();
    const bytes = std.Io.Dir.cwd().readFileAlloc(io, "/proc/self/environ", allocator, .limited(1 << 16)) catch return null;
    defer allocator.free(bytes);
    var it = std.mem.splitScalar(u8, bytes, 0);
    while (it.next()) |entry| {
        const eq = std.mem.indexOfScalar(u8, entry, '=') orelse continue;
        if (std.mem.eql(u8, entry[0..eq], name))
            return allocator.dupe(u8, entry[eq + 1 ..]) catch null;
    }
    return null;
}

/// Splits `command` on whitespace into `argv`, then appends `extra`. Returns
/// the number of entries written; if `argv` fills up the rest is DROPPED,
/// never written past the end. No quotes, no globs, no shell — by design.
pub fn splitCommand(argv: [][]const u8, command: []const u8, extra: []const []const u8) usize {
    var count: usize = 0;
    var it = std.mem.tokenizeAny(u8, command, " \t\r\n");
    while (it.next()) |word| {
        if (count == argv.len) return count;
        argv[count] = word;
        count += 1;
    }
    for (extra) |arg| {
        if (count == argv.len) break;
        argv[count] = arg;
        count += 1;
    }
    return count;
}

const Reaper = struct {
    child: std.process.Child,
    io: std.Io,
    allocator: std.mem.Allocator,

    /// The ONLY owner of the child after `openFile` returns. `wait` is
    /// blocking; on this thread that is exactly what we want.
    fn run(self: *Reaper) void {
        defer self.allocator.destroy(self);
        _ = self.child.wait(self.io) catch {};
    }
};

/// Launches the configured editor on `path` and returns as soon as the child
/// exists. Errors are returned, never thrown into a frame: the caller logs
/// them and carries on.
///
/// `allocator` is used only for the small reaper context (allocation happens
/// on the preFrame side of the frame guard); argv itself is a stack buffer.
pub fn openFile(allocator: std.mem.Allocator, cfg: Config, path: []const u8) !void {
    if (path.len == 0) return error.EmptyPath;

    // 128 command bytes => at most 64 one-character words, plus the path.
    var argv_buf: [max_command + 2][]const u8 = undefined;
    const argc = splitCommand(&argv_buf, cfg.get(), &.{path});
    if (argc == 0) return error.EmptyCommand;

    const io = std.Io.Threaded.global_single_threaded.io();
    const child = try std.process.spawn(io, .{
        .argv = argv_buf[0..argc],
        // The editor is a separate program: its output is not Ember's log.
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    });

    const reaper = try allocator.create(Reaper);
    reaper.* = .{ .child = child, .io = io, .allocator = allocator };

    if (builtin.single_threaded) {
        // No thread to hand the wait to. Reap here rather than leave a
        // zombie; this build cannot be the windowed editor anyway.
        defer allocator.destroy(reaper);
        _ = reaper.child.wait(io) catch {};
        return;
    }
    const thread = std.Thread.spawn(.{}, Reaper.run, .{reaper}) catch {
        // Thread exhaustion is the rare case where blocking briefly is
        // better than leaking a child process.
        defer allocator.destroy(reaper);
        _ = reaper.child.wait(io) catch {};
        return;
    };
    thread.detach();
}

/// Modification time in nanoseconds, or null when the file does not exist (or
/// cannot be stat'ed). Null means "no evidence", not "zero": zero is a valid
/// epoch timestamp and must not be mistaken for a missing file.
pub fn stamp(path: []const u8) ?i128 {
    const io = std.Io.Threaded.global_single_threaded.io();
    const st = std.Io.Dir.cwd().statFile(io, path, .{}) catch return null;
    return @intCast(st.mtime.nanoseconds);
}

/// True only when the file is readable NOW and its stamp differs from a
/// previously known one. A null baseline means "not primed yet", so this
/// returns false — the caller primes the baseline explicitly instead of
/// treating every first observation as a change.
pub fn changed(path: []const u8, last: ?i128) bool {
    const previous = last orelse return false;
    const now = stamp(path) orelse return false;
    return now != previous;
}

/// One diagnostic. The two strings are NUL-terminated inside their fixed
/// buffers, the same convention the editor's other path fields use, so the
/// JSON writer never emits padding bytes.
pub const DiagnosticEntry = struct {
    path: [256]u8,
    line: u32,
    message: [256]u8,

    /// Zeroes the buffers first: a partially filled entry must not leak
    /// stale bytes from a previous diagnostic into the JSON.
    pub fn init(path: []const u8, line: u32, message: []const u8) DiagnosticEntry {
        var e = DiagnosticEntry{
            .path = @splat(0),
            .line = line,
            .message = @splat(0),
        };
        @memcpy(e.path[0..@min(path.len, e.path.len - 1)], path[0..@min(path.len, e.path.len - 1)]);
        @memcpy(e.message[0..@min(message.len, e.message.len - 1)], message[0..@min(message.len, e.message.len - 1)]);
        return e;
    }

    pub fn pathSlice(self: *const DiagnosticEntry) []const u8 {
        return std.mem.sliceTo(&self.path, 0);
    }

    pub fn messageSlice(self: *const DiagnosticEntry) []const u8 {
        return std.mem.sliceTo(&self.message, 0);
    }
};

/// Writes a JSON array of diagnostics to `path` (normally
/// `diagnostics_path`), creating the parent directory first.
///
/// Manual JSON with escaping, not `engine.core.json`: that writer uses libc
/// `open()` and NUL-terminated paths, while this module has to compile in the
/// headless editor-core tests where libc is absent.
pub fn writeDiagnostics(allocator: std.mem.Allocator, path: []const u8, entries: []const DiagnosticEntry) !void {
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    const w = &out.writer;

    try w.writeAll("[");
    for (entries, 0..) |*entry, i| {
        if (i != 0) try w.writeAll(",");
        try w.writeAll("{\"path\":");
        try writeJsonString(w, entry.pathSlice());
        try w.writeAll(",\"line\":");
        try w.print("{d}", .{entry.line});
        try w.writeAll(",\"message\":");
        try writeJsonString(w, entry.messageSlice());
        try w.writeAll("}");
    }
    try w.writeAll("]\n");

    const io = std.Io.Threaded.global_single_threaded.io();
    if (std.Io.Dir.path.dirname(path)) |dir| {
        if (!std.mem.eql(u8, dir, ".") and dir.len > 0)
            try std.Io.Dir.cwd().createDirPath(io, dir);
    }
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = out.writer.buffered() });
}

/// The common case: write to the one path every client agrees on. Keeping
/// this a wrapper means a caller cannot quietly invent a second filename.
pub fn writeDefaultDiagnostics(allocator: std.mem.Allocator, entries: []const DiagnosticEntry) !void {
    return writeDiagnostics(allocator, diagnostics_path, entries);
}

/// The minimum escaping a JSON string needs: quotes, backslashes and the
/// control bytes below 0x20. Everything else (including UTF-8) passes through
/// unchanged, which keeps the output readable and small.
fn writeJsonString(w: *std.Io.Writer, text: []const u8) !void {
    try w.writeByte('"');
    for (text) |ch| {
        switch (ch) {
            '"' => try w.writeAll("\\\""),
            '\\' => try w.writeAll("\\\\"),
            '\n' => try w.writeAll("\\n"),
            '\r' => try w.writeAll("\\r"),
            '\t' => try w.writeAll("\\t"),
            // The three named escapes above are inside 0...0x1f; Zig rejects
            // overlapping switch ranges, so leave those bytes out here.
            0...8, 11...12, 14...0x1f => try w.print("\\u00{x:0>2}", .{ch}),
            else => try w.writeByte(ch),
        }
    }
    try w.writeByte('"');
}

test "config holds the default and truncates long commands" {
    const cfg = Config{};
    try std.testing.expectEqualStrings(default_command, cfg.get());
    var other = Config{};
    other.set("nvim --clean");
    try std.testing.expectEqualStrings("nvim --clean", other.get());
    var long = Config{};
    long.set(@as([max_command + 8]u8, @splat('x'))[0..]);
    try std.testing.expectEqual(max_command - 1, long.get().len);
}

test "splitCommand never interprets shell syntax" {
    var argv: [8][]const u8 = undefined;
    // Every word stays a SEPARATE argv entry: `;`, `/` and `-rf` are ordinary
    // bytes here, not shell syntax. The extra path is appended as one more
    // entry, so a trailing `;` in the command can never start a second command.
    const n = splitCommand(&argv, "code --wait; rm -rf /", &.{"scripts/game.lua"});
    try std.testing.expectEqual(@as(usize, 6), n);
    try std.testing.expectEqualStrings("code", argv[0]);
    try std.testing.expectEqualStrings("--wait;", argv[1]);
    try std.testing.expectEqualStrings("rm", argv[2]);
    try std.testing.expectEqualStrings("-rf", argv[3]);
    try std.testing.expectEqualStrings("/", argv[4]);
    try std.testing.expectEqualStrings("scripts/game.lua", argv[5]);
    var small: [2][]const u8 = undefined;
    try std.testing.expectEqual(@as(usize, 2), splitCommand(&small, "code --wait", &.{"x.lua"}));
}

test "stamp and changed follow a file on disk" {
    const path = "/tmp/opencode/ember_external_stamp_test.txt";
    const io = std.Io.Threaded.global_single_threaded.io();
    defer std.Io.Dir.cwd().deleteFile(io, path) catch {};

    std.Io.Dir.cwd().deleteFile(io, path) catch {};
    try std.testing.expect(stamp(path) == null);
    try std.testing.expect(!changed(path, null));

    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = "one" });
    const first = stamp(path) orelse return error.MissingStamp;
    try std.testing.expect(!changed(path, first));
    try std.testing.expect(!changed(path, null)); // unprimed is not a change

    // A short pause makes the new mtime distinct even on coarse filesystems.
    std.Io.sleep(io, std.Io.Duration.fromMilliseconds(20), .awake) catch {};
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = "two" });
    try std.testing.expect(changed(path, first));

    try std.Io.Dir.cwd().deleteFile(io, path);
    // Missing files are NOT changes: reload code must not delete a buffer.
    try std.testing.expect(!changed(path, first));
    try std.testing.expect(stamp(path) == null);
}

test "diagnostics JSON round-trips through std.json" {
    const allocator = std.testing.allocator;
    const path = "/tmp/opencode/ember_diagnostics_test.json";
    const io = std.Io.Threaded.global_single_threaded.io();
    defer std.Io.Dir.cwd().deleteFile(io, path) catch {};

    const entries = [_]DiagnosticEntry{
        DiagnosticEntry.init("scripts/a.lua", 7, "expected `end` near \"x\""),
        DiagnosticEntry.init("scripts/b.lua", 12, "back\\slash\tand\nnewline"),
    };
    try writeDiagnostics(allocator, path, &entries);

    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(1 << 16));
    defer allocator.free(bytes);

    const Parsed = struct {
        path: []const u8,
        line: u32,
        message: []const u8,
    };
    var parsed = try std.json.parseFromSlice([]Parsed, allocator, bytes, .{});
    defer parsed.deinit();
    try std.testing.expectEqual(@as(usize, 2), parsed.value.len);
    try std.testing.expectEqualStrings("scripts/a.lua", parsed.value[0].path);
    try std.testing.expectEqual(@as(u32, 7), parsed.value[0].line);
    try std.testing.expectEqualStrings("expected `end` near \"x\"", parsed.value[0].message);
    try std.testing.expectEqualStrings("back\\slash\tand\nnewline", parsed.value[1].message);

    // An empty set is still valid JSON — clients can parse without a special
    // case for "no diagnostics yet".
    try writeDiagnostics(allocator, path, &.{});
    const empty = try std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(1 << 16));
    defer allocator.free(empty);
    try std.testing.expectEqualStrings("[]\n", empty);
}
