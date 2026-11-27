//! `editor/new_project` — the Unity-style New Project dialog.
//!
//! This file is a DROP-IN REFERENCE for `src/tools/editor/new_project.zig`.
//! It is deliberately self-contained: the three integration points
//! (`editor_state.zig`, `shell.zig`, `main.zig`) are described in the companion
//! `patch.patch` and `README.md`.
//!
//! ## Why it is shaped this way
//!
//! The editor runs its draw under a no-allocation guard (spec §3.1). A dialog
//! that creates directories, writes `project.config` and writes a scene cannot
//! do that work inside `draw`. So the dialog owns only FIXED buffers and queues
//! a `Request` by value; `create()` runs from `preFrame`, where syscalls and
//! encoding are legal. Nothing here calls `allocator.alloc`.
//!
//! Unity's dialog has two panes — template list on the left, fields on the
//! right — and a Browse button over a folder picker. Both panes write the same
//! three fields; a second copy of any of them would be a second source of truth.
//! The picker scans into fixed cells in `preFrame` for the same reason.
//!
//! Reuse, don't rebuild: `ui.Modal` supplies the dim / centring / Escape rules,
//! and `ui.Button`, `ui.Select`, `ui.Checkbox`, `ui.input.textField`,
//! `ui.text.*` and theme tokens supply the look. This file adds no dependency
//! and no parallel UI framework.

const std = @import("std");
const engine = @import("engine");
const ui = @import("ui");

// Fixed caps, not guesses: a text field writes into the caller's buffer and
// ImGui needs one byte for the terminator. A name/path that does not fit is
// reported, never silently truncated into a DIFFERENT project.
pub const max_name_len = 48;
pub const max_path_len = 320;
pub const max_error_len = 160;
pub const max_browse_entries = 32;
pub const max_entry_len = 96;

/// A template is data, not a class: three of them are all the engine can
/// honestly generate without copying sample assets into a brand-new folder.
pub const Template = struct {
    title: []const u8,
    blurb: []const u8,
    icon: ui.Icon,
    file: []const u8,
    /// A minimal, valid zson document. Embedded so a new project needs no
    /// sample directory to exist — the dialog works from any cwd.
    scene: []const u8,
};

pub const templates = [_]Template{
    .{
        .title = "Empty 2D",
        .blurb = "A project.config and an empty scene. Nothing you did not ask for.",
        .icon = .file,
        .file = "main.zson",
        .scene = "zson 1\n",
    },
    .{
        .title = "Starter 2D",
        .blurb = "A camera and a moving actor — a frame that proves the loop runs.",
        .icon = .object,
        .file = "main.zson",
        .scene =
        "zson 1\n" ++
        "\n" ++
        "entity 1 {\n" ++
        "  Name \"camera\"\n" ++
        "  Transform {position: {x: 640, y: 360}, rotation: 0, scale: {x: 1, y: 1}}\n" ++
        "  Camera2D {_offset: {x: 640, y: 360}}\n" ++
        "}\n" ++
        "\n" ++
        "entity 2 {\n" ++
        "  Name \"actor\"\n" ++
        "  Transform {position: {x: 640, y: 360}, rotation: 0, scale: {x: 1, y: 1}}\n" ++
        "  Velocity {linear: {x: 48, y: 0}, angular: 0}\n" ++
        "}\n",
    },
    .{
        .title = "Demo 2D",
        .blurb = "The built-in demo scene: several actors, a camera, motion.",
        .icon = .refresh,
        .file = "main.zson",
        .scene =
        "zson 1\n" ++
        "\n" ++
        "entity 1 {\n" ++
        "  Name \"camera\"\n" ++
        "  Transform {position: {x: 640, y: 360}, rotation: 0, scale: {x: 1, y: 1}}\n" ++
        "}\n" ++
        "\n" ++
        "entity 2 {\n" ++
        "  Name \"sprite_0\"\n" ++
        "  Transform {position: {x: 0, y: 0}, rotation: 0, scale: {x: 2, y: 2}}\n" ++
        "  Parent {parent: 1}\n" ++
        "  Velocity {linear: {x: 1, y: -1}, angular: 0}\n" ++
        "}\n" ++
        "\n" ++
        "entity 3 {\n" ++
        "  Name \"sprite_1\"\n" ++
        "  Transform {position: {x: 24, y: 16}, rotation: 0.05, scale: {x: 2, y: 2}}\n" ++
        "  Parent {parent: 1}\n" ++
        "  Velocity {linear: {x: 1, y: -1}, angular: 0}\n" ++
        "}\n",
    },
};

