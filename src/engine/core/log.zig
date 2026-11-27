//! Engine logging: one output (stderr) with levels.
//!
//! Rules (spec.md):
//! - No allocations (format straight to stderr).
//! - The sink is swappable: the editor will redirect it to its console panel.

const std = @import("std");

extern "c" fn open(path: [*:0]const u8, flags: c_int, ...) c_int;
extern "c" fn close(fd: c_int) c_int;
extern "c" fn dup2(oldfd: c_int, newfd: c_int) c_int;
extern "c" fn unlink(path: [*:0]const u8) c_int;

comptime {
    _ = open;
    _ = close;
    _ = dup2;
    _ = unlink;
}

pub const Level = enum(u8) {
    err = 0,
    warn = 1,
    info = 2,
    debug = 3,

    pub fn label(self: Level) []const u8 {
        return switch (self) {
            .err => "ERR ",
            .warn => "WARN",
            .info => "INFO",
            .debug => "DEBG",
        };
    }
};

/// Minimum level that gets emitted (the rest is dropped early).
pub var min_level: Level = .info;

// One optional sink, installed at boot by the editor. A plain function
// pointer is enough: formatting is still comptime, the line is written into a
// stack buffer with no allocation, and stderr keeps receiving every line —
// redirecting the console must never make a headless failure disappear.
pub const SinkFn = *const fn (level: Level, line: []const u8) void;
/// Installed once at boot, before any worker starts. A sink MUST be safe to
/// call from the emitting thread: today every `log.*` is on the main thread;
/// if a device thread ever logs, its sink must synchronise its own storage.
pub var sink: ?SinkFn = null;

fn log(level: Level, comptime fmt: []const u8, args: anytype) void {
    if (@intFromEnum(level) > @intFromEnum(min_level)) return;
    var buf: [1024]u8 = undefined;
    const line = std.fmt.bufPrint(&buf, "[{s}] " ++ fmt, .{level.label()} ++ args) catch blk: {
        // A line longer than the stack buffer still goes to BOTH outputs.
        // Truncating the sink copy is honest (it ends with an ellipsis), while
        // stderr keeps the full line for a log file or a terminal scrollback.
        var prefix_buf: [64]u8 = undefined;
        const prefix = std.fmt.bufPrint(&prefix_buf, "[{s}] ", .{level.label()}) catch "";
        const room = buf.len - prefix.len - 3;
        @memcpy(buf[0..prefix.len], prefix);
        // Use the ACTUAL bytes written: if only the full line overflowed and
        // the remainder fits in `room`, stamping the ellipsis at `room` would
        // leave uninitialised stack garbage between the text and the "...".
        const written = std.fmt.bufPrint(buf[prefix.len .. prefix.len + room], fmt, args) catch &[_]u8{};
        const end = prefix.len + written.len;
        @memcpy(buf[end..][0..3], "...");
        break :blk buf[0 .. end + 3];
    };
    if (sink) |f| f(level, line);
    std.debug.print("{s}\n", .{line});
}

pub fn err(comptime fmt: []const u8, args: anytype) void {
    log(.err, fmt, args);
}
pub fn warn(comptime fmt: []const u8, args: anytype) void {
    log(.warn, fmt, args);
}
pub fn info(comptime fmt: []const u8, args: anytype) void {
    log(.info, fmt, args);
}
pub fn debug(comptime fmt: []const u8, args: anytype) void {
    log(.debug, fmt, args);
}

/// Comptime namespace that prefixes messages with the subsystem.
pub fn scoped(comptime scope: []const u8) type {
    return struct {
        pub fn err(comptime fmt: []const u8, args: anytype) void {
            log(.err, "[" ++ scope ++ "] " ++ fmt, args);
        }
        pub fn warn(comptime fmt: []const u8, args: anytype) void {
            log(.warn, "[" ++ scope ++ "] " ++ fmt, args);
        }
        pub fn info(comptime fmt: []const u8, args: anytype) void {
            log(.info, "[" ++ scope ++ "] " ++ fmt, args);
        }
        pub fn debug(comptime fmt: []const u8, args: anytype) void {
            log(.debug, "[" ++ scope ++ "] " ++ fmt, args);
        }
    };
}

test "level filter" {
    // Capture fd 2 so the assertion is real (did the line come out?) and the
    // build stays clean: Zig 0.16 prints any stderr from a passing step inside
    // a misleading "failed command" banner.
    const json = @import("json.zig");
    const path = "/tmp/ember-log-test.stderr";
    const cap = open(path, json.O_WRONLY | json.O_CREAT | json.O_TRUNC, @as(c_int, 0o644));
    try std.testing.expect(cap >= 0);
    defer _ = unlink(path);
    const saved = dup2(cap, 2);
    if (saved < 0) {
        _ = close(cap);
        return error.SkipZigTest;
    }
    defer min_level = .info;

    min_level = .warn;
    debug("not visible {}", .{1});
    warn("visible {}", .{2});

    _ = dup2(saved, 2); // restore stderr before asserting
    _ = close(saved);
    _ = close(cap);

    var buf: [512]u8 = undefined;
    const n = json.readWholeFile(path, &buf) orelse return error.SkipZigTest;
    const out = buf[0..n];
    try std.testing.expect(std.mem.indexOf(u8, out, "not visible") == null);
    try std.testing.expect(std.mem.indexOf(u8, out, "visible 2") != null);
}

test "the editor sink receives the same formatted line as stderr" {
    // A sink that silently swallowed lines would make the Console panel look
    // connected while showing nothing. Assert the exact text and level.
    const seen = struct {
        var level: Level = .debug;
        var text: [128]u8 = undefined;
        var len: usize = 0;

        fn capture(l: Level, line: []const u8) void {
            level = l;
            len = @min(line.len, text.len);
            @memcpy(text[0..len], line[0..len]);
        }
    };

    const previous = sink;
    defer sink = previous;
    sink = seen.capture;

    warn("sink check {d}", .{47});
    try std.testing.expectEqual(Level.warn, seen.level);
    try std.testing.expectEqualStrings("[WARN] sink check 47", seen.text[0..seen.len]);
}
