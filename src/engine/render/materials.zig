//! `materials` — shared user-material loading for runtime and editor (F2/F9).
//!
//! Extracted from `runtime/main.zig` so the editor's Play-in-editor runs the
//! exact same registration path as an exported game: scan a materials
//! directory (sorted by filename, so slot assignment is deterministic),
//! parse each `Material` `.ember`, resolve its shader + companion schema,
//! assemble, register the pipeline, apply param values and bind `tex1`.
//! File reads go through an injected reader: the runtime's is VFS-backed
//! (pak-aware), the editor's is the filesystem. Directory *listing* is
//! filesystem-only in both (a pak listing hook can swap in later).

const std = @import("std");
const core = @import("core");
const assets = @import("assets");
const render = @import("render.zig");
const shader_registry = @import("shader_registry.zig");

const log = core.log.scoped("materials");

pub const ReadFn = *const fn (ctx: ?*anyopaque, allocator: std.mem.Allocator, path: []const u8) ?[]u8;

/// Host for `material.set_param`: owns the instances + schemas and forwards
/// writes to the backend param blocks. The `script.material_hooks` pointer
/// signature matches this fn exactly (primitives only, no import cycle).
pub const Host = struct {
    instances: *[64]shader_registry.MaterialInstance,
    schemas: *[64]?*shader_registry.Schema,
    renderer: *render.Renderer,
};

pub fn setParamHook(ctx: ?*anyopaque, slot: u32, name: [*:0]const u8, v0: f64, v1: f64, v2: f64, v3: f64) bool {
    if (slot == 0 or slot > 63) return false;
    const host: *Host = @ptrCast(@alignCast(ctx orelse return false));
    const schema = host.schemas[slot] orelse return false;
    host.instances[slot].setParam(schema, std.mem.span(name), .{ v0, v1, v2, v3 }) catch return false;
    host.renderer.setMaterialParams(slot, &host.instances[slot].values);
    return true;
}

fn stripResPrefix(path: []const u8) []const u8 {
    return if (std.mem.startsWith(u8, path, "res://")) path["res://".len..] else path;
}

fn resourceVec4(v: *const assets.resource.Value) [4]f64 {
    var out: [4]f64 = .{ 0, 0, 0, 0 };
    switch (v.*) {
        .float => |f| out[0] = f,
        .integer => |i| out[0] = @floatFromInt(i),
        .vec => |vec| for (vec, 0..) |c, idx| {
            if (idx < 4) out[idx] = c;
        },
        else => {},
    }
    return out;
}