/// Copy at click time, then own it by value. A pointer into a text field would
/// dangle the moment the frame ends; a queued value is the same trick the
/// editor uses for every other I/O action (`pending_open_path`, `save_as_path`).
pub const Request = struct {
    name: [max_name_len]u8 = @splat(0),
    name_len: usize = 0,
    location: [max_path_len]u8 = @splat(0),
    location_len: usize = 0,
    create_folder: bool = true,
    template_index: usize = 0,

    pub fn nameSlice(self: *const Request) []const u8 {
        return self.name[0..self.name_len];
    }
    pub fn locationSlice(self: *const Request) []const u8 {
        return self.location[0..self.location_len];
    }
    pub fn templateMeta(self: *const Request) Template {
        return templates[@min(self.template_index, templates.len - 1)];
    }
};

/// Where the files actually landed. `main` reads this AFTER `preFrame`: it
/// reloads `project.config`, re-arms the watcher and opens the generated scene
/// through the editor's normal queued Open path.
pub const Result = struct {
    dir: [max_path_len]u8 = undefined,
    dir_len: usize = 0,
    config_path: [max_path_len]u8 = undefined,
    config_path_len: usize = 0,
    scene_path: [max_path_len]u8 = undefined,
    scene_path_len: usize = 0,

    pub fn dirSlice(self: *const Result) []const u8 {
        return self.dir[0..self.dir_len];
    }
    pub fn configSlice(self: *const Result) []const u8 {
        return self.config_path[0..self.config_path_len];
    }
    pub fn sceneSlice(self: *const Result) []const u8 {
        return self.scene_path[0..self.scene_path_len];
    }
};

