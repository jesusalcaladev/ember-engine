//! Tracked allocator (spec §5 and §3.1).
//!
//! Counts allocs/frees/live bytes for the memory report and, while
//! `in_frame` is on, forbids allocating through it inside the frame loop:
//! all transient memory must come from the frame arena. That way the
//! "zero allocations through the tracked allocator in the frame" invariant
//! is verified, not hoped for. Scope is explicit (spec §3.1): this guard
//! covers the Zig core only — Lua has its own tracked heap and the C/C++
//! subsystems (RmlUi, Box2D) allocate outside it by design.
//!
//! Enforcement is two-mode by build: in Debug an in-frame allocation (or
//! growth through resize/remap) panics at the call site; in release builds
//! it is counted in `frame_allocs`/`frame_alloc_bytes`, which the runtime
//! copies into the profiler counters so the budget gate (`ember-profile`)
//! fails CI instead of crashing a shipped game. Tests may set
//! `panic_in_frame = false` to exercise the counting path in Debug.

const std = @import("std");
const builtin = @import("builtin");

pub const TrackedAllocator = struct {
    child: std.mem.Allocator,
    count_allocs: u64 = 0,
    count_frees: u64 = 0,
    live_bytes: i64 = 0,
    peak_live_bytes: usize = 0,
    in_frame: bool = false,
    /// In-frame allocations (or growths) since `beginFrame`. Reset there;
    /// read after `endFrame` and copied into the profiler counters.
    frame_allocs: u64 = 0,
    frame_alloc_bytes: u64 = 0,
    /// Debug: panic on an in-frame allocation. Release: count and let the
    /// CI gate fail on the number. Tests override to exercise counting.
    panic_in_frame: bool = builtin.mode == .debug,

    const vtable = std.mem.Allocator.VTable{
        .alloc = allocFn,
        .resize = resizeFn,
        .remap = remapFn,
        .free = freeFn,
    };

    pub fn allocator(self: *TrackedAllocator) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &vtable };
    }

    fn noteInFrame(self: *TrackedAllocator, bytes: usize) void {
        self.frame_allocs += 1;
        self.frame_alloc_bytes += @intCast(bytes);
        if (self.panic_in_frame) {
            std.debug.panic("allocation of {} bytes outside the frame arena during the frame", .{bytes});
        }
    }

    pub fn beginFrame(self: *TrackedAllocator) void {
        self.in_frame = true;
        self.frame_allocs = 0;
        self.frame_alloc_bytes = 0;
    }

    pub fn endFrame(self: *TrackedAllocator) void {
        self.in_frame = false;
        if (self.live_bytes > 0) {
            const live: usize = @intCast(self.live_bytes);
            if (live > self.peak_live_bytes) self.peak_live_bytes = live;
        }
    }

    fn allocFn(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *TrackedAllocator = @ptrCast(@alignCast(ctx));
        if (self.in_frame) self.noteInFrame(len);
        const mem = self.child.rawAlloc(len, alignment, ret_addr) orelse return null;
        self.count_allocs += 1;
        self.live_bytes += @intCast(len);
        return mem;
    }

    fn resizeFn(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
        const self: *TrackedAllocator = @ptrCast(@alignCast(ctx));
        // Growth in-frame is an allocation the old guard missed: Vec-style
        // growth goes through resize/remap, not alloc, so it sailed past
        // the panic. Shrinking is free and stays allowed.
        if (self.in_frame and new_len > memory.len) self.noteInFrame(new_len - memory.len);
        if (!self.child.rawResize(memory, alignment, new_len, ret_addr)) return false;
        self.live_bytes += @as(i64, @intCast(new_len)) - @as(i64, @intCast(memory.len));
        return true;
    }

    fn remapFn(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        const self: *TrackedAllocator = @ptrCast(@alignCast(ctx));
        if (self.in_frame and new_len > memory.len) self.noteInFrame(new_len - memory.len);
        const mem = self.child.rawRemap(memory, alignment, new_len, ret_addr) orelse return null;
        self.live_bytes += @as(i64, @intCast(new_len)) - @as(i64, @intCast(memory.len));
        return mem;
    }

    fn freeFn(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self: *TrackedAllocator = @ptrCast(@alignCast(ctx));
        self.child.rawFree(memory, alignment, ret_addr);
        self.count_frees += 1;
        self.live_bytes -= @intCast(memory.len);
    }
};

test "counts allocs, frees and live bytes" {
    var tracked = TrackedAllocator{ .child = std.heap.page_allocator };
    const a = tracked.allocator();

    const buf = try a.alloc(u8, 256);
    try std.testing.expectEqual(@as(u64, 1), tracked.count_allocs);
    try std.testing.expectEqual(@as(i64, 256), tracked.live_bytes);

    const bigger = try a.realloc(buf, 512);
    try std.testing.expectEqual(@as(i64, 512), tracked.live_bytes);

    a.free(bigger);
    try std.testing.expectEqual(@as(u64, 1), tracked.count_frees);
    try std.testing.expectEqual(@as(i64, 0), tracked.live_bytes);
}

test "peak live bytes recorded when the frame closes" {
    var tracked = TrackedAllocator{ .child = std.heap.page_allocator };
    const a = tracked.allocator();

    // Boot allocations go BEFORE beginFrame: inside the frame this allocator
    // forbids allocating (that is the spec's invariant).
    const buf = try a.alloc(u8, 100);
    tracked.beginFrame();
    tracked.endFrame();
    try std.testing.expectEqual(@as(usize, 100), tracked.peak_live_bytes);
    a.free(buf);
}

test "in-frame allocations are counted, not panicked, when panic_in_frame is off" {
    var tracked = TrackedAllocator{ .child = std.heap.page_allocator, .panic_in_frame = false };
    const a = tracked.allocator();

    tracked.beginFrame();
    const buf = try a.alloc(u8, 64);
    try std.testing.expectEqual(@as(u64, 1), tracked.frame_allocs);
    try std.testing.expectEqual(@as(u64, 64), tracked.frame_alloc_bytes);

    // Growth through realloc counts too (the path the old guard missed);
    // byte credit depends on whether resize/remap/alloc served it, so
    // assert the count exactly and the bytes as a floor.
    const grown = try a.realloc(buf, 128);
    try std.testing.expectEqual(@as(u64, 2), tracked.frame_allocs);
    try std.testing.expect(tracked.frame_alloc_bytes >= 128);
    tracked.endFrame();
    a.free(grown);

    // Outside the frame nothing counts, and beginFrame resets the tally.
    tracked.beginFrame();
    try std.testing.expectEqual(@as(u64, 0), tracked.frame_allocs);
    tracked.endFrame();
}

test "resize shrink in frame does not count as an allocation" {
    var tracked = TrackedAllocator{ .child = std.heap.page_allocator, .panic_in_frame = false };
    const a = tracked.allocator();
    const buf = try a.alloc(u8, 32);

    tracked.beginFrame();
    try std.testing.expect(true == a.resize(buf, 16));
    try std.testing.expectEqual(@as(u64, 0), tracked.frame_allocs);
    tracked.endFrame();
    a.free(buf[0..16]);
}
