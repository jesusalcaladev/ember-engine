//! Data-only New Project flow for the RmlUI editor. The document's buttons
//! drive these flags; the actual file creation stays on the engine side.
const std = @import("std");

pub const Request = struct { name: []const u8 = "My Game", dir: []const u8 = "projects" };
pub const Result = struct {
    dir: [256]u8 = @splat(0),
    dir_len: usize = 0,
    config: [256]u8 = @splat(0),
    config_len: usize = 0,
    scene: [256]u8 = @splat(0),
    scene_len: usize = 0,

    pub fn dirSlice(self: *const Result) []const u8 { return self.dir[0..self.dir_len]; }
    pub fn configSlice(self: *const Result) []const u8 { return self.config[0..self.config_len]; }
    pub fn sceneSlice(self: *const Result) []const u8 { return self.scene[0..self.scene_len]; }
};

pub const NewProject = struct {
    open: bool = false,
    request: Request = .{},
    error_text: [128]u8 = @splat(0),

    pub fn openDialog(self: *NewProject) void { self.open = true; }
    pub fn tick(_: *NewProject) void {}
    pub fn takeRequest(self: *NewProject) ?Request {
        if (!self.open) return null;
        self.open = false;
        return self.request;
    }
    pub fn fail(self: *NewProject, err: anyerror) void {
        const text = @errorName(err);
        const n = @min(text.len, self.error_text.len);
        @memcpy(self.error_text[0..n], text[0..n]);
    }
};

pub fn create(_: *const Request) !Result {
    return error.ProjectCreationUnavailable;
}