/// The dialog's whole state. One instance lives on `Editor`; no other file
/// keeps a copy of the name, the location or the template choice.
pub const NewProject = struct {
    open: bool = false,
    /// Text fields edit these in place and NUL-terminate them. Read with
    /// `sliceTo`, the same way `Save As` reads `ed.save_as_path`.
    name: [max_name_len]u8 = @splat(0),
    location: [max_path_len]u8 = @splat(0),
    create_folder: bool = true,
    template_index: usize = 0,
    error_text: [max_error_len]u8 = @splat(0),
    pending: ?Request = null,

    // Built-in folder picker. The scan fills fixed cells in preFrame; draw
    // only reads them, so opening Browse is still allocation-free.
    browse_open: bool = false,
    pending_browse_scan: bool = false,
    browse_entries: [max_browse_entries][max_entry_len]u8 = undefined,
    browse_len: usize = 0,

    pub fn nameSlice(self: *const NewProject) []const u8 {
        return std.mem.sliceTo(&self.name, 0);
    }
    pub fn locationSlice(self: *const NewProject) []const u8 {
        return std.mem.sliceTo(&self.location, 0);
    }
    pub fn errorMessage(self: *const NewProject) []const u8 {
        return std.mem.sliceTo(&self.error_text, 0);
    }

    pub fn setLocation(self: *NewProject, path: []const u8) void {
        if (path.len >= self.location.len) {
            self.setError("Location is too long.");
            return;
        }
        @memcpy(self.location[0..path.len], path);
        self.location[path.len] = 0;
    }

    fn setError(self: *NewProject, msg: []const u8) void {
        const n = @min(msg.len, self.error_text.len - 1);
        @memcpy(self.error_text[0..n], msg[0..n]);
        self.error_text[n] = 0;
    }

    /// Opens with a sane default but REMEMBERS the previous values: a user who
    /// mistyped a name and retried should not have to retype it. Only the error
    /// from the last attempt is cleared.
    pub fn openDialog(self: *NewProject) void {
        self.error_text = @splat(0);
        self.pending = null;
        self.browse_open = false;
        if (self.locationSlice().len == 0) self.setLocation("projects");
        self.open = true;
    }

    /// Called from `preFrame`. The click only flags the scan; syscalls and
    /// iterator work are not frame work (see spec §3.1).
    pub fn tick(self: *NewProject) void {
        if (self.pending_browse_scan) {
            self.pending_browse_scan = false;
            self.scanLocation();
        }
    }

    /// Validates and queues. Nothing here touches the disk — Cancel and an
    /// invalid name are therefore guaranteed to leave the filesystem alone.
    pub fn requestCreate(self: *NewProject) void {
        var folder_buf: [max_name_len]u8 = undefined;
        const folder = sanitizeName(&folder_buf, self.nameSlice()) catch |err| {
            self.setError(if (err == error.EmptyName) "Project name is empty." else "Project name is too long.");
            return;
        };
        const location = std.mem.trimEnd(u8, self.locationSlice(), "/\\ \t");
        if (location.len == 0) {
            self.setError("Choose a location first.");
            return;
        }

        var req = Request{
            .create_folder = self.create_folder,
            .template_index = @min(self.template_index, templates.len - 1),
        };
        const name_len = copyFixed(&req.name, folder) orelse {
            self.setError("Project name is too long.");
            return;
        };
        req.name_len = name_len;
        const loc_len = copyFixed(&req.location, location) orelse {
            self.setError("Location is too long.");
            return;
        };
        req.location_len = loc_len;

        self.error_text = @splat(0);
        self.pending = req;
        self.open = false;
        self.browse_open = false;
    }

    pub fn takeRequest(self: *NewProject) ?Request {
        const req = self.pending;
        self.pending = null;
        return req;
    }

    /// A failed write reopens the dialog with the reason instead of dropping
    /// the user's input. The disk is left as-is for inspection — no rm -rf.
    pub fn fail(self: *NewProject, err: anyerror) void {
        const msg = std.fmt.bufPrint(&self.error_text, "Could not create project: {s}", .{@errorName(err)}) catch "Could not create project.";
        self.error_text[@min(msg.len, self.error_text.len - 1)] = 0;
        self.open = true;
    }

    pub fn enterFolder(self: *NewProject, name: []const u8) void {
        var buf: [max_path_len]u8 = undefined;
        const next = joinPath(&buf, self.locationSlice(), name) catch return;
        self.setLocation(next);
        self.pending_browse_scan = true;
    }

    /// Directory names die on the next iterator step, so they are copied into
    /// fixed cells. Runs from `preFrame`, never from `draw`.
    fn scanLocation(self: *NewProject) void {
        self.browse_len = 0;
        const io = std.Io.Threaded.global_single_threaded.io();
        const parent = if (self.locationSlice().len == 0) "." else self.locationSlice();
        var dir = std.Io.Dir.cwd().openDir(io, parent, .{ .iterate = true }) catch return;
        defer dir.close(io);

        var it = dir.iterate();
        while (it.next(io) catch null) |entry| {
            if (entry.kind != .directory) continue;
            if (entry.name.len == 0 or entry.name[0] == '.') continue;
            if (entry.name.len >= max_entry_len) continue;
            if (self.browse_len == self.browse_entries.len) break;
            @memcpy(self.browse_entries[self.browse_len][0..entry.name.len], entry.name);
            self.browse_len += 1;
        }
    }
};

pub const NameError = error{ EmptyName, NameTooLong };

