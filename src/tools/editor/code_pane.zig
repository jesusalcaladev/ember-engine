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
) u32 {
    if (line_starts.len == 0) return 0;
    const lh: f32 = if (line_h > 1.0) line_h else 14.0;
    const adv: f32 = if (advance > 0.0) advance else 1.0;

    const row = (point.y - origin.y) / lh + scroll;
    const line_f = @floor(row);
    const line: u32 = @intFromFloat(std.math.clamp(
        line_f,
        0.0,
        @as(f32, @floatFromInt(line_starts.len - 1)),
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

    // Set by a click handler during the draw, acted on after it: mutating the
    // buffer while ImGui is mid-window is how a re-entrancy bug is born.
    request_save: bool = false,
    request_format: bool = false,
    request_undo: bool = false,
    request_redo: bool = false,
    /// A click on a completion row is detected during draw; the buffer is
    /// mutated only in applyRequests, after the window has closed.
    request_accept: bool = false,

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
        try self.view_tokens.ensureTotalCapacity(self.allocator, spans.len);
        self.view_tokens.items.len = spans.len;
        for (spans, 0..) |s, i| {
            self.view_tokens.items[i] = .{ .start = s.start, .len = s.len, .kind = codeKind(s.kind) };
        }
        return self.view_tokens.items;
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
        self.scroll = @max(@as(f32, @floatFromInt(line)) - 4.0, 0.0);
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
        self.scroll = @max(@as(f32, @floatFromInt(self.buffer.lineOfOffset(span.start))) - 4.0, 0.0);
    }

    fn nextDiagnostic(self: *Pane) void {
        if (self.diags.len == 0) return;
        self.diag_cursor = (self.diag_cursor + 1) % self.diags.len;
        const d = self.diags[self.diag_cursor];
        self.cursor.anchor = d.start;
        self.cursor.moveTo(d.start + d.len);
        self.scroll = @max(@as(f32, @floatFromInt(self.buffer.lineOfOffset(d.start))) - 4.0, 0.0);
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
        const header_h: f32 = 40.0;
        const bar = ui.draw.rect(origin.x, origin.y, origin.x + avail.x, origin.y + header_h);
        list.rect(bar, t.colors.surface, 0);
        list.separator(ui.draw.rect(bar.min.x, bar.max.y - 1, bar.max.x, bar.max.y), t.colors.border);

        ui.draw.setCursorPos(.{ .x = local.x + m.panel_pad(), .y = local.y + 8 });
        const name = if (self.path.len > 0) std.fs.path.basename(self.path) else "(unsaved)";
        var title_buf: [160]u8 = undefined;
        const title = std.fmt.bufPrint(&title_buf, "{s}{s}", .{ name, if (self.buffer.isDirty()) " *" else "" }) catch name;
        list.text(.{ .x = origin.x + m.panel_pad(), .y = origin.y + 12 }, t.colors.text, title);

        // A breadcrumb, the way every code editor shows where the file lives.
        // Two files called `main.lua` in different folders are indistinguishable
        // from the basename alone, which is the exact moment a developer opens
        // the wrong one.
        if (self.path.len > 0) {
            if (std.fs.path.dirname(self.path)) |dir| {
                if (dir.len > 0) {
                    const tx = origin.x + m.panel_pad() + ui.draw.textSize(title).x + m.gap();
                    list.text(.{ .x = tx, .y = origin.y + 12 }, t.colors.text_faint, dir);
                }
            }
        }

        // Buttons, drawn with the framework's own component. The labels carry
        // their shortcut, which is the cheapest documentation an editor has.
        //
        // The title above is a DRAW-LIST text, not an ImGui item, so it does not
        // advance the layout cursor — each button still needs an explicit
        // `setCursorPos`. The positions are measured from the RIGHT edge now,
        // though: the old fixed offsets (240/380/490/578) put Redo 578px into a
        // dock that can legally be 260px wide, so the actions vanished or drew
        // on top of the inspector. Drop actions from the right when the title
        // and the buttons cannot both fit.
        const btn_y = local.y + 6;
        const btn_gap = m.gap();
        const action_text = [_][]const u8{ "Save (Ctrl+S)", "Format", "Undo", "Redo" };
        var action_w: [action_text.len]f32 = undefined;
        var actions_total: f32 = 0;
        for (action_text, 0..) |label, idx| {
            action_w[idx] = ui.draw.textSize(label).x + m.pad_x() * 2;
            actions_total += action_w[idx];
        }
        actions_total += btn_gap * @as(f32, @floatFromInt(action_text.len - 1));

        const title_right = local.x + m.panel_pad() + ui.draw.textSize(title).x + btn_gap;
        var shown = action_text.len;
        while (shown > 0) {
            const left = local.x + avail.x - m.panel_pad() - actions_total;
            if (left >= title_right) break;
            shown -= 1; // drop the rightmost action (Redo, then Undo, ...)
            actions_total -= action_w[shown];
            if (shown > 0) actions_total -= btn_gap;
        }

        var bx = local.x + avail.x - m.panel_pad() - actions_total;
        if (shown >= 1) {
            ui.draw.setCursorPos(.{ .x = bx, .y = btn_y });
            _ = ui.Button(.{ .ctx = ctx, .id = "save", .text = action_text[0], .on_click = clickSave, .ctx_arg = self });
            bx += action_w[0] + btn_gap;
        }
        if (shown >= 2) {
            ui.draw.setCursorPos(.{ .x = bx, .y = btn_y });
            _ = ui.Button(.{ .ctx = ctx, .id = "format", .text = action_text[1], .on_click = clickFormat, .ctx_arg = self });
            bx += action_w[1] + btn_gap;
        }
        if (shown >= 3) {
            ui.draw.setCursorPos(.{ .x = bx, .y = btn_y });
            _ = ui.Button(.{ .ctx = ctx, .id = "undo", .text = action_text[2], .variant = .ghost, .on_click = clickUndo, .ctx_arg = self });
            bx += action_w[2] + btn_gap;
        }
        if (shown >= 4) {
            ui.draw.setCursorPos(.{ .x = bx, .y = btn_y });
            _ = ui.Button(.{ .ctx = ctx, .id = "redo", .text = action_text[3], .variant = .ghost, .on_click = clickRedo, .ctx_arg = self });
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
            .width = avail.x,
            .height = code_h,
        });

        const panel = ui.draw.rect(origin.x, code_screen_y, origin.x + avail.x, code_screen_y + code_h);
        self.handleMouse(ctx, panel, geom);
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
            })) |picked| {
                self.popup_selected = picked;
                self.request_accept = true;
            }
        }

        // ── Footer ─────────────────────────────────────────────────────────
        const fy = code_screen_y + code_h;
        const foot = ui.draw.rect(origin.x, fy, origin.x + avail.x, fy + footer_h);
        list.rect(foot, t.colors.surface, 0);
        list.separator(ui.draw.rect(foot.min.x, foot.min.y, foot.max.x, foot.min.y + 1), t.colors.border);

        const lc = self.buffer.lineColOfOffset(self.cursor.pos);
        const counts = self.diagCounts();
        var problems_buf: [48]u8 = undefined;
        const problems = std.fmt.bufPrint(&problems_buf, "{d} errors · {d} warnings (F8)", .{
            counts.errors, counts.warnings,
        }) catch "";
        var sbuf: [320]u8 = undefined;
        const status = if (self.notice.len > 0)
            std.fmt.bufPrint(&sbuf, "{s}   ·   {s}   ·   Ln {d}, Col {d}   ·   {d} lines", .{
                self.notice, problems, lc.line + 1, lc.col + 1, self.buffer.lineCount(),
            }) catch ""
        else
            std.fmt.bufPrint(&sbuf, "{s}   ·   Ln {d}, Col {d}   ·   {d} lines   ·   {d} tokens", .{
                problems, lc.line + 1, lc.col + 1, self.buffer.lineCount(), self.last_tokens,
            }) catch "";
        list.text(.{ .x = foot.min.x + m.panel_pad(), .y = foot.min.y + 5 }, t.colors.text_dim, status);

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
    fn handleMouse(self: *Pane, ctx: *ui.Context, panel: cimgui.Rect, geom: Geom) void {
        const mouse = &ctx.window.input.mouse;
        const inside = mouse.x >= panel.min.x and mouse.x <= panel.max.x and
            mouse.y >= panel.min.y and mouse.y <= panel.max.y;
        if (!inside) return;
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

    /// Keeps the caret on screen. Whole lines, because a half-scrolled editor is
    /// a screenshot nobody can read.
    fn followCaret(self: *Pane, line_h: f32, height: f32) void {
        const line = self.buffer.lineOfOffset(self.cursor.pos);
        const visible = @max(height / line_h, 1.0);
        const caret_f: f32 = @floatFromInt(line);
        if (caret_f < self.scroll) self.scroll = caret_f;
        if (caret_f >= self.scroll + visible) self.scroll = caret_f - visible + 1.0;
        self.scroll = ui.code_view.clampScroll(self.scroll, self.buffer.lineCount(), visible);
    }

    fn caretScreenPos(self: *Pane, panel: cimgui.Rect, geom: Geom) Vec2 {
        const line = self.buffer.lineOfOffset(self.cursor.pos);
        const ls = self.buffer.lineStart(line);
        const col = ui.code_view.columnAt(self.buffer.textBytes(), ls, self.cursor.pos, 4);
        return .{
            .x = panel.min.x + geom.gutter + 8.0 + @as(f32, @floatFromInt(col)) * geom.advance,
            .y = panel.min.y + (@as(f32, @floatFromInt(line)) - self.scroll + 1.0) * geom.line_h,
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
