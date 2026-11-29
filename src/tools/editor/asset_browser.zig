//! Data-only asset browser state for the RmlUI editor.

const std = @import("std");

pub const AssetBrowser = struct {
    want_refresh: bool = false,
    path: []const u8 = "assets",

    editor: ?*anyopaque = null,

    pub fn init(_: std.mem.Allocator) AssetBrowser { return .{}; }
    pub fn deinit(_: *AssetBrowser) void {}
    pub fn refresh(self: *AssetBrowser) void {
        self.want_refresh = false;
    }
};