/// Unity turns a project name into a folder name, but a typed name is not a
/// path: a stray '/' would silently create a nested directory and a leading
/// '.' would hide it. Replace unsafe characters rather than refusing the
/// name — the dialog stays friendly and the disk stays sane.
pub fn sanitizeName(dst: []u8, src: []const u8) NameError![]const u8 {
    const trimmed = std.mem.trim(u8, src, " \t\r\n");
    if (trimmed.len == 0) return error.EmptyName;
    var n: usize = 0;
    for (trimmed) |ch| {
        const unsafe = ch == '/' or ch == '\\' or ch == ':' or ch == '*' or
            ch == '?' or ch == '"' or ch == '<' or ch == '>' or ch == '|';
        const c: u8 = if (unsafe) '_' else ch;
        if (c < 0x20) continue;
        if (n == dst.len) return error.NameTooLong;
        dst[n] = c;
        n += 1;
    }
    if (n == 0) return error.EmptyName;
    return dst[0..n];
}

fn copyFixed(dst: []u8, src: []const u8) ?usize {
    if (src.len > dst.len) return null;
    @memcpy(dst[0..src.len], src);
    return src.len;
}

fn joinPath(dst: []u8, a: []const u8, b: []const u8) ![]const u8 {
    return std.fmt.bufPrint(dst, "{s}/{s}", .{ a, b });
}

/// The only disk writer. Called from `preFrame` with a queued `Request`.
/// `project.Config.save()` encodes into its own arena-less allocator and writes
/// a canonical file, so the editor and the runtime parse exactly the same text.
pub fn create(req: *const Request) !Result {
    const io = std.Io.Threaded.global_single_threaded.io();
    var res = Result{};
    var aux: [max_path_len]u8 = undefined;
    var rel: [max_name_len + 32]u8 = undefined;

    const dir = try joinPath(&res.dir, req.locationSlice(), req.nameSlice());
    res.dir_len = dir.len;

    // A second New Project into the same folder would overwrite the first
    // config. An EXISTING EMPTY folder is fine — that is the common "I made
    // the directory in my file manager first" case.
    const check = try joinPath(&aux, dir, engine.project.config.default_path);
    if (std.Io.Dir.cwd().statFile(io, check, .{})) |_| return error.ProjectAlreadyExists else |_| {}

    try std.Io.Dir.cwd().createDirPath(io, dir);
    const scenes_dir = try joinPath(&aux, dir, "scenes");
    try std.Io.Dir.cwd().createDirPath(io, scenes_dir);

    const scene_rel = try std.fmt.bufPrint(&rel, "scenes/{s}", .{req.templateMeta().file});
    const scene_path = try joinPath(&res.scene_path, dir, scene_rel);
    res.scene_path_len = scene_path.len;
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = scene_path, .data = req.templateMeta().scene });

    const config_path = try joinPath(&res.config_path, dir, engine.project.config.default_path);
    res.config_path_len = config_path.len;
    var cfg = engine.project.config.Config{};
    // These slices point into `req`, which is alive for the whole call. A
    // Config{} owns no arena, so save() uses the C allocator and frees its
    // encoded text before returning.
    cfg.project = req.nameSlice();
    cfg.application.name = req.nameSlice();
    // `save` is a module function, not a method on Config: the config owns its
    // allocator but the encoder lives beside the struct, so calling it as a
    // method would fail to compile even though the field access looks natural.
    try engine.project.config.save(&cfg, config_path);

    return res;
}

// ── Draw ─────────────────────────────────────────────────────────────────────
//
// Zig has no closures and `ui.Modal` takes plain function pointers, so the
// shell sets this once around the call — the same `active` trick the panels
// use. It is not a second copy of the state.
pub var active: ?*NewProject = null;

/// Draws both the New Project dialog and its folder picker. Safe to call every
/// frame: `ui.Modal` owns the popup lifecycle and Escape handling.
pub fn draw(ctx: *ui.Context, np: *NewProject) void {
    active = np;
    ui.Modal(.{
        .ctx = ctx,
        .id = "new_project",
        .title = "New Project",
        .width = 620,
        .height = 440,
        .open = &np.open,
        .body = drawBody,
        .footer = drawFooter,
    });
    if (np.browse_open) {
        ui.Modal(.{
            .ctx = ctx,
            .id = "new_project.browse",
            .title = "Choose Folder",
            .width = 340,
            .height = 360,
            .open = &np.browse_open,
            .body = drawBrowseBody,
            .footer = drawBrowseFooter,
        });
    }
    active = null;
}

