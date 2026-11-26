//! The asset browser — a real filesystem view of the project's assets.
//!
//! ## Why the filesystem and not the AssetManager
//!
//! `assets.AssetManager` is a *loaded-asset* cache: it knows what the running
//! game has pulled in, keyed by handle. An asset browser has to show what is on
//! DISK — including the file the artist saved ninety seconds ago and nothing has
//! imported yet. Those are different questions, and answering the first one with
//! the second is how an editor ends up with an asset browser that cannot see a
//! new file until the game reloads.
//!
//! So this walks a directory with `std.Io.Dir`, and the M6 importer will later
//! hang thumbnails and GUIDs off the same listing.
//!
//! ## The frame rule
//!
//! Scanning allocates (the names are owned, because a `Dir.Entry`'s name is only
//! valid until the iterator advances). Scanning therefore happens in
//! `refresh()`, which the editor calls OUTSIDE the allocation-guarded frame;
//! `draw()` only reads the cached list. A navigation click inside the frame just
//! writes the new path and sets `want_refresh`, so the work still lands on the
//! safe side of the guard.

const std = @import("std");
const ui = @import("ui");
const cimgui = ui.cimgui;
const fmt_compat = @import("fmt_compat");

const ed_mod = @import("editor_state.zig");

/// Extensions the browser treats as assets. Anything else is still shown when
/// `show_all` is on — the list is a filter, not a permission system.
const asset_extensions = [_][]const u8{
    "png",  "jpg",  "jpeg", "bmp",  "tga", "webp", "gif",
    "wav",  "ogg",  "mp3",  "flac", "lua",  "zson", "anim",
    "ttf",  "otf",  "json", "config", "atlas", "wgsl",
};

