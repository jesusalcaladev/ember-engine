//! `editor.code_pane` — the bridge between the editor CORE and `engine.ui`.
//!
//! ## Why this file exists at all
//!
//! `engine.editor` is a document, a cursor, a lexer and a formatter: pure Zig,
//! no window, no ImGui, testable in milliseconds. `engine.ui` is a component
//! library over Dear ImGui: pure functions of props, no document, no lexer. The
//! two are separate modules on purpose — `ui` may not import `editor` (see the
//! long note at the top of `ui/widgets/code_view.zig`), and `editor` may not
//! import `ui` (its whole test suite runs with no GPU).
//!
//! Something has to hold both, and that something is the editor tool. This file
//! is that adapter and nothing else: it owns the state the two need to share
//! (where the caret is, what is selected, what the tokens are) and it is where
//! the two vocabularies are translated into each other.
//!
//! ## The three translations, and why each one is here
//!
//! 1. **`editor.Kind` -> `ui.CodeKind`.** Two enums with the same nine arms,
//!    deliberately not the same type: each module owns its own vocabulary, and a
//!    shared enum would make `ui` depend on `editor` (or vice versa). The switch
//!    is exhaustive, so a tenth arm added on either side is a compile error here
//!    rather than a colour that silently stops being applied.
//! 2. **A `Buffer` -> the widget's plain data.** `text` is `buffer.textBytes()`,
//!    `line_starts` is `buffer.line_starts.items` (the index the widget is
//!    documented to take, and the one the buffer already maintains, so no scan
//!    happens per frame), and `tokens` is the cached span list re-tagged. The
//!    widget never sees a `Buffer`.
//! 3. **The window's input -> the cursor.** The editor owns its own keyboard
//!    (the same split `ui/widgets/completion.zig` documents for the popup), so
//!    nothing here goes through ImGui's focus machinery: a key press is a key
//!    press, and the code panel is the only text surface in the app.
//!
//! ## The performance contract
//!
//! A frame with no typing must do NO tokenizer work. That is what
//! `editor.highlight_cache` is for, and it is why `tokens()` is keyed on
//! `buffer.version`: a 200k-line file costs one tokenize per EDIT, and an idle
//! frame costs one `u32` compare. The re-tag into `ui.CodeToken` is the only
//! per-frame work in the steady state, and it is a linear copy over the token
//! count, not a re-scan of the text.
//!
//! ## Folding and the minimap
//!
//! Both are VIEWS of that same token list. Fold ranges are derived from keyword
//! spans when the version moves (`doc/fold.zig`); the pane keeps only the START
//! lines the user collapsed and a row -> line map, and the widget draws the rows
//! it is handed. The minimap paints the cached tokens and a viewport rectangle
//! on the right strip. Neither path lexes, allocates or learns a document type
//! inside a frame — the widget's fold input is a `[]u32`, not a `Pane`.
//!
//! ## What is deliberately NOT here (yet)
//!
//! - **An incremental lexer.** Editing still re-tokenizes the whole document.
//!   The fix is lexer STATE (are we inside a `--[[`?) carried across a resume
//!   point, which is a change to `lexer.zig`, not to this file. See the note in
//!   `highlight_cache.zig`; the cost is one pass per edit, not per frame.
//! - **Multiple files / tabs.** One document, opened from argv or a built-in
//!   sample. The session model that owns several documents belongs to M5, and
//!   wiring a second one before the first is right is how a pane becomes a
//!   framework.

const std = @import("std");
const ui = @import("ui");
const editor = @import("editor");
const platform = @import("platform");
const glfw = platform.glfw;
const cimgui = ui.cimgui;
const Vec2 = cimgui.Vec2;

const Buffer = editor.Buffer;
const Cursor = editor.Cursor;
// Folds are pane state derived from the SAME spans the highlighter cached. The
// engine's `editor` module re-exports the pure `doc/fold.zig`, so the pane takes
// it from there — a relative import crosses the module boundary and fails to
// compile. `ui` still never sees it.
const fold = editor.fold;

// ── Translation 1: the two Kind enums ────────────────────────────────────

/// `editor.Kind` -> `ui.CodeKind`. Exhaustive on purpose: a new arm on either
/// side is a compile error here, which is the only way a colour cannot silently
/// stop being applied.
pub fn codeKind(k: editor.Kind) ui.CodeKind {
    return switch (k) {
        .plain => .plain,
        .comment => .comment,
        .string => .string,
        .number => .number,
        .keyword => .keyword,
        .global => .global,
        .field => .field,
        .operator => .operator,
        .invalid => .invalid,
    };
}

// ── Export geometry: a display column -> a byte offset ───────────────────

/// The byte offset on a line whose DISPLAY column is `col`, expanding tabs the
/// same way `code_view.columnAt` does — this is that function's inverse, and the
/// two have to agree or a click lands the caret one column off per indent level.
///
/// `col` past the end of the line clamps to the line's end, which is what makes
/// a click to the right of the last character put the caret after it instead of
/// on the next line. The scroll/line resolution belongs to the caller: this is
/// pure line geometry with no document in it.
pub fn byteAtColumn(
    text: []const u8,
    line_start: u32,
    line_end: u32,
    col: u32,
    tab_width: u32,
) u32 {
    const tw: u32 = if (tab_width == 0) 1 else tab_width;
    const start: usize = @min(line_start, text.len);
    const end: usize = @min(line_end, text.len);
    var c: u32 = 0;
    var i: usize = start;
    while (i < end) : (i += 1) {
        // Tabs advance to the next stop; a column inside the tab's span lands
        // on the tab, which is what makes clicking the middle of an indent put
        // the caret at the start of it rather than somewhere inside.
        const w: u32 = if (text[i] == '\t') ((c / tw) + 1) * tw - c else 1;
        if (c + w > col) return @intCast(i);
        c += w;
    }
    return @intCast(end);
}

/// The byte offset for a click at `point`, given the panel's own geometry. Kept
/// as a free function of numbers so it is readable and so the widget's layout
/// rules (`gutter + 8` for the text origin, `line_h` per line) live in ONE place
/// in this file rather than being re-derived at the call site.
pub fn offsetAtPoint(
    text: []const u8,
    line_starts: []const u32,
    point: Vec2,
    origin: Vec2,
    scroll: f32,
    line_h: f32,
    advance: f32,
    gutter: f32,
    tab_width: u32,
    /// Visual row -> source line, when the view is folded. A click is a row in
    /// what the user SEES; without this map it would land on the source line
    /// with the same number and select code from inside a collapsed block.
    row_lines: ?[]const u32,
) u32 {
    if (line_starts.len == 0) return 0;
    const lh: f32 = if (line_h > 1.0) line_h else 14.0;
    const adv: f32 = if (advance > 0.0) advance else 1.0;

    const row_f = (point.y - origin.y) / lh + scroll;
    const last_line: u32 = @intCast(line_starts.len - 1);
    const line: u32 = if (row_lines) |m| blk: {
        const row_u: u32 = @intFromFloat(@max(@floor(row_f), 0.0));
        break :blk @min(if (row_u < m.len) m[row_u] else last_line, last_line);
    } else @intFromFloat(std.math.clamp(
        @floor(row_f),
        0.0,
        @as(f32, @floatFromInt(last_line)),
    ));

    const col_f = (point.x - origin.x - gutter - 8.0) / adv;
    const col: u32 = @intFromFloat(@max(@floor(col_f), 0.0));

    var end: u32 = @intCast(text.len);
    if (@as(usize, line) + 1 < line_starts.len) end = line_starts[line + 1];
    // The click is inside the text, so the newline is not a column: a click at
    // the very end of the line lands BEFORE the newline rather than on it.
    var text_end = end;
    while (text_end > line_starts[line] and (text[text_end - 1] == '\n' or text[text_end - 1] == '\r')) {
        text_end -= 1;
    }
    return byteAtColumn(text, line_starts[line], text_end, col, tab_width);
}

/// The dominant token colour at `offset`, for one minimap row. A binary search
/// over the cached, sorted tokens: a 200k-line file still draws a handful of
/// rows, and none of them scans the token list from the beginning. Plain gaps
/// stay plain — a blank line should not inherit the colour of the line before.
fn minimapKind(tokens: []const ui.CodeToken, offset: u32) ui.CodeKind {
    var lo: usize = 0;
    var hi: usize = tokens.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (tokens[mid].start <= offset) lo = mid + 1 else hi = mid;
    }
    if (lo == 0) return .plain;
    const tok = tokens[lo - 1];
    if (offset < tok.start + tok.len and tok.kind != .plain) return tok.kind;
    return .plain;
}

// ── The pane ─────────────────────────────────────────────────────────────

/// Above this many bytes, the full-document parse that completion needs is not
/// run automatically while typing. The highlight, the caret and the formatter
/// are unaffected — only the popup is, and Ctrl+Space still forces it. This is a
/// stated limit rather than a hidden one: the parser has no incremental mode, so
/// "completion on every keystroke of a 100k-line file" would be a per-keystroke
/// full parse, which is a slower editor with a nicer popup.
pub const completion_parse_budget: usize = 256 * 1024;

pub const default_sample =
    \\-- ember editor — Lua
    \\--
    \\-- The panel to the right is a real document: type into it, Ctrl+S formats
    \\-- and writes it, Ctrl+Space completes, Tab indents.
    \\
    \\local speed = 12.5
    \\
    \\function update(self, dt)
    \\    self.x = self.x + speed * dt
    \\    if self.x > 100 then
    \\        self.x = 0
    \\    end
    \\end
    \\
;

