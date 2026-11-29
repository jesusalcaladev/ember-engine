//! Data-only code pane for the RmlUI editor. The old `code_pane.zig` mixed a
//! text buffer with ImGui widgets; `Editor` only needs the document state
//! (path, dirty flag, load/save), and the RmlUI shell reads the cached source.
//! No UI toolkit dependency.

const std = @import("std");

pub const default_sample =
    "-- Open a script from the Project panel.\n" ++
    "local M = {}\n" ++
    "function M:update(dt)\n" ++
    "end\n" ++
    "return M\n";

pub const Buffer = struct {
    text: []u8 = &.{},
    allocator: std.mem.Allocator = undefined,
    saved: bool = true,

    pub fn init(allocator: std.mem.Allocator) Buffer {
        return .{ .allocator = allocator };
    }
    pub fn deinit(self: *Buffer) void {
        if (self.text.len != 0) self.allocator.free(self.text);
        self.* = undefined;
    }
    pub fn load(self: *Buffer, source: []const u8) !void {
        if (self.text.len != 0) self.allocator.free(self.text);
        self.text = try self.allocator.dupe(u8, source);
        self.saved = false;
    }
    pub fn textBytes(self: *const Buffer) []const u8 {
        return self.text;
    }
    pub fn isDirty(self: *const Buffer) bool {
        return !self.saved;
    }
    pub fn markSaved(self: *Buffer) void {
        self.saved = true;
    }
};

pub const Pane = struct {
    allocator: std.mem.Allocator = undefined,
    path: []const u8 = "",
    buffer: Buffer = undefined,

    pub fn init(self: *Pane, allocator: std.mem.Allocator, path: []const u8, source: []const u8) !void {
        self.* = .{
            .allocator = allocator,
            .path = try allocator.dupe(u8, path),
            .buffer = Buffer.init(allocator),
        };
        errdefer allocator.free(self.path);
        try self.buffer.load(source);
        self.buffer.markSaved();
    }

    pub fn deinit(self: *Pane) void {
        self.buffer.deinit();
        if (self.path.len != 0) self.allocator.free(self.path);
        self.* = undefined;
    }

    pub fn loadFile(self: *Pane, io: std.Io, allocator: std.mem.Allocator, path: []const u8) !void {
        const source = try std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(1024 * 1024));
        defer allocator.free(source);
        const owned = try allocator.dupe(u8, path);
        allocator.free(self.path);
        self.path = owned;
        try self.buffer.load(source);
        self.buffer.markSaved();
    }

    /// Input/text are handled by the RmlUI code pane; these hooks remain so
    /// the legacy frame path still compiles during the migration.
    pub fn handleInput(_: *Pane, _: anytype) void {}
    pub fn handleText(_: *Pane, _: anytype) void {}
    pub fn applyRequests(_: *Pane) void {}
    pub fn tokens(self: *const Pane) ![]const u8 { return self.textBytes(); }

    pub fn textBytes(self: *const Pane) []const u8 {
        return self.buffer.textBytes();
    }
};
