//! Parallel Lua validation — real threads, isolated VMs.
//!
//! ## Why VMs, not shared state
//!
//! A `lua_State` is single-threaded: two threads must never enter the same
//! state, and closures/prototypes cannot be shared between states. So this
//! module never shares a VM. Every worker creates its OWN sandboxed `Vm`,
//! compiles a disjoint slice of scripts, reports diagnostics and closes it.
//! No ECS world, no signals, no globals are touched — only source text in and
//! an error string out. That is why this is safe at load time and why it does
//! NOT try to "parallelise gameplay": mutating the world from a worker would
//! break both thread safety and determinism (spec §6).
//!
//! Results are written by job INDEX, so the caller always gets a deterministic
//! array regardless of which worker finished first.

const std = @import("std");
const vm_mod = @import("vm.zig");
const core = @import("core");

pub const Job = struct {
    /// Diagnostic label, usually the script name. Sentinel for the Lua C API.
    name: [:0]const u8,
    /// Lua source to compile. Borrowed for the whole call.
    source: []const u8,
};

pub const Result = struct {
    name: []const u8 = "",
    /// Null means the script compiled. Otherwise an owned `file:line: msg`.
    message: ?[]u8 = null,

    pub fn deinit(self: *Result, allocator: std.mem.Allocator) void {
        if (self.message) |m| allocator.free(m);
        self.* = .{};
    }
};

fn worker(allocator: std.mem.Allocator, jobs: []const Job, results: []Result) void {
    var vm = vm_mod.Vm.init(allocator) catch {
        // A VM could not be created: report it for every job in this slice so
        // the caller never sees a silently skipped script.
        for (results, 0..) |*r, i| {
            r.* = .{
                .name = jobs[i].name,
                .message = allocator.dupe(u8, "worker: could not create a Lua VM") catch null,
            };
        }
        return;
    };
    defer vm.deinit();
    vm.sandbox();

    var error_buf: [512]u8 = undefined;
    for (results, 0..) |*r, i| {
        const job = jobs[i];
        r.* = .{ .name = job.name };
        vm.loadBuffer(job.source, job.name) catch {
            const msg = vm.readError(&error_buf) orelse "syntax error";
            r.message = allocator.dupe(u8, msg) catch null;
            continue;
        };
        // `loadBuffer` leaves the compiled function on the stack; pop it so a
        // long slice cannot grow the stack across jobs.
        _ = lua_pop_count(&vm);
    }
}

fn lua_pop_count(vm: *vm_mod.Vm) usize {
    const L = vm.state() orelse return 0;
    const lua = @import("luajit.zig");
    const n: usize = @intCast(lua.lua_gettop(L));
    lua.lua_settop(L, 0);
    return n;
}

/// Validates every job. `max_workers` is clamped to the job count and to a
/// hard ceiling: thread creation is a LOAD-TIME cost, never a frame cost.
pub fn validateAll(allocator: std.mem.Allocator, jobs: []const Job, max_workers: usize) ![]Result {
    const results = try allocator.alloc(Result, jobs.len);
    errdefer allocator.free(results);
    for (results) |*r| r.* = .{};

    if (jobs.len == 0) return results;
    const workers = @min(@max(1, max_workers), @min(jobs.len, 16));
    if (workers == 1) {
        worker(allocator, jobs, results);
        return results;
    }

    const per_worker = (jobs.len + workers - 1) / workers;
    const actual = (jobs.len + per_worker - 1) / per_worker;
    var threads = try allocator.alloc(std.Thread, actual - 1);
    defer allocator.free(threads);
    var started: usize = 0;
    errdefer {
        for (threads[0..started]) |t| t.join();
    }
    var t: usize = 1;
    while (t < actual) : (t += 1) {
        const first = t * per_worker;
        const count = @min(per_worker, jobs.len - first);
        threads[started] = try std.Thread.spawn(.{}, worker, .{ allocator, jobs[first .. first + count], results[first .. first + count] });
        started += 1;
    }
    worker(allocator, jobs[0..@min(per_worker, jobs.len)], results[0..@min(per_worker, jobs.len)]);
    for (threads[0..started]) |th| th.join();
    return results;
}

pub fn deinitResults(allocator: std.mem.Allocator, results: []Result) void {
    for (results) |*r| r.deinit(allocator);
    allocator.free(results);
}

// ── Tests ────────────────────────────────────────────────────────────────────

const testing = std.testing;

test "parallel validation is deterministic and reports the broken script by name" {
    const jobs = [_]Job{
        .{ .name = "ok1.lua", .source = "local x = 1" },
        .{ .name = "broken.lua", .source = "local = =" },
        .{ .name = "ok2.lua", .source = "return 2" },
        .{ .name = "broken2.lua", .source = "function f( end" },
    };

    const one = try validateAll(testing.allocator, &jobs, 1);
    defer deinitResults(testing.allocator, one);
    const many = try validateAll(testing.allocator, &jobs, 4);
    defer deinitResults(testing.allocator, many);

    try testing.expectEqual(jobs.len, one.len);
    try testing.expectEqual(jobs.len, many.len);
    for (0..jobs.len) |i| {
        try testing.expectEqualStrings(jobs[i].name, one[i].name);
        try testing.expectEqualStrings(jobs[i].name, many[i].name);
        // One and many workers MUST agree on which script is broken.
        try testing.expect((one[i].message == null) == (many[i].message == null));
        if (i == 1 or i == 3) {
            try testing.expect(many[i].message != null);
        } else {
            try testing.expect(many[i].message == null);
        }
    }
}
