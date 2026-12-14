//! Data-only New Project flow for the RmlUI editor. The document's buttons
//! drive these flags; the actual file creation stays on the engine side.
const std = @import("std");
const engine = @import("engine");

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
    /// Set only by the dialog's Create button: opening the dialog must
    /// never create anything (preFrame polls takeRequest every frame).
    submitted: bool = false,
    request: Request = .{},
    error_text: [128]u8 = @splat(0),

    pub fn openDialog(self: *NewProject) void {
        self.open = true;
        self.submitted = false;
        self.error_text = @splat(0);
    }
    pub fn submit(self: *NewProject, req: Request) void {
        self.request = req;
        self.submitted = true;
    }
    pub fn cancel(self: *NewProject) void {
        self.open = false;
        self.submitted = false;
    }
    pub fn tick(_: *NewProject) void {}
    pub fn takeRequest(self: *NewProject) ?Request {
        if (!self.open or !self.submitted) return null;
        self.open = false;
        self.submitted = false;
        return self.request;
    }
    pub fn fail(self: *NewProject, err: anyerror) void {
        const text = @errorName(err);
        const n = @min(text.len, self.error_text.len);
        @memcpy(self.error_text[0..n], text[0..n]);
    }
};

/// Writes the project scaffold (see `engine.project.create`) and returns
/// the cwd-relative paths `main` switches to. Runs in preFrame: it writes
/// files and encodes the config, neither of which may happen in-frame.
pub fn create(io: std.Io, req: *const Request) !Result {
    const created = try engine.project.create.scaffold(io, req.dir, req.name);
    var result: Result = .{};
    try copyPath(&result.dir, &result.dir_len, created.dirSlice());
    try copyPath(&result.config, &result.config_len, created.configSlice());
    try copyPath(&result.scene, &result.scene_len, created.sceneSlice());
    return result;
}

fn copyPath(dst: []u8, len: *usize, src: []const u8) !void {
    if (src.len >= dst.len) return error.PathTooLong;
    @memcpy(dst[0..src.len], src);
    len.* = src.len;
}

/// Resolves an existing project directory to the switch Result `main`
/// consumes: config at `<root>/project.config`, scene = scenes/main.zson,
/// else main.zson/game.zson in the root, else the first .zson found there.
pub fn resolveOpen(io: std.Io, root: []const u8) !Result {
    var result: Result = .{};
    var buf: [512]u8 = undefined;
    const cfg = try joinBuf(&buf, root, "project.config");
    if (!fileExists(io, cfg)) return error.NotAProject;
    try copyPath(&result.dir, &result.dir_len, root);
    try copyPath(&result.config, &result.config_len, cfg);

    const scene_candidates = [_][]const u8{ "scenes/main.zson", "main.zson", "game.zson" };
    for (scene_candidates) |cand| {
        const p = try joinBuf(&buf, root, cand);
        if (fileExists(io, p)) {
            try copyPath(&result.scene, &result.scene_len, p);
            return result;
        }
    }
    var dir = std.Io.Dir.cwd().openDir(io, root, .{ .iterate = true }) catch return error.NoScene;
    defer dir.close(io);
    var it = dir.iterate();
    while (it.next(io) catch null) |entry| {
        if (entry.kind != .file) continue;
        if (!std.mem.endsWith(u8, entry.name, ".zson")) continue;
        const p = try joinBuf(&buf, root, entry.name);
        try copyPath(&result.scene, &result.scene_len, p);
        return result;
    }
    return error.NoScene;
}

fn fileExists(io: std.Io, path: []const u8) bool {
    const f = std.Io.Dir.cwd().openFile(io, path, .{}) catch return false;
    f.close(io);
    return true;
}

fn joinBuf(buf: []u8, a: []const u8, b: []const u8) ![]const u8 {
    if (a.len == 0 or std.mem.eql(u8, a, ".")) return std.fmt.bufPrint(buf, "{s}", .{b}) catch error.PathTooLong;
    return std.fmt.bufPrint(buf, "{s}/{s}", .{ a, b }) catch error.PathTooLong;
}
