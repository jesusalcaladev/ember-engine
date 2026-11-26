//! The editor console — a bounded ring of log lines, drawn as a panel.
//!
//! ## Why the console owns its own buffer
//!
//! The engine's `log` still writes every line to stderr, and now also calls an
//! optional sink (see `core/log.zig`). The editor installs that sink at boot
//! (`tools/editor/main.zig:onEngineLog`), so these lines are the ENGINE's words
//! rather than a second, hand-written stream. stderr stays the authoritative
//! copy: a headless failure must never disappear because a panel was hidden.
//!
//! `push` remains the explicit API for editor-only messages. It is allocation
//! free and safe to call from the frame; a sink called from another thread
//! would need its own synchronisation (documented on `core.log.sink`).
//!
//! ## Why a ring and not an `ArrayList`
//!
//! A console is the one panel that grows without bound: a chatty frame writes a
//! line every tick, and a list that appends forever is a leak with a scrollbar.
//! The ring caps memory at `capacity * sizeof(Line)` (about 100 KiB), never
//! allocates after init, and — the part that matters for an editor running
//! inside a no-allocation frame — can be written to from inside the frame.

const std = @import("std");
const ui = @import("ui");
const cimgui = ui.cimgui;

pub const Level = enum(u8) {
    info = 0,
    success = 1,
    warn = 2,
    err = 3,

    /// A 2-character gutter marker. Wide enough to scan, narrow enough that it
    /// does not read as the message.
    pub fn tag(self: Level) []const u8 {
        return switch (self) {
            .info => "  ",
            .success => "ok",
            .warn => "!!",
            .err => "XX",
        };
    }

    pub fn color(self: Level, t: *const ui.Theme) ui.Rgba {
        return switch (self) {
            .info => t.colors.text_dim,
            .success => t.colors.success,
            .warn => t.colors.warning,
            .err => t.colors.danger,
        };
    }
};

pub const Console = struct {
    pub const capacity = 512;
    /// At least core.log's format buffer: a long engine error path is exactly
    /// the line you need to read in full, not a bare !! marker.
    pub const line_capacity = 1024;

    pub const Line = struct {
        level: Level = .info,
        text: [line_capacity]u8 = @as([line_capacity]u8, @splat(0)),
        len: u16 = 0,

        pub fn slice(self: *const Line) []const u8 {
            return self.text[0..self.len];
        }
    };

    lines: [capacity]Line = @as([capacity]Line, @splat(.{})),
    /// Where the next line is written. The newest line is at `head - 1`.
    head: usize = 0,
    /// Live lines, saturating at `capacity` so an ancient message is dropped
    /// rather than the array wrapping onto itself.
    count: usize = 0,
    /// Minimum severity shown. The filter is a view setting, not a write
    /// setting: a line below it is still stored, so raising the filter and
    /// lowering it again does not lose history.
    filter: Level = .info,
    /// Keep the newest line in view. Cleared when the user scrolls up, so a
    /// console that is being read does not get yanked to the bottom by the next
    /// log line.
    follow: bool = true,
    /// Counts per level since the last `clear`, for the tab badges.
    counts: [4]u32 = @as([4]u32, @splat(0)),

    // ── Prompt state (the shell owns the command DISPATCH) ──────────────────
    //
    // Fixed buffers: the prompt is drawn inside the allocation-guarded frame.
    command_buf: [160]u8 = @as([160]u8, @splat(0)),
    command_history: [16][160]u8 = @as([16][160]u8, @splat(@as([160]u8, @splat(0)))),
    command_history_len: usize = 0,
    /// One past the newest entry when not browsing; decremented by Up.
    command_cursor: usize = 0,

    pub fn pushCommand(self: *Console, text: []const u8) void {
        if (text.len == 0) return;
        const n = @min(text.len, self.command_buf.len - 1);
        // Consecutive duplicates are noise: pressing Up twice should not walk
        // through the same command twice.
        if (self.command_history_len > 0) {
            const last = std.mem.sliceTo(&self.command_history[(self.command_history_len - 1) % self.command_history.len], 0);
            if (std.mem.eql(u8, last, text[0..n])) {
                self.command_cursor = self.command_history_len;
                return;
            }
        }
        const slot = &self.command_history[self.command_history_len % self.command_history.len];
        @memset(slot, 0);
        @memcpy(slot[0..n], text[0..n]);
        if (self.command_history_len < self.command_history.len) self.command_history_len += 1;
        self.command_cursor = self.command_history_len;
    }

    pub fn historyAt(self: *const Console, ordinal: usize) []const u8 {
        if (ordinal >= self.command_history_len) return "";
        const start = if (self.command_history_len < self.command_history.len)
            0
        else
            self.command_history_len % self.command_history.len;
        return std.mem.sliceTo(&self.command_history[(start + ordinal) % self.command_history.len], 0);
    }

    pub fn push(self: *Console, level: Level, comptime fmt: []const u8, args: anytype) void {
        const line = &self.lines[self.head];
        line.level = level;
        // `bufPrint` writes atomically: on overflow it writes NOTHING, so the
        // fallback is not a truncation of a good message but an explicit marker
        // saying the line was too long. Silently showing half a message is how
        // a 300-character error becomes a mystery.
        const written = std.fmt.bufPrint(&line.text, fmt, args) catch blk: {
            line.text[0] = '!';
            line.text[1] = '!';
            break :blk line.text[0..2];
        };
        line.len = @intCast(written.len);
        self.head = (self.head + 1) % capacity;
        if (self.count < capacity) self.count += 1;
        self.counts[@intFromEnum(level)] +%= 1;
    }

    pub fn clear(self: *Console) void {
        self.head = 0;
        self.count = 0;
        self.counts = @as([4]u32, @splat(0));
    }

    /// The `i`th live line, oldest first, or null past the end.
    pub fn nth(self: *const Console, i: usize) ?*const Line {
        if (i >= self.count) return null;
        const idx = (self.head + capacity - self.count + i) % capacity;
        return &self.lines[idx];
    }

    /// The slot this logical line occupies in the ring. Unlike the logical
    /// ordinal `i`, this is stable for a given line while older lines are
    /// dropped — which is exactly what an ImGui id has to be. Use it for ids,
    /// never `i`: after the ring wraps, ordinal 0 is a different line each
    /// frame, so hover and selection jump between messages on their own.
    pub fn ringIndex(self: *const Console, i: usize) usize {
        if (i >= self.count) return 0;
        return (self.head + capacity - self.count + i) % capacity;
    }

    /// Lines at or above the current filter. The console row count is this, not
    /// `count`: the scroll region must not reserve space for lines it will not
    /// draw, or the scrollbar lies about how much there is to read.
    pub fn visibleCount(self: *const Console) usize {
        const min = @intFromEnum(self.filter);
        var n: usize = 0;
        var i: usize = 0;
        while (i < self.count) : (i += 1) {
            if (@intFromEnum(self.nth(i).?.level) >= min) n += 1;
        }
        return n;
    }

    pub fn errorCount(self: *const Console) u32 {
        return self.counts[@intFromEnum(Level.err)];
    }
    pub fn warnCount(self: *const Console) u32 {
        return self.counts[@intFromEnum(Level.warn)];
    }

    // ── Tests ──────────────────────────────────────────────────────────────

    pub fn nthIsOldestFirst(self: *const Console, i: usize, want: []const u8) bool {
        const line = self.nth(i) orelse return false;
        return std.mem.eql(u8, line.slice(), want);
    }
};

