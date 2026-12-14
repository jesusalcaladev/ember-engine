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

pub const ExtraRange = struct { anchor: usize, caret: usize };

pub const Buffer = struct {
    text: []u8 = &.{},
    allocator: std.mem.Allocator = undefined,
    saved: bool = true,
    /// Caret + selection anchor (byte offsets, clamped to the buffer).
    /// The VSCode-style editing model (F5): insertions replace the
    /// selection, movement keys are pure index arithmetic on these two.
    caret: usize = 0,
    anchor: usize = 0,
    /// Additional carets (Ctrl+click, F5), each with its own selection
    /// (anchor..caret). The main caret keeps its selection semantics;
    /// extras edit in lockstep and collapse after each edit.
    extra_ranges: [16]ExtraRange = @splat(.{ .anchor = 0, .caret = 0 }),
    extra_count: usize = 0,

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
        self.caret = 0;
        self.anchor = 0;
        self.extra_count = 0;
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

    pub fn setCaret(self: *Buffer, pos: usize, extend: bool) void {
        self.caret = @min(pos, self.text.len);
        if (!extend) {
            self.anchor = self.caret;
            self.extra_count = 0;
        }
    }

    /// Ctrl+click: adds a collapsed extra caret at `pos`, or removes the
    /// extra whose caret/range contains it. The main caret is a no-op
    /// (already a caret) — clicking it keeps the multi-caret session.
    pub fn toggleExtraCaret(self: *Buffer, pos_in: usize) void {
        const pos = @min(pos_in, self.text.len);
        if (pos == self.caret) return;
        for (0..self.extra_count) |i| {
            const r = self.extra_ranges[i];
            const lo = @min(r.anchor, r.caret);
            const hi = @max(r.anchor, r.caret);
            if (pos >= lo and pos <= hi) {
                self.extra_count -= 1;
                if (i != self.extra_count) self.extra_ranges[i] = self.extra_ranges[self.extra_count];
                return;
            }
        }
        if (self.extra_count < self.extra_ranges.len) {
            self.extra_ranges[self.extra_count] = .{ .anchor = pos, .caret = pos };
            self.extra_count += 1;
        }
    }

    /// Moves every caret horizontally (arrows): with `extend`, anchors stay
    /// (selections grow/shrink); without, each caret collapses to its new
    /// point. Extras landing on the main caret or each other merge away.
    pub fn moveAllHoriz(self: *Buffer, delta: i32, extend: bool) void {
        self.caret = clampDelta(self.caret, delta, self.text.len);
        if (!extend) self.anchor = self.caret;
        for (0..self.extra_count) |i| {
            self.extra_ranges[i].caret = clampDelta(self.extra_ranges[i].caret, delta, self.text.len);
            if (!extend) self.extra_ranges[i].anchor = self.extra_ranges[i].caret;
        }
        self.dedupeExtras();
    }

    /// Moves every caret one line up/down keeping its column (clamped to
    /// the target line's length).
    pub fn moveAllLines(self: *Buffer, delta: i32, extend: bool) void {
        self.caret = self.lineMovePos(self.caret, delta);
        if (!extend) self.anchor = self.caret;
        for (0..self.extra_count) |i| {
            self.extra_ranges[i].caret = self.lineMovePos(self.extra_ranges[i].caret, delta);
            if (!extend) self.extra_ranges[i].anchor = self.extra_ranges[i].caret;
        }
        self.dedupeExtras();
    }

    /// Home/End for every caret.
    pub fn moveAllHomeEnd(self: *Buffer, to_start: bool, extend: bool) void {
        const move_one = struct {
            fn f(buf: *Buffer, pos: usize, start: bool) usize {
                if (start) return buf.lineStart(pos);
                const end = std.mem.indexOfScalarPos(u8, buf.text, pos, '\n') orelse buf.text.len;
                return end;
            }
        }.f;
        self.caret = move_one(self, self.caret, to_start);
        if (!extend) self.anchor = self.caret;
        for (0..self.extra_count) |i| {
            self.extra_ranges[i].caret = move_one(self, self.extra_ranges[i].caret, to_start);
            if (!extend) self.extra_ranges[i].anchor = self.extra_ranges[i].caret;
        }
        self.dedupeExtras();
    }

    fn clampDelta(pos: usize, delta: i32, len: usize) usize {
        const v = @as(i64, @intCast(pos)) + @as(i64, delta);
        return @intCast(std.math.clamp(v, 0, @as(i64, @intCast(len))));
    }

    fn lineMovePos(self: *const Buffer, pos_in: usize, delta: i32) usize {
        const text = self.text;
        const pos = @min(pos_in, text.len);
        var line: usize = 0;
        var line_start: usize = 0;
        var total: usize = 0;
        for (text, 0..) |ch, i| {
            if (ch == '\n') {
                total += 1;
                if (i < pos) {
                    line += 1;
                    line_start = i + 1;
                }
            }
        }
        total += 1;
        const col = pos - line_start;
        const target64 = @as(i64, @intCast(line)) + @as(i64, delta);
        const target: usize = @intCast(std.math.clamp(target64, 0, @as(i64, @intCast(total - 1))));
        var start: usize = 0;
        var cur: usize = 0;
        while (cur < target) {
            const nl = std.mem.indexOfScalarPos(u8, text, start, '\n') orelse break;
            start = nl + 1;
            cur += 1;
        }
        const end = std.mem.indexOfScalarPos(u8, text, start, '\n') orelse text.len;
        return start + @min(col, end - start);
    }

    fn dedupeExtras(self: *Buffer) void {
        var i: usize = 0;
        while (i < self.extra_count) {
            const c = self.extra_ranges[i].caret;
            var drop = c == self.caret;
            if (!drop) {
                for (0..i) |j| {
                    if (self.extra_ranges[j].caret == c) drop = true;
                }
            }
            if (drop) {
                self.extra_count -= 1;
                if (i != self.extra_count) self.extra_ranges[i] = self.extra_ranges[self.extra_count];
            } else {
                i += 1;
            }
        }
    }

    /// The selection as [start, end); empty when caret == anchor.
    pub fn selectionRange(self: *const Buffer) [2]usize {
        return .{ @min(self.caret, self.anchor), @max(self.caret, self.anchor) };
    }

    /// 1-based (line, column) of a byte offset; column counts bytes from
    /// the last newline (monospace pane: bytes == cells for ASCII/Lua054).
    pub fn lineCol(self: *const Buffer, pos_in: usize) struct { line: usize, col: usize } {
        const pos = @min(pos_in, self.text.len);
        var line: usize = 1;
        var line_start: usize = 0;
        for (self.text[0..pos], 0..) |ch, i| {
            if (ch == '\n') {
                line += 1;
                line_start = i + 1;
            }
        }
        return .{ .line = line, .col = pos - line_start + 1 };
    }

    pub fn lineStart(self: *const Buffer, pos_in: usize) usize {
        const pos = @min(pos_in, self.text.len);
        var i = pos;
        while (i > 0 and self.text[i - 1] != '\n') i -= 1;
        return i;
    }

    fn replaceRange(self: *Buffer, begin: usize, end: usize, replacement: []const u8) !void {
        const new_len = self.text.len - (end - begin) + replacement.len;
        const fresh = try self.allocator.alloc(u8, new_len);
        @memcpy(fresh[0..begin], self.text[0..begin]);
        @memcpy(fresh[begin .. begin + replacement.len], replacement);
        @memcpy(fresh[begin + replacement.len ..], self.text[end..]);
        if (self.text.len != 0) self.allocator.free(self.text);
        self.text = fresh;
        self.saved = false;
    }

    const EditRange = struct { begin: usize, end: usize, is_main: bool };
    const EditMode = enum { insert, backspace, forward };

    /// Applies one edit at every caret (main selection first-class, extras
    /// as points), highest offset first so earlier ranges stay valid.
    /// Collapses every caret to after its edit; extras pointing inside the
    /// main selection are absorbed by it (main wins).
    fn applyEdit(self: *Buffer, mode: EditMode, insertion: []const u8) !void {
        var ranges: [17]EditRange = undefined;
        var count: usize = 0;
        const main_range = self.selectionRange();
        const main_edit: EditRange = switch (mode) {
            .insert => .{ .begin = main_range[0], .end = main_range[1], .is_main = true },
            .backspace => blk: {
                if (main_range[0] != main_range[1]) break :blk .{ .begin = main_range[0], .end = main_range[1], .is_main = true };
                if (self.caret == 0) break :blk .{ .begin = 0, .end = 0, .is_main = true };
                break :blk .{ .begin = self.caret - 1, .end = self.caret, .is_main = true };
            },
            .forward => blk: {
                if (main_range[0] != main_range[1]) break :blk .{ .begin = main_range[0], .end = main_range[1], .is_main = true };
                if (self.caret >= self.text.len) break :blk .{ .begin = self.caret, .end = self.caret, .is_main = true };
                break :blk .{ .begin = self.caret, .end = self.caret + 1, .is_main = true };
            },
        };
        ranges[count] = main_edit;
        count += 1;
        for (0..self.extra_count) |i| {
            const er = self.extra_ranges[i];
            const elo = @min(er.anchor, er.caret);
            const ehi = @max(er.anchor, er.caret);
            // Absorbed by the main selection when it overlaps a real one.
            if (main_range[0] != main_range[1] and elo <= main_range[1] and ehi >= main_range[0]) continue;
            var dup = false;
            for (ranges[0..count]) |r| {
                if (r.begin == elo and r.end == ehi) dup = true;
            }
            if (dup) continue;
            const r: EditRange = switch (mode) {
                .insert => .{ .begin = elo, .end = ehi, .is_main = false },
                .backspace => blk: {
                    if (elo != ehi) break :blk .{ .begin = elo, .end = ehi, .is_main = false };
                    if (er.caret == 0) continue;
                    break :blk .{ .begin = er.caret - 1, .end = er.caret, .is_main = false };
                },
                .forward => blk: {
                    if (elo != ehi) break :blk .{ .begin = elo, .end = ehi, .is_main = false };
                    if (er.caret >= self.text.len) continue;
                    break :blk .{ .begin = er.caret, .end = er.caret + 1, .is_main = false };
                },
            };
            ranges[count] = r;
            count += 1;
        }
        if (count == 1 and main_edit.begin == main_edit.end and mode != .insert) return;
        // Ascending with a running offset: each edit shifts the ranges
        // after it by exactly (inserted - deleted), so every result caret
        // lands where the user expects in the FINAL text.
        for (0..count) |a| {
            for (a + 1..count) |b| {
                if (ranges[b].begin < ranges[a].begin) std.mem.swap(EditRange, &ranges[a], &ranges[b]);
            }
        }
        var results: [17]usize = @splat(0);
        var result_is_main: [17]bool = @splat(false);
        var shift: i64 = 0;
        for (0..count) |i| {
            const r = ranges[i];
            const replacement: []const u8 = switch (mode) {
                .insert => insertion,
                else => "",
            };
            const actual_begin: usize = @intCast(@as(i64, @intCast(r.begin)) + shift);
            const actual_end: usize = @intCast(@as(i64, @intCast(r.end)) + shift);
            try self.replaceRange(actual_begin, actual_end, replacement);
            results[i] = actual_begin + replacement.len;
            result_is_main[i] = r.is_main;
            shift += @as(i64, @intCast(replacement.len)) - @as(i64, @intCast(r.end - r.begin));
        }
        // Rebuild: main caret from its own result; extras collapse to
        // points after their edit (VSCode behaviour) and deduplicate.
        self.extra_count = 0;
        for (0..count) |i| {
            if (result_is_main[i]) {
                self.caret = results[i];
            } else if (results[i] != self.caret and self.extra_count < self.extra_ranges.len) {
                var dup = false;
                for (0..self.extra_count) |j| {
                    if (self.extra_ranges[j].caret == results[i]) dup = true;
                }
                if (!dup) {
                    self.extra_ranges[self.extra_count] = .{ .anchor = results[i], .caret = results[i] };
                    self.extra_count += 1;
                }
            }
        }
        self.anchor = self.caret;
    }

    /// Inserts text at every caret (replacing the main selection); carets
    /// land after their inserted text, collapsed.
    pub fn insertText(self: *Buffer, insertion: []const u8) !void {
        try self.applyEdit(.insert, insertion);
    }

    pub fn deleteSelectionOrBefore(self: *Buffer) !void {
        try self.applyEdit(.backspace, "");
    }

    pub fn deleteForward(self: *Buffer) !void {
        try self.applyEdit(.forward, "");
    }

    /// The bracket matching the caret (on it, or just after it), skipping
    /// strings, comments and long brackets. One forward pass builds the
    /// pair table with a stack, so nesting and stray closers are handled.
    pub fn matchingBracket(self: *const Buffer, pos_in: usize) ?usize {
        const text = self.text;
        const pos = @min(pos_in, text.len);
        const is_open = struct {
            fn f(c: u8) bool {
                return c == '(' or c == '[' or c == '{';
            }
        }.f;
        const is_close = struct {
            fn f(c: u8) bool {
                return c == ')' or c == ']' or c == '}';
            }
        }.f;
        const pairs_of = struct {
            fn f(c: u8) u8 {
                return switch (c) {
                    '(' => ')',
                    '[' => ']',
                    '{' => '}',
                    ')' => '(',
                    ']' => '[',
                    '}' => '{',
                    else => 0,
                };
            }
        }.f;

        var stack_pos: [256]usize = undefined;
        var stack_ch: [256]u8 = undefined;
        var depth: usize = 0;
        var pairs: [512][2]usize = undefined;
        var pair_count: usize = 0;

        var i: usize = 0;
        var in_str: u8 = 0;
        var long_level: ?usize = null;
        while (i < text.len) {
            const c = text[i];
            if (long_level) |level| {
                if (c == ']') {
                    var k = i + 1;
                    var n: usize = 0;
                    while (k < text.len and text[k] == '=') : (k += 1) n += 1;
                    if (n == level and k < text.len and text[k] == ']') {
                        long_level = null;
                        i = k + 1;
                        continue;
                    }
                }
                i += 1;
                continue;
            }
            if (in_str != 0) {
                if (c == '\\') {
                    i += 2;
                    continue;
                }
                if (c == in_str) in_str = 0;
                i += 1;
                continue;
            }
            if (c == '-' and i + 1 < text.len and text[i + 1] == '-') {
                // Long comment --[[ ]] or line comment to end of line.
                var j = i + 2;
                var level: usize = 0;
                if (j < text.len and text[j] == '[') {
                    var k = j + 1;
                    while (k < text.len and text[k] == '=') : (k += 1) level += 1;
                    if (k < text.len and text[k] == '[') long_level = level;
                }
                if (long_level != null) {
                    i = j;
                    continue;
                }
                while (j < text.len and text[j] != '\n') j += 1;
                i = j;
                continue;
            }
            if (c == '"' or c == '\'') {
                in_str = c;
                i += 1;
                continue;
            }
            if (c == '[') {
                // Long string --[[ ]] handled above; a bare [[ opens one too.
                var k = i + 1;
                var level: usize = 0;
                while (k < text.len and text[k] == '=') : (k += 1) level += 1;
                if (k < text.len and text[k] == '[') {
                    long_level = level;
                    i = k + 1;
                    continue;
                }
                // Plain '[' bracket falls through to the stack below.
            }
            if (is_open(c)) {
                if (depth < stack_pos.len) {
                    stack_pos[depth] = i;
                    stack_ch[depth] = c;
                    depth += 1;
                }
            } else if (is_close(c)) {
                if (depth > 0 and stack_ch[depth - 1] == pairs_of(c)) {
                    depth -= 1;
                    if (pair_count < pairs.len) {
                        pairs[pair_count] = .{ stack_pos[depth], i };
                        pair_count += 1;
                    }
                }
            }
            i += 1;
        }

        const probe = struct {
            fn hit(pair_list: [][2]usize, at: usize) ?usize {
                for (pair_list) |pair| {
                    if (pair[0] == at) return pair[1];
                    if (pair[1] == at) return pair[0];
                }
                return null;
            }
        }.hit;
        if (pos < text.len) {
            if (probe(pairs[0..pair_count], pos)) |matched| return matched;
        }
        if (pos > 0) {
            if (probe(pairs[0..pair_count], pos - 1)) |matched| return matched;
        }
        return null;
    }

    pub fn deleteRange(self: *Buffer, begin_in: usize, end_in: usize) !void {
        const begin = @min(begin_in, self.text.len);
        const end = @min(@max(end_in, begin), self.text.len);
        if (begin == end) return;
        try self.replaceRange(begin, end, "");
        self.caret = @min(self.caret, begin);
        self.anchor = @min(self.anchor, begin);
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

const testing = std.testing;

test "buffer editing: insert, selection replace, backspace, positions" {
    var buf = Buffer.init(testing.allocator);
    defer buf.deinit();
    try buf.load("hello\nworld");
    buf.markSaved();

    // Caret starts at 0; inserting prepends and lands after the text.
    try buf.insertText(">> ");
    try testing.expectEqualStrings(">> hello\nworld", buf.textBytes());
    try testing.expectEqual(@as(usize, 3), buf.caret);
    try testing.expect(buf.isDirty());

    // Selection replace: select "hello" (3..8) and type over it.
    buf.setCaret(3, false);
    buf.setCaret(8, true);
    try testing.expectEqual([_]usize{ 3, 8 }, buf.selectionRange());
    try buf.insertText("bye");
    try testing.expectEqualStrings(">> bye\nworld", buf.textBytes());
    try testing.expectEqual(@as(usize, 6), buf.caret);

    // Backspace with no selection deletes the byte before the caret.
    try buf.deleteSelectionOrBefore();
    try testing.expectEqualStrings(">> by\nworld", buf.textBytes());

    // Line/col + lineStart across the newline.
    const lc = buf.lineCol(8);
    try testing.expectEqual(@as(usize, 2), lc.line);
    try testing.expectEqual(@as(usize, 3), lc.col);
    try testing.expectEqual(@as(usize, 6), buf.lineStart(9));

    // Backspace at position 0 is a no-op, not an underflow.
    buf.setCaret(0, false);
    try buf.deleteSelectionOrBefore();
    try testing.expectEqualStrings(">> by\nworld", buf.textBytes());

    try buf.deleteRange(0, 3);
    try testing.expectEqualStrings("by\nworld", buf.textBytes());
}

const code_keywords = [_][]const u8{ "local", "function", "if", "then", "else", "elseif", "end", "return", "for", "in", "while", "do", "not", "and", "or", "true", "false", "nil", "self", "break", "repeat", "until", "goto" };
const code_builtins = [_][]const u8{ "print", "pairs", "ipairs", "next", "type", "tostring", "tonumber", "require", "error", "assert", "pcall", "xpcall", "select", "rawget", "rawset", "rawequal", "setmetatable", "getmetatable", "unpack", "math", "string", "table", "os", "io", "coroutine", "debug", "ember" };

fn inWordList(word: []const u8, list: []const []const u8) bool {
    for (list) |entry| {
        if (std.mem.eql(u8, word, entry)) return true;
    }
    return false;
}


/// Start of a Lua long bracket (`[[`, `[=[`) at `at`: the level of `=` signs
/// and the index just past the opening bracket pair.
const LongBracket = struct { level: usize, body: usize };
fn longBracketStart(line: []const u8, at: usize) ?LongBracket {
    if (at >= line.len or line[at] != '[') return null;
    var p = at + 1;
    var level: usize = 0;
    while (p < line.len and line[p] == '=') : (p += 1) level += 1;
    if (p >= line.len or line[p] != '[') return null;
    return .{ .level = level, .body = p + 1 };
}


fn emitRaw(text: []const u8, out: *[16384:0]u8, pos: usize) usize {
    if (pos + text.len >= out.len) return 0;
    @memcpy(out[pos .. pos + text.len], text);
    return text.len;
}

fn emitEscaped(text: []const u8, out: *[16384:0]u8, pos: usize) usize {
    var n: usize = 0;
    for (text) |ch| {
        if (n + 8 >= out.len - pos) break;
        switch (ch) {
            '<' => {
                @memcpy(out[pos + n ..][0..4], "&lt;");
                n += 4;
            },
            '>' => {
                @memcpy(out[pos + n ..][0..4], "&gt;");
                n += 4;
            },
            '&' => {
                @memcpy(out[pos + n ..][0..5], "&amp;");
                n += 5;
            },
            else => {
                out[pos + n] = ch;
                n += 1;
            },
        }
    }
    return n;
}


fn longBracketEnd(line: []const u8, from: usize, level: usize) ?usize {
    var p = from;
    while (std.mem.indexOfScalarPos(u8, line, p, ']')) |q| {
        var k = q + 1;
        var n: usize = 0;
        while (k < line.len and line[k] == '=') : (k += 1) n += 1;
        if (n == level and k < line.len and line[k] == ']') return k + 1;
        p = q + 1;
    }
    return null;
}

/// Build a real code view: line numbers plus a deterministic Lua lexer for
/// keywords, builtins, calls, table fields, numbers, strings, comments and
/// long brackets. All output is escaped RML, so a script can never break the
/// editor document. The markup is built ONCE at load, never in the frame; the
/// source is kept beside it for the outline.

/// Lua syntax-highlight markup builder (moved from main.zig so the
/// driver can rebuild the pane from the edit buffer while editing).
pub fn buildCodeMarkup(source: []const u8, out: *[16384:0]u8) void {
    const LongKind = enum { none, comment, string };
    var long_kind: LongKind = .none;
    var long_level: usize = 0;
    var pos: usize = 0;
    var line_no: usize = 1;
    var line_start: usize = 0;
    var i: usize = 0;
    while (i <= source.len) {
        if (i != source.len and source[i] != '\n') {
            i += 1;
            continue;
        }
        const raw_line = source[line_start..i];
        // The pane clips horizontally; a very long line would cost more markup
        // than the fixed buffer can hold, so keep a generous hard cap.
        const line = raw_line[0..@min(raw_line.len, 100)];
        if (pos + 200 >= out.len) break;
        const head = std.fmt.bufPrint(out[pos .. pos + 96], "<div class=\"code-line\"><span class=\"ln\">{d: >3}</span><span class=\"code\">", .{line_no}) catch break;
        pos += head.len;
        // Leading whitespace becomes indent guides: one dim box-drawing stem
        // and a space per level of two columns. The stem occupies the same
        // monospace cell a space would, so the code keeps its exact column
        // while the nesting lines read as a ladder instead of empty air.
        var pad_end: usize = 0;
        var pad_cols: usize = 0;
        while (pad_end < line.len) {
            if (line[pad_end] == ' ') {
                pad_end += 1;
                pad_cols += 1;
            } else if (line[pad_end] == '\t') {
                pad_end += 1;
                pad_cols += 2;
            } else break;
        }
        const levels = pad_cols / 2;
        // A blank line keeps no ladder: guides belong to the code under them.
        const has_code = pad_end < line.len;
        if (levels != 0 and has_code) {
            pos += emitRaw("<span class=\"ind\">", out, pos);
            var level: usize = 0;
            while (level < levels) : (level += 1) pos += emitRaw("\u{2502} ", out, pos);
            pos += emitRaw("</span>", out, pos);
        }
        // An odd number of columns (one stray space) stays literal.
        if (pad_cols % 2 == 1 and has_code) pos += emitRaw(" ", out, pos);
        var j: usize = pad_end;
        // A long comment/string opened on a previous line keeps its colour.
        var finished = false;
        if (long_kind != .none) {
            const open: []const u8 = if (long_kind == .comment) "<span class=\"com\">" else "<span class=\"str\">";
            const close_at = longBracketEnd(line, pad_end, long_level);
            const upto = close_at orelse line.len;
            pos += emitRaw(open, out, pos);
            pos += emitEscaped(line[pad_end..upto], out, pos);
            pos += emitRaw("</span>", out, pos);
            if (close_at) |end| {
                long_kind = .none;
                j = end;
            } else {
                finished = true;
            }
        }
        var prev_punct: u8 = 0;
        while (!finished and j < line.len and pos + 96 < out.len) {
            const ch = line[j];
            if (ch == '-' and j + 1 < line.len and line[j + 1] == '-') {
                // `--[[ ... ]]` comments can span lines; `-- text` cannot.
                if (longBracketStart(line, j + 2)) |lb| {
                    const close_at = longBracketEnd(line, lb.body, lb.level);
                    const upto = close_at orelse line.len;
                    pos += emitRaw("<span class=\"com\">", out, pos);
                    pos += emitEscaped(line[j..upto], out, pos);
                    pos += emitRaw("</span>", out, pos);
                    if (close_at) |end| {
                        j = end;
                        prev_punct = 0;
                        continue;
                    }
                    long_kind = .comment;
                    long_level = lb.level;
                    finished = true;
                    break;
                }
                pos += emitRaw("<span class=\"com\">", out, pos);
                pos += emitEscaped(line[j..], out, pos);
                pos += emitRaw("</span>", out, pos);
                j = line.len;
                break;
            }
            if (ch == '"' or ch == '\'') {
                const quote = ch;
                const start = j;
                j += 1;
                while (j < line.len and line[j] != quote) : (j += 1) {
                    if (line[j] == '\\') j += 1;
                }
                if (j < line.len) j += 1;
                pos += emitRaw("<span class=\"str\">", out, pos);
                pos += emitEscaped(line[start..j], out, pos);
                pos += emitRaw("</span>", out, pos);
                prev_punct = 0;
                continue;
            }
            if (ch == '[') {
                if (longBracketStart(line, j)) |lb| {
                    const close_at = longBracketEnd(line, lb.body, lb.level);
                    const upto = close_at orelse line.len;
                    pos += emitRaw("<span class=\"str\">", out, pos);
                    pos += emitEscaped(line[j..upto], out, pos);
                    pos += emitRaw("</span>", out, pos);
                    if (close_at) |end| {
                        j = end;
                        prev_punct = 0;
                        continue;
                    }
                    long_kind = .string;
                    long_level = lb.level;
                    finished = true;
                    break;
                }
            }
            if (std.ascii.isDigit(ch)) {
                const start = j;
                if (ch == '0' and j + 1 < line.len and (line[j + 1] == 'x' or line[j + 1] == 'X')) {
                    j += 2;
                    while (j < line.len and std.ascii.isHex(line[j])) j += 1;
                } else {
                    while (j < line.len and (std.ascii.isDigit(line[j]) or line[j] == '.')) j += 1;
                }
                pos += emitRaw("<span class=\"num\">", out, pos);
                pos += emitEscaped(line[start..j], out, pos);
                pos += emitRaw("</span>", out, pos);
                prev_punct = 0;
                continue;
            }
            if (std.ascii.isAlphabetic(ch) or ch == '_') {
                const start = j;
                while (j < line.len and (std.ascii.isAlphanumeric(line[j]) or line[j] == '_')) j += 1;
                const word = line[start..j];
                var k = j;
                while (k < line.len and (line[k] == ' ' or line[k] == '\t')) k += 1;
                const next_ch = if (k < line.len) line[k] else 0;
                const keyword = inWordList(word, &code_keywords);
                const field = !keyword and (prev_punct == '.' or prev_punct == ':');
                const builtin = !keyword and !field and inWordList(word, &code_builtins);
                const call = !keyword and !field and !builtin and next_ch == '(';
                const open: []const u8 = if (keyword)
                    "<span class=\"kw\">"
                else if (field)
                    "<span class=\"field\">"
                else if (builtin)
                    "<span class=\"bui\">"
                else if (call)
                    "<span class=\"fn\">"
                else
                    "";
                if (open.len != 0) pos += emitRaw(open, out, pos);
                pos += emitEscaped(word, out, pos);
                if (open.len != 0) pos += emitRaw("</span>", out, pos);
                prev_punct = 0;
                continue;
            }
            prev_punct = if (ch == '.' or ch == ':') ch else 0;
            pos += emitEscaped(line[j .. j + 1], out, pos);
            j += 1;
        }
        pos += emitRaw("</span></div>", out, pos);
        line_no += 1;
        line_start = @min(i + 1, source.len);
        i += 1;
    }
    out[pos] = 0;
}

test "multi-caret: Ctrl+click carets edit in lockstep" {
    var buf = Buffer.init(testing.allocator);
    defer buf.deinit();
    try buf.load("aa bb cc");
    buf.setCaret(0, false);
    buf.toggleExtraCaret(3);
    buf.toggleExtraCaret(6);
    try testing.expectEqual(@as(usize, 2), buf.extra_count);

    // Toggling an existing extra removes it; toggling the main caret is a no-op.
    buf.toggleExtraCaret(3);
    try testing.expectEqual(@as(usize, 1), buf.extra_count);
    buf.toggleExtraCaret(0);
    try testing.expectEqual(@as(usize, 1), buf.extra_count);
    buf.toggleExtraCaret(3);

    try buf.insertText("x");
    try testing.expectEqualStrings("xaa xbb xcc", buf.textBytes());
    try testing.expectEqual(@as(usize, 1), buf.caret);

    // Backspace eats one char before every caret.
    try buf.deleteSelectionOrBefore();
    try testing.expectEqualStrings("aa bb cc", buf.textBytes());

    // Plain click clears extras (setCaret without extend).
    buf.setCaret(1, false);
    try testing.expectEqual(@as(usize, 0), buf.extra_count);
}

test "matchingBracket pairs nesting and ignores strings/comments" {
    var buf = Buffer.init(testing.allocator);
    defer buf.deinit();
    try buf.load("f(a, [b, {c}], \"(\") -- )\ng()");
    // '(' at 1 matches ')' at 18 (the "(" inside the string is ignored).
    try testing.expectEqual(@as(?usize, 18), buf.matchingBracket(1));
    // Caret just after the ']' at 12 matches '[' at 5.
    try testing.expectEqual(@as(?usize, 5), buf.matchingBracket(13));
    try testing.expectEqual(@as(?usize, 12), buf.matchingBracket(5));
    // The '(' inside the string is not a bracket; the ')' in the comment
    // does not close anything. 'g()' parens pair among themselves.
    const g_open = buf.matchingBracket(26);
    try testing.expect(g_open != null);
    // No bracket at plain text.
    try testing.expectEqual(@as(?usize, null), buf.matchingBracket(0));
    try testing.expectEqual(@as(?usize, null), buf.matchingBracket(20));
}

test "per-caret selections edit independently; arrows move all carets" {
    var buf = Buffer.init(testing.allocator);
    defer buf.deinit();
    try buf.load("aa bb cc");
    buf.setCaret(0, false);
    buf.toggleExtraCaret(3);
    // Extend both carets right by one (main anchor stays, extra anchor stays).
    buf.moveAllHoriz(1, true);
    try testing.expectEqual(@as(usize, 1), buf.caret);
    try testing.expectEqual(@as(usize, 0), buf.anchor);
    try testing.expectEqual(@as(usize, 4), buf.extra_ranges[0].caret);
    try testing.expectEqual(@as(usize, 3), buf.extra_ranges[0].anchor);

    // Typing replaces each selection: "aa bb cc" -> main [0,1]='a', extra [3,4]='b'.
    try buf.insertText("x");
    try testing.expectEqualStrings("xa xb cc", buf.textBytes());
    try testing.expectEqual(@as(usize, 1), buf.caret);
    try testing.expectEqual(@as(usize, 4), buf.extra_ranges[0].caret);
    try testing.expectEqual(buf.caret, buf.anchor);
    try testing.expectEqual(buf.extra_ranges[0].caret, buf.extra_ranges[0].anchor);

    // Plain arrows collapse and move every caret together.
    buf.moveAllHoriz(-1, false);
    try testing.expectEqual(@as(usize, 0), buf.caret);
    try testing.expectEqual(@as(usize, 3), buf.extra_ranges[0].caret);

    // Toggling inside an extended extra's range removes it.
    buf.moveAllHoriz(1, true); // extra: anchor 3 caret 4 (after collapse+move? caret moves to 4, anchor stays 3... plain move collapsed anchor=caret first)
    buf.toggleExtraCaret(3);
    try testing.expectEqual(@as(usize, 0), buf.extra_count);
}
