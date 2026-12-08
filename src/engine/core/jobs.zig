//! Real OS-thread job pool for the engine. Persistent workers created at boot;
//! NO thread is created inside the frame loop.
//!
//! The pool is deliberately primitive and deterministic: `run()` posts a batch
//! of jobs and fences; no thread is created in the frame. A worker that takes a
//! job writes to a DISTINCT index in the caller's result array; ordering of
//! completion is irrelevant, ordering of RESULTS is the caller's business. That
//! is the contract the Lua layer builds on for deterministic command buffers.
//!
//! ## Why two slots
//!
//! A single shared `next`/`done` pair has a lost-wakeup race: a worker still on
//! generation N can observe the reset `next` before the main thread publishes
//! generation N+1, take a job of the new batch, and increment `done` BEFORE the
//! reset of `done`. The increment is wiped, the fence never opens, and `run()`
//! hangs forever (this actually froze `zig build bench` at 4095/4096 jobs).
//!
//! The fix is to never mutate state a worker may still be reading. `Shared`
//! holds TWO slots; `run()` fills the inactive one, publishes it with an
//! acquire/release `active` store, then bumps `generation`. Workers only read
//! the active slot after observing their generation change. Before the next
//! `run()` may reuse a slot, `ack` must equal `worker_count`: every worker has
//! seen the switch and can no longer be touching the old slot.
//!
//! A worker that starts LATE must still ack: `seen` begins at a sentinel that
//! no real generation can equal. Initialising it from `generation` let a worker
//! spawned after the first `run()` skip its ack and hang the fence forever
//! (only reproducible in slow Debug builds).
//!
//! No mutexes or allocations in `run`: atomics only, with a bounded sleep once
//! a worker has drained the batch. Workers do not spin at full speed while the
//! game is idle. The caller caps the job slice at load time.

const std = @import("std");
const core_time = @import("time.zig");

pub const JobFn = *const fn (ctx: ?*anyopaque, index: usize) void;

const Slot = struct {
    /// Borrowed for one `run()`; valid until the fence opens.
    jobs: []const JobFn = &.{},
    ctx: ?*anyopaque = null,
    next: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    done: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
};

const Shared = struct {
    generation: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    /// Index of the slot workers must read. Stored BEFORE `generation`.
    active: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    /// Workers that observed the latest generation. Bounds slot reuse.
    ack: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    stop: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    slots: [2]Slot = .{ .{}, .{} },
};

fn worker(shared: *Shared) void {
    // Sentinel, NOT `generation.load()`: a thread spawned after the first
    // batch was published must still acknowledge that generation.
    var seen: u32 = std.math.maxInt(u32);
    var idle: usize = 0;
    while (!shared.stop.load(.acquire)) {
        const current = shared.generation.load(.acquire);
        if (current != seen) {
            seen = current;
            idle = 0;
            _ = shared.ack.fetchAdd(1, .release);
            continue;
        }
        // Seeing our generation with acquire also publishes the `active` store
        // that preceded it. A worker that has NOT seen it keeps the old slot;
        // `run()` waits for its ack before reusing that slot.
        const slot = &shared.slots[shared.active.load(.acquire)];
        const jobs = slot.jobs;
        if (jobs.len == 0) {
            std.atomic.spinLoopHint();
            continue;
        }
        const index = slot.next.fetchAdd(1, .acq_rel);
        if (index >= jobs.len) {
            // Batch drained. Back off exponentially instead of burning a core
            // while the main thread finishes the frame.
            idle = @min(idle + 1, 7);
            var spins: usize = 0;
            const pause_count: usize = @as(usize, 1) << @intCast(idle);
            while (spins < pause_count) : (spins += 1) std.atomic.spinLoopHint();
            if (idle == 7) core_time.sleepNs(50_000);
            continue;
        }
        jobs[index](slot.ctx, index);
        _ = slot.done.fetchAdd(1, .release);
        idle = 0;
    }
}