pub const Pane = struct {
    allocator: std.mem.Allocator,
    buffer: Buffer,
    /// Points at `buffer`; only valid after `init`, which is why `init` takes a
    /// pointer rather than returning a value (a returned `Cursor` would point at
    /// the copy's buffer).
    cursor: Cursor,
    cache: editor.highlight_cache.Cache,
    /// The re-tagged spans handed to the widget. Grown once and reused: an edit
    /// re-fills it, it does not reallocate.
    view_tokens: std.ArrayListUnmanaged(ui.CodeToken) = .empty,
    scroll: f32 = 0.0,
    /// Owned. Empty means "no file yet": Ctrl+S says so instead of writing one.
    path: []u8 = &.{},
    /// One line of feedback, drawn in the footer. Set by an action, cleared by
    /// the next one, so it never becomes a stale status bar.
    notice: []const u8 = "",
    /// How many tokens were drawn last frame. Kept so the footer can report it
    /// without calling `tokens()` a second time from inside a format argument.
    last_tokens: usize = 0,
    /// ImGui draw commands the panel queued on the frame it last drew. Sampled
    /// INSIDE the window, because `GetWindowDrawList` is only valid between
    /// `Begin` and `End` — asking after the frame is a null-pointer panic, which
    /// is exactly what happened the first time this was reported from the
    /// summary instead of from here.
    last_draw_cmds: usize = 0,

    // ── Folding ──────────────────────────────────────────────────────────────
    // All of this is rebuilt in `tokens()`, which the main loop warms OUTSIDE
    // the frame guard. Draw only reads it. The collapsed set is a tiny array of
    // fold START lines rather than a per-line bitset: an edit shifts line
    // numbers, so a bitset would need a full rewrite anyway, while a handful of
    // starts can be matched against freshly derived ranges and dropped if they
    // no longer exist.
    fold_ranges: []fold.Range = &.{},
    fold_version: u64 = std.math.maxInt(u64),
    collapsed: std.ArrayListUnmanaged(u32) = .empty,
    /// Visual row -> source line. Rebuilt only when folds or the line count
    /// change, so an idle frame is still one integer compare.
    row_lines: std.ArrayListUnmanaged(u32) = .empty,
    rows_line_count: u32 = 0,

    // Set by a click handler during the draw, acted on after it: mutating the
    // buffer while ImGui is mid-window is how a re-entrancy bug is born.
    request_save: bool = false,
    request_format: bool = false,
    request_undo: bool = false,
    request_redo: bool = false,
    /// A click on a completion row is detected during draw; the buffer is
    /// mutated only in applyRequests, after the window has closed.
    request_accept: bool = false,
    /// A gutter chevron click is detected during draw; rebuilding the row map
    /// allocates, so the toggle itself waits for `applyRequests` like every
    /// other edit that originates in a draw callback.
    request_fold_line: ?u32 = null,

    // ── Find / replace ─────────────────────────────────────────────────────
    // The find ENGINE lives in engine/editor/doc/find.zig and is fully tested;
    // these fields are only the UI state around it. Ctrl+F opens the strip,
    // Enter/Shift+Enter navigate, and both replace buttons are deferred like
    // every other mutation that originates in a draw callback.
    find_open: bool = false,
    find_needle: [96]u8 = @as([96]u8, @splat(0)),
    find_replacement: [96]u8 = @as([96]u8, @splat(0)),
    find_replace_mode: bool = false,
    find_case: bool = false,
    find_word: bool = false,
    find_note: [80]u8 = undefined,
    find_note_len: usize = 0,
    request_find_next: bool = false,
    request_find_prev: bool = false,
    request_replace_one: bool = false,
    request_replace_all: bool = false,
    request_find_close: bool = false,

    // ── Diagnostics (error lens) ──────────────────────────────────────────
    diags: []editor.diagnostics.Diagnostic = &.{},
    diags_version: u64 = std.math.maxInt(u64),
    diag_cursor: usize = 0,
    /// The parse behind both diagnostics and hover. Kept alive so `help.Topic`
    /// can borrow names from it without copying on every frame.
    held_parsed: ?editor.parser.Result = null,
    /// Outline rows, computed from the SAME parse as diagnostics and outside
    /// the frame guard; the panel only reads them during draw.
    outline_rows: []editor.outline.Row = &.{},

    // ── Help / Ctrl+Click ─────────────────────────────────────────────────
    help_open: bool = false,
    /// Borrowed from `held_parsed` and the API registry; both outlive it.
    help_topic: ?editor.help.Topic = null,

    // ── Rename (F2) ───────────────────────────────────────────────────────
    rename_open: bool = false,
    rename_buf: [96]u8 = @as([96]u8, @splat(0)),
    request_rename: bool = false,

    // ── Completion state ─────────────────────────────────────────────────
    items: []editor.complete.Item = &.{},
    item_views: std.ArrayListUnmanaged(ui.CompletionItem) = .empty,
    /// The parse the current item list borrows from. `complete.complete` returns
    /// labels that POINT INTO the source for locals, so the parse and the text it
    /// borrowed have to outlive the popup. They do: both are replaced together.
    parsed: ?editor.parser.Result = null,
    popup_open: bool = false,
    popup_selected: usize = 0,
    /// The word being completed, copied out of the buffer so it survives the
    /// mutation that accepting a completion performs.
    prefix_buf: [96]u8 = undefined,
    prefix_len: usize = 0,
    prefix_start: u32 = 0,
    /// End of the identifier being replaced, including characters after the
    /// caret. Mid-word completion has to overwrite the whole word.
    prefix_end: u32 = 0,

    /// Frames on which the tokenizer actually ran. The cache's own counter, shown
    /// in the footer: it is the number that proves a big file is not being
    /// re-tokenized per frame.
    pub fn builds(self: *const Pane) u64 {
        return self.cache.builds;
    }

    pub fn init(self: *Pane, allocator: std.mem.Allocator, path: []const u8, source: []const u8) !void {
        self.* = .{
            .allocator = allocator,
            .buffer = Buffer.init(allocator),
            .cursor = undefined,
            .cache = editor.highlight_cache.Cache.init(allocator),
        };
        // AFTER the struct is in its final home: `Cursor` stores `&buffer`, and
        // taking that pointer before the assignment would point at the temporary.
        self.cursor = Cursor.init(&self.buffer);
        try self.buffer.load(source);
        // A file that was just read from disk is CLEAN. Without this every
        // opened document showed `*` immediately and `requestClosePane`
        // refused to close it until the user saved an unmodified file.
        self.buffer.markSaved();
        if (path.len > 0) self.path = try allocator.dupe(u8, path);
    }

    /// Replace the document with a file on disk. One entry point so Quick Open
    /// and the project-file double click cannot disagree about how a file is
    /// loaded (or about the 4 MB read cap).
    pub fn loadFile(self: *Pane, io: std.Io, allocator: std.mem.Allocator, path: []const u8) !void {
        const source = try std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(4 << 20));
        defer allocator.free(source);
        self.deinit();
        try self.init(allocator, path, source);
    }

    pub fn deinit(self: *Pane) void {
        self.dropCompletions();
        if (self.diags.len > 0) self.allocator.free(self.diags);
        if (self.held_parsed) |*p| p.deinit(self.allocator);
        if (self.outline_rows.len > 0) self.allocator.free(self.outline_rows);
        if (self.path.len > 0) self.allocator.free(self.path);
        self.view_tokens.deinit(self.allocator);
        self.item_views.deinit(self.allocator);
        if (self.fold_ranges.len > 0) self.allocator.free(self.fold_ranges);
        self.collapsed.deinit(self.allocator);
        self.row_lines.deinit(self.allocator);
        self.cache.deinit();
        self.buffer.deinit();
    }

    /// The document text. Valid until the next mutation.
    pub fn text(self: *const Pane) []const u8 {
        return self.buffer.textBytes();
    }

    // ── Tokenisation ─────────────────────────────────────────────────────

    /// The widget's token list for the CURRENT buffer version. One pass over the
    /// cached spans to re-tag them; the lexer runs only when the version moved.
    pub fn tokens(self: *Pane) ![]const ui.CodeToken {
        const spans = try self.cache.spans(self.buffer.textBytes(), self.buffer.version);
        // Folding is derived from these SAME spans, on this same pre-frame warm
        // path: no second lex, no allocation inside the draw guard.
        self.refreshFolds(spans);
        try self.view_tokens.ensureTotalCapacity(self.allocator, spans.len);
        self.view_tokens.items.len = spans.len;
        for (spans, 0..) |s, i| {
            self.view_tokens.items[i] = .{ .start = s.start, .len = s.len, .kind = codeKind(s.kind) };
        }
        return self.view_tokens.items;
    }

    // ── Folds ─────────────────────────────────────────────────────────────

    /// Rebuilds ranges when the buffer version moved, keeping the collapsed
    /// starts that still name a fold. The row map is left alone when neither
    /// the ranges nor the line count changed — the common case, including every
    /// idle frame and most keystrokes.
    fn refreshFolds(self: *Pane, spans: []const editor.highlight_cache.Span) void {
        // The row map is derived state too. An unmodified document that has
        // never been warmed (a freshly opened pane) still needs its first map;
        // returning on version equality alone left every pane with a zero-row
        // view until the first keystroke.
        if (self.fold_version == self.buffer.version and
            self.rows_line_count == self.buffer.lineCount() and
            self.fold_ranges.len != 0) return;
        const next = fold.ranges(self.allocator, self.buffer.textBytes(), spans) catch return;
        var same = next.len == self.fold_ranges.len;
        if (same) {
            for (next, self.fold_ranges) |a, b| {
                if (a.start_line != b.start_line or a.end_line != b.end_line) {
                    same = false;
                    break;
                }
            }
        }
        if (self.fold_ranges.len > 0) self.allocator.free(self.fold_ranges);
        self.fold_ranges = next;
        self.fold_version = self.buffer.version;

        // An edit can delete the line a fold started on. Remembering a stale
        // start would hide a range that now belongs to different code.
        var w: usize = 0;
        for (self.collapsed.items) |start| {
            if (self.foldRangeAt(start) != null) {
                self.collapsed.items[w] = start;
                w += 1;
            }
        }
        self.collapsed.items.len = w;
        if (!same or self.rows_line_count != self.buffer.lineCount()) self.rebuildRows();
    }

    fn foldRangeAt(self: *const Pane, start_line: u32) ?fold.Range {
        for (self.fold_ranges) |r| {
            if (r.start_line == start_line) return r;
        }
        return null;
    }

    /// The fold a key or a click on `line` should act on: an exact start wins,
    /// otherwise the innermost range that contains the line. Acting on the
    /// innermost block is what makes Ctrl+] inside an `if` inside a `function`
    /// collapse the `if` first.
    fn enclosingFoldStart(self: *const Pane, line: u32) ?u32 {
        var best: ?u32 = null;
        for (self.fold_ranges) |r| {
            if (r.start_line == line) return line;
            if (line > r.start_line and line < r.end_line) {
                if (best == null or r.start_line > best.?) best = r.start_line;
            }
        }
        return best;
    }

    fn collapsedIndex(self: *const Pane, start_line: u32) ?usize {
        for (self.collapsed.items, 0..) |s, i| {
            if (s == start_line) return i;
        }
        return null;
    }

    /// True only for lines strictly inside a collapsed block: the opener line
    /// and its `end` stay visible, which is what makes the arrow meaningful.
    pub fn isLineHidden(self: *const Pane, line: u32) bool {
        for (self.collapsed.items) |start| {
            if (self.foldRangeAt(start)) |r| {
                // `end_line` names the line that CLOSES the block; it stays
                // visible so the chevron has something to point at.
                if (line > r.start_line and line < r.end_line) return true;
            }
        }
        return false;
    }

    /// Toggles the fold starting at (or enclosing) `line`. Public so a menu or
    /// a future gutter gesture can share the exact same behaviour as the keys.
    pub fn toggleFoldAtLine(self: *Pane, line: u32) void {
        const start = self.enclosingFoldStart(line) orelse return;
        self.setCollapsed(start, self.collapsedIndex(start) == null);
    }

    fn setCollapsed(self: *Pane, start_line: u32, collapse: bool) void {
        if (collapse) {
            if (self.collapsedIndex(start_line) != null) return;
            self.collapsed.append(self.allocator, start_line) catch return;
        } else {
            const idx = self.collapsedIndex(start_line) orelse return;
            _ = self.collapsed.orderedRemove(idx);
        }
        self.rebuildRows();
    }

    /// Rebuilds the row -> line map. Called only from a mutation on the
    /// pre-frame side of the guard; draw never grows this array.
    fn rebuildRows(self: *Pane) void {
        const count = self.buffer.lineCount();
        self.row_lines.clearRetainingCapacity();
        self.row_lines.ensureTotalCapacity(self.allocator, count) catch return;

        // Resolve the collapsed STARTS to ranges ONCE, before the line loop.
        // Calling `isLineHidden` per line would turn a large file into
        // lines x folds x collapsed comparisons on every edit.
        var active: std.ArrayListUnmanaged(fold.Range) = .empty;
        defer active.deinit(self.allocator);
        active.ensureTotalCapacity(self.allocator, self.collapsed.items.len) catch return;
        for (self.collapsed.items) |start| {
            if (self.foldRangeAt(start)) |r| active.appendAssumeCapacity(r);
        }
        var line: u32 = 0;
        while (line < count) : (line += 1) {
            var hidden = false;
            for (active.items) |r| {
                if (line > r.start_line and line < r.end_line) {
                    hidden = true;
                    break;
                }
            }
            if (!hidden) self.row_lines.appendAssumeCapacity(line);
        }
        self.rows_line_count = count;
    }

    /// The tokens LAST warmed outside the frame guard. `tokens()` can run the
    /// lexer and allocate, so a draw must never call it: an edit applied in
    /// preFrame after the warm used to panic with "allocation outside arena".
    pub fn cachedTokens(self: *const Pane) []const ui.CodeToken {
        return self.view_tokens.items;
    }

    // ── Actions ──────────────────────────────────────────────────────────

    /// Formats the document as ONE undo step and reports whether it changed.
    pub fn formatDocument(self: *Pane) !bool {
        const changed = try editor.format.formatBuffer(self.allocator, &self.buffer, .{});
        // The formatter replaces the whole buffer as one act and can SHORTEN it
        // (blank runs, trailing spaces). The caret kept its old byte offset,
        // which could be past the new end — the next keystroke then called
        // ArrayList.insertSlice with an out-of-range index and crashed.
        const len_after = self.buffer.byteLen();
        self.cursor.pos = @min(self.cursor.pos, len_after);
        self.cursor.anchor = null;
        self.cursor.preferred_column = null;
        self.dropCompletions();
        return changed;
    }

    /// Format-on-save, then write. The ORDER is the feature the user asked for:
    /// the bytes that reach the disk are the formatted ones, not the ones that
    /// happened to be on screen.
    pub fn save(self: *Pane, format_first: bool) void {
        if (format_first) {
            _ = self.formatDocument() catch {
                // The formatter's error set is exactly `OutOfMemory` — it walks
                // the text and appends, and nothing in it can fail any other
                // way. A wider catch here would be a lie about the contract.
                self.notice = "format failed: out of memory";
                return;
            };
        }
        if (self.path.len == 0) {
            // Formatting an untitled buffer is an EDIT, not a save. Marking it
            // saved here made closing the tab discard the change without a
            // warning.
            self.notice = "no path: formatted in memory only";
            return;
        }
        // The Io API the rest of the engine uses (`project/config.zig`): Zig's
        // filesystem is reached through an explicit `Io` instance, which is what
        // makes a blocking write and an async one the same call site.
        const io = std.Io.Threaded.global_single_threaded.io();
        std.Io.Dir.cwd().writeFile(io, .{
            .sub_path = self.path,
            .data = self.buffer.textBytes(),
        }) catch {
            self.notice = "save failed: write error";
            return;
        };
        self.buffer.markSaved();
        self.notice = "saved (formatted)";
    }

    // ── Completion ───────────────────────────────────────────────────────

    fn dropCompletions(self: *Pane) void {
        if (self.parsed) |*p| p.deinit(self.allocator);
        self.parsed = null;
        self.items = &.{};
        self.item_views.clearRetainingCapacity();
        self.popup_open = false;
        self.prefix_len = 0;
    }

    /// Recomputes the suggestion list for the word at the caret. Returns whether
    /// the popup should be shown.
    fn refreshCompletions(self: *Pane, force: bool) !void {
        if (!force and self.buffer.byteLen() > completion_parse_budget) {
            self.dropCompletions();
            return;
        }
        const src = self.buffer.textBytes();
        const ctx = editor.complete.contextOf(src, self.cursor.pos);
        if (ctx.prefix.len == 0 and !force) {
            self.dropCompletions();
            return;
        }
        if (!force and ctx.prefix.len < 1) {
            self.dropCompletions();
            return;
        }

        // Both are replaced together: the old parse must go only after the list
        // that borrows from it is gone.
        self.dropCompletions();
        const parsed = editor.parser.parse(self.allocator, src) catch return;
        const items = editor.complete.complete(self.allocator, src, parsed, self.cursor.pos) catch {
            var p = parsed;
            p.deinit(self.allocator);
            return;
        };
        self.parsed = parsed;
        self.items = items;

        const n = @min(ctx.prefix.len, self.prefix_buf.len);
        @memcpy(self.prefix_buf[0..n], ctx.prefix[0..n]);
        self.prefix_len = n;
        self.prefix_start = ctx.start;
        self.prefix_end = ctx.end;
        self.popup_selected = 0;
        self.popup_open = items.len > 0;
        self.syncItemViews();
    }

    /// Maps the editor's `Item`s onto the widget's `Item`s. Labels are BORROWED
    /// straight through — the parse that owns the local names outlives the popup,
    /// so nothing is copied and nothing dangles.
    fn syncItemViews(self: *Pane) void {
        self.item_views.clearRetainingCapacity();
        self.item_views.ensureTotalCapacity(self.allocator, self.items.len) catch return;
        for (self.items) |it| {
            self.item_views.appendAssumeCapacity(.{
                .label = it.label,
                .detail = it.detail,
                .doc = it.doc,
                .kind = switch (it.kind) {
                    .keyword => .keyword,
                    .module => .module,
                    .function => .function_,
                    .local => .variable,
                    .snippet => .keyword,
                },
            });
        }
    }

    /// Replaces the word under the caret with the selected suggestion.
    fn acceptCompletion(self: *Pane) void {
        if (self.items.len == 0) return;
        const idx = @min(self.popup_selected, self.items.len - 1);
        const item = self.items[idx];
        const bytes = item.text();
        const caret_rel: u32 = if (item.insert.len > 0) item.caret else @intCast(bytes.len);
        // Replace the WHOLE identifier, not just the bytes before the caret:
        // accepting "actor" on "ac|to" used to produce "actorto".
        self.buffer.replace(self.prefix_start, @max(self.prefix_end, self.prefix_start), bytes) catch return;
        self.cursor.moveTo(self.prefix_start + caret_rel);
        self.dropCompletions();
    }

    // ── Find / replace ─────────────────────────────────────────────────────

    fn setFindNote(self: *Pane, comptime fmt: []const u8, args: anytype) void {
        const s = std.fmt.bufPrint(&self.find_note, fmt, args) catch return;
        self.find_note_len = s.len;
    }

    fn findOptions(self: *const Pane) editor.find.Options {
        return .{ .case_sensitive = self.find_case, .whole_word = self.find_word };
    }

    /// Runs the parse + diagnostic rules only when the buffer version moved.
    /// The engine already has these rules; the editor was never drawing them.
    fn refreshDiagnostics(self: *Pane) void {
        if (self.diags_version == self.buffer.version) return;
        if (self.diags.len > 0) self.allocator.free(self.diags);
        self.diags = &.{};
        if (self.outline_rows.len > 0) self.allocator.free(self.outline_rows);
        self.outline_rows = &.{};
        if (self.held_parsed) |*p| p.deinit(self.allocator);
        self.held_parsed = null;
        const src = self.buffer.textBytes();
        const parsed = editor.parser.parse(self.allocator, src) catch return;
        self.held_parsed = parsed;
        self.diags = editor.diagnostics.analyze(self.allocator, src, parsed) catch return;
        self.outline_rows = editor.outline.outline(self.allocator, src, parsed, .{}) catch &.{};
        self.diags_version = self.buffer.version;
        if (self.diag_cursor >= self.diags.len) self.diag_cursor = 0;
    }

    fn diagCounts(self: *const Pane) struct { errors: usize, warnings: usize } {
        var e: usize = 0;
        var w: usize = 0;
        for (self.diags) |d| {
            switch (d.severity) {
                .err => e += 1,
                .warn => w += 1,
                .hint => {},
            }
        }
        return .{ .errors = e, .warnings = w };
    }

    /// Moves the caret to a byte offset and centres that line — used by the
    /// outline panel, whose rows are byte ranges from the same parse.
    pub fn jumpTo(self: *Pane, offset: u32) void {
        self.cursor.anchor = @min(offset, self.buffer.byteLen());
        self.cursor.moveTo(offset);
        const line = self.buffer.lineOfOffset(self.cursor.pos);
        // Scroll is in visible rows: a jump to a line inside a folded block
        // lands on the chevron that represents it, not on a blank gap.
        self.scroll = @max(@as(f32, @floatFromInt(self.rowOfSourceLine(line))) - 4.0, 0.0);
    }

    /// Ctrl+Click resolves the name at the CLICKED offset and opens the Help
    /// dock. `hover` allocates nothing, so this is safe from a mouse callback.
    fn isIdentByte(ch: u8) bool {
        return std.ascii.isAlphanumeric(ch) or ch == '_';
    }

    /// F2 seeds the field with the identifier under the caret; the engine's
    /// `rename` then rewrites every reference in scope as ONE undo act.
    fn openRename(self: *Pane) void {
        const src = self.buffer.textBytes();
        var lo = @min(self.cursor.pos, @as(u32, @intCast(src.len)));
        while (lo > 0 and isIdentByte(src[lo - 1])) lo -= 1;
        var hi = lo;
        while (hi < src.len and isIdentByte(src[hi])) hi += 1;
        if (lo == hi) return;
        const n = @min(@as(usize, hi - lo), self.rename_buf.len - 1);
        @memcpy(self.rename_buf[0..n], src[lo .. lo + n]);
        self.rename_buf[n] = 0;
        self.rename_open = true;
    }

    fn doRename(self: *Pane) void {
        const name = std.mem.sliceTo(&self.rename_buf, 0);
        if (name.len == 0) return;
        const n = editor.rename.rename(&self.buffer, self.allocator, self.cursor.pos, name) catch 0;
        self.rename_open = false;
        self.notice = if (n > 0) "renamed" else "no local to rename";
        self.afterEdit();
    }

    fn openHelp(self: *Pane, offset: u32) void {
        const parsed = self.held_parsed orelse return;
        if (editor.help.hover(self.buffer.textBytes(), parsed, offset)) |topic| {
            self.help_topic = topic;
            self.help_open = true;
        }
    }

    fn gotoDefinition(self: *Pane) void {
        const parsed = self.held_parsed orelse return;
        const span = editor.goto.definition(self.buffer.textBytes(), parsed, self.cursor.pos) orelse return;
        self.cursor.anchor = span.start;
        self.cursor.moveTo(span.start + span.len);
        self.scroll = @max(@as(f32, @floatFromInt(self.rowOfSourceLine(self.buffer.lineOfOffset(span.start)))) - 4.0, 0.0);
    }

    fn nextDiagnostic(self: *Pane) void {
        if (self.diags.len == 0) return;
        self.diag_cursor = (self.diag_cursor + 1) % self.diags.len;
        const d = self.diags[self.diag_cursor];
        self.cursor.anchor = d.start;
        self.cursor.moveTo(d.start + d.len);
        self.scroll = @max(@as(f32, @floatFromInt(self.rowOfSourceLine(self.buffer.lineOfOffset(d.start)))) - 4.0, 0.0);
    }

    /// Moves the caret to the next (or previous) match and SELECTS it, so a
    /// plain typing keystroke overwrites the match — the behaviour every editor
    /// has trained people to expect from Find.
    fn doFind(self: *Pane, backwards: bool) void {
        const needle = std.mem.sliceTo(&self.find_needle, 0);
        if (needle.len == 0) return;
        const f = editor.find.Finder{ .needle = needle, .options = self.findOptions() };
        const bytes = self.buffer.textBytes();
        const hit = if (backwards)
            f.findPrev(bytes, self.cursor.pos)
        else
            f.findNext(bytes, @min(self.cursor.pos + 1, @as(u32, @intCast(bytes.len))));
        if (hit) |m| {
            self.cursor.anchor = m.start;
            self.cursor.moveTo(m.end());
            self.setFindNote("match", .{});
        } else {
            self.setFindNote("no matches", .{});
        }
    }

    fn doReplaceOne(self: *Pane) void {
        const needle = std.mem.sliceTo(&self.find_needle, 0);
        if (needle.len == 0) return;
        const sel = self.cursor.selection() orelse {
            self.doFind(false);
            return;
        };
        const selected = self.buffer.textBytes()[sel.from..sel.to];
        if (!std.ascii.eqlIgnoreCase(selected, needle)) {
            self.doFind(false);
            return;
        }
        const rep = std.mem.sliceTo(&self.find_replacement, 0);
        self.buffer.replace(sel.from, sel.to, rep) catch return;
        self.cursor.anchor = null;
        self.cursor.moveTo(sel.from + @as(u32, @intCast(rep.len)));
        self.doFind(false);
    }

    fn doReplaceAll(self: *Pane) void {
        const needle = std.mem.sliceTo(&self.find_needle, 0);
        if (needle.len == 0) return;
        const n = editor.find.replaceAll(
            &self.buffer,
            self.allocator,
            needle,
            std.mem.sliceTo(&self.find_replacement, 0),
            self.findOptions(),
        ) catch return;
        self.cursor.anchor = null;
        self.cursor.moveTo(@min(self.cursor.pos, self.buffer.byteLen()));
        self.setFindNote("{d} replaced", .{n});
    }

    // ── Input ────────────────────────────────────────────────────────────

    /// The window's input, applied to the document. Called once per frame, before
    /// drawing, so the frame draws the state the user just produced.
    pub fn handleInput(self: *Pane, input: *platform.Input) void {
        if (!input.mouse.focused) return;
        const ctrl = input.ctrl();
        const shift = input.shift();

        // ── The popup owns the keyboard while it is open ───────────────────
        if (self.popup_open) {
            if (input.pressed(glfw.KEY_ESCAPE)) {
                self.dropCompletions();
                return;
            }
            if (input.pressed(glfw.KEY_UP)) {
                self.popup_selected = ui.completion.step(self.popup_selected, self.items.len, -1);
                return;
            }
            if (input.pressed(glfw.KEY_DOWN)) {
                self.popup_selected = ui.completion.step(self.popup_selected, self.items.len, 1);
                return;
            }
            if (input.pressed(glfw.KEY_ENTER) or input.pressed(glfw.KEY_TAB)) {
                self.acceptCompletion();
                return;
            }
        }

        // ── Find strip ─────────────────────────────────────────────────────
        if (ctrl and !shift and input.pressed(glfw.KEY_F)) {
            self.find_open = !self.find_open;
            self.dropCompletions();
            return;
        }
        if (self.find_open and input.pressed(glfw.KEY_ESCAPE)) {
            self.find_open = false;
            return;
        }
        // F8 walks the diagnostics the panel underlines; the counts in the
        // footer are useless if there is no way to reach the offending line.
        if (input.pressed(glfw.KEY_F8)) {
            self.nextDiagnostic();
            return;
        }
        // F12 jumps to the declaration of the name under the caret. The engine
        // resolves it from the parse without allocating, so a keystroke cannot
        // fail because memory was tight.
        if (input.pressed(glfw.KEY_F12)) {
            self.gotoDefinition();
            return;
        }
        if (input.pressed(glfw.KEY_F2)) {
            self.openRename();
            return;
        }
        if (self.rename_open and input.pressed(glfw.KEY_ESCAPE)) {
            self.rename_open = false;
            return;
        }

        // ── Commands ───────────────────────────────────────────────────────
        if (ctrl) {
            if (input.pressed(glfw.KEY_S)) {
                self.save(true);
                return;
            }
            if (input.pressed(glfw.KEY_Z)) {
                _ = self.buffer.undo();
                self.afterEdit();
                return;
            }
            if (input.pressed(glfw.KEY_Y)) {
                _ = self.buffer.redo();
                self.afterEdit();
                return;
            }
            if (input.pressed(glfw.KEY_A)) {
                self.cursor.selectAll();
                return;
            }
            if (input.pressed(glfw.KEY_SPACE)) {
                self.refreshCompletions(true) catch {};
                return;
            }
            // Ctrl+[ / Ctrl+] collapse / expand the block around the caret.
            // They live in the command block, before movement, so a bracket
            // press can never also move the caret one character.
            if (input.pressed(glfw.KEY_LEFT_BRACKET)) {
                const start = self.enclosingFoldStart(self.buffer.lineOfOffset(self.cursor.pos));
                if (start) |s| self.setCollapsed(s, true);
                return;
            }
            if (input.pressed(glfw.KEY_RIGHT_BRACKET)) {
                const start = self.enclosingFoldStart(self.buffer.lineOfOffset(self.cursor.pos));
                if (start) |s| self.setCollapsed(s, false);
                return;
            }
            if (shift and input.pressed(glfw.KEY_F)) {
                self.request_format = true;
                return;
            }
        }

        // ── Movement ───────────────────────────────────────────────────────
        const page = self.pageLines();
        if (input.pressed(glfw.KEY_LEFT)) {
            self.buffer.breakRun();
            if (ctrl) self.cursor.moveWordLeft(shift) else self.cursor.moveLeft(shift);
        } else if (input.pressed(glfw.KEY_RIGHT)) {
            self.buffer.breakRun();
            if (ctrl) self.cursor.moveWordRight(shift) else self.cursor.moveRight(shift);
        } else if (input.pressed(glfw.KEY_UP)) {
            self.buffer.breakRun();
            self.cursor.moveUp(shift);
        } else if (input.pressed(glfw.KEY_DOWN)) {
            self.buffer.breakRun();
            self.cursor.moveDown(shift);
        } else if (input.pressed(glfw.KEY_PAGE_UP)) {
            self.buffer.breakRun();
            self.cursor.page_lines = page;
            self.cursor.movePageUp(shift);
        } else if (input.pressed(glfw.KEY_PAGE_DOWN)) {
            self.buffer.breakRun();
            self.cursor.page_lines = page;
            self.cursor.movePageDown(shift);
        } else if (input.pressed(glfw.KEY_HOME)) {
            self.buffer.breakRun();
            if (ctrl) {
                // Document start, not the first non-blank of the current line.
                self.cursor.anchor = if (shift) self.cursor.pos else null;
                self.cursor.moveTo(0);
            } else {
                self.cursor.moveLineStart(shift);
            }
        } else if (input.pressed(glfw.KEY_END)) {
            self.buffer.breakRun();
            if (ctrl) {
                self.cursor.anchor = if (shift) self.cursor.pos else null;
                self.cursor.moveTo(@intCast(self.buffer.byteLen()));
            } else {
                self.cursor.moveLineEnd(shift);
            }
        } else if (input.pressed(glfw.KEY_BACKSPACE)) {
            self.cursor.backspace() catch return;
            self.afterEdit();
        } else if (input.pressed(glfw.KEY_DELETE)) {
            self.cursor.delete() catch return;
            self.afterEdit();
        } else if (input.pressed(glfw.KEY_ENTER)) {
            self.cursor.insertNewline() catch return;
            self.afterEdit();
        } else if (input.pressed(glfw.KEY_TAB)) {
            self.cursor.indent(shift) catch return;
            self.afterEdit();
        } else if (input.pressed(glfw.KEY_V) and ctrl) {
            // handled in the ctrl block above; kept here so the ordering is
            // obvious to a reader of this switch.
        }
    }

    /// Typed characters. Separate from `handleInput` because the window reports
    /// text as its own stream, and because a typed character is the only thing
    /// that *should* refresh the completion list as it goes.
    pub fn handleText(self: *Pane, input: *platform.Input) void {
        if (!input.mouse.focused) return;
        if (input.ctrl() or input.alt()) return; // a shortcut, not a character
        const typed = input.text.slice();
        if (typed.len == 0) return;
        // Control bytes are not text: Enter, Tab and Backspace are keys, and
        // letting their raw byte through would insert a literal `\n` twice.
        var printable: [64]u8 = undefined;
        var n: usize = 0;
        for (typed) |b| {
            if (b < 0x20 or b == 0x7F) continue;
            if (n == printable.len) break;
            printable[n] = b;
            n += 1;
        }
        if (n == 0) return;
        self.cursor.typeChar(printable[0..n]) catch return;
        self.afterEdit();

        // The list follows the word being typed. Recomputing here (rather than
        // per frame) is what keeps an idle frame free of parser work.
        const src = self.buffer.textBytes();
        const ctx = editor.complete.contextOf(src, self.cursor.pos);
        const same_word = self.popup_open and ctx.start == self.prefix_start;
        if (ctx.prefix.len == 0) {
            self.dropCompletions();
        } else if (!same_word or ctx.prefix.len != self.prefix_len) {
            self.refreshCompletions(false) catch {};
        }
    }

    fn afterEdit(self: *Pane) void {
        // Any edit invalidates the borrowed completion labels, because local
        // labels point into the buffer that just moved.
        self.dropCompletions();
    }

    fn pageLines(self: *const Pane) u32 {
        _ = self;
        return 30;
    }

    // ── Drawing ──────────────────────────────────────────────────────────

    /// Draws the pane as a full-window editor. Kept for a standalone run (and
    /// for the `--frames` smoke test); the editor shell calls `drawContents`
    /// inside its centre panel so the pane shares the dock with the viewport.
    pub fn draw(self: *Pane, ctx: *ui.Context, dt: f32) void {
        const flags: u32 = cimgui.WindowFlags.NoTitleBar |
            cimgui.WindowFlags.NoResize |
            cimgui.WindowFlags.NoCollapse |
            cimgui.WindowFlags.NoMove |
            cimgui.WindowFlags.NoSavedSettings |
            cimgui.WindowFlags.NoBringToFrontOnFocus;
        cimgui.ember_ui_set_next_window_pos(0, 0, @intFromEnum(cimgui.Cond.Always));
        cimgui.ember_ui_set_next_window_size(
            @floatFromInt(ctx.window.fb_width),
            @floatFromInt(ctx.window.fb_height),
            @intFromEnum(cimgui.Cond.Always),
        );
        if (cimgui.ember_ui_begin(cimgui.text("##editor_code"), @bitCast(flags)) == 0) {
            cimgui.ember_ui_end();
            return;
        }
        defer cimgui.ember_ui_end();
        self.drawContents(ctx, dt);
    }

    /// The pane's body, drawn into the CURRENT window at the current cursor.
    ///
    /// Everything below measures from the cursor and the remaining content
    /// area, so the same code fills a full screen and a 900×600 dock panel. The
    /// caller owns the window (and its begin/end pair); this owns the chrome
    /// and the document.
    ///
    /// `dt` is unused today and taken anyway, so adding an animation later does
    /// not change every call site.
    pub fn drawContents(self: *Pane, ctx: *ui.Context, dt: f32) void {
        _ = dt;
        const t = &ctx.theme;
        const m = t.metrics;

        const list = ui.draw.List.window();
        // Draw-lists take SCREEN coordinates; `SetCursorPos` takes WINDOW-local
        // ones. The pane used to feed the same screen-space `origin` to both,
        // so when the dock was not at x=0 the text started hundreds of pixels
        // to the right of its own header. Keep both origins, use each for what
        // it is for.
        const origin = ui.draw.cursorScreenPos();
        const local = ui.draw.cursorPos();
        const avail = ui.draw.contentAvail();

        // ── Header ─────────────────────────────────────────────────────────
        const header_h: f32 = 28.0;
        const bar = ui.draw.rect(origin.x, origin.y, origin.x + avail.x, origin.y + header_h);
        list.rect(bar, t.colors.bg, 0);
        list.separator(ui.draw.rect(bar.min.x, bar.max.y - 1, bar.max.x, bar.max.y), t.colors.border);

        // The document name is already ON THE TAB above this pane. Repeating
        // it here with a second dirty asterisk ("(unsaved) *") was duplicate
        // chrome; what is left is a breadcrumb, like VSCode's.
        const act_w = m.icon_btn();
        const act_gap: f32 = 2.0;
        const actions_total = act_w * 4 + act_gap * 3;
        const show_actions = avail.x > actions_total + 120;
        const text_right = @max(
            if (show_actions) origin.x + avail.x - actions_total - m.panel_pad() * 2 else origin.x + avail.x - m.panel_pad(),
            origin.x + m.panel_pad() + 24,
        );

        list.pushClip(ui.draw.rect(bar.min.x, bar.min.y, text_right, bar.max.y), true);
        if (self.path.len > 0) {
            const base = std.fs.path.basename(self.path);
            const dir = std.fs.path.dirname(self.path) orelse "";
            var tx = origin.x + m.panel_pad();
            if (dir.len > 0) {
                list.text(.{ .x = tx, .y = origin.y + 6 }, t.colors.text_faint, dir);
                tx += ui.draw.textSize(dir).x + 4;
                list.text(.{ .x = tx, .y = origin.y + 6 }, t.colors.text_faint, "›");
                tx += ui.draw.textSize("›").x + 4;
            }
            list.text(.{ .x = tx, .y = origin.y + 6 }, if (self.buffer.isDirty()) t.colors.accent_text else t.colors.text, base);
        } else {
            list.text(.{ .x = origin.x + m.panel_pad(), .y = origin.y + 6 }, t.colors.text_faint, "Unsaved document");
        }
        list.popClip();

        if (show_actions) {
            var bx = local.x + avail.x - m.panel_pad() - actions_total;
            const btn_y = local.y + (header_h - act_w) * 0.5;
            const actions = [_]struct { id: []const u8, icon: ui.Icon, tip: []const u8, cb: *const fn (?*anyopaque) void }{
                .{ .id = "save", .icon = .save, .tip = "Save (Ctrl+S)", .cb = clickSave },
                .{ .id = "format", .icon = .gear, .tip = "Format document", .cb = clickFormat },
                .{ .id = "undo", .icon = .undo, .tip = "Undo (Ctrl+Z)", .cb = clickUndo },
                .{ .id = "redo", .icon = .redo, .tip = "Redo (Ctrl+Y)", .cb = clickRedo },
            };
            for (actions) |a| {
                ui.draw.setCursorPos(.{ .x = bx, .y = btn_y });
                _ = ui.button.icon(.{
                    .ctx = ctx,
                    .id = a.id,
                    .icon = a.icon,
                    .tooltip = a.tip,
                    .on_click = a.cb,
                    .ctx_arg = self,
                });
                bx += act_w + act_gap;
            }
        }

        // ── Find / replace strip ───────────────────────────────────────────
        // Ctrl+F toggles it. Draw-lists use the screen origin; the widgets
        // listen to window-local coordinates, like every other control here.
        const strip_h: f32 = if (self.find_open or self.rename_open) m.row_h() + m.gap() else 0;
        if (self.find_open) {
            ui.draw.setCursorPos(.{ .x = local.x + m.panel_pad(), .y = local.y + header_h });
            _ = ui.input.textField(.{
                .ctx = ctx,
                .id = "find.needle",
                .buf = &self.find_needle,
                .capacity = @intCast(self.find_needle.len - 1),
                .placeholder = "Find…",
                .width = @min(240.0, @max(avail.x * 0.4, 120.0)),
                .on_enter = clickFindNext,
                .ctx_arg = self,
            });
            cimgui.ember_ui_same_line(0, m.gap());
            if (ui.button.icon(.{ .ctx = ctx, .id = "find.prev", .icon = .chevron_up, .variant = .icon, .tooltip = "Previous match (Shift+Enter)", .on_click = clickFindPrev, .ctx_arg = self })) {}
            cimgui.ember_ui_same_line(0, 2);
            if (ui.button.icon(.{ .ctx = ctx, .id = "find.next", .icon = .chevron_down, .variant = .icon, .tooltip = "Next match (Enter)", .on_click = clickFindNext, .ctx_arg = self })) {}
            cimgui.ember_ui_same_line(0, m.gap());
            if (ui.toggle.checkbox(.{ .ctx = ctx, .id = "find.case", .label = "Aa", .value = &self.find_case })) self.doFind(false);
            cimgui.ember_ui_same_line(0, m.gap());
            if (ui.toggle.checkbox(.{ .ctx = ctx, .id = "find.word", .label = "word", .value = &self.find_word })) self.doFind(false);
            cimgui.ember_ui_same_line(0, m.gap());
            if (ui.button.icon(.{
                .ctx = ctx,
                .id = "find.mode",
                .icon = .copy,
                .variant = if (self.find_replace_mode) .primary else .icon,
                .tooltip = "Show replace field",
            })) self.find_replace_mode = !self.find_replace_mode;
            if (self.find_replace_mode) {
                cimgui.ember_ui_same_line(0, m.gap());
                _ = ui.input.textField(.{
                    .ctx = ctx,
                    .id = "find.replacement",
                    .buf = &self.find_replacement,
                    .capacity = @intCast(self.find_replacement.len - 1),
                    .placeholder = "Replace…",
                    .width = @min(200.0, @max(avail.x * 0.3, 100.0)),
                    .on_enter = clickReplaceOne,
                    .ctx_arg = self,
                });
                cimgui.ember_ui_same_line(0, m.gap());
                if (ui.button.icon(.{ .ctx = ctx, .id = "find.replace", .icon = .check, .variant = .ghost, .tooltip = "Replace this match", .on_click = clickReplaceOne, .ctx_arg = self })) {}
                cimgui.ember_ui_same_line(0, 2);
                if (ui.button.icon(.{ .ctx = ctx, .id = "find.replace_all", .icon = .refresh, .variant = .ghost, .tooltip = "Replace all matches", .on_click = clickReplaceAll, .ctx_arg = self })) {}
            }
            cimgui.ember_ui_same_line(0, m.gap());
            if (ui.button.icon(.{ .ctx = ctx, .id = "find.close", .icon = .close, .variant = .icon, .tooltip = "Close find (Esc)", .on_click = clickFindClose, .ctx_arg = self })) {}
            if (self.find_note_len > 0) {
                const note_w = ui.draw.textSize(self.find_note[0..self.find_note_len]).x;
                const nx = origin.x + avail.x - note_w - m.icon_btn() - m.pad_x() * 2;
                list.text(.{ .x = nx, .y = origin.y + header_h + 2 }, t.colors.text_dim, self.find_note[0..self.find_note_len]);
            }
        }

        // ── Rename strip ───────────────────────────────────────────────────
        if (self.rename_open) {
            ui.draw.setCursorPos(.{ .x = local.x + m.panel_pad(), .y = local.y + header_h });
            _ = ui.input.textField(.{
                .ctx = ctx,
                .id = "rename.new",
                .buf = &self.rename_buf,
                .capacity = @intCast(self.rename_buf.len - 1),
                .placeholder = "Rename to…",
                .width = @min(240.0, @max(avail.x * 0.4, 120.0)),
                .on_enter = clickRename,
                .ctx_arg = self,
            });
            cimgui.ember_ui_same_line(0, m.gap());
            if (ui.button.icon(.{ .ctx = ctx, .id = "rename.ok", .icon = .check, .tooltip = "Rename (Enter)", .on_click = clickRename, .ctx_arg = self })) {}
            cimgui.ember_ui_same_line(0, m.gap());
            if (ui.button.icon(.{ .ctx = ctx, .id = "rename.no", .icon = .close, .tooltip = "Cancel (Esc)", .on_click = clickRenameCancel, .ctx_arg = self })) {}
        }

        // ── The code view ──────────────────────────────────────────────────
        const footer_h: f32 = 26.0;
        const code_y = local.y + header_h + strip_h; // window-local, for SetCursorPos
        const code_screen_y = origin.y + header_h + strip_h; // screen, for draw-lists
        const code_h = @max(avail.y - header_h - strip_h - footer_h, 40.0);
        // The minimap is drawn by THIS pane (it needs token colours and the
        // buffer), so the widget is narrowed by its width. Without that, the
        // code view's own scrollbar would sit underneath the strip.
        const map_w: f32 = if (avail.x > 360.0) 14.0 else 0.0;
        const code_w = avail.x - map_w;
        // `CodeView` asks the CURRENT layout cursor for its rect, so the cursor
        // has to be parked at the panel's top-left before the call.
        ui.draw.setCursorPos(.{ .x = local.x, .y = code_y });

        // The caret's screen position is computed from the SAME numbers the
        // widget uses (`gutter + 8`, the mono line height, the advance of "0"),
        // because it is the popup's anchor. Measuring them here, before the call,
        // is the only way to have them in scope for the popup afterwards.
        const geom = self.measure(ctx);

        var sel: ?ui.code_view.Selection = null;
        if (self.cursor.selection()) |s| sel = .{ .from = s.from, .to = s.to };

        // The main loop warms `tokens()` BEFORE tracker.beginFrame(). Reading
        // the last warmed list here keeps highlighting one frame behind an
        // edit at worst, instead of allocating inside the guard.
        const toks: []const ui.CodeToken = self.cachedTokens();
        self.last_tokens = toks.len;

        // Map the engine's diagnostics onto the UI's marker shape. This is the
        // same module boundary the syntax tokens already cross.
        var markers: [128]ui.code_view.Marker = undefined;
        var marker_count: usize = 0;
        for (self.diags) |d| {
            if (marker_count >= markers.len) break;
            markers[marker_count] = .{
                .start = d.start,
                .len = d.len,
                .severity = switch (d.severity) {
                    .err => .err,
                    .warn => .warn,
                    .hint => .hint,
                },
            };
            marker_count += 1;
        }

        ui.CodeView(.{
            .ctx = ctx,
            .id = "code",
            .text = self.buffer.textBytes(),
            .line_starts = self.buffer.line_starts.items,
            .tokens = toks,
            .scroll = &self.scroll,
            .caret = self.cursor.pos,
            .selection = sel,
            .markers = markers[0..marker_count],
            .row_lines = if (self.row_lines.items.len > 0) self.row_lines.items else null,
            .width = code_w,
            .height = code_h,
        });

        const panel = ui.draw.rect(origin.x, code_screen_y, origin.x + code_w, code_screen_y + code_h);
        const map: ?cimgui.Rect = if (map_w > 0) ui.code_view.minimapRect(
            ui.draw.rect(origin.x, code_screen_y, origin.x + avail.x, code_screen_y + code_h),
            map_w,
            2.0,
        ) else null;

        // Fold chevrons belong to the gutter, not to the code view: the widget
        // never learns what a fold is. A chevron is only drawn on a line that
        // actually starts a fold, and its shape comes from asking whether the
        // NEXT line is hidden — the same predicate the row map used.
        if (self.fold_ranges.len > 0) {
            const visible_f: f32 = @max(@floor(@max(code_h / geom.line_h, 1.0)), 1.0);
            const visible_rows: u32 = @as(u32, @intFromFloat(visible_f)) + 2;
            var row: u32 = @intFromFloat(@max(@floor(self.scroll), 0.0));
            const row_end = @min(row + visible_rows, @as(u32, @intCast(self.row_lines.items.len)));
            while (row < row_end) : (row += 1) {
                const line = self.row_lines.items[row];
                if (self.foldRangeAt(line) == null) continue;
                const fy = panel.min.y + (@as(f32, @floatFromInt(row)) - self.scroll) * geom.line_h + geom.line_h * 0.5;
                const fx = panel.min.x + 8.0;
                const fc = if (self.isLineHidden(line + 1)) t.colors.accent else t.colors.text_faint;
                if (self.isLineHidden(line + 1)) {
                    // A right-pointing wedge: the body is tucked away.
                    list.line(.{ .x = fx, .y = fy - 3 }, .{ .x = fx + 3, .y = fy }, fc, 1.5);
                    list.line(.{ .x = fx + 3, .y = fy }, .{ .x = fx, .y = fy + 3 }, fc, 1.5);
                } else {
                    // A down-pointing wedge: click it to collapse.
                    list.line(.{ .x = fx - 2, .y = fy - 1 }, .{ .x = fx, .y = fy + 2 }, fc, 1.5);
                    list.line(.{ .x = fx, .y = fy + 2 }, .{ .x = fx + 2, .y = fy - 1 }, fc, 1.5);
                }
            }
        }

        // The minimap paints one pixel-row per two source lines. It reads the
        // warmed token list, never `tokens()`, so no lexing happens here.
        if (map) |mr| {
            list.rect(mr, t.colors.surface_hi.withAlpha(0.7), 2);
            const map_h = mr.max.y - mr.min.y;
            const rows: u32 = @intFromFloat(@max(@floor(map_h / 2.0), 1.0));
            const line_count = self.buffer.lineCount();
            const pal = ui.code_view.palette(t);
            var r: u32 = 0;
            while (r < rows) : (r += 1) {
                const line = ui.code_view.minimapLine(r, line_count, rows);
                const ls = self.buffer.lineStart(line);
                const le = @min(self.buffer.lineEnd(line), @as(u32, @intCast(self.buffer.byteLen())));
                const bar_w = @min(mr.max.x - mr.min.x - 4.0, 2.0 + @as(f32, @floatFromInt(le - ls)) * 0.12);
                const y0 = mr.min.y + @as(f32, @floatFromInt(r)) * map_h / @as(f32, @floatFromInt(rows));
                list.rect(
                    ui.draw.rect(mr.min.x + 2.0, y0, mr.min.x + 2.0 + bar_w, y0 + 1.5),
                    pal.of(minimapKind(toks, ls)),
                    0,
                );
            }
            // The viewport rectangle is the only thing on the map that moves
            // with scrolling: it answers "where am I" without reading a number.
            const visible = @max(code_h / geom.line_h, 1.0);
            // The map shows SOURCE lines, so the viewport has to be placed by
            // the source line at the top row — not by the row number itself,
            // which diverges as soon as a block is folded away.
            const top_row: u32 = @intFromFloat(@max(@floor(self.scroll), 0.0));
            const top_line: f32 = if (self.row_lines.items.len > 0)
                @floatFromInt(self.row_lines.items[@min(top_row, self.row_lines.items.len - 1)])
            else
                self.scroll;
            const vp = ui.code_view.minimapViewport(mr, top_line, visible, line_count);
            list.rectOutline(vp, t.colors.accent.withAlpha(0.9), 2.0, 1.0);
        }

        self.handleMouse(ctx, panel, geom, map);
        self.drawHoverTooltip(ctx, panel, geom);
        self.followCaret(geom.line_h, code_h);

        // ── Completion popup ───────────────────────────────────────────────
        if (self.popup_open and self.items.len > 0) {
            const at = self.caretScreenPos(panel, geom);
            var header_buf: [48]u8 = undefined;
            const header = std.fmt.bufPrint(&header_buf, "{d} matches", .{self.items.len}) catch "";
            if (ui.Completion(.{
                .ctx = ctx,
                .id = "##completion",
                .items = self.item_views.items,
                .selected = &self.popup_selected,
                .anchor = at,
                .header = header,
                .bounds = panel,
            })) |picked| {
                self.popup_selected = picked;
                self.request_accept = true;
            }
        }

        // ── Footer ─────────────────────────────────────────────────────────
        const fy = code_screen_y + code_h;
        const foot = ui.draw.rect(origin.x, fy, origin.x + avail.x, fy + footer_h);
        list.rect(foot, t.colors.surface_hi, 0);
        list.separator(ui.draw.rect(foot.min.x, foot.min.y, foot.max.x, foot.min.y + 1), t.colors.border);

        const lc = self.buffer.lineColOfOffset(self.cursor.pos);
        const counts = self.diagCounts();
        var pos_buf: [96]u8 = undefined;
        const pos = std.fmt.bufPrint(&pos_buf, "Ln {d}, Col {d}    Spaces: 4    UTF-8", .{
            lc.line + 1, lc.col + 1,
        }) catch "";
        const pos_w = ui.draw.textSize(pos).x;
        list.text(.{ .x = foot.max.x - pos_w - m.panel_pad(), .y = foot.min.y + 5 }, t.colors.text_faint, pos);

        // Problems answer "is this file healthy" before the cursor position
        // does, so they own the left edge. The old single grey line buried
        // them between the notice and the line count.
        var problems_buf: [64]u8 = undefined;
        const problems = std.fmt.bufPrint(&problems_buf, "{d} errors   {d} warnings", .{
            counts.errors, counts.warnings,
        }) catch "";
        const problems_col = if (counts.errors > 0) t.colors.danger else if (counts.warnings > 0) t.colors.warning else t.colors.text_faint;
        const left_limit = @max(foot.max.x - pos_w - m.panel_pad() * 2 - 12, foot.min.x + 40);
        list.pushClip(ui.draw.rect(foot.min.x, foot.min.y, left_limit, foot.max.y), true);
        var lx = foot.min.x + m.panel_pad();
        list.text(.{ .x = lx, .y = foot.min.y + 5 }, problems_col, problems);
        lx += ui.draw.textSize(problems).x + m.gap() * 2;
        if (self.notice.len > 0) {
            list.text(.{ .x = lx, .y = foot.min.y + 5 }, t.colors.text_dim, self.notice);
            lx += ui.draw.textSize(self.notice).x + m.gap() * 2;
        }
        var meta_buf: [64]u8 = undefined;
        const meta = std.fmt.bufPrint(&meta_buf, "{d} lines   {d} tokens", .{ self.buffer.lineCount(), self.last_tokens }) catch "";
        list.text(.{ .x = lx, .y = foot.min.y + 5 }, t.colors.text_faint, meta);
        list.popClip();

        // Still inside the window: see the note on `last_draw_cmds`.
        self.last_draw_cmds = ctx.drawCommands();
    }

    const Geom = struct {
        line_h: f32,
        advance: f32,
        gutter: f32,
    };

    /// The mono metrics the widget will use. Measured with the mono face pushed,
    /// exactly as `CodeView` measures them.
    fn measure(self: *Pane, ctx: *ui.Context) Geom {
        _ = self;
        var pushed = false;
        if (ctx.font_mono >= 0) {
            _ = cimgui.ember_ui_push_font(ctx.font_mono);
            pushed = true;
        }
        defer if (pushed) cimgui.ember_ui_pop_font();
        const lh = cimgui.ember_ui_text_line_height();
        const adv = ui.draw.textSize("0").x;
        return .{
            .line_h = if (lh > 1.0) lh else 14.0,
            .advance = @max(adv, 1.0),
            .gutter = 52.0,
        };
    }

    /// Places the caret and drags a selection. Uses the panel rect plus the same
    /// geometry the widget drew with, so a click lands where the user aimed.
    /// The minimap and the fold gutter claim their own pixels before the code
    /// hit test runs, so neither gesture moves the caret by accident.
    fn handleMouse(self: *Pane, ctx: *ui.Context, panel: cimgui.Rect, geom: Geom, map: ?cimgui.Rect) void {
        const mouse = &ctx.window.input.mouse;
        const inside = mouse.x >= panel.min.x and mouse.x <= panel.max.x and
            mouse.y >= panel.min.y and mouse.y <= panel.max.y;
        if (!inside) {
            if (map) |mr| {
                if (mouse.x >= mr.min.x and mouse.x <= mr.max.x and
                    mouse.y >= mr.min.y and mouse.y <= mr.max.y)
                {
                    self.handleMinimapClick(mouse, mouse.x, mouse.y, mr, geom, panel);
                }
            }
            return;
        }
        if (map) |mr| {
            if (mouse.x >= mr.min.x and mouse.x <= mr.max.x and
                mouse.y >= mr.min.y and mouse.y <= mr.max.y)
            {
                self.handleMinimapClick(mouse, mouse.x, mouse.y, mr, geom, panel);
                return;
            }
        }
        // The chevron column is only ~16px wide. A click there toggles a fold
        // instead of putting the caret at column 0 on that line.
        if (mouse.justPressed(0) and mouse.x >= panel.min.x + 4 and mouse.x <= panel.min.x + 14) {
            const visible_f: f32 = @max(@floor(@max((panel.max.y - panel.min.y) / geom.line_h, 1.0)), 1.0);
            const visible_rows: u32 = @as(u32, @intFromFloat(visible_f)) + 2;
            const first_row: u32 = @intFromFloat(@max(@floor(self.scroll), 0.0));
            const row: u32 = @intFromFloat(@max(@floor((mouse.y - panel.min.y) / geom.line_h + self.scroll), 0.0));
            if (row >= first_row and row < first_row + visible_rows and row < self.row_lines.items.len) {
                const line = self.row_lines.items[row];
                if (self.foldRangeAt(line) != null) {
                    self.request_fold_line = line;
                    return;
                }
            }
        }
        const at = offsetAtPoint(
            self.buffer.textBytes(),
            self.buffer.line_starts.items,
            .{ .x = mouse.x, .y = mouse.y },
            panel.min,
            self.scroll,
            geom.line_h,
            geom.advance,
            geom.gutter,
            4,
            if (self.row_lines.items.len > 0) self.row_lines.items else null,
        );
        if (mouse.justPressed(0)) {
            self.buffer.breakRun();
            self.cursor.moveTo(at);
            self.cursor.anchor = at;
            // Ctrl+Click is the Godot-style "go to definition" gesture. The
            // name is resolved from the parse at the CLICKED offset, not from
            // wherever the caret happened to be before.
            if (ctx.window.input.ctrl()) self.openHelp(at);
        } else if (mouse.down(0)) {
            self.buffer.breakRun();
            self.cursor.moveTo(at);
            // A drag WITHOUT a shift claims the selection; a click that never
            // moves leaves an empty one, which `selection()` reports as null.
        } else if (mouse.justPressed(2)) {
            self.buffer.breakRun();
            self.cursor.moveTo(at);
        }
    }

    /// A click (or a drag) on the minimap centres that source line. The caret
    /// follows so `followCaret` cannot immediately undo the scroll, and the
    /// mapping is the widget's own inverse — no duplicate ratio in this file.
    fn handleMinimapClick(self: *Pane, mouse: *const platform.Mouse, x: f32, y: f32, mr: cimgui.Rect, geom: Geom, panel: cimgui.Rect) void {
        _ = x;
        if (!mouse.justPressed(0) and !mouse.down(0)) return;
        const map_h = mr.max.y - mr.min.y;
        const rows: u32 = @intFromFloat(@max(@floor(map_h / 2.0), 1.0));
        const row: u32 = @intFromFloat(std.math.clamp(
            @floor((y - mr.min.y) / map_h * @as(f32, @floatFromInt(rows))),
            0.0,
            @as(f32, @floatFromInt(rows - 1)),
        ));
        const line_count = self.buffer.lineCount();
        const line = ui.code_view.minimapLine(row, line_count, rows);
        const visible = @max((panel.max.y - panel.min.y) / geom.line_h, 1.0);
        self.buffer.breakRun();
        self.cursor.anchor = null;
        self.cursor.moveTo(self.buffer.lineStart(line));
        self.scroll = ui.code_view.clampScroll(@as(f32, @floatFromInt(line)) - visible * 0.5, line_count, visible);
    }

    /// Keeps the caret on screen. Whole rows, because a half-scrolled editor is
    /// a screenshot nobody can read. A caret inside a collapsed fold follows
    /// the chevron row rather than its hidden source line.
    fn followCaret(self: *Pane, line_h: f32, height: f32) void {
        const visible = @max(height / line_h, 1.0);
        const row_count: u32 = if (self.row_lines.items.len > 0) @intCast(self.row_lines.items.len) else self.buffer.lineCount();
        const caret_f: f32 = @floatFromInt(self.caretRow());
        if (caret_f < self.scroll) self.scroll = caret_f;
        if (caret_f >= self.scroll + visible) self.scroll = caret_f - visible + 1.0;
        self.scroll = ui.code_view.clampScroll(self.scroll, row_count, visible);
    }

    /// Visual row of a source line. Binary search over the row map: the last
    /// row whose source line is at or before `line` is exactly the fold start
    /// when the line itself is hidden.
    fn rowOfSourceLine(self: *const Pane, line: u32) u32 {
        const m = self.row_lines.items;
        if (m.len == 0) return line;
        var lo: usize = 0;
        var hi: usize = m.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (m[mid] <= line) lo = mid + 1 else hi = mid;
        }
        return if (lo == 0) 0 else @intCast(lo - 1);
    }

    fn caretRow(self: *const Pane) u32 {
        return self.rowOfSourceLine(self.buffer.lineOfOffset(self.cursor.pos));
    }

    fn caretScreenPos(self: *Pane, panel: cimgui.Rect, geom: Geom) Vec2 {
        const line = self.buffer.lineOfOffset(self.cursor.pos);
        const ls = self.buffer.lineStart(line);
        const col = ui.code_view.columnAt(self.buffer.textBytes(), ls, self.cursor.pos, 4);
        return .{
            .x = panel.min.x + geom.gutter + 8.0 + @as(f32, @floatFromInt(col)) * geom.advance,
            .y = panel.min.y + (@as(f32, @floatFromInt(self.caretRow())) - self.scroll + 1.0) * geom.line_h,
        };
    }

    /// Hover over a name resolves it through `editor.help` and shows the
    /// registry summary — the Godot-style documentation hook from M5.5, minus
    /// the Ctrl+Click panel (which opens the same topic on demand).
    fn drawHoverTooltip(self: *Pane, ctx: *ui.Context, panel: cimgui.Rect, geom: Geom) void {
        if (self.popup_open) return;
        const mouse = &ctx.window.input.mouse;
        const inside = mouse.x >= panel.min.x and mouse.x <= panel.max.x and
            mouse.y >= panel.min.y and mouse.y <= panel.max.y;
        if (!inside) return;
        const parsed = self.held_parsed orelse return;
        const at = offsetAtPoint(
            self.buffer.textBytes(),
            self.buffer.line_starts.items,
            .{ .x = mouse.x, .y = mouse.y },
            panel.min,
            self.scroll,
            geom.line_h,
            geom.advance,
            geom.gutter,
            4,
            if (self.row_lines.items.len > 0) self.row_lines.items else null,
        );
        const topic = editor.help.hover(self.buffer.textBytes(), parsed, at) orelse return;
        const tip = if (topic.summary.len > 0) topic.summary else if (topic.signature.len > 0) topic.signature else topic.name;
        if (tip.len == 0) return;
        cimgui.ember_ui_set_tooltip(cimgui.text(tip));
    }

    // ── Click handlers (ImGui calls these from inside the draw) ──────────

    fn clickSave(arg: ?*anyopaque) void {
        const self: *Pane = @ptrCast(@alignCast(arg.?));
        self.request_save = true;
    }
    fn clickFormat(arg: ?*anyopaque) void {
        const self: *Pane = @ptrCast(@alignCast(arg.?));
        self.request_format = true;
    }
    fn clickUndo(arg: ?*anyopaque) void {
        const self: *Pane = @ptrCast(@alignCast(arg.?));
        self.request_undo = true;
    }
    fn clickRedo(arg: ?*anyopaque) void {
        const self: *Pane = @ptrCast(@alignCast(arg.?));
        self.request_redo = true;
    }
    fn clickFindNext(arg: ?*anyopaque) void {
        const self: *Pane = @ptrCast(@alignCast(arg.?));
        self.request_find_next = true;
    }
    fn clickFindPrev(arg: ?*anyopaque) void {
        const self: *Pane = @ptrCast(@alignCast(arg.?));
        self.request_find_prev = true;
    }
    fn clickReplaceOne(arg: ?*anyopaque) void {
        const self: *Pane = @ptrCast(@alignCast(arg.?));
        self.request_replace_one = true;
    }
    fn clickReplaceAll(arg: ?*anyopaque) void {
        const self: *Pane = @ptrCast(@alignCast(arg.?));
        self.request_replace_all = true;
    }
    fn clickFindClose(arg: ?*anyopaque) void {
        const self: *Pane = @ptrCast(@alignCast(arg.?));
        self.request_find_close = true;
    }
    fn clickRename(arg: ?*anyopaque) void {
        const self: *Pane = @ptrCast(@alignCast(arg.?));
        self.request_rename = true;
    }
    fn clickRenameCancel(arg: ?*anyopaque) void {
        const self: *Pane = @ptrCast(@alignCast(arg.?));
        self.rename_open = false;
    }

    /// Runs the actions a click asked for. Called OUTSIDE the draw, next frame,
    /// so no buffer mutation happens while ImGui is walking its window stack.
    pub fn applyRequests(self: *Pane) void {
        // The parse + diagnostic rules allocate, so they run HERE — ahead of
        // the frame's no-allocation guard — and the draw only reads the cache.
        self.refreshDiagnostics();
        if (self.request_fold_line) |line| {
            self.request_fold_line = null;
            self.toggleFoldAtLine(line);
        }
        if (self.request_save) {
            self.request_save = false;
            self.save(true);
        }
        if (self.request_format) {
            self.request_format = false;
            const changed = self.formatDocument() catch false;
            self.notice = if (changed) "formatted" else "already formatted";
        }
        if (self.request_undo) {
            self.request_undo = false;
            _ = self.buffer.undo();
            self.afterEdit();
        }
        if (self.request_redo) {
            self.request_redo = false;
            _ = self.buffer.redo();
            self.afterEdit();
        }
        if (self.request_accept) {
            self.request_accept = false;
            self.acceptCompletion();
        }
        if (self.request_find_next) {
            self.request_find_next = false;
            self.doFind(false);
        }
        if (self.request_find_prev) {
            self.request_find_prev = false;
            self.doFind(true);
        }
        if (self.request_replace_one) {
            self.request_replace_one = false;
            self.doReplaceOne();
        }
        if (self.request_replace_all) {
            self.request_replace_all = false;
            self.doReplaceAll();
        }
        if (self.request_find_close) {
            self.request_find_close = false;
            self.find_open = false;
            self.find_note_len = 0;
        }
        if (self.request_rename) {
            self.request_rename = false;
            self.doRename();
        }
    }
};