pub const AssetBrowser = struct {
    pub const Entry = struct {
        name: []u8,
        is_dir: bool,
    };

    allocator: std.mem.Allocator,

    entries: std.ArrayListUnmanaged(Entry) = .empty,
    /// The directory being shown. A buffer and not a slice: navigating must not
    /// allocate, because the click that navigates happens inside the frame.
    path: [512]u8 = undefined,
    path_len: usize = 0,
    selected: usize = 0,
    /// Set by anything that changes the directory; drained by `refresh`.
    want_refresh: bool = true,
    /// True once a scan has completed, so "empty because it failed" and "empty
    /// because it is still loading" are different pictures.
    scanned: bool = false,
    show_all: bool = false,
    /// Column the file list is sorted by, and its direction. Sorting is a view
    /// setting over the CACHED entries: it never walks the filesystem again.
    sort_by: enum { name, type } = .name,
    sort_asc: bool = true,
    /// Row the context menu was opened on.
    context_index: usize = 0,
    /// Unity's Project panel has both a list and a thumbnail grid. One flag,
    /// no new data: both views walk the same `entries` and share activation.
    grid_view: bool = false,
    /// The owning editor, set once in `Editor.init`. It is what makes the
    /// browser CONNECTED rather than a read-only listing: a double click on a
    /// `.zson` opens that scene through the editor's queued Open act.
    editor: ?*@import("editor_state.zig").Editor = null,
    /// Human-readable result of the last scan (or its failure).
    status: [160]u8 = undefined,
    status_len: usize = 0,
    /// Search is a view filter, not a scan: changing it never touches the
    /// cached entries, so it costs no I/O and no allocations in the frame.
    filter_buf: [128]u8 = @as([128]u8, @splat(0)),

    pub fn init(allocator: std.mem.Allocator) AssetBrowser {
        var b = AssetBrowser{ .allocator = allocator };
        // The first directory that exists wins. `assets` is the M6 layout;
        // `samples` is what this repository ships; `.` is the honest fallback
        // for a project that has neither yet.
        const candidates = [_][]const u8{ "assets", "samples", "." };
        for (candidates) |c| {
            if (dirExists(c)) {
                b.setPath(c);
                break;
            }
        }
        if (b.path_len == 0) b.setPath(".");
        return b;
    }

    pub fn deinit(self: *AssetBrowser) void {
        self.freeEntries();
        self.entries.deinit(self.allocator);
        self.* = undefined;
    }

    fn freeEntries(self: *AssetBrowser) void {
        for (self.entries.items) |e| self.allocator.free(e.name);
        self.entries.clearRetainingCapacity();
    }

    pub fn pathSlice(self: *const AssetBrowser) []const u8 {
        return self.path[0..self.path_len];
    }

    pub fn statusSlice(self: *const AssetBrowser) []const u8 {
        return self.status[0..self.status_len];
    }

    fn setPath(self: *AssetBrowser, p: []const u8) void {
        const n = @min(p.len, self.path.len);
        @memcpy(self.path[0..n], p[0..n]);
        self.path_len = n;
        self.want_refresh = true;
    }

    fn setStatus(self: *AssetBrowser, comptime fmt: []const u8, args: anytype) void {
        const s = std.fmt.bufPrint(&self.status, fmt, args) catch blk: {
            self.status[0] = '?';
            break :blk self.status[0..1];
        };
        self.status_len = s.len;
    }

    /// Navigates into a subdirectory of the current path.
    fn pushPath(self: *AssetBrowser, name: []const u8) void {
        var buf: [512]u8 = undefined;
        const joined = std.fmt.bufPrint(&buf, "{s}/{s}", .{ self.pathSlice(), name }) catch return;
        self.setPath(joined);
    }

    /// Navigates to the parent of the current path. `..` is computed by
    /// trimming the last component rather than by joining "..": the browser
    /// shows a path the user can read, and "/a/b/.." is not that.
    fn popPath(self: *AssetBrowser) void {
        const p = self.pathSlice();
        if (std.mem.lastIndexOfScalar(u8, p, '/')) |cut| {
            if (cut == 0) return self.setPath("/");
            return self.setPath(p[0..cut]);
        }
        // A bare name ("samples"): the parent is the current directory.
        self.setPath(".");
    }

    pub fn selectedName(self: *const AssetBrowser) []const u8 {
        if (self.selected >= self.entries.items.len) return "";
        return self.entries.items[self.selected].name;
    }

    // ── Scanning (OUTSIDE the frame) ────────────────────────────────────────

    pub fn refresh(self: *AssetBrowser) void {
        self.want_refresh = false;
        self.freeEntries();
        self.selected = 0;

        const io = std.Io.Threaded.global_single_threaded.io();
        var dir = std.Io.Dir.cwd().openDir(io, self.pathSlice(), .{ .iterate = true }) catch |err| {
            self.scanned = true;
            self.setStatus("cannot open '{s}': {s}", .{ self.pathSlice(), @errorName(err) });
            return;
        };
        defer dir.close(io);

        var it = dir.iterate();
        var dirs: usize = 0;
        var files: usize = 0;
        while (it.next(io) catch null) |entry| {
            if (entry.name.len == 0) continue;
            if (entry.name[0] == '.') continue; // dotfiles are not assets
            const is_dir = entry.kind == .directory;
            if (!is_dir and !self.show_all and !isAsset(entry.name)) continue;

            // `entry.name` dies on the next `next`, so the copy is not
            // optional — and it is why this runs outside the frame.
            const name = self.allocator.dupe(u8, entry.name) catch return;
            self.entries.append(self.allocator, .{ .name = name, .is_dir = is_dir }) catch {
                self.allocator.free(name);
                return;
            };
            if (is_dir) dirs += 1 else files += 1;
        }

        std.mem.sort(Entry, self.entries.items, self, lessBy);
        self.scanned = true;
        self.setStatus("{d} dirs, {d} files in {s}", .{ dirs, files, self.pathSlice() });
    }

    /// Directories first, then the selected column. A descending sort never
    /// moves folders below files: that convention is the one thing a file
    /// browser cannot change without feeling broken.
    fn lessBy(self: *const AssetBrowser, a: Entry, b: Entry) bool {
        if (a.is_dir != b.is_dir) return a.is_dir;
        const ak = if (self.sort_by == .type) extensionOf(a.name) else a.name;
        const bk = if (self.sort_by == .type) extensionOf(b.name) else b.name;
        var order = std.mem.order(u8, ak, bk);
        if (order == .eq and self.sort_by == .type) order = std.mem.order(u8, a.name, b.name);
        return if (self.sort_asc) order == .lt else order == .gt;
    }

    // ── Drawing (INSIDE the frame) ──────────────────────────────────────────

    /// Published for the scroll body, which is a function pointer and so cannot
    /// close over the editor's state. See the shell for why Zig's lack of
    /// closures makes this the shape every panel takes.
    pub var drawing: ?*AssetBrowser = null;

    /// The view filter is a method so every call site reads the same way, and
    /// the implementation lives in the free function below.
    fn matchesFilter(self: *const AssetBrowser, name: []const u8) bool {
        return filterMatches(self, name);
    }

    fn scrollBody(ctx: *ui.Context) void {
        const self = drawing.?;
        if (self.entries.items.len > 0) {
            var visible: usize = 0;
            for (self.entries.items) |entry| {
                if (self.matchesFilter(entry.name)) visible += 1;
            }
            if (visible == 0) {
                ui.text.caption(ctx, "no matching assets — clear the search");
                return;
            }
        }
        if (self.grid_view) self.drawGrid(ctx) else self.drawRows(ctx);
    }

    /// Double-click means OPEN. A `.lua` that only got selected was a browser
    /// that lied about its most obvious gesture: scripts are the one file type
    /// this editor has a real editor for, and they did nothing.
    fn openEntry(self: *AssetBrowser, entry: Entry) void {
        const ext = extensionOf(entry.name);
        if (!std.ascii.eqlIgnoreCase(ext, "zson") and !std.ascii.eqlIgnoreCase(ext, "lua")) return;
        if (self.editor) |ed| {
            var buf: [600]u8 = undefined;
            const path = std.fmt.bufPrint(&buf, "{s}/{s}", .{ self.pathSlice(), entry.name }) catch entry.name;
            if (std.ascii.eqlIgnoreCase(ext, "zson")) {
                ed.openFile(path);
            } else {
                ed.requestOpenDocument(path);
                ed.workspace = .script;
            }
        }
    }

    /// One activation path for both views: a directory navigates, a scene or
    /// script opens, everything else is just selected (and can be spawned if
    /// it is an image).
    fn activate(self: *AssetBrowser, index: usize) void {
        if (index >= self.entries.items.len) return;
        self.selected = index;
        const entry = self.entries.items[index];
        if (entry.is_dir) {
            self.pushPath(entry.name);
        } else {
            self.openEntry(entry);
        }
    }

    fn drawGrid(self: *AssetBrowser, ctx: *ui.Context) void {
        if (self.entries.items.len == 0) {
            ui.text.caption(ctx, if (self.scanned) "empty" else "scanning…");
            return;
        }
        // Thumbnails need room to be thumbnails. The old 92×50 cells were
        // toolbar chips with a filename — you could not tell a sprite from a
        // scene without reading the label, which defeats the point of a grid.
        const cell_w: f32 = 116;
        const cell_h: f32 = 92;
        const gap = ctx.theme.metrics.gap();
        var id_buf: [640]u8 = undefined;
        for (self.entries.items, 0..) |entry, i| {
            if (!self.matchesFilter(entry.name)) continue;
            // Wrap by reserving a full-width dummy when the next cell would
            // not fit. ImGui has no flow layout; this is the one-line version.
            if (ui.draw.contentAvail().x < cell_w + gap) {
                ui.cimgui.ember_ui_dummy(@max(ui.draw.contentAvail().x, 1), 1);
            }
            var name_buf: [28]u8 = undefined;
            const name = if (entry.name.len > 17)
                std.fmt.bufPrint(&name_buf, "{s}…", .{entry.name[0..16]}) catch entry.name
            else
                entry.name;
            if (ui.Button(.{
                .ctx = ctx,
                .id = std.fmt.bufPrint(&id_buf, "ab.grid.{s}", .{entry.name}) catch "ab.grid.item",
                .text = name,
                .icon = if (entry.is_dir) .folder else .file,
                .variant = if (self.selected == i) .primary else .secondary,
                .width = cell_w,
                .height = cell_h,
                .tooltip = entry.name,
            })) self.activate(i);
            ui.cimgui.ember_ui_same_line(0, gap);
        }
    }

    pub fn drawRows(self: *AssetBrowser, ctx: *ui.Context) void {
        if (self.entries.items.len == 0) {
            ui.text.caption(ctx, if (self.scanned) "empty" else "scanning…");
            return;
        }
        var path_buf: [640]u8 = undefined;
        for (self.entries.items, 0..) |entry, i| {
            if (!self.matchesFilter(entry.name)) continue;
            const dot: ?ui.Rgba = if (entry.is_dir) null else extensionColor(ctx, entry.name);
            // Files are drag sources: the payload is the path relative to the
            // cwd, the same one `AssetManager.getOrLoad` takes. Directories
            // navigate, they do not drag.
            const src: ?ui.list.DragSrc = if (entry.is_dir) null else blk: {
                const j = fmt_compat.bufPrintZ(&path_buf, "{s}/{s}", .{ self.pathSlice(), entry.name }) catch break :blk null;
                break :blk .{
                    .kind = ed_mod.drag_kinds.file,
                    .data = path_buf[0 .. j.len + 1],
                    .preview = entry.name,
                };
            };
            const r = ui.list.row(
                .{
                    .id = entry.name,
                    .label = entry.name,
                    .icon = if (entry.is_dir) .folder else .file,
                    .trailing = if (entry.is_dir) "" else extensionOf(entry.name),
                    .dot = dot,
                    .selected = self.selected == i,
                    .drag = src,
                },
                .{ .ctx = ctx },
            );
            if (cimgui.ember_ui_is_item_clicked(@intFromEnum(cimgui.MouseButton.Right)) != 0) {
                self.selected = i;
                self.context_index = i;
                _ = cimgui.ember_ui_open_popup(cimgui.text("ab.context"));
            }
            if (r.clicked) {
                self.selected = i;
                if (entry.is_dir) self.pushPath(entry.name);
            }
            if (r.activated) {
                if (entry.is_dir) {
                    self.pushPath(entry.name);
                } else {
                    self.openEntry(entry);
                }
            }
        }
    }

    /// The right-click menu on a file row. Every action here uses the same
    /// entry the selection points at, so the menu can never act on a different
    /// row than the one it was opened on.
    fn drawContextMenu(self: *AssetBrowser, ctx: *ui.Context) void {
        _ = ctx;
        if (cimgui.ember_ui_begin_popup(cimgui.text("ab.context"), 0) == 0) return;
        defer cimgui.ember_ui_end_popup();

        if (self.context_index >= self.entries.items.len) {
            cimgui.ember_ui_close_current_popup();
            return;
        }
        const entry = self.entries.items[self.context_index];
        var path_buf: [600]u8 = undefined;
        // The fallback must stay NUL-terminated: set_clipboard_text takes a
        // sentinel pointer, and `entry.name` is a plain slice.
        const path = fmt_compat.bufPrintZ(&path_buf, "{s}/{s}", .{ self.pathSlice(), entry.name }) catch "";

        var selected: c_int = 0;
        if (cimgui.ember_ui_menu_item(cimgui.text("Open"), cimgui.text("Enter"), &selected, 0) != 0 and !entry.is_dir) {
            self.openEntry(entry);
        }
        if (cimgui.ember_ui_menu_item(cimgui.text("Copy Path"), null, &selected, 0) != 0) {
            cimgui.ember_ui_set_clipboard_text(path);
        }
        if (self.selectedImageSlice().len > 0 and cimgui.ember_ui_menu_item(cimgui.text("Spawn Sprite"), null, &selected, 0) != 0) {
            if (self.editor) |ed| ed.requestSpawnSprite(path);
        }
        cimgui.ember_ui_separator();
        if (cimgui.ember_ui_menu_item(cimgui.text("Refresh"), cimgui.text("F5"), &selected, 0) != 0) {
            self.want_refresh = true;
        }
    }

    /// The left pane of the Project browser: a folder tree. Unity's panel has
    /// one, and without it a file list is a pile of names with no sense of
    /// where you are. Only directories are listed; files belong in the other
    /// pane, where they get columns.
    fn drawFolderPane(self: *AssetBrowser, ctx: *ui.Context) void {
        ui.text.caption(ctx, "Folders");
        ui.layout.space(ctx, 1);

        const up = ui.list.row(.{
            .id = "ab.tree.up",
            .label = "..",
            .icon = .chevron_up,
        }, .{ .ctx = ctx });
        if (up.clicked or up.activated) self.popPath();

        for (self.entries.items) |entry| {
            if (!entry.is_dir) continue;
            const r = ui.list.row(.{
                .id = entry.name,
                .label = entry.name,
                .icon = .folder,
            }, .{ .ctx = ctx });
            if (r.clicked or r.activated) self.pushPath(entry.name);
        }
    }

    /// Clickable column headers: clicking the active column flips direction,
    /// clicking the other one switches to it. The rows below read as a table
    /// because the same sort keys are what the header is showing.
    fn drawColumnHeader(self: *AssetBrowser, ctx: *ui.Context) void {
        const t = &ctx.theme;
        const gap = t.metrics.gap();
        const type_w = 64.0;
        const name_w = @max(ui.draw.contentAvail().x - type_w - gap, 60.0);

        const arrow: []const u8 = if (self.sort_asc) "▲" else "▼";
        var name_buf: [32]u8 = undefined;
        var type_buf: [32]u8 = undefined;
        const name_label = if (self.sort_by == .name)
            std.fmt.bufPrint(&name_buf, "Name {s}", .{arrow}) catch "Name"
        else
            "Name";
        const type_label = if (self.sort_by == .type)
            std.fmt.bufPrint(&type_buf, "Type {s}", .{arrow}) catch "Type"
        else
            "Type";

        if (ui.Button(.{
            .ctx = ctx,
            .id = "ab.sort.name",
            .text = name_label,
            .variant = if (self.sort_by == .name) .primary else .ghost,
            .width = name_w,
            .tooltip = "Sort by name",
        })) self.setSort(.name);
        cimgui.ember_ui_same_line(0, gap);
        if (ui.Button(.{
            .ctx = ctx,
            .id = "ab.sort.type",
            .text = type_label,
            .variant = if (self.sort_by == .type) .primary else .ghost,
            .width = type_w,
            .tooltip = "Sort by type",
        })) self.setSort(.type);
    }

    fn setSort(self: *AssetBrowser, by: @TypeOf(self.sort_by)) void {
        if (self.sort_by == by) {
            self.sort_asc = !self.sort_asc;
        } else {
            self.sort_by = by;
            self.sort_asc = true;
        }
        std.mem.sort(Entry, self.entries.items, self, lessBy);
    }

    /// Breadcrumbs instead of a flat path label: every component is a button,
    /// so going up three levels is three clicks instead of three `..` clicks.
    fn drawBreadcrumbs(self: *AssetBrowser, ctx: *ui.Context) void {
        var parts = std.mem.splitScalar(u8, self.pathSlice(), '/');
        var acc: [512]u8 = undefined;
        var acc_len: usize = 0;
        var first = true;
        var id_buf: [32]u8 = undefined;
        while (parts.next()) |part| {
            if (part.len == 0) continue;
            if (!first) {
                cimgui.ember_ui_same_line(0, 2);
                ui.text.caption(ctx, "/");
                cimgui.ember_ui_same_line(0, 2);
            }
            if (acc_len > 0) {
                acc[acc_len] = '/';
                acc_len += 1;
            }
            const n = @min(part.len, acc.len - acc_len - 1);
            @memcpy(acc[acc_len .. acc_len + n], part[0..n]);
            acc_len += n;
            const current = acc[0..acc_len];
            if (ui.Button(.{
                .ctx = ctx,
                .id = std.fmt.bufPrint(&id_buf, "ab.crumb.{d}", .{acc_len}) catch "ab.crumb",
                .text = part,
                .variant = .ghost,
                .tooltip = current,
            })) self.setPath(current);
            first = false;
        }
    }

    /// The VS Code-style sidebar: folders and files always visible while you
    /// edit. It is the SAME browser as the bottom Project panel — one cached
    /// listing, one selection, two views — so there is no second model to keep
    /// in sync and no extra filesystem walk in the frame.
    pub fn drawSidebar(self: *AssetBrowser, ctx: *ui.Context) void {
        drawing = self;
        ui.text.caption(ctx, "Explorer");
        ui.layout.space(ctx, 0.5);
        _ = ui.input.search(.{
            .ctx = ctx,
            .id = "ab.side.search",
            .buf = &self.filter_buf,
            .capacity = @intCast(self.filter_buf.len),
            .placeholder = "Search files…",
        });
        ui.layout.space(ctx, 1);

        const avail = ui.draw.contentAvail();
        const tree_h = @min(@as(f32, 180), @max(avail.y * 0.4, 60));
        ui.cimgui.ember_ui_push_id_str(ui.cimgui.text("ab.side"));
        const child_flags: c_int = @intCast(ui.cimgui.ChildFlags.Borders);

        const tree_visible = ui.cimgui.ember_ui_begin_child("tree", 0, tree_h, child_flags, 0) != 0;
        if (tree_visible) self.drawFolderPane(ctx);
        ui.cimgui.ember_ui_end_child();

        ui.layout.space(ctx, 1);
        const files_visible = ui.cimgui.ember_ui_begin_child("files", 0, @max(avail.y - tree_h - 32, 40), child_flags, 0) != 0;
        if (files_visible) scrollBody(ctx);
        ui.cimgui.ember_ui_end_child();
        ui.cimgui.ember_ui_pop_id();
    }

    pub fn draw(self: *AssetBrowser, ctx: *ui.Context) void {
        const t = &ctx.theme;
        drawing = self;

        // Header: clickable path components, then the navigation controls.
        self.drawBreadcrumbs(ctx);
        cimgui.ember_ui_same_line(0, t.metrics.gap());
        if (ui.button.icon(.{ .ctx = ctx, .id = "ab.up", .icon = .chevron_up, .variant = .icon, .tooltip = "Parent directory" })) {
            self.popPath();
        }
        ui.cimgui.ember_ui_same_line(0, t.metrics.gap());
        if (ui.button.icon(.{ .ctx = ctx, .id = "ab.re", .icon = .refresh, .variant = .icon, .tooltip = "Rescan" })) {
            self.want_refresh = true;
        }
        ui.cimgui.ember_ui_same_line(0, t.metrics.gap());
        if (ui.button.icon(.{ .ctx = ctx, .id = "ab.list", .icon = .list_, .variant = if (self.grid_view) .icon else .primary, .tooltip = "List view" })) {
            self.grid_view = false;
        }
        ui.cimgui.ember_ui_same_line(0, 2);
        if (ui.button.icon(.{ .ctx = ctx, .id = "ab.grid", .icon = .grid, .variant = if (self.grid_view) .primary else .icon, .tooltip = "Thumbnail grid" })) {
            self.grid_view = true;
        }
        ui.cimgui.ember_ui_same_line(0, t.metrics.gap());
        var all = self.show_all;
        if (ui.toggle.checkbox(.{ .ctx = ctx, .id = "ab.all", .label = "all files", .value = &all })) {
            self.show_all = all;
            self.want_refresh = true;
        }

        // A filter belongs where the user is looking. It filters the cached
        // list, so typing here never walks the filesystem.
        ui.layout.space(ctx, 1);
        _ = ui.input.search(.{
            .ctx = ctx,
            .id = "ab.search",
            .buf = &self.filter_buf,
            .capacity = @intCast(self.filter_buf.len),
            .placeholder = "Search assets…",
        });

        ui.layout.space(ctx, 1);

        // Unity's Project panel is two panes: folders on the left, things on
        // the right. The old browser was a single flat list in a thin strip.
        const avail = ui.draw.contentAvail();
        const tree_w = @min(@as(f32, 176), @max(avail.x * 0.30, 96));
        const pane_h = @max(avail.y - 34, 48);
        const child_flags: c_int = @intCast(ui.cimgui.ChildFlags.Borders);

        ui.cimgui.ember_ui_push_id_str(ui.cimgui.text("ab.tree.pane"));
        const tree_visible = ui.cimgui.ember_ui_begin_child("pane", tree_w, pane_h, child_flags, 0) != 0;
        if (tree_visible) self.drawFolderPane(ctx);
        ui.cimgui.ember_ui_end_child();
        ui.cimgui.ember_ui_pop_id();

        ui.cimgui.ember_ui_same_line(0, t.metrics.gap());

        ui.cimgui.ember_ui_push_id_str(ui.cimgui.text("ab.files.pane"));
        const files_visible = ui.cimgui.ember_ui_begin_child("pane", 0, pane_h, child_flags, 0) != 0;
        if (files_visible) {
            if (!self.grid_view) self.drawColumnHeader(ctx);
            scrollBody(ctx);
            self.drawContextMenu(ctx);
        }
        ui.cimgui.ember_ui_end_child();
        ui.cimgui.ember_ui_pop_id();

        ui.layout.space(ctx, 1);
        // The browser's one action button, for the one kind of asset a click
        // can already turn into something in the scene: an image becomes a
        // sprite entity (loaded, packed, uploaded — the Lua-API path). Scenes
        // open by double click; scripts and audio wait on their own importers.
        if (self.selectedImageSlice().len > 0) {
            if (ui.Button(.{
                .ctx = ctx,
                .id = "ab.spawn",
                .text = "Spawn Sprite",
                .icon = .plus,
                .variant = .primary,
                .width = @max(ui.draw.contentAvail().x, 1),
            })) {
                if (self.editor) |ed| {
                    var buf: [600]u8 = undefined;
                    const path = std.fmt.bufPrint(&buf, "{s}/{s}", .{ self.pathSlice(), self.selectedImageSlice() }) catch "";
                    if (path.len > 0) ed.requestSpawnSprite(path);
                }
            }
        }
        ui.text.caption(ctx, self.statusSlice());
    }

    /// The name of the selected entry when it is an image the pipeline can
    /// decode, else empty. Kept a read on THIS struct so the draw body above
    /// stays a row of widget calls.
    fn selectedImageSlice(self: *const AssetBrowser) []const u8 {
        if (self.selected >= self.entries.items.len) return "";
        const name = self.entries.items[self.selected].name;
        if (self.entries.items[self.selected].is_dir) return "";
        const ext = extensionOf(name);
        inline for (.{ "png", "jpg", "jpeg", "bmp", "tga", "webp" }) |img| {
            if (std.ascii.eqlIgnoreCase(ext, img)) return name;
        }
        return "";
    }
};