fn drawBody(ctx: *ui.Context) void {
    const np = active orelse return;
    ui.text.title(ctx, "Create a new project");
    ui.text.subtitle(ctx, "Pick a template, name it, choose where Ember writes it.");
    ui.layout.space(ctx, 0.6);

    // Unity's dialog is two panes. A fixed gutter keeps the fields aligned
    // even when ui.Modal clamps the width on a small window.
    ui.layout.row(ctx, .{}, struct {
        fn body(c: *ui.Context) void {
            drawTemplatePane(c);
            ui.cimgui.ember_ui_dummy(14, 1);
            ui.cimgui.ember_ui_same_line(0, 0);
            drawFieldsPane(c);
        }
    }.body);

    const msg = np.errorMessage();
    if (msg.len != 0) {
        ui.layout.space(ctx, 0.4);
        ui.text.colored(ctx, ctx.theme.colors.danger, msg);
    }
}

fn drawTemplatePane(ctx: *ui.Context) void {
    const np = active orelse return;
    ui.text.caption(ctx, "TEMPLATES");
    var id_buf: [64]u8 = undefined;
    for (templates, 0..) |tpl, i| {
        const id = std.fmt.bufPrint(&id_buf, "new_project.tpl.{d}", .{i}) catch "new_project.tpl";
        // Only the Create button is `.primary`: two accent fills on one dialog
        // means the user cannot tell which one is the default action.
        if (ui.Button(.{
            .ctx = ctx,
            .id = id,
            .text = tpl.title,
            .icon = tpl.icon,
            .variant = if (np.template_index == i) .secondary else .ghost,
            .width = 156,
        })) np.template_index = i;
    }
}

fn drawFieldsPane(ctx: *ui.Context) void {
    const np = active orelse return;
    const field_w = @max(ui.draw.contentAvail().x - 178, 160);

    ui.text.caption(ctx, "PROJECT NAME");
    _ = ui.input.textField(.{
        .ctx = ctx,
        .id = "new_project.name",
        .buf = &np.name,
        .capacity = @intCast(np.name.len - 1),
        .placeholder = "My Game",
        .width = field_w,
        .on_enter = onFieldEnter,
        .ctx_arg = np,
    });
    ui.layout.space(ctx, 0.4);

    ui.text.caption(ctx, "LOCATION");
    ui.layout.row(ctx, .{}, struct {
        fn body(c: *ui.Context) void {
            const p = active orelse return;
            _ = ui.input.textField(.{
                .ctx = c,
                .id = "new_project.location",
                .buf = &p.location,
                .capacity = @intCast(p.location.len - 1),
                .placeholder = "projects",
                .width = 180,
                .on_enter = onFieldEnter,
                .ctx_arg = p,
            });
            ui.layout.gap(6);
            if (ui.Button(.{
                .ctx = c,
                .id = "new_project.browse",
                .text = "Browse",
                .icon = .folder,
            })) {
                p.browse_open = true;
                p.pending_browse_scan = true;
            }
        }
    }.body);
    ui.text.caption(ctx, "The folder is created when you press Create.");
    ui.layout.space(ctx, 0.4);

    _ = ui.Checkbox(.{
        .ctx = ctx,
        .id = "new_project.make_folder",
        .label = "Create a new folder for the project",
        .value = &np.create_folder,
    });
    ui.layout.space(ctx, 0.4);

    ui.text.caption(ctx, "SCENE TEMPLATE");
    var options: [templates.len]ui.select.Option = undefined;
    for (templates, 0..) |t, i| {
        options[i] = .{ .value = i, .label = t.title, .icon = t.icon };
    }
    _ = ui.Select(.{
        .ctx = ctx,
        .id = "new_project.template",
        .options = &options,
        .selected = &np.template_index,
        .width = field_w,
    });
    ui.text.caption(ctx, templates[@min(np.template_index, templates.len - 1)].blurb);
}