/// Loads `<dir>/*.ember` Materials, registers one pipeline per resource and
/// applies its param values. Returns the registered count. An unreadable
/// or invalid material logs and is skipped — its sprites fall back to stock.
pub fn loadMaterialsDir(
    allocator: std.mem.Allocator,
    renderer: *render.Renderer,
    registry: *shader_registry.Registry,
    instances: *[64]shader_registry.MaterialInstance,
    schemas: *[64]?*shader_registry.Schema,
    dir: []const u8,
    read_fn: ReadFn,
    read_ctx: ?*anyopaque,
) usize {
    const io = std.Io.Threaded.global_single_threaded.io();
    var names: [64][128:0]u8 = @splat(@splat(0));
    var count: usize = 0;
    {
        var dir_handle = std.Io.Dir.cwd().openDir(io, dir, .{ .iterate = true }) catch return 0;
        defer dir_handle.close(io);
        var it = dir_handle.iterate();
        while (it.next(io) catch null) |entry| {
            if (entry.kind != .file) continue;
            if (!std.mem.endsWith(u8, entry.name, ".ember")) continue;
            if (count >= names.len) break;
            const n = @min(entry.name.len, 127);
            @memcpy(names[count][0..n], entry.name[0..n]);
            names[count][n] = 0;
            count += 1;
        }
    }
    std.mem.sort([128:0]u8, names[0..count], {}, struct {
        fn lessThan(_: void, a: [128:0]u8, b: [128:0]u8) bool {
            return std.mem.lessThan(u8, std.mem.sliceTo(&a, 0), std.mem.sliceTo(&b, 0));
        }
    }.lessThan);

    var registered: usize = 0;
    for (names[0..count]) |*name_row| {
        const name = std.mem.sliceTo(name_row, 0);
        var path_buf: [256]u8 = undefined;
        const mat_path = std.fmt.bufPrint(&path_buf, "{s}/{s}", .{ dir, name }) catch continue;
        const bytes = read_fn(read_ctx, allocator, mat_path) orelse continue;
        defer allocator.free(bytes);
        var diag: assets.resource.Diag = .{};
        var res = assets.resource.parse(allocator, bytes, &diag) catch {
            log.warn("material {s}: line {d}: {s}", .{ name, diag.line, diag.message() });
            continue;
        };
        defer res.deinit(allocator);
        if (!std.mem.eql(u8, res.type_name, "Material")) continue;
        const shader_path = res.fieldString("shader") orelse continue;
        const clean_shader = stripResPrefix(shader_path);
        const wgsl = read_fn(read_ctx, allocator, clean_shader) orelse {
            log.warn("material {s}: shader {s} unreadable", .{ name, clean_shader });
            continue;
        };
        defer allocator.free(wgsl);

        const empty_res = assets.resource.Resource{
            .uid = @constCast(""),
            .type_name = @constCast("Shader"),
            .version = 1,
            .deps = &.{},
            .fields = &.{},
        };
        var schema_res_storage: assets.resource.Resource = empty_res;
        var schema_owned: ?assets.resource.Resource = null;
        defer if (schema_owned) |*sr| sr.deinit(allocator);
        if (std.mem.endsWith(u8, clean_shader, ".glsl") or std.mem.endsWith(u8, clean_shader, ".wgsl")) {
            var sbuf: [256]u8 = undefined;
            const spath = std.fmt.bufPrint(&sbuf, "{s}.ember", .{clean_shader[0 .. clean_shader.len - 5]}) catch clean_shader;
            if (read_fn(read_ctx, allocator, spath)) |sbytes| {
                defer allocator.free(sbytes);
                var sdiag: assets.resource.Diag = .{};
                if (assets.resource.parse(allocator, sbytes, &sdiag)) |parsed| {
                    schema_owned = parsed;
                    schema_res_storage = parsed;
                } else |_| {
                    log.warn("material {s}: schema {s}: line {d}: {s}", .{ name, spath, sdiag.line, sdiag.message() });
                }
            }
        }
        const slot = registry.register(allocator, wgsl, &schema_res_storage) catch {
            log.warn("material {s}: shader refused (see shader_registry)", .{name});
            continue;
        };
        const entry = registry.get(slot) orelse continue;
        var inst = shader_registry.MaterialInstance.init(&entry.schema);
        if (res.field("params")) |params_v| {
            if (params_v.asTable()) |table| {
                for (table.fields) |*f| {
                    if (f.value == .string) continue; // textures handled below
                    inst.setParam(&entry.schema, f.name, resourceVec4(&f.value)) catch {};
                }
            }
        }
        instances[slot] = inst;
        schemas[slot] = &entry.schema;
        if (!renderer.registerMaterial(slot, entry.assembled, &inst.values)) {
            log.warn("material {s}: pipeline creation failed, slot {d} renders stock", .{ name, slot });
            continue;
        }
        for (entry.schema.params) |*pd| {
            if (pd.kind != .texture) continue;
            var tex_path: ?[]const u8 = pd.texture_path;
            if (res.field("params")) |params_v| {
                if (params_v.asTable()) |table| {
                    for (table.fields) |*f| {
                        if (std.mem.eql(u8, f.name, pd.name) and f.value == .string) tex_path = f.value.string;
                    }
                }
            }
            const tp = tex_path orelse continue;
            const clean_tp = stripResPrefix(tp);
            const img_bytes = read_fn(read_ctx, allocator, clean_tp) orelse continue;
            defer allocator.free(img_bytes);
            const image = assets.image.decodeMemory(allocator, img_bytes) catch continue;
            defer allocator.free(image.pixels);
            _ = renderer.setMaterialTexture(slot, image.width, image.height, image.pixels);
        }
        registered += 1;
        log.info("material {s}: slot {d} registered", .{ name, slot });
    }
    return registered;
}