// ── Tests ────────────────────────────────────────────────────────────────

const testing = std.testing;

/// A pane with a real buffer/cursor but no window. Folds are pure document
/// state, so their tests do not need ImGui, a font or a frame at all.
fn testPane(allocator: std.mem.Allocator, src: []const u8) !Pane {
    var p = Pane{
        .allocator = allocator,
        .buffer = Buffer.init(allocator),
        .cursor = undefined,
        .cache = editor.highlight_cache.Cache.init(allocator),
    };
    p.cursor = Cursor.init(&p.buffer);
    errdefer p.deinit();
    try p.buffer.load(src);
    const spans = try p.cache.spans(p.buffer.textBytes(), p.buffer.version);
    // Reuse the warmed spans: a fold test must prove the cache path, not run
    // the lexer a second time behind the module's back.
    p.refreshFolds(spans);
    return p;
}

test "code pane: a collapsed fold hides its body but neither border" {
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
    var p = try testPane(a, src);
    defer p.deinit();
    try testing.expectEqual(@as(usize, 2), p.fold_ranges.len);
    try testing.expectEqual(@as(usize, 7), p.row_lines.items.len);

    p.toggleFoldAtLine(1); // the outer function
    try testing.expect(!p.isLineHidden(0));
    try testing.expect(!p.isLineHidden(1)); // the chevron's own line stays
    try testing.expect(p.isLineHidden(2));
    try testing.expect(p.isLineHidden(4));
    try testing.expect(!p.isLineHidden(5)); // so does its `end`
    try testing.expect(!p.isLineHidden(6));
    try testing.expectEqual(@as(usize, 4), p.row_lines.items.len);
    try testing.expectEqual(@as(u32, 0), p.row_lines.items[0]);
    try testing.expectEqual(@as(u32, 5), p.row_lines.items[2]);

    p.toggleFoldAtLine(1); // expand again
    try testing.expectEqual(@as(usize, 7), p.row_lines.items.len);
    try testing.expect(!p.isLineHidden(3));

    // A line inside the nested if acts on the INNERMOST fold, not on the
    // function that contains it — that is what Ctrl+] should do at the caret.
    p.toggleFoldAtLine(3);
    try testing.expect(p.isLineHidden(3));
    try testing.expect(!p.isLineHidden(2));
    try testing.expect(!p.isLineHidden(4));
    try testing.expectEqual(@as(usize, 6), p.row_lines.items.len);
}
