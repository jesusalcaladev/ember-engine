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
    "wav",  "ogg",  "mp3",  "flac", "lua",  "zig",  "zson", "anim",
    "ttf",  "otf",  "json", "config", "atlas", "wgsl",
};

pub const AssetBrowser = struct {
    pub const Entry = struct {
        name: []u8,
        is_dir: bool,
    };

    /// Unity's Favorites are shortcuts to KINDS of asset. Naming them after
    /// kinds this engine actually has is the difference between a familiar
    /// shape and three buttons that lead nowhere.
    pub const Kind = enum { none, scripts, scenes, images };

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
    /// Unity's Project panel opens on ICONS, with the list one toggle away.
    /// Both views walk the same `entries` and share activation — the view is
    /// presentation, never a second copy of the filesystem.
    grid_view: bool = true,
    /// Active Favorites shortcut, mirrored as a filter over the cached list.
    favorite: Kind = .none,
    /// Last folder clicked in the tree, so the tree shows a real selection.
    tree_selected: [128]u8 = @as([128]u8, @splat(0)),
    tree_selected_len: usize = 0,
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
        self.setStatus("{d} objects  ·  {d} folders, {d} files in {s}", .{ dirs + files, dirs, files, self.pathSlice() });
    }

    /// Directories first, then the selected column. A descending sort never
    /// moves folders below files: that convention is the one thing a file
    /// browser cannot change without feeling broken.
    fn lessBy(self: *const AssetBrowser, a: Entry, b: Entry) bool {
        if (a.is_dir != b.is_dir) return a.is_dir;
        const ak = if (self.sort_by == .type) extensionOf(a.name) else a.name;
        const bk = if (self.sort_by == .type) extensionOf(b.name) else b.name;
        var order = orderFold(ak, bk);
        if (order == .eq and self.sort_by == .type) order = orderFold(a.name, b.name);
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

    /// The view filter every pane shares: the search box AND the active
    /// Favorites shortcut. Folders always survive the kind filter — hiding
    /// them would leave a tree with no way back out of a category.
    fn matches(self: *const AssetBrowser, name: []const u8, is_dir: bool) bool {
        if (!self.matchesFilter(name)) return false;
        if (is_dir) return true;
        return switch (self.favorite) {
            .none => true,
            .scripts => blk: {
                const ext = extensionOf(name);
                break :blk std.ascii.eqlIgnoreCase(ext, "lua") or std.ascii.eqlIgnoreCase(ext, "zig");
            },
            .scenes => std.ascii.eqlIgnoreCase(extensionOf(name), "zson"),
            .images => isImageFile(name),
        };
    }

    /// Clicking the active shortcut again clears it — a filter with no escape
    /// is a trap, and Unity's Favorites behave the same way.
    fn setFavorite(self: *AssetBrowser, kind: Kind) void {
        self.favorite = if (self.favorite == kind) .none else kind;
        self.tree_selected_len = 0;
        self.selected = 0;
    }

    fn scrollBody(ctx: *ui.Context) void {
        const self = drawing.?;
        if (self.entries.items.len > 0) {
            var visible: usize = 0;
            for (self.entries.items) |entry| {
                if (self.matches(entry.name, entry.is_dir)) visible += 1;
            }
            if (visible == 0) {
                // Say which filter is hiding the assets. "No assets" when a
                // category or a search string is active is a lie the user
                // has to debug themselves.
                if (self.filter_buf[0] != 0 or self.favorite != .none) {
                    ui.text.caption(ctx, "no matching assets — clear the search or category");
                } else {
                    ui.text.caption(ctx, if (self.scanned) "empty folder" else "scanning…");
                }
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
        // Zig sources are scripts too: the engine is written in Zig, and a
        // browser that lists .zig but refuses to open it is broken.
        if (!std.ascii.eqlIgnoreCase(ext, "zson") and
            !std.ascii.eqlIgnoreCase(ext, "lua") and
            !std.ascii.eqlIgnoreCase(ext, "zig")) return;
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

    /// Unity's Project grid: a BIG folder glyph with the name UNDER it, not a
    /// 92px button with a label squeezed next to a 16px icon. The hit area and
    /// the paint share one rectangle — the rule every custom control here
    /// follows — and the cursor is parked per cell because ImGui has no flow
    /// layout. The cells are a view over `entries`; nothing is duplicated.
    fn drawGrid(self: *AssetBrowser, ctx: *ui.Context) void {
        if (self.entries.items.len == 0) {
            ui.text.caption(ctx, if (self.scanned) "empty folder" else "scanning…");
            return;
        }
        const t = &ctx.theme;
        const m = t.metrics;
        const list = ui.draw.itemList();
        const gap = m.gap();
        const cell_w: f32 = 92;
        const cell_h: f32 = 84;
        const avail = @max(ui.draw.contentAvail().x, cell_w);
        const start = ui.draw.cursorPos();

        var x: f32 = 0;
        var y: f32 = 0;
        var id_buf: [640]u8 = undefined;
        for (self.entries.items, 0..) |entry, i| {
            if (!self.matches(entry.name, entry.is_dir)) continue;
            if (x > 0 and x + cell_w > avail) {
                x = 0;
                y += cell_h + gap;
            }

            ui.cimgui.ember_ui_set_cursor_pos(start.x + x, start.y + y);
            const id = std.fmt.bufPrint(&id_buf, "ab.grid.{s}", .{entry.name}) catch "ab.grid.item";
            const hit = ui.widget.submit(ui.cimgui.text(id), cell_w, cell_h, false);
            const sel = self.selected == i;

            const bg = if (sel) t.colors.accent_soft else t.colors.surface;
            list.rect(hit.rect, bg, m.radius_sm());
            list.rectOutline(hit.rect, if (sel) t.colors.accent else t.colors.border, m.radius_sm(), 1);

            const icon_col = if (entry.is_dir) t.colors.text else extensionColor(ctx, entry.name) orelse t.colors.text_dim;
            ui.icons.render(list, if (entry.is_dir) .folder else .file, .{
                .x = hit.rect.min.x + cell_w * 0.5,
                .y = hit.rect.min.y + 30,
            }, icon_col, 38, 0);

            var name_buf: [28]u8 = undefined;
            const name = if (entry.name.len > 14)
                std.fmt.bufPrint(&name_buf, "{s}…", .{entry.name[0..13]}) catch entry.name
            else
                entry.name;
            const label_w = ui.draw.textSize(name).x;
            list.text(.{
                .x = hit.rect.min.x + (cell_w - label_w) * 0.5,
                .y = hit.rect.min.y + cell_h - 20,
            }, if (sel) t.colors.text else t.colors.text_dim, name);

            // Click SELECTS, double click OPENS. A single click that opened
            // every file made the grid impossible to browse: every attempt to
            // look at the next asset replaced the pane.
            if (hit.clicked) self.selected = i;
            if (cimgui.ember_ui_is_item_clicked(@intFromEnum(cimgui.MouseButton.Right)) != 0) {
                self.selected = i;
                self.context_index = i;
                _ = cimgui.ember_ui_open_popup(cimgui.text("ab.context"));
            }
            if (hit.hovered and cimgui.ember_ui_is_mouse_double_clicked(@intFromEnum(cimgui.MouseButton.Left)) != 0) {
                self.activate(i);
            }
            if (hit.hovered) ui.cimgui.ember_ui_set_tooltip(ui.cimgui.text(entry.name));
            x += cell_w + gap;
        }
        // The last invisible button already advanced the cursor past its cell,
        // so the scroll extent and the next row both start below the grid.
    }

    pub fn drawRows(self: *AssetBrowser, ctx: *ui.Context) void {
        if (self.entries.items.len == 0) {
            ui.text.caption(ctx, if (self.scanned) "empty" else "scanning…");
            return;
        }
        var path_buf: [640]u8 = undefined;
        for (self.entries.items, 0..) |entry, i| {
            if (!self.matches(entry.name, entry.is_dir)) continue;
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
                    // A tile per kind, the way Unity's Project panel colours
                    // a script, a sprite and a scene differently. The dot
                    // column was doing the same job with 3px, which nobody
                    // can read at a glance.
                    .icon_box = true,
                    .icon_tint = dot orelse ctx.theme.colors.text_dim,
                    .trailing = if (entry.is_dir) "" else extensionOf(entry.name),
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
        // The Project → GameObject gesture, without the drag: attach the
        // behaviour to whatever the hierarchy has selected.
        if (std.ascii.eqlIgnoreCase(extensionOf(entry.name), "lua") and
            cimgui.ember_ui_menu_item(cimgui.text("Attach to Selected Entity"), null, &selected, 0) != 0)
        {
            if (self.editor) |ed| {
                if (ed.selection) |sel| ed.requestAttachScript(path, sel);
            }
        }
        cimgui.ember_ui_separator();
        if (cimgui.ember_ui_menu_item(cimgui.text("New Script Here…"), null, &selected, 0) != 0) {
            if (self.editor) |ed| ed.requestNewScript(self.pathSlice(), ed.selection);
        }
        var all_flag: c_int = if (self.show_all) 1 else 0;
        if (cimgui.ember_ui_menu_item(cimgui.text("Show All Files"), null, &all_flag, 0) != 0) {
            self.show_all = all_flag != 0;
            self.want_refresh = true;
        }
        if (cimgui.ember_ui_menu_item(cimgui.text("Refresh"), null, &selected, 0) != 0) {
            self.want_refresh = true;
        }
    }

    /// The left pane of the Project browser: a folder tree. Unity's panel has
    /// one, and without it a file list is a pile of names with no sense of
    /// where you are. Only directories are listed; files belong in the other
    /// pane, where they get columns.
    fn drawFolderPane(self: *AssetBrowser, ctx: *ui.Context) void {
        // Unity's left pane starts with Favorites: one click narrows the
        // right pane to a KIND of asset. These are filters over the cached
        // listing, so they cost no I/O and cannot disagree with the disk.
        ui.text.caption(ctx, "Favorites");
        ui.layout.space(ctx, 1);
        const favorites = [_]struct { label: []const u8, kind: Kind }{
            .{ .label = "All Scripts", .kind = .scripts },
            .{ .label = "All Scenes", .kind = .scenes },
            .{ .label = "All Images", .kind = .images },
        };
        var fav_id_buf: [48]u8 = undefined;
        for (favorites) |fav| {
            const r = ui.list.row(.{
                .id = std.fmt.bufPrint(&fav_id_buf, "ab.fav.{s}", .{@tagName(fav.kind)}) catch "ab.fav",
                .label = fav.label,
                .icon = .search,
                .selected = self.favorite == fav.kind,
            }, .{ .ctx = ctx });
            if (r.clicked or r.activated) self.setFavorite(fav.kind);
        }

        ui.layout.space(ctx, 1);
        ui.text.caption(ctx, "Assets");
        ui.layout.space(ctx, 1);

        const up = ui.list.row(.{
            .id = "ab.tree.up",
            .label = "..",
            .icon = .chevron_up,
        }, .{ .ctx = ctx });
        if (up.clicked or up.activated) {
            self.favorite = .none;
            self.popPath();
        }

        var id_buf: [160]u8 = undefined;
        for (self.entries.items) |entry| {
            if (!entry.is_dir) continue;
            const selected = std.mem.eql(u8, self.tree_selected[0..self.tree_selected_len], entry.name);
            const r = ui.list.row(.{
                .id = std.fmt.bufPrint(&id_buf, "ab.tree.{s}", .{entry.name}) catch "ab.tree.folder",
                .label = entry.name,
                .icon = if (selected) .folder_open else .folder,
                .selected = selected,
            }, .{ .ctx = ctx });
            if (r.clicked or r.activated) {
                const n = @min(entry.name.len, self.tree_selected.len);
                @memcpy(self.tree_selected[0..n], entry.name[0..n]);
                self.tree_selected_len = n;
                self.favorite = .none;
                self.pushPath(entry.name);
            }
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

    /// The grid has no columns, so its sort control is a single label. It
    /// talks to the SAME `sort_by`/`sort_asc` the list header does — one sort
    /// state for two views, never two orders that disagree.
    fn drawGridSort(self: *AssetBrowser, ctx: *ui.Context) void {
        const gap = ctx.theme.metrics.gap();
        const arrow: []const u8 = if (self.sort_asc) "▲" else "▼";
        var buf: [48]u8 = undefined;
        const label = std.fmt.bufPrint(&buf, "Sort: {s} {s}", .{ @tagName(self.sort_by), arrow }) catch "Sort";
        if (ui.Button(.{
            .ctx = ctx,
            .id = "ab.grid.sort",
            .text = label,
            .variant = .ghost,
            .tooltip = "Toggle name / type sorting",
        })) self.setSort(if (self.sort_by == .name) .type else .name);
        cimgui.ember_ui_same_line(0, gap * 2);
        ui.text.caption(ctx, "click a file to open it");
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
            })) {
                self.favorite = .none;
                self.tree_selected_len = 0;
                self.setPath(current);
            }
            first = false;
        }
    }

    pub fn draw(self: *AssetBrowser, ctx: *ui.Context) void {
        const t = &ctx.theme;
        drawing = self;

        // Header: clickable path components, then the navigation controls.
        // Create is FIRST: Unity's Project panel puts the "+" at the left of
        // its toolbar, because making an asset is the primary action here.
        if (self.editor) |ed| {
            if (ui.button.icon(.{
                .ctx = ctx,
                .id = "ab.create",
                .icon = .plus,
                .variant = .primary,
                .tooltip = "New behaviour script in this folder",
            })) ed.requestNewScript(self.pathSlice(), ed.selection);
            cimgui.ember_ui_same_line(0, t.metrics.gap());
        }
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
        // The "all files" switch is a debugging aid, not a control that
        // belongs next to the navigation: it lives in the context menu. The
        // header is now one row of navigation and one row of search.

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
            if (self.grid_view) self.drawGridSort(ctx) else self.drawColumnHeader(ctx);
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
        return if (isImageFile(name)) name else "";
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

/// One predicate for both the Favorites filter and Spawn Sprite, so a format
/// the pipeline can decode is never offered in one place and hidden in another.
fn isImageFile(name: []const u8) bool {
    const ext = extensionOf(name);
    inline for (.{ "png", "jpg", "jpeg", "bmp", "tga", "webp", "gif" }) |img| {
        if (std.ascii.eqlIgnoreCase(ext, img)) return true;
    }
    return false;
}

fn extensionOf(name: []const u8) []const u8 {
    const dot = std.mem.lastIndexOfScalar(u8, name, '.') orelse return "";
    return name[dot + 1 ..];
}

/// A case-insensitive byte order. `std.mem.order` puts every uppercase name
/// before every lowercase one, which is why "Zelda.png" landed above "apple.png":
/// a file browser has to sort the way a person reads a list.
fn orderFold(a: []const u8, b: []const u8) std.math.Order {
    const n = @min(a.len, b.len);
    for (a[0..n], b[0..n]) |ac, bc| {
        const x = std.ascii.toLower(ac);
        const y = std.ascii.toLower(bc);
        if (x < y) return .lt;
        if (x > y) return .gt;
    }
    return std.math.order(a.len, b.len);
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
    try testing.expect(isAsset("main.zig")); // Zig sources are scripts too
}

test "asset browser: names sort the way people read them, not by ASCII case" {
    try testing.expectEqual(std.math.Order.lt, orderFold("apple.png", "Zelda.png"));
    try testing.expectEqual(std.math.Order.eq, orderFold("Scene.zson", "scene.zson"));
}