// ── The panel ────────────────────────────────────────────────────────────

/// Published for the scroll body. See the shell for why every panel body that
/// is a function pointer needs one of these.
pub var drawing: ?*Console = null;

const TextRun = struct {
    list: ui.draw.List,
    at: cimgui.Vec2,
    color: ui.Rgba,
    text: []const u8,
};

fn drawMono(run: TextRun) void {
    run.list.text(run.at, run.color, run.text);
}

fn scrollBody(ctx: *ui.Context) void {
    const c = drawing.?;
    const t = &ctx.theme;
    const min = @intFromEnum(c.filter);
    const list = ui.draw.itemList();
    const row_h: f32 = 17.0;
    // A terminal reads as a terminal because the MESSAGE is monospace and the
    // gutter is coloured by severity. `ui.list.row` painted both in the UI face,
    // which made a stack trace look like another settings row.
    // Ids must be unique among the SIBLINGS ImGui sees, and a filtered list
    // changes which line is at which position — so the id is the RING index,
    // which is stable for a given line, and not the visible ordinal `i`.
    var id_buf: [24]u8 = undefined;
    var i: usize = 0;
    while (i < c.count) : (i += 1) {
        const line = c.nth(i).?;
        if (@intFromEnum(line.level) < min) continue;
        const id = std.fmt.bufPrint(&id_buf, "cl{d}", .{c.ringIndex(i)}) catch "cl";
        const hit = ui.widget.submit(cimgui.text(id), @max(ui.draw.contentAvail().x, 1), row_h, false);
        if (hit.state != .idle) list.rect(hit.rect, ui.theme.fill(t, hit.state), 2.0);

        const y = hit.rect.min.y + 1.0;
        ctx.withFont(.mono, drawMono, .{TextRun{
            .list = list,
            .at = .{ .x = hit.rect.min.x + 2, .y = y },
            .color = line.level.color(t),
            .text = line.level.tag(),
        }});
        ctx.withFont(.mono, drawMono, .{TextRun{
            .list = list,
            .at = .{ .x = hit.rect.min.x + 30, .y = y },
            .color = if (line.level == .err) t.colors.text else t.colors.text_dim,
            .text = line.slice(),
        }});
    }
    if (c.visibleCount() == 0) ui.text.caption(ctx, "no messages at this level");

    // Keep the newest line in view. `SetScrollHereY(1)` has to run while the
    // scroll child is the current window, which is exactly here — after the
    // rows are submitted and before the child closes.
    if (c.follow) ui.cimgui.ember_ui_set_scroll_here_y(1.0);
}

