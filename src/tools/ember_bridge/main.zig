//! `ember-bridge` — the small CLI an outside editor talks to.
//!
//! The Ember editor remains authoritative: this tool never edits a project.
//! It launches the configured editor, reads the diagnostics file Ember wrote,
//! and watches one file so an outside integration can ask the editor to
//! reload. Everything it does is also available through `editor.external`,
//! so the CLI and the in-editor menu cannot drift apart.
//!
//! No shell is involved in either `open` or `watch --command`: both split
//! their text into an explicit argv and pass that to `std.process.spawn`.

const std = @import("std");
// Through the module, never a relative path: the same file is reachable from
// the in-engine editor and the CLI, and a second import path would make Zig
// compile it twice into two different types.
const external = @import("editor").external;

const USAGE =
    \\usage: ember-bridge <command> [args]
    \\
    \\  open <path>                      launch $EMBER_EDITOR on <path>
    \\  diagnostics [path]                print .ember/diagnostics.json (or "none")
    \\  watch <path> --command <cmd>      run <cmd> (argv, no shell) when <path> changes
    \\
;

const poll_ms: i64 = 200;

fn out(bytes: []const u8) void {
    const io = std.Io.Threaded.global_single_threaded.io();
    std.Io.File.stdout().writeStreamingAll(io, bytes) catch {};
}

fn outLine(comptime fmt: []const u8, args: anytype) void {
    const io = std.Io.Threaded.global_single_threaded.io();
    var buf: [2048]u8 = undefined;
    const text = std.fmt.bufPrint(&buf, fmt ++ "\n", args) catch return;
    std.Io.File.stdout().writeStreamingAll(io, text) catch {};
}

pub fn main(init: std.process.Init.Minimal) !void {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var it = std.process.Args.Iterator.init(init.args);
    _ = it.next(); // argv[0]
    const sub = it.next() orelse {
        out(USAGE);
        return error.MissingCommand;
    };

    if (std.mem.eql(u8, sub, "open")) {
        const path = it.next() orelse {
            outLine("ember-bridge: open needs a path", .{});
            return error.MissingPath;
        };
        const cfg = external.Config.fromEnviron(allocator, init.environ);
        external.openFile(allocator, cfg, path) catch |err| {
            outLine("ember-bridge: open {s} with {s}: {s}", .{ path, cfg.get(), @errorName(err) });
            return err;
        };
        outLine("ember-bridge: opened {s} in {s}", .{ path, cfg.get() });
        return;
    }

    if (std.mem.eql(u8, sub, "diagnostics")) {
        const path = it.next() orelse external.diagnostics_path;
        printDiagnostics(allocator, path);
        return;
    }

    if (std.mem.eql(u8, sub, "watch")) {
        const path = it.next() orelse {
            outLine("ember-bridge: watch needs a path", .{});
            return error.MissingPath;
        };
        var command: ?[]const u8 = null;
        while (it.next()) |arg| {
            if (std.mem.eql(u8, arg, "--command")) {
                command = it.next() orelse {
                    outLine("ember-bridge: --command needs a command", .{});
                    return error.MissingCommandText;
                };
            }
        }
        const cmd = command orelse {
            outLine("ember-bridge: watch needs --command <cmd>", .{});
            return error.MissingCommandText;
        };
        return watchFile(allocator, path, cmd);
    }

    outLine("ember-bridge: unknown command '{s}'", .{sub});
    out(USAGE);
    return error.UnknownCommand;
}

/// Prints the diagnostics file verbatim — JSON is for machines, reformatting
/// it here would only create a second representation to keep in sync. A
/// missing or unreadable file is a plain "none" line, never a crash.
fn printDiagnostics(allocator: std.mem.Allocator, path: []const u8) void {
    const io = std.Io.Threaded.global_single_threaded.io();
    const bytes = std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(1 << 20)) catch |err| {
        outLine("none  ({s}: {s})", .{ path, @errorName(err) });
        return;
    };
    defer allocator.free(bytes);
    if (bytes.len == 0) {
        outLine("none  ({s} is empty)", .{path});
        return;
    }
    out(bytes);
    if (bytes[bytes.len - 1] != '\n') out("\n");
}

/// Polls the file's mtime every 200 ms. The baseline is taken BEFORE the loop,
/// so an unchanged file produces no work at startup; a missing file is simply
/// skipped (it may be written a moment later). Nothing is allocated inside
/// the loop: argv is a stack buffer, and the only I/O is one stat per tick.
///
/// The command is short-lived (typically another `ember-bridge` call), so
/// this CLI does wait for it — unlike `open`, which must not wait for a GUI
/// editor. Waiting here prevents a zombie per file change.
fn watchFile(allocator: std.mem.Allocator, path: []const u8, command: []const u8) !void {
    _ = allocator; // argv is stack-only; kept in the signature for symmetry
    const io = std.Io.Threaded.global_single_threaded.io();
    var last: ?i128 = external.stamp(path);
    var argv_buf: [64][]const u8 = undefined;
    const argc = external.splitCommand(&argv_buf, command, &.{});
    if (argc == 0) {
        outLine("ember-bridge: --command has no program", .{});
        return error.EmptyCommand;
    }

    outLine("ember-bridge: watching {s} (every 200 ms)", .{path});
    while (true) {
        std.Io.sleep(io, std.Io.Duration.fromMilliseconds(poll_ms), .awake) catch break;
        const now = external.stamp(path) orelse continue;
        // A file that appears after the watch starts is a change too: an
        // unprimed baseline must not silently skip it forever.
        if (last != null and !external.changed(path, last)) continue;
        last = now;

        var child = std.process.spawn(io, .{
            .argv = argv_buf[0..argc],
            .stdin = .ignore,
            .stdout = .inherit,
            .stderr = .inherit,
        }) catch |err| {
            outLine("ember-bridge: command {s}: {s}", .{ argv_buf[0], @errorName(err) });
            continue;
        };
        _ = child.wait(io) catch {};
    }
}