/// The search box filters the CURRENT directory without rescanning it. Empty
/// query matches everything, and the match is case-insensitive so a filename
/// does not have to be typed with its original caps.
fn filterMatches(self: *const AssetBrowser, name: []const u8) bool {
    const q = std.mem.sliceTo(&self.filter_buf, 0);
    if (q.len == 0) return true;
    if (q.len > name.len) return false;
    var i: usize = 0;
    while (i + q.len <= name.len) : (i += 1) {
        var same = true;
        for (q, 0..) |ch, k| {
            if (std.ascii.toLower(ch) != std.ascii.toLower(name[i + k])) {
                same = false;
                break;
            }
        }
        if (same) return true;
    }
    return false;
}

fn isAsset(name: []const u8) bool {
    const ext = extensionOf(name);
    for (asset_extensions) |known| {
        if (std.ascii.eqlIgnoreCase(ext, known)) return true;
    }
    return false;
}

fn extensionOf(name: []const u8) []const u8 {
    const dot = std.mem.lastIndexOfScalar(u8, name, '.') orelse return "";
    return name[dot + 1 ..];
}

/// A colour coding by kind, so a list of filenames can be scanned by
/// silhouette: images green, audio blue, code accent, data dim. It is a
/// hint, not information — the extension is still on the row.
fn extensionColor(ctx: *ui.Context, name: []const u8) ?ui.Rgba {
    const ext = extensionOf(name);
    const c = ctx.theme.colors;
    if (std.ascii.eqlIgnoreCase(ext, "png") or std.ascii.eqlIgnoreCase(ext, "jpg") or
        std.ascii.eqlIgnoreCase(ext, "jpeg") or std.ascii.eqlIgnoreCase(ext, "webp") or
        std.ascii.eqlIgnoreCase(ext, "bmp") or std.ascii.eqlIgnoreCase(ext, "tga")) return c.success;
    if (std.ascii.eqlIgnoreCase(ext, "wav") or std.ascii.eqlIgnoreCase(ext, "ogg") or
        std.ascii.eqlIgnoreCase(ext, "mp3") or std.ascii.eqlIgnoreCase(ext, "flac")) return c.accent_text;
    if (std.ascii.eqlIgnoreCase(ext, "lua")) return c.warning;
    return null;
}