pub fn draw(c: *Console, ctx: *ui.Context) void {
    drawing = c;

    // Filter, clear, follow — one row, because a console's own controls must not
    // cost more vertical space than the messages they filter.
    var errors_only = c.filter == .warn;
    if (ui.toggle.checkbox(.{ .ctx = ctx, .id = "con.err", .label = "warnings +", .value = &errors_only })) {
        c.filter = if (errors_only) .warn else .info;
        // Turning the filter OFF is the one case that should snap back to the
        // newest line: the user is looking for something that just happened.
        if (!errors_only) c.follow = true;
    }
    ui.cimgui.ember_ui_same_line(0, ctx.theme.metrics.gap());
    var follow = c.follow;
    if (ui.toggle.checkbox(.{ .ctx = ctx, .id = "con.follow", .label = "follow", .value = &follow })) {
        c.follow = follow;
    }
    ui.cimgui.ember_ui_same_line(0, ctx.theme.metrics.gap());
    if (ui.Button(.{ .ctx = ctx, .id = "con.clear", .text = "Clear", .icon = .trash, .variant = .ghost })) {
        c.clear();
    }

    ui.layout.space(ctx, 1);

    // A negative height means "everything left", which keeps the counts row
    // pinned to the bottom of the dock at any panel size.
    _ = ui.list.scrollable(ctx, "con.scroll", -30, scrollBody);

    ui.text.caption(ctx, std.fmt.bufPrint(&status_buf, "{d} lines · {d} warnings · {d} errors", .{
        c.count,
        c.warnCount(),
        c.errorCount(),
    }) catch "");
}

var status_buf: [96]u8 = undefined;

const testing = std.testing;

test "console: oldest-first order and the ring evicting the oldest" {
    var c = Console{};
    c.push(.info, "one", .{});
    c.push(.warn, "two", .{});
    c.push(.err, "three", .{});
    try testing.expectEqual(@as(usize, 3), c.count);
    try testing.expect(c.nthIsOldestFirst(0, "one"));
    try testing.expect(c.nthIsOldestFirst(2, "three"));
    try testing.expect(c.nth(3) == null);

    // Overflowing the ring keeps the LAST `capacity` lines, still in order.
    var i: usize = 0;
    while (i < Console.capacity + 10) : (i += 1) c.push(.info, "line {d}", .{i});
    try testing.expectEqual(Console.capacity, c.count);
    try testing.expect(c.nthIsOldestFirst(0, "line 10"));
    // The newest is `capacity + 9`, and `count` live lines end there.
    var buf: [32]u8 = undefined;
    const newest = std.fmt.bufPrint(&buf, "line {d}", .{Console.capacity + 9}) catch unreachable;
    try testing.expect(c.nthIsOldestFirst(Console.capacity - 1, newest));
}

test "console: ids follow the line, not the row position" {
    var c = Console{};
    c.push(.info, "anchor", .{});
    const anchor_slot = c.ringIndex(0);

    // While the ring is not full, a line keeps its slot as newer lines arrive.
    c.push(.info, "second", .{});
    try testing.expectEqual(anchor_slot, c.ringIndex(0));

    // Once the ring wraps the anchor is evicted, and ordinal 0 is a DIFFERENT
    // line. With `i` as the id, hover and selection would silently move to that
    // other line; with the ring slot they do not.
    var i: usize = 0;
    while (i < Console.capacity) : (i += 1) c.push(.info, "filler {d}", .{i});
    try testing.expectEqual(Console.capacity, c.count);
    try testing.expect(c.ringIndex(0) != anchor_slot);
}

test "console: a long line is marked, never silently halved" {
    var c = Console{};
    const long = @as([Console.line_capacity + 40]u8, @splat('x'))[0..];
    c.push(.info, "{s}", .{long});
    const line = c.nth(0).?;
    // The fallback marker, not a prefix of the message.
    try testing.expectEqualStrings("!!", line.slice());
}

test "console: prompt history ignores duplicates and keeps its cursor at the end" {
    var c = Console{};
    c.pushCommand("help");
    c.pushCommand("help");
    c.pushCommand("clear");
    try testing.expectEqual(@as(usize, 2), c.command_history_len);
    try testing.expectEqual(@as(usize, 2), c.command_cursor);
    try testing.expectEqualStrings("help", c.historyAt(0));
    try testing.expectEqualStrings("clear", c.historyAt(1));
    try testing.expectEqualStrings("", c.historyAt(2));
}

test "console: the filter hides but does not delete" {
    var c = Console{};
    c.push(.info, "quiet", .{});
    c.push(.err, "loud", .{});
    try testing.expectEqual(@as(usize, 2), c.visibleCount());
    c.filter = .warn;
    try testing.expectEqual(@as(usize, 1), c.visibleCount());
    c.filter = .info;
    try testing.expectEqual(@as(usize, 2), c.visibleCount());
}
