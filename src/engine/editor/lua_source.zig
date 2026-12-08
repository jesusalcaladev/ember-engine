//! `ember-lua` — the ONE bone of the in-engine code editor.
//!
//! Everything the editor needs to WRITE REAL LUA lives behind this single
//! file: the text document, the Lua lexer/parser, diagnostics, completion,
//! formatting, folding, outline, goto, rename and find. The UI panels (owned by
//! the other agents) consume this facade; they never reach into `lang/lua/*`
//! by path. If a language file moves, only this bone has to change.
//!
//! Nothing here renders pixels. It is pure, headless, and testable with
//! `zig build test-editor`.

const std = @import("std");
const editor = @import("root.zig");

// ── The tools, in one place ─────────────────────────────────────────────────
pub const Buffer = editor.Buffer;
pub const Cursor = editor.Cursor;
pub const Span = editor.Span;
pub const LineCol = editor.LineCol;
pub const Token = editor.Token;

pub const lexer = editor.lexer;
pub const parser = editor.parser;
pub const diagnostics = editor.diagnostics;
pub const complete = editor.complete;
pub const help = editor.help;
pub const outline = editor.outline;
pub const goto = editor.goto;
pub const rename = editor.rename;
pub const format = editor.format;
pub const fold = editor.fold;
pub const find = editor.find;
pub const resolve = editor.resolve;
pub const highlight_cache = editor.highlight_cache;

// ── One document API ────────────────────────────────────────────────────────

/// A Lua source document with every language operation attached. The buffer
/// owns the text; every analysis call parses the CURRENT text, so a stale
/// diagnostic cannot survive an edit.
pub const Source = struct {
    allocator: std.mem.Allocator,
    buffer: Buffer,

    pub fn init(allocator: std.mem.Allocator) Source {
        return .{ .allocator = allocator, .buffer = Buffer.init(allocator) };
    }

    pub fn deinit(self: *Source) void {
        self.buffer.deinit();
    }

    pub fn text(self: *const Source) []const u8 {
        return self.buffer.textBytes();
    }

    /// Replaces the whole document. One undo run, one mutation span returned.
    pub fn set(self: *Source, bytes: []const u8) !void {
        try self.buffer.replace(0, @intCast(self.buffer.byteLen()), bytes);
    }

    /// Parse + semantic diagnostics for the CURRENT text. Caller frees.
    pub fn check(self: *Source) ![]diagnostics.Diagnostic {
        var parsed = try parser.parse(self.allocator, self.text());
        defer parsed.deinit(self.allocator);
        return diagnostics.analyze(self.allocator, self.text(), parsed);
    }

    /// Completions at a byte offset in the CURRENT text. Caller frees.
    pub fn completions(self: *Source, offset: u32) ![]complete.Item {
        var parsed = try parser.parse(self.allocator, self.text());
        defer parsed.deinit(self.allocator);
        return complete.complete(self.allocator, self.text(), parsed, offset);
    }

    /// Canonical formatting of the CURRENT text. Caller frees.
    pub fn formatted(self: *Source) ![]u8 {
        return format.format(self.allocator, self.text(), .{});
    }

    /// Syntax tree of the CURRENT text. The caller owns the result.
    pub fn parse(self: *Source) !parser.Result {
        return parser.parse(self.allocator, self.text());
    }
};

// ── Tests: the bone is the thing under test ─────────────────────────────────

const testing = std.testing;

test "the single Lua source facade parses, diagnoses, completes and formats" {
    var src = Source.init(testing.allocator);
    defer src.deinit();
    try src.set("local hp = 10\nactor.set_position(nil, 1, 2)\n");

    var parsed = try src.parse();
    defer parsed.deinit(testing.allocator);
    try testing.expect(parsed.symbols.len > 0);

    const found = try src.check();
    defer testing.allocator.free(found);

    const items = try src.completions(@intCast(src.text().len));
    defer testing.allocator.free(items);
    try testing.expect(items.len > 0);

    const pretty = try src.formatted();
    defer testing.allocator.free(pretty);
    try testing.expect(pretty.len > 0);

    // A second set is one mutation, seen immediately by every tool.
    try src.set("local hp = 20\n");
    var again = try src.parse();
    defer again.deinit(testing.allocator);
    try testing.expect(again.symbols.len > 0);
    try testing.expect(std.mem.indexOf(u8, src.text(), "20") != null);
}
