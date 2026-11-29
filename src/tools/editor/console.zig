//! Data-only console for the RmlUI editor: keeps the log ring and levels,
//! without the ImGui widget that used to draw it.

const std = @import("std");

pub const Level = enum { info, warn, err, debug, success };

pub const Entry = struct { level: Level = .info, text: [256]u8 = @splat(0), len: u16 = 0 };

pub const Console = struct {
    entries: [256]Entry = @splat(.{}),
    count: usize = 0,

    pub fn push(self: *Console, level: Level, comptime fmt: []const u8, args: anytype) void {
        var buf: [256]u8 = undefined;
        const text = std.fmt.bufPrint(buf[0..], fmt, args) catch return;
        const slot = &self.entries[self.count % self.entries.len];
        slot.level = level;
        slot.len = @intCast(@min(text.len, slot.text.len));
        @memcpy(slot.text[0..slot.len], text[0..slot.len]);
        self.count += 1;
    }

    /// The Console tab's Clear button. The ring is a log, not history: once
    /// the designer clears it, old lines must not come back on the next push.
    pub fn clear(self: *Console) void {
        self.count = 0;
    }
};