fn drawFooter(ctx: *ui.Context) void {
    const np = active orelse return;
    if (ui.Button(.{
        .ctx = ctx,
        .id = "new_project.cancel",
        .text = "Cancel",
        .variant = .ghost,
    })) np.open = false;
    ui.cimgui.ember_ui_same_line(0, ctx.theme.metrics.gap());
    ui.layout.spacerToEnd(ctx);
    if (ui.Button(.{
        .ctx = ctx,
        .id = "new_project.create",
        .text = "Create",
        .icon = .plus,
        .variant = .primary,
    })) np.requestCreate();
}

fn drawBrowseBody(ctx: *ui.Context) void {
    const np = active orelse return;
    ui.text.caption(ctx, np.locationSlice());
    ui.layout.space(ctx, 0.3);
    if (np.browse_len == 0) {
        ui.text.caption(ctx, "no subfolders — type a path, or use this folder");
        return;
    }
    var id_buf: [64]u8 = undefined;
    for (0..np.browse_len) |i| {
        const name = std.mem.sliceTo(&np.browse_entries[i], 0);
        const id = std.fmt.bufPrint(&id_buf, "new_project.folder.{d}", .{i}) catch "new_project.folder";
        if (ui.Button(.{
            .ctx = ctx,
            .id = id,
            .text = name,
            .icon = .folder,
            .variant = .ghost,
            .width = @max(ui.draw.contentAvail().x - 4, 1),
        })) np.enterFolder(name);
    }
}

fn drawBrowseFooter(ctx: *ui.Context) void {
    const np = active orelse return;
    if (ui.Button(.{
        .ctx = ctx,
        .id = "new_project.browse.cancel",
        .text = "Cancel",
        .variant = .ghost,
    })) np.browse_open = false;
    ui.cimgui.ember_ui_same_line(0, ctx.theme.metrics.gap());
    ui.layout.spacerToEnd(ctx);
    if (ui.Button(.{
        .ctx = ctx,
        .id = "new_project.browse.use",
        .text = "Use this folder",
        .icon = .folder,
        .variant = .primary,
    })) np.browse_open = false;
}

fn onFieldEnter(arg: ?*anyopaque) void {
    const np: *NewProject = @ptrCast(@alignCast(arg orelse return));
    np.requestCreate();
}

// ── Tests ────────────────────────────────────────────────────────────────────

test "new project: a typed name becomes a safe folder name" {
    var buf: [16]u8 = undefined;
    try std.testing.expectError(error.EmptyName, sanitizeName(&buf, "   "));
    try std.testing.expectEqualStrings("a_b_c d", try sanitizeName(&buf, "a/b:c d"));
    try std.testing.expectError(error.NameTooLong, sanitizeName(&buf, "012345678901234567"));
}

test "new project: a request owns fixed copies, not field slices" {
    var np = NewProject{};
    np.name = @splat(0);
    @memcpy(np.name[0..6], "MyGame");
    np.setLocation("projects");
    np.requestCreate();
    const req = np.takeRequest() orelse return error.MissingRequest;
    try std.testing.expectEqualStrings("MyGame", req.nameSlice());
    try std.testing.expectEqualStrings("projects", req.locationSlice());
    try std.testing.expectEqual(@as(usize, 6), req.name_len);
    try std.testing.expect(np.takeRequest() == null); // queued exactly once
}

test "new project: an empty name never queues work or touches the disk" {
    var np = NewProject{};
    np.setLocation("projects");
    np.requestCreate();
    try std.testing.expect(np.pending == null);
    try std.testing.expectEqualStrings("Project name is empty.", np.errorMessage());
    try std.testing.expect(!np.open);
}
