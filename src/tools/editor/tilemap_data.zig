//! Data-only tilemap placeholder for the RmlUI editor. The tilemap STORE
//! (`ecs.tilemap.Store`) still owns the real tiles; this panel handle only
//! exists so the editor can call the save/load hooks. No ImGui dependency.

const std = @import("std");
const ecs = @import("ecs");

/// The real tile data store, without the ImGui panel around it.
pub const Store = struct {
    backend: ecs.tilemap.Store,
    entity: ecs.Entity = ecs.Entity.invalid,

    pub fn init(allocator: std.mem.Allocator) !Store {
        return .{ .backend = ecs.tilemap.Store.init(allocator) };
    }
    pub fn deinit(self: *Store) void {
        self.backend.deinit();
    }
    pub fn setTile(self: *Store, x: i32, y: i32, tile: ecs.components.Tile) !bool {
        if (self.entity.eql(ecs.Entity.invalid)) return error.NoTileLayer;
        const layer = self.backend.findLayer(self.entity) orelse return error.NoTileLayer;
        try self.backend.setTile(layer, x, y, tile);
        return true;
    }
};

pub var draws: usize = 0;

pub const Cell = struct { i32, i32 };
pub const Brush = enum { pencil, eraser, flood_fill, picker, rect_fill, rect_outline };

pub const Panel = struct {
    store: ?*Store = null,
    data_path: []const u8 = "",
    tile_size: f32 = 32,
    hover: ?Cell = null,
    drag_anchor: ?Cell = null,
    brush: Brush = .pencil,
    on_edit: ?*const fn (?*anyopaque) void = null,
    edit_ctx: ?*anyopaque = null,

    pub fn paintAt(_: *Panel, _: i32, _: i32, _: bool) !void {}
    pub fn pushTiles(_: *Panel, _: anytype) usize { return 0; }
    pub fn rebind(_: *Panel, _: *anyopaque, _: []const u8) void {}

    pub fn dataPath(self: *const Panel) []const u8 {
        return self.data_path;
    }

    pub fn syncLayer(_: *Panel, _: anytype, _: []const u8) !void {}

    pub fn saveData(_: *Panel, _: std.mem.Allocator, _: *anyopaque) !?usize {
        return 0;
    }

    pub fn loadData(_: *Panel, _: *anyopaque) !?usize {
        return 0;
    }
};
