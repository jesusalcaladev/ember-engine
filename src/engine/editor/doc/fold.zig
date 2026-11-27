//! `editor.doc.fold` — the blocks a code view can collapse, from cached spans.
//!
//! ## Why fold ranges are derived, not stored
//!
//! A fold is a VIEW of a document, not part of it: deleting a line shifts every
//! range below it, so persisting ranges would mean repairing them on every edit.
//! Deriving them from the token list instead makes them a pure function of what
//! the highlighter already computed — no second scan of the text, no stale state
//! to fix up, and no new syntax rules that can drift away from the lexer.
//!
//! ## Why keywords are read from SPANS and not from the raw text
//!
//! `-- if function end` and `local s = "if end"` contain the same bytes as real
//! blocks. Searching the source for keywords would fold comments and strings,
//! which is worse than folding nothing. The cached spans tag those bytes as
//! `.comment` and `.string`; only `.keyword` spans are considered here, so a
//! fold start is always a word Lua would actually read as a block opener.
//!
//! `then`, `else` and `elseif` are deliberately NOT openers: they are the
//! middle of an `if` block, and folding them would put a chevron on the line
//! that continues a block rather than on the line that starts it.
//!
//! ## Why the token type is generic
//!
//! This file lives in `doc/` but consumes the Lua highlighter's spans. Naming
//! that type here would either import `api_meta` into whichever module happens
//! to compile this file, or pin the fold engine to one language. `ranges` takes
//! any token with `start`, `len` and a `kind` ENUM carrying a `keyword` arm, and
//! asks for that arm by NAME. The editor's `Span` satisfies it unchanged; so
//! does the small POD below, which is what the tests use.

const std = @import("std");

/// The POD shape a caller without a lexer can hand in. Structured exactly like
/// `editor.Kind` so a caller's own span type works too — `ranges` is generic.
pub const Kind = enum {
    plain,
    comment,
    string,
    number,
    keyword,
    global,
    field,
    operator,
    invalid,
};

pub const LexToken = struct {
    start: u32,
    len: u32,
    kind: Kind = .plain,
};

/// A collapsible region, inclusive on both ends. `start_line` is the line the
/// opener keyword sits on, `end_line` the line with its matching `end`/`until`.
/// Folding hides the BODY (`start_line < line < end_line`) and keeps both
/// borders visible: a collapsed block without its `end` is unreadable.
pub const Range = struct {
    start_line: u32,
    end_line: u32,
};

const FrameKind = enum {
    /// `function`, `if` and a bare `do` — all closed by `end`.
    block,
    /// `for` / `while`; their `do` is part of the SAME block, not another one.
    loop,
    /// `repeat` — closed by `until`, not by `end`.
    repeat_,
};

const Frame = struct {
    start_line: u32,
    kind: FrameKind,
    awaiting_do: bool,
};

fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

fn opener(word: []const u8) ?FrameKind {
    if (eql(word, "function") or eql(word, "if")) return .block;
    if (eql(word, "for") or eql(word, "while")) return .loop;
    if (eql(word, "repeat")) return .repeat_;
    return null;
}

fn lessThan(_: void, a: Range, b: Range) bool {
    return a.start_line < b.start_line;
}

/// Computes the sorted fold ranges for `src` from its cached keyword spans.
///
/// `tokens` is any slice of `{ start, len, kind }` records whose `kind` is an
/// enum with a `keyword` arm — the editor's cached `Span` is the intended one.
/// The returned slice is owned by the caller. Unbalanced openers at EOF are
/// dropped rather than folded to the last line: half-typed code is the normal
/// state of an editor, and a fold that swallows the caret is not helpful.
pub fn ranges(allocator: std.mem.Allocator, src: []const u8, tokens: anytype) ![]Range {
    var out: std.ArrayListUnmanaged(Range) = .empty;
    errdefer out.deinit(allocator);
    var stack: std.ArrayListUnmanaged(Frame) = .empty;
    defer stack.deinit(allocator);

    // Spans are sorted and non-overlapping, so the line of each keyword is one
    // newline count over the gap since the previous span — the whole pass is
    // linear in the text and allocates only for the ranges it returns.
    const len: u32 = @intCast(src.len);
    var line: u32 = 0;
    var cursor: u32 = 0;
    for (tokens) |tok| {
        const start = @min(tok.start, len);
        const end = @min(start + tok.len, len);
        if (start < cursor) continue; // defensive: never count a span twice
        // Count up to the END of this span, not just up to its START. The
        // real lexer emits a span for whitespace too, so most newlines live
        // INSIDE a span; the pure test double skips whitespace and hides this.
        // Counting only the gaps made every keyword land on line 0 and no
        // fold ever formed in the actual editor.
        line += @intCast(std.mem.count(u8, src[cursor..end], "\n"));
        cursor = end;

        // Asking for the arm by name keeps this independent of the enum's arm
        // ORDER, which is an implementation detail of whichever lexer cached
        // the spans. It is a comptime lookup, not a string compare per token.
        const keyword_kind = std.meta.stringToEnum(@TypeOf(tok.kind), "keyword") orelse unreachable;
        if (tok.kind != keyword_kind) continue;
        const word = src[start..end];

        if (opener(word)) |kind| {
            try stack.append(allocator, .{
                .start_line = line,
                .kind = kind,
                .awaiting_do = kind == .loop,
            });
            continue;
        }
        if (eql(word, "do")) {
            // `for i = 1, 10 do` opens ONE block. The loop frame remembers that
            // its `do` has been seen; any other `do` is a block of its own.
            if (stack.items.len > 0) {
                const top = &stack.items[stack.items.len - 1];
                if (top.kind == .loop and top.awaiting_do) {
                    top.awaiting_do = false;
                    continue;
                }
            }
            try stack.append(allocator, .{ .start_line = line, .kind = .block, .awaiting_do = false });
            continue;
        }
        if (eql(word, "until")) {
            if (stack.items.len > 0 and stack.items[stack.items.len - 1].kind == .repeat_) {
                const frame = stack.pop().?;
                if (line > frame.start_line) try out.append(allocator, .{ .start_line = frame.start_line, .end_line = line });
            }
            continue;
        }
        if (eql(word, "end")) {
            if (stack.items.len == 0 or stack.items[stack.items.len - 1].kind == .repeat_) continue;
            const frame = stack.pop().?;
            // A one-line `if x then y end` has nothing to hide: folding it would
            // replace a whole line of code with an arrow.
            if (line > frame.start_line) try out.append(allocator, .{ .start_line = frame.start_line, .end_line = line });
            continue;
        }
        // `then`, `else`, `elseif`, `in` and every other keyword are
        // continuations of a frame already on the stack.
    }

    std.mem.sort(Range, out.items, {}, lessThan);
    return out.toOwnedSlice(allocator);
}