fn dirExists(path: []const u8) bool {
    const io = std.Io.Threaded.global_single_threaded.io();
    var dir = std.Io.Dir.cwd().openDir(io, path, .{}) catch return false;
    dir.close(io);
    return true;
}

const testing = std.testing;

test "asset browser: sorting keeps folders first in both directions" {
    var b = AssetBrowser{ .allocator = testing.allocator };
    const dir = AssetBrowser.Entry{ .name = @constCast("textures"), .is_dir = true };
    const a = AssetBrowser.Entry{ .name = @constCast("a.lua"), .is_dir = false };
    const z = AssetBrowser.Entry{ .name = @constCast("z.png"), .is_dir = false };

    b.sort_by = .name;
    b.sort_asc = true;
    try std.testing.expect(b.lessBy(a, z));
    try std.testing.expect(b.lessBy(dir, z));
    b.sort_asc = false;
    try std.testing.expect(b.lessBy(z, a));
    try std.testing.expect(b.lessBy(dir, z));

    b.sort_by = .type;
    b.sort_asc = true;
    try std.testing.expect(b.lessBy(a, z)); // "lua" before "png"
    try std.testing.expect(b.lessBy(dir, a));
}

test "asset browser: extension parsing" {
    try testing.expectEqualStrings("png", extensionOf("hero.png"));
    try testing.expectEqualStrings("zson", extensionOf("a/b/scene.zson"));
    try testing.expectEqualStrings("", extensionOf("Makefile"));
    try testing.expect(isAsset("hero.PNG"));
    try testing.expect(isAsset("music.ogg"));
    try testing.expect(!isAsset("main.zig"));
}