pub const ThreadPool = struct {
    allocator: std.mem.Allocator,
    shared: *Shared,
    threads: []std.Thread,
    worker_count: usize,

    pub fn init(allocator: std.mem.Allocator, requested: usize) !ThreadPool {
        const count = @max(1, requested);
        const shared = try allocator.create(Shared);
        errdefer allocator.destroy(shared);
        shared.* = .{};
        const threads = try allocator.alloc(std.Thread, count);
        errdefer allocator.free(threads);

        var started: usize = 0;
        errdefer for (threads[0..started]) |t| t.join();
        for (threads) |*thread| {
            thread.* = try std.Thread.spawn(.{}, worker, .{shared});
            started += 1;
        }
        return .{ .allocator = allocator, .shared = shared, .threads = threads, .worker_count = count };
    }

    pub fn deinit(self: *ThreadPool) void {
        self.shared.stop.store(true, .seq_cst);
        for (self.threads) |thread| thread.join();
        self.allocator.free(self.threads);
        self.allocator.destroy(self.shared);
        self.* = undefined;
    }

    /// Runs every job once, by index, and waits for all of them. Safe to call
    /// repeatedly; no allocation and no thread creation inside this method.
    pub fn run(self: *ThreadPool, ctx: ?*anyopaque, jobs: []const JobFn) void {
        if (jobs.len == 0) return;

        const old: usize = @intCast(self.shared.active.load(.seq_cst));
        const next: usize = 1 - old;
        const slot = &self.shared.slots[next];
        // The inactive slot is unreachable to workers: the previous `run()`
        // fenced its jobs and waited for every worker to ack the new active
        // slot. Writing it here cannot race with a reader.
        slot.ctx = ctx;
        slot.jobs = jobs;
        slot.next.store(0, .seq_cst);
        slot.done.store(0, .seq_cst);
        self.shared.ack.store(0, .seq_cst);

        // Publish the slot FIRST: a worker that sees the new generation must
        // also see the new active index. Release/acquire makes that ordering
        // visible without a mutex.
        self.shared.active.store(@intCast(next), .seq_cst);
        _ = self.shared.generation.fetchAdd(1, .seq_cst);

        while (slot.done.load(.seq_cst) < jobs.len) {
            std.atomic.spinLoopHint();
        }
        // Fence the slot too: until every worker has acked, one of them may
        // still be reading the slot the NEXT `run()` wants to overwrite.
        while (self.shared.ack.load(.seq_cst) < self.worker_count) {
            core_time.sleepNs(1000);
        }
    }
};

// ── Tests ────────────────────────────────────────────────────────────────────

const testing = std.testing;

const Ctx = struct {
    values: []u64,
};

fn addOne(ctx: ?*anyopaque, index: usize) void {
    const c: *Ctx = @ptrCast(@alignCast(ctx.?));
    c.values[index] += 1;
}

test "a real thread pool runs every job exactly once and fences" {
    const allocator = testing.allocator;
    var pool = try ThreadPool.init(allocator, 8);
    defer pool.deinit();

    const values = try allocator.alloc(u64, 10_000);
    defer allocator.free(values);
    @memset(values, 0);
    var ctx = Ctx{ .values = values };

    const jobs = try allocator.alloc(JobFn, values.len);
    defer allocator.free(jobs);
    for (jobs) |*job| job.* = addOne;

    var round: usize = 0;
    while (round < 8) : (round += 1) {
        pool.run(&ctx, jobs);
        for (values) |v| try testing.expectEqual(@as(u64, round + 1), v);
    }
}

test "batches of different sizes never lose a completion" {
    // Regression: with one shared next/done pair a worker still on generation
    // N could take a job of generation N+1 and increment `done` before its
    // reset. The fence then waited forever at 4095/4096. Varying the slice
    // length exercises the case where the OLD `next` is still inside the NEW
    // batch, which is the sharpest form of that race.
    const allocator = testing.allocator;
    var pool = try ThreadPool.init(allocator, 4);
    defer pool.deinit();

    const capacity = 512;
    const values = try allocator.alloc(u64, capacity);
    defer allocator.free(values);
    const jobs = try allocator.alloc(JobFn, capacity);
    defer allocator.free(jobs);
    for (jobs) |*job| job.* = addOne;
    var ctx = Ctx{ .values = values };

    for (0..64) |round| {
        const n = 1 + (round * 37) % capacity;
        @memset(values[0..n], 0);
        pool.run(&ctx, jobs[0..n]);
        for (values[0..n]) |v| try testing.expectEqual(@as(u64, 1), v);
    }
}

test "a worker spawned after the first batch still acknowledges it" {
    // Regression: initialising `seen` from `generation` let a late-starting
    // worker skip its ack, leaving ack == worker_count-1 forever in Debug.
    const allocator = testing.allocator;
    var pool = try ThreadPool.init(allocator, 16);
    defer pool.deinit();

    var values: [8]u64 = @splat(0);
    var ctx = Ctx{ .values = &values };
    var jobs: [values.len]JobFn = undefined;
    for (&jobs) |*job| job.* = addOne;
    for (0..32) |_| pool.run(&ctx, &jobs);
    for (values) |v| try testing.expectEqual(@as(u64, 32), v);
}