// ── Tests ────────────────────────────────────────────────────────────────

const testing = std.testing;

/// Just enough tokenization to exercise the fold matcher: identifiers become
/// keyword spans, `--` comments and quoted strings become non-keyword spans.
/// The integration test in `code_pane.zig` covers the REAL cached spans; this
/// one keeps the pure module testable with no lexer module in its dependency.
fn spansFor(allocator: std.mem.Allocator, src: []const u8) !std.ArrayListUnmanaged(LexToken) {
    var out: std.ArrayListUnmanaged(LexToken) = .empty;
    errdefer out.deinit(allocator);
    var i: usize = 0;
    while (i < src.len) {
        if (src[i] == '-' and i + 1 < src.len and src[i + 1] == '-') {
            const start = i;
            while (i < src.len and src[i] != '\n') : (i += 1) {}
            try out.append(allocator, .{ .start = @intCast(start), .len = @intCast(i - start), .kind = .comment });
            continue;
        }
        if (src[i] == '"') {
            const start = i;
            i += 1;
            while (i < src.len and src[i] != '"') : (i += 1) {}
            if (i < src.len) i += 1;
            try out.append(allocator, .{ .start = @intCast(start), .len = @intCast(i - start), .kind = .string });
            continue;
        }
        if (std.ascii.isAlphabetic(src[i]) or src[i] == '_') {
            const start = i;
            while (i < src.len and (std.ascii.isAlphanumeric(src[i]) or src[i] == '_')) : (i += 1) {}
            try out.append(allocator, .{ .start = @intCast(start), .len = @intCast(i - start), .kind = .keyword });
            continue;
        }
        i += 1;
    }
    return out;
}

test "fold: nested function/if ranges pair with their own end" {
    const a = testing.allocator;
    const src =
        \\local x = 0
        \\function f()
        \\    if x > 0 then
        \\        x = 1
        \\    end
        \\end
        \\local y = 2
    ;
    var spans = try spansFor(a, src);
    defer spans.deinit(a);
    const rs = try ranges(a, src, spans.items);
    defer a.free(rs);

    // The outer function closes on line 5; the inner if closes on line 4.
    // Sorted by start line, so the outer range comes first and CONTAINS the
    // inner one — the shape the pane's row map relies on.
    try testing.expectEqual(@as(usize, 2), rs.len);
    try testing.expectEqual(@as(u32, 1), rs[0].start_line);
    try testing.expectEqual(@as(u32, 5), rs[0].end_line);
    try testing.expectEqual(@as(u32, 2), rs[1].start_line);
    try testing.expectEqual(@as(u32, 4), rs[1].end_line);
}

test "fold: keywords inside comments and strings do not open blocks" {
    const a = testing.allocator;
    const src =
        \\-- if x then end
        \\local s = "function end"
        \\function g()
        \\end
    ;
    var spans = try spansFor(a, src);
    defer spans.deinit(a);
    const rs = try ranges(a, src, spans.items);
    defer a.free(rs);
    try testing.expectEqual(@as(usize, 1), rs.len);
    try testing.expectEqual(@as(u32, 2), rs[0].start_line);
    try testing.expectEqual(@as(u32, 3), rs[0].end_line);
}

test "fold: for/while do is one block and repeat closes on until" {
    const a = testing.allocator;
    const src =
        \\for i = 1, 2 do
        \\    while i > 0 do
        \\        i = i - 1
        \\    end
        \\end
        \\repeat
        \\    local q = 1
        \\until q
    ;
    var spans = try spansFor(a, src);
    defer spans.deinit(a);
    const rs = try ranges(a, src, spans.items);
    defer a.free(rs);
    try testing.expectEqual(@as(usize, 3), rs.len);
    try testing.expectEqual(Range{ .start_line = 0, .end_line = 4 }, rs[0]);
    try testing.expectEqual(Range{ .start_line = 1, .end_line = 3 }, rs[1]);
    try testing.expectEqual(Range{ .start_line = 5, .end_line = 7 }, rs[2]);
}

test "fold: a one-line block and an unfinished block are not folds" {
    const a = testing.allocator;
    const src =
        \\if x then y() end
        \\function h()
        \\    local z = 1
    ;
    var spans = try spansFor(a, src);
    defer spans.deinit(a);
    const rs = try ranges(a, src, spans.items);
    defer a.free(rs);
    try testing.expectEqual(@as(usize, 0), rs.len);
}
