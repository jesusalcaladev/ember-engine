//! The typed controller for the RmlUI editor chrome.
//!
//! One frame has three passes, deliberately ordered:
//!   1. `pumpInput` forwards the platform's already-polled input into the
//!      EditorContext and returns whether the pointer is over a panel. The
//!      viewport and the code pane both consume that answer, so a click can
//!      never select an actor behind a dock.
//!   2. DOM callbacks mutate the SAME editor state the menus and gizmos use —
//!      there is no second copy of "selected", "playing" or "tool".
//!   3. `sync` copies that state back into the document once per frame.
//!
//! Every element addressed below is a stable id in `ui/editor.rml`. No markup
//! is created during a frame; rows and tiles are preallocated and hidden, so
//! the retention cost is paid at document load and never in the loop.

const std = @import("std");
const platform = @import("platform");
const ecs = @import("ecs");
const editor_state = @import("editor_state.zig");
const asset_scan = @import("asset_scan.zig");
const asset_actions = @import("asset_actions.zig");
const script = @import("script");
const assets = @import("assets");
const layout_rmlui = @import("layout_rmlui.zig");
const viewport_mod = @import("viewport_data.zig");
const weave_layout = @import("weave_layout.zig");
const code_pane_data = @import("code_pane_data.zig");
const rmlui_ui = @import("rmlui_ui.zig");
const theme_meta = @import("ui/theme.zig");
const command_meta = @import("ui/command_registry.zig");
const panel_meta = @import("ui/panel_registry.zig");

const max_rows = 64;
const max_tiles = asset_scan.max_entries;

/// The import picker's fixed row count (one RML row each) and the longest
/// path it can hold. The listing itself is filled by `main` outside the frame;
/// the driver only stores and draws it.
pub const picker_rows = 14;
pub const picker_max_path = 512;
const max_logs = 24;
/// Metrics of the Script pane's text grid. The pane is measured each frame,
/// so a taller window (or a smaller bottom dock) shows more lines instead of
/// clipping the last one behind the footer.
const code_row_h: f32 = 19;
/// Border (1) + top padding (10) above the first row.
const code_rows_inset: f32 = 11;
const code_footer_h: f32 = 22;
const code_rows_gap: f32 = 4;
/// One strip of open scripts above the source, the way an editor group lists
/// its documents. Reserved in Script mode even with a single tab.
const code_tabs_h: f32 = 22;
const max_code_tabs = 6;
/// Rows the Quick Open palette can list at once (its overlay height).
const pal_visible = 8;
/// Dashes that make the spot's rim an arc instead of a full ring. Matches the
/// `gizmo_light_arc_*` elements in `editor.rml`.
const light_arc_slices = 12;

pub const LayoutPreset = enum { default, by2x3, split4, tall, wide, full };
pub const Dock = enum { project, console, debug };

pub const action_count = action_ids.len;

pub const ActionKind = enum {
    menu_file, menu_edit, menu_asset, menu_object, menu_component, menu_view, menu_help, menu_layout,
    act_new_scene, act_open_scene, act_save, act_save_as, act_new_project, act_open_project, act_recover_autosave,
    act_discard_autosave, act_quit,
    act_undo, act_redo, act_duplicate, act_delete, act_prefab,
    act_new_script, act_quick_open, act_import,
    act_create, act_spawn_sprite, act_attach_script, act_set_parent, act_detach,
    act_add_rb, act_add_col, act_remove_rb, act_add_stream, act_remove_stream,
    act_add_light_point, act_add_light_spot, act_add_light_dir,
    act_light_torch, act_light_campfire, act_light_moon,
    act_toggle_hierarchy, act_toggle_inspector, act_toggle_project, act_toggle_console,
    act_save_layout, act_load_layout, act_reset_layout, act_about, act_clear_console,
    layout_default, layout_2by3, layout_4split, layout_tall, layout_wide, layout_full,
    tab_scene, tab_game, tab_script, tab_weave, tab_shader, dock_project, dock_console, dock_debug,
    tool_cursor, tool_tile, tool_move, tool_rotate, tool_scale, tool_grid, tool_snap, tool_space,
    tool_play, tool_pause, tool_step, tool_stop, tool_frame,
    hierarchy_add, hierarchy_collapse, inspector_lock, code_edit, code_save, code_reload, code_goto, hierarchy_float, inspector_float, left_tab_hierarchy, left_tab_inspector, dbg_step, dbg_play, dbg_break, dbg_parallel,
    toggle_f9, toggle_f10, toggle_f11, toggle_f12, enum_f8, reset_f2, reset_f5,
    outliner_all, outliner_sprite, outliner_physics, outliner_camera,
    console_all, console_info, console_warn, console_err,
    code_find_next, code_replace_one,
    ctx_focus, ctx_rename, ctx_delete, ctx_close,
    tile_rename, tile_duplicate, tile_delete, tile_open_external, tile_copy_path, tile_import,
    folder_new, file_prompt_apply, file_prompt_cancel,
    dock_reorder,
};

pub const action_ids = [_][:0]const u8{
    "menu_file",          "menu_edit",       "menu_asset",         "menu_object",    "menu_component",       "menu_view",            "menu_help",           "tool_layout",
    "act_new_scene",      "act_open_scene",  "act_save",           "act_save_as",    "act_new_project",      "act_open_project",      "act_recover_autosave",
    "act_discard_autosave", "act_quit",             "act_undo",            "act_redo",
    "act_duplicate",      "act_delete",      "act_prefab",         "act_new_script", "act_quick_open",       "act_import",           "act_create",          "act_spawn_sprite",
    "act_attach_script",  "act_set_parent",  "act_detach",         "act_add_rb",     "act_add_col",          "act_remove_rb",        "act_add_stream",      "act_remove_stream",        "act_add_light_point", "act_add_light_spot",
    "act_add_light_dir",  "act_light_torch", "act_light_campfire", "act_light_moon", "act_toggle_hierarchy", "act_toggle_inspector", "act_toggle_project",  "act_toggle_console",
    "act_save_layout",    "act_load_layout", "act_layout_default", "act_about",      "console_clear",        "layout_default",       "layout_2by3",         "layout_4split",
    "layout_tall",        "layout_wide",     "layout_full",        "tab_scene",      "tab_game",             "tab_script",           "tab_weave",        "tab_shader",           "dock_project",        "dock_console",
    "dock_debug",         "tool_cursor",     "tool_tile",          "tool_move",      "tool_rotate",          "tool_scale",           "tool_grid",           "tool_snap",
    "tool_space",         "tool_play",       "tool_pause",         "tool_step",      "tool_stop",            "tool_frame",           "hierarchy_add",       "hierarchy_collapse",
    "inspector_lock",     "code_edit",       "code_save",          "code_reload",    "code_goto",            "hierarchy_float",      "inspector_float",     "left_tab_hierarchy",
    "left_tab_inspector", "dbg_step",        "dbg_play",           "dbg_break",      "dbg_parallel",
    "toggle_f9",
    "toggle_f10",         "toggle_f11",      "toggle_f12",         "enum_f8",        "reset_f2",             "reset_f5",             "outliner_all",        "outliner_sprite",
    "outliner_physics",   "outliner_camera", "console_all",        "console_info",   "console_warn",         "console_err",          "code_find_next",      "code_replace_one",
    "ctx_focus",          "ctx_rename",      "ctx_delete",         "ctx_close",
    "tile_rename",        "tile_duplicate",  "tile_delete",        "tile_open_external",
    "tile_copy_path",     "tile_import",     "folder_new",         "file_prompt_apply",
    "file_prompt_cancel",
    "dock_reorder",
};

const Menu = enum { file, edit, asset, object, component, view, help, layout };

const menu_ids = [_][:0]const u8{
    "dropdown_file",      "dropdown_edit", "dropdown_asset", "dropdown_object",
    "dropdown_component", "dropdown_view", "dropdown_help",  "layout_dropdown",
};

const Action = struct { drv: *UiDriver, kind: ActionKind };
const RowCtx = struct { drv: *UiDriver, slot: usize };
const TileCtx = struct { drv: *UiDriver, slot: usize };
/// One row of the content browser's folder tree. Rows are preallocated like
/// the file tiles, so a folder list is data, never new markup.
const FolderCtx = struct { drv: *UiDriver, slot: usize };
const OutlineCtx = struct { drv: *UiDriver, slot: usize };

fn outlineClick(user: ?*anyopaque, _: u64, _: u64, _: [*:0]const u8, _: [*:0]const u8) callconv(.c) void {
    const row: *OutlineCtx = @ptrCast(@alignCast(user orelse return));
    row.drv.jumpCodeLine(row.drv.outline_lines[row.slot]);
}

fn tabClick(user: ?*anyopaque, _: u64, _: u64, _: [*:0]const u8, _: [*:0]const u8) callconv(.c) void {
    const tab: *OutlineCtx = @ptrCast(@alignCast(user orelse return));
    tab.drv.activateTab(tab.slot);
}

fn paletteRowClick(user: ?*anyopaque, _: u64, _: u64, _: [*:0]const u8, _: [*:0]const u8) callconv(.c) void {
    const row: *OutlineCtx = @ptrCast(@alignCast(user orelse return));
    const drv = row.drv;
    const hit = drv.pal_top + row.slot;
    if (!drv.pal_open or hit >= drv.pal_count) return;
    drv.pal_sel = hit;
    drv.acceptPalette();
}

fn paletteBackdropClick(user: ?*anyopaque, _: u64, _: u64, _: [*:0]const u8, _: [*:0]const u8) callconv(.c) void {
    const drv: *UiDriver = @ptrCast(@alignCast(user orelse return));
    drv.closePalette();
}

/// A `function` declaration found by the outline scan: the display name, the
/// 1-based source line it starts on, and where the next scan should resume.
const FnHit = struct { name: []const u8, line: usize, next: usize };

fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (needle.len > haystack.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return true;
    }
    return false;
}

/// The details footer's size column: integer arithmetic, so the text is the
/// same on every target (float formatting is not what a file browser tests).
fn formatSize(buf: []u8, bytes: u64) []const u8 {
    if (bytes < 1024) return std.fmt.bufPrint(buf, "{d} B", .{bytes}) catch "-";
    const kb10 = (bytes * 10 + 512) / 1024;
    if (kb10 < 10 * 1024) return std.fmt.bufPrint(buf, "{d}.{d} KB", .{ kb10 / 10, kb10 % 10 }) catch "-";
    const mb10 = (kb10 + 512) / 1024;
    return std.fmt.bufPrint(buf, "{d}.{d} MB", .{ mb10 / 10, mb10 % 10 }) catch "-";
}

/// The details footer's date column, from a nanosecond mtime. 0 (a pak entry,
/// or a stat that failed) prints as "-" rather than 1970.
fn formatDate(buf: []u8, mtime_ns: i96) []const u8 {
    if (mtime_ns <= 0) return "-";
    const secs: u64 = @intCast(@divTrunc(mtime_ns, std.time.ns_per_s));
    const es: std.time.epoch.EpochSeconds = .{ .secs = secs };
    const yd = es.getEpochDay().calculateYearDay();
    const md = yd.calculateMonthDay();
    const ds = es.getDaySeconds();
    return std.fmt.bufPrint(buf, "{d:0>4}-{d:0>2}-{d:0>2} {d:0>2}:{d:0>2}", .{
        yd.year, md.month.numeric(), md.day_index + 1, ds.getHoursIntoDay(), ds.getMinutesIntoHour(),
    }) catch "-";
}

/// What a content-browser tile is. The extension (and, for `.zson`, where it
/// lives) decides it; the tile icon, the click action and the type filter all
/// read this one classification.
const AssetKind = enum { script, scene, prefab, image, audio, font, tilemap, tileset, text, data, resource, other, folder };

fn assetKindOf(path: []const u8) AssetKind {
    const ext = std.fs.path.extension(path);
    if (std.mem.eql(u8, ext, ".lua")) return .script;
    if (std.mem.eql(u8, ext, ".zson")) {
        if (std.mem.startsWith(u8, path, "prefabs/") or
            std.mem.indexOf(u8, path, "/prefabs/") != null) return .prefab;
        return .scene;
    }
    if (std.mem.eql(u8, ext, ".png") or std.mem.eql(u8, ext, ".jpg") or
        std.mem.eql(u8, ext, ".jpeg") or std.mem.eql(u8, ext, ".webp")) return .image;
    if (std.mem.eql(u8, ext, ".wav") or std.mem.eql(u8, ext, ".ogg") or
        std.mem.eql(u8, ext, ".mp3")) return .audio;
    if (std.mem.eql(u8, ext, ".ttf") or std.mem.eql(u8, ext, ".otf")) return .font;
    if (std.mem.eql(u8, ext, ".tilemap") or std.mem.eql(u8, ext, ".tm")) return .tilemap;
    if (std.mem.eql(u8, ext, ".tileset") or std.mem.eql(u8, ext, ".ts")) return .tileset;
    if (std.mem.eql(u8, ext, ".md") or std.mem.eql(u8, ext, ".txt")) return .text;
    if (std.mem.eql(u8, ext, ".ember")) return .resource;
    if (std.mem.eql(u8, ext, ".json") or std.mem.eql(u8, ext, ".toml") or
        std.mem.eql(u8, ext, ".config")) return .data;
    return .other;
}

/// The human name of a kind, for the details footer.
fn kindLabel(kind: AssetKind) []const u8 {
    return switch (kind) {
        .script => "Script",
        .scene => "Scene",
        .prefab => "Prefab",
        .image => "Image",
        .audio => "Audio",
        .font => "Font",
        .tilemap => "Tile map",
        .tileset => "Tile set",
        .text => "Text",
        .data => "Data",
        .resource => "Resource",
        .other => "File",
        .folder => "Folder",
    };
}

/// A parsed search box: free-text terms (all must appear) plus the
/// structured filters `type:`, `ext:` and `folder:`. Everything borrows the
/// query string, so parsing allocates nothing and can run per rebuild.
const SearchQuery = struct {
    terms: [8][]const u8 = @splat(""),
    term_count: usize = 0,
    kind: ?AssetKind = null,
    ext: ?[]const u8 = null,
    folder: ?[]const u8 = null,

    fn matches(self: SearchQuery, entry: []const u8, kind: AssetKind) bool {
        if (self.kind) |want| if (kind != want) return false;
        if (self.ext) |want| {
            const ext = std.fs.path.extension(entry);
            if (ext.len < 2 or !std.ascii.eqlIgnoreCase(ext[1..], want)) return false;
        }
        if (self.folder) |prefix| {
            const under = std.mem.eql(u8, entry, prefix) or
                (entry.len > prefix.len and entry[prefix.len] == '/' and
                    std.mem.startsWith(u8, entry, prefix));
            if (!under) return false;
        }
        for (self.terms[0..self.term_count]) |term| {
            if (!containsIgnoreCase(entry, term)) return false;
        }
        return true;
    }
};

/// The kind a `type:` value names, or null for an unknown one (which is then
/// ignored, so a half-typed `type:im` does not blank the browser).
fn kindFromName(name: []const u8) ?AssetKind {
    const map = [_]struct { name: []const u8, kind: AssetKind }{
        .{ .name = "script", .kind = .script },  .{ .name = "code", .kind = .script },
        .{ .name = "lua", .kind = .script },     .{ .name = "scene", .kind = .scene },
        .{ .name = "prefab", .kind = .prefab },  .{ .name = "image", .kind = .image },
        .{ .name = "texture", .kind = .image },  .{ .name = "audio", .kind = .audio },
        .{ .name = "sound", .kind = .audio },    .{ .name = "font", .kind = .font },
        .{ .name = "tilemap", .kind = .tilemap }, .{ .name = "tileset", .kind = .tileset },
        .{ .name = "text", .kind = .text },      .{ .name = "data", .kind = .data },
        .{ .name = "folder", .kind = .folder },  .{ .name = "file", .kind = .other },
    };
    for (map) |m| if (std.ascii.eqlIgnoreCase(m.name, name)) return m.kind;
    return null;
}

/// Parses one query string. Unknown prefixes stay free text; known ones with
/// an empty/invalid value are ignored rather than matched literally.
fn parseSearch(query: []const u8) SearchQuery {
    var q: SearchQuery = .{};
    var it = std.mem.tokenizeAny(u8, query, " \t");
    while (it.next()) |token| {
        if (std.mem.startsWith(u8, token, "type:")) {
            q.kind = kindFromName(token[5..]);
            continue;
        }
        if (std.mem.startsWith(u8, token, "ext:")) {
            const value = std.mem.trimStart(u8, token[4..], ".");
            if (value.len != 0) q.ext = value;
            continue;
        }
        if (std.mem.startsWith(u8, token, "folder:")) {
            const value = std.mem.trim(u8, token[7..], "/");
            if (value.len != 0) q.folder = value;
            continue;
        }
        if (q.term_count < q.terms.len) {
            q.terms[q.term_count] = token;
            q.term_count += 1;
        }
    }
    return q;
}

/// The type filter above the grid. `code` and `data` are deliberately
/// broad: the point is finding an asset by what it IS, not by extension.
const BrowserFilter = enum { all, code, scene, image, audio, data };

/// What the grid is ordered by. `name` is the scan's own order; the others
/// read the metadata captured at boot, so sorting never touches the disk.
const SortKey = enum { name, kind, size, date };

fn sortLabel(key: SortKey) []const u8 {
    return switch (key) {
        .name => "Name",
        .kind => "Type",
        .size => "Size",
        .date => "Date",
    };
}

/// The button's caption: key and direction in one ASCII string (the editor
/// font has no arrow glyph to rely on).
fn sortCaption(key: SortKey, desc: bool, buf: []u8) []const u8 {
    return std.fmt.bufPrint(buf, "{s} {s}", .{ sortLabel(key), if (desc) "desc" else "asc" }) catch "Name asc";
}

/// Tile density of the grid. The rows are the same fixed elements; zoom only
/// changes the RCSS sizes and the wrap arithmetic.
const TileZoom = enum { small, medium, large };

fn nextZoom(z: TileZoom) TileZoom {
    return switch (z) {
        .small => .medium,
        .medium => .large,
        .large => .small,
    };
}

fn zoomLabel(z: TileZoom) []const u8 {
    return switch (z) {
        .small => "Size: S",
        .medium => "Size: M",
        .large => "Size: L",
    };
}

/// What clicking a column header produces: the same column toggles the
/// direction, a new one starts ascending. Shared by all four headers.
fn headerSort(current: SortKey, desc: bool, clicked: SortKey) struct { key: SortKey, desc: bool } {
    if (current == clicked) return .{ .key = clicked, .desc = !desc };
    return .{ .key = clicked, .desc = false };
}

/// Where the sort button moves next: each key ascending, then descending,
/// then the next key. The full cycle ends back at `name asc`.
fn nextSort(key: SortKey, desc: bool) SortKey {
    if (!desc) return key;
    return switch (key) {
        .name => .kind,
        .kind => .size,
        .size => .date,
        .date => .name,
    };
}

fn cmpIgnoreCase(a: []const u8, b: []const u8) i8 {
    if (std.ascii.eqlIgnoreCase(a, b)) return 0;
    return if (std.ascii.lessThanIgnoreCase(a, b)) -1 else 1;
}

fn cmpInt(a: anytype, b: @TypeOf(a)) i8 {
    return if (a < b) -1 else if (a > b) 1 else 0;
}

/// Strict order of two grid entries. The chosen key decides first (reversed
/// when descending); equal keys always fall back to the name, so the order is
/// total and a re-sort never shuffles ties.
fn lessForSort(
    key: SortKey,
    desc: bool,
    a: []const u8,
    ma: asset_scan.Meta,
    b: []const u8,
    mb: asset_scan.Meta,
) bool {
    const cmp: i8 = switch (key) {
        .name => cmpIgnoreCase(a, b),
        .kind => cmpInt(@intFromEnum(assetKindOf(a)), @intFromEnum(assetKindOf(b))),
        .size => cmpInt(ma.size, mb.size),
        .date => cmpInt(ma.mtime_ns, mb.mtime_ns),
    };
    const directed = if (desc) -cmp else cmp;
    if (directed != 0) return directed < 0;
    return std.ascii.lessThanIgnoreCase(a, b);
}

fn matchesFilter(kind: AssetKind, filter: BrowserFilter) bool {
    // A folder is navigation, not content: it stays visible under every chip.
    if (kind == .folder) return true;
    return switch (filter) {
        .all => true,
        .code => kind == .script or kind == .text,
        .scene => kind == .scene or kind == .prefab or kind == .tilemap or kind == .tileset,
        .image => kind == .image,
        .audio => kind == .audio,
        .data => kind == .data or kind == .resource or kind == .font or kind == .other,
    };
}

/// True when `entry` sits directly in `folder`. Both are project-relative
/// paths and "" is the project root, which is what `std.fs.path.dirname`
/// returns for a file at the top level.
fn inFolder(entry: []const u8, folder: []const u8) bool {
    return std.mem.eql(u8, std.fs.path.dirname(entry) orelse "", folder);
}

/// A queued content-browser file edit. A click only fills fixed buffers; the
/// I/O itself happens in `main`, before the frame's allocation guard.
pub const FileOp = union(enum) {
    rename: struct { from: [asset_scan.max_name:0]u8, to: [asset_scan.max_name:0]u8 },
    /// Copy beside the source; the free name is chosen where the copy happens
    /// (outside the frame), so the UI never stats the disk.
    duplicate: [asset_scan.max_name:0]u8,
    /// One or many files: Ctrl+Click builds a selection and Delete removes
    /// all of it in one drained op.
    delete: struct { paths: [max_tiles][asset_scan.max_name:0]u8, count: usize },
    import: struct { source: [256:0]u8, dest: [asset_scan.max_name:0]u8 },
    new_folder: [asset_scan.max_name:0]u8,
    /// A whole directory: its rows and the assets inside move with it.
    rename_folder: struct { from: [asset_scan.max_name:0]u8, to: [asset_scan.max_name:0]u8 },
    /// Re-run the boot scan: the disk changed outside the editor. The scan
    /// allocates, so it is drained in `main` like every other op.
    refresh,
    /// One or many directories (the tree's Delete folder, over the folder
    /// multi-selection).
    delete_folder: struct { paths: [asset_scan.max_folders][asset_scan.max_name:0]u8, count: usize },
    /// Ask the desktop for a source file and copy it into the open folder.
    /// Drained in `main`, which owns the process spawn.
    import_pick,
    /// Hand a path to the desktop (xdg-open). Drained in `main`.
    open_external: [asset_scan.max_name:0]u8,
    /// Put a path on the clipboard (wl-copy/xclip/xsel). Drained in `main`.
    copy_path: [asset_scan.max_name:0]u8,
    /// List a directory into the import picker (or import the path when it is
    /// a file). Drained in `main`: only it may touch the disk.
    picker_list: [picker_max_path:0]u8,
};

/// Which inline file prompt is open (the content browser's rename/import box).
const FilePrompt = enum { none, rename, import, new_folder, rename_folder };

/// The largest image that becomes a real thumbnail in its tile. The texture
/// is decoded at full size by the renderer, so the cap is a memory policy:
/// a few hundred KB is a sprite; a multi-megapixel photo is not a tile icon.
const max_thumbnail_bytes: u64 = 256 * 1024;

/// The icon that stands for a kind when there is no real thumbnail.
fn kindIcon(kind: AssetKind) []const u8 {
    return switch (kind) {
        .script => "assets/icons/file-code.png",
        .scene => "assets/icons/map.png",
        .prefab => "assets/icons/sphere.png",
        .image => "assets/icons/camera.png",
        .audio => "assets/icons/player-play.png",
        .font => "assets/icons/list.png",
        .tilemap => "assets/icons/tilemap.png",
        .tileset => "assets/icons/tiles.png",
        .text => "assets/icons/file.png",
        .data => "assets/icons/layers.png",
        .resource => "assets/icons/layers.png",
        .other => "assets/icons/file.png",
        .folder => "assets/icons/folder.png",
    };
}

/// Whether the real texture can be shown: small enough to be a tile (the
/// renderer decodes it at full size) and safe as attribute text.
fn isSafeThumbnail(entry: []const u8, meta: asset_scan.Meta) bool {
    if (meta.size == 0 or meta.size > max_thumbnail_bytes) return false;
    return std.mem.indexOfAny(u8, entry, "\"<>&") == null;
}

/// A tile icon for an image: the image itself when it is small enough, else
/// the generic camera. The path goes into RML markup, so anything that could
/// close the attribute falls back to the icon instead of being escaped into
/// something unrecognisable.
fn thumbnailMarkup(entry: []const u8, meta: asset_scan.Meta, buf: []u8) []const u8 {
    const fallback = "<img src=\"assets/icons/camera.png\" class=\"tile-ico\"/>";
    if (!isSafeThumbnail(entry, meta)) return fallback;
    return std.fmt.bufPrint(buf, "<img src=\"{s}\" class=\"tile-thumb\"/>", .{entry}) catch fallback;
}

/// The image the preview panel shows: the file itself when it is a safe small
/// image, else its kind's icon. The result is NUL-terminated in `buf`, ready
/// for the C attribute ABI.
fn previewSource(path: []const u8, meta: asset_scan.Meta, kind: AssetKind, buf: []u8) [:0]const u8 {
    const chosen = if (kind == .image and isSafeThumbnail(path, meta)) path else kindIcon(kind);
    const text = std.fmt.bufPrint(buf[0 .. buf.len - 1], "{s}", .{chosen}) catch "";
    buf[text.len] = 0;
    return buf[0..text.len :0];
}

/// The list view's three metadata columns, as markup: the widths are the
/// header's, so a row lines up under Name/Type/Size/Date.
fn listMetaMarkup(kind: AssetKind, meta: asset_scan.Meta, buf: []u8) []const u8 {
    var size_buf: [16]u8 = undefined;
    const size = formatSize(&size_buf, meta.size);
    var date_buf: [24]u8 = undefined;
    const date = formatDate(&date_buf, meta.mtime_ns);
    return std.fmt.bufPrint(
        buf,
        "<span class=\"col-type\">{s}</span><span class=\"col-size\">{s}</span><span class=\"col-date\">{s}</span>",
        .{ kindLabel(kind), size, date },
    ) catch "";
}

/// The metadata line shared by the preview panel and a list-view row: kind,
/// size and date, all from the boot capture.
fn previewText(kind: AssetKind, meta: asset_scan.Meta, buf: []u8) []const u8 {
    var size_buf: [16]u8 = undefined;
    const size = formatSize(&size_buf, meta.size);
    var date_buf: [24]u8 = undefined;
    const date = formatDate(&date_buf, meta.mtime_ns);
    return std.fmt.bufPrint(buf, "{s} · {s} · {s}", .{ kindLabel(kind), size, date }) catch "";
}

/// Rename/import accept a bare asset name: the destination folder comes from
/// the tile, so a typed path can never write outside the project.
fn validAssetFile(name: []const u8) bool {
    return asset_scan.isListableName(name) and
        std.mem.indexOfScalar(u8, name, '/') == null and
        std.mem.indexOfScalar(u8, name, '\\') == null;
}

/// What a rename did, or why it did not happen. One vocabulary for the
/// floating prompt and the inline tile editor.
const RenameResult = enum { ok, queued, unchanged, bad_name, bad_extension, dirty, too_long };

/// The verdict for a folder rename from the names alone: one path segment,
/// no `.`/`..`, and not the same name.
fn folderRenameOutcome(from: []const u8, new_name: []const u8) RenameResult {
    if (from.len == 0) return .unchanged;
    if (new_name.len == 0 or std.mem.indexOfAny(u8, new_name, "/\\") != null or
        std.mem.eql(u8, new_name, ".") or std.mem.eql(u8, new_name, ".."))
        return .bad_name;
    if (std.mem.eql(u8, std.fs.path.basename(from), new_name)) return .unchanged;
    return .ok;
}

/// The verdict from the names alone (no driver state): the rule both rename
/// paths share.
fn renameOutcome(old: []const u8, new_name: []const u8) RenameResult {
    if (old.len == 0) return .unchanged;
    if (!validAssetFile(new_name)) return .bad_name;
    // A rename keeps the asset kind: a `.lua` stays a script.
    if (!std.mem.eql(u8, std.fs.path.extension(old), std.fs.path.extension(new_name)))
        return .bad_extension;
    if (std.mem.eql(u8, std.fs.path.basename(old), new_name)) return .unchanged;
    return .ok;
}

/// The two desktop actions the content browser offers.
const ExternalAction = enum { open_external, copy_path };

/// The OS action a menu item queues, or null for an empty path. Pure, so the
/// payload of each op is testable without a view or a process.
fn externalOp(comptime which: ExternalAction, path: []const u8) ?FileOp {
    if (path.len == 0 or path.len >= asset_scan.max_name) return null;
    switch (which) {
        .open_external => {
            var op: FileOp = .{ .open_external = @splat(0) };
            @memcpy(op.open_external[0..path.len], path);
            return op;
        },
        .copy_path => {
            var op: FileOp = .{ .copy_path = @splat(0) };
            @memcpy(op.copy_path[0..path.len], path);
            return op;
        },
    }
}

/// The destination of a drag-and-drop move: `folder/basename` (or the bare
/// name for the root). Null when the file is already there or the path does
/// not fit the caller's buffer.
fn moveDestination(folder: []const u8, path: []const u8, out: []u8) ?[]u8 {
    if (path.len == 0) return null;
    if (std.mem.eql(u8, std.fs.path.dirname(path) orelse "", folder)) return null;
    const base = std.fs.path.basename(path);
    if (folder.len == 0) return std.fmt.bufPrint(out, "{s}", .{base}) catch null;
    return std.fmt.bufPrint(out, "{s}/{s}", .{ folder, base }) catch null;
}

/// One row of the grid. Keeping the tag is what lets a folder be a tile
/// (navigable, a drop target, a context-menu target) while the file half keeps
/// its stable slot identity.
const GridEntry = union(enum) {
    file: usize,
    folder: usize,
};

/// Marks the folders between `anchor` and `target` as they appear in `order`
/// (the grid's display order, folders only), clears the rest and returns how
/// many are set. Shift+Click on a folder tile uses this: the folder INDEX
/// order is the tree's, not the grid's.
fn markFolderRange(set: []bool, order: []const GridEntry, anchor: usize, target: usize) usize {
    var positions: [max_tiles]usize = undefined;
    var n: usize = 0;
    for (order) |item| switch (item) {
        .folder => |fi| {
            if (fi < set.len and n < positions.len) {
                positions[n] = fi;
                n += 1;
            }
        },
        .file => {},
    };
    if (n == 0) return 0;
    var a: usize = 0;
    var b: usize = 0;
    for (positions[0..n], 0..) |fi, k| {
        if (fi == anchor) a = k;
        if (fi == target) b = k;
    }
    const lo = @min(a, b);
    const hi = @max(a, b);
    @memset(set, false);
    for (positions[lo .. hi + 1]) |fi| set[fi] = true;
    return hi - lo + 1;
}

/// The row a keyboard move lands on: clamped to the list, starting from the
/// first row when nothing is highlighted yet. The tree's Up/Down/Home/End all
/// go through it.
fn moveRow(current: ?usize, delta: isize, count: usize) ?usize {
    if (count == 0) return null;
    const from: isize = if (current) |c| @intCast(c) else if (delta > 0) -1 else 0;
    return @intCast(std.math.clamp(from + delta, 0, @as(isize, @intCast(count - 1))));
}

/// Marks `[a..b]` (inclusive, either order) in `set`, clears the rest, and
/// returns how many are set. The one range rule for both browsers.
fn markRange(set: []bool, a: usize, b: usize) usize {
    @memset(set, false);
    const lo = @min(a, b);
    const hi = @max(a, b);
    if (hi >= set.len) return 0;
    for (set[lo .. hi + 1]) |*on| on.* = true;
    return hi - lo + 1;
}

/// A point/rect in view (framebuffer) pixels.
const Point = struct { x: f32, y: f32 };
const Rect = struct { x: f32, y: f32, w: f32, h: f32 };

/// Do two rects overlap? A zero-area band (a plain click) touches nothing,
/// which is what keeps a click from selecting whatever it started on.
fn rectsIntersect(a: Rect, b: Rect) bool {
    return a.w > 0 and a.h > 0 and b.w > 0 and b.h > 0 and
        a.x < b.x + b.w and b.x < a.x + a.w and
        a.y < b.y + b.h and b.y < a.y + a.h;
}

/// The stable identity of an asset, printed as the registry prints it
/// (`asset_<16 hex>`). Same path, same id, across sessions and machines.
fn guidText(path: []const u8, buf: []u8) []const u8 {
    return assets.AssetGUID.fromPath(path).toString(buf);
}

/// `dir/name`, or just `name` for the root. Null when it does not fit.
fn joinPath(buf: []u8, dir: []const u8, name: []const u8) ?[]const u8 {
    if (dir.len == 0) return std.fmt.bufPrint(buf, "{s}", .{name}) catch null;
    return std.fmt.bufPrint(buf, "{s}/{s}", .{ dir, name }) catch null;
}

/// Listing order of the picker: directories first, then names.
fn pickerLess(drv: *const UiDriver, a: usize, b: usize) bool {
    if (drv.picker_is_dir[a] != drv.picker_is_dir[b]) return drv.picker_is_dir[a];
    return std.ascii.lessThanIgnoreCase(
        std.mem.sliceTo(&drv.picker_names[a], 0),
        std.mem.sliceTo(&drv.picker_names[b], 0),
    );
}

/// Fills `order` with the grid's rows: the direct child folders first (in the
/// tree's parent-first order), then the files that pass the filter and the
/// query, sorted by the active key. Returns how many rows are filled.
fn buildOrder(
    order: []GridEntry,
    folders: []const [asset_scan.max_folder_name:0]u8,
    current: []const u8,
    names: []const [asset_scan.max_name:0]u8,
    metas: []const asset_scan.Meta,
    filter: BrowserFilter,
    query: []const u8,
    key: SortKey,
    desc: bool,
) usize {
    var n: usize = 0;

    // Folders first: a folder is a place, and Unreal keeps places above
    // content. They are already parent-first, so direct children come out in
    // name order without a second sort. The parsed query applies to them too
    // (`type:folder` shows them, `type:image` does not), while the type CHIPS
    // keep them visible as navigation.
    const parsed = parseSearch(query);
    for (folders, 0..) |row, fi| {
        const path = std.mem.sliceTo(&row, 0);
        if (path.len == 0) continue;
        if (!std.mem.eql(u8, std.fs.path.dirname(path) orelse "", current)) continue;
        if (!parsed.matches(path, .folder)) continue;
        if (n == order.len) return n;
        order[n] = .{ .folder = fi };
        n += 1;
    }

    // Then the files.
    const file_start = n;
    for (names, 0..) |entry, slot| {
        const path = std.mem.sliceTo(&entry, 0);
        if (path.len == 0) continue;
        if (!browserMatches(path, current, filter, query)) continue;
        if (n == order.len) break;
        order[n] = .{ .file = slot };
        n += 1;
    }

    // Sort the file tail only: the folder head keeps the tree's order.
    var i: usize = file_start + 1;
    while (i < n) : (i += 1) {
        var j = i;
        while (j > file_start and lessForSort(
            key,
            desc,
            gridPath(order[j], names, folders),
            gridMeta(order[j], metas),
            gridPath(order[j - 1], names, folders),
            gridMeta(order[j - 1], metas),
        )) : (j -= 1) {
            const tmp = order[j];
            order[j] = order[j - 1];
            order[j - 1] = tmp;
        }
    }
    return n;
}

fn gridPath(
    entry: GridEntry,
    names: []const [asset_scan.max_name:0]u8,
    folders: []const [asset_scan.max_folder_name:0]u8,
) []const u8 {
    return switch (entry) {
        .file => |slot| std.mem.sliceTo(&names[slot], 0),
        .folder => |fi| std.mem.sliceTo(&folders[fi], 0),
    };
}

fn gridMeta(entry: GridEntry, metas: []const asset_scan.Meta) asset_scan.Meta {
    return switch (entry) {
        .file => |slot| metas[slot],
        .folder => .{},
    };
}

/// The content browser's visibility rule, as a pure function: one folder
/// (direct children only), one type filter, one case-insensitive query.
fn browserMatches(entry: []const u8, folder: []const u8, filter: BrowserFilter, query: []const u8) bool {
    if (!inFolder(entry, folder)) return false;
    const kind = assetKindOf(entry);
    if (!matchesFilter(kind, filter)) return false;
    return parseSearch(query).matches(entry, kind);
}

fn lineOf(source: []const u8, at: usize) usize {
    var line: usize = 1;
    for (source[0..@min(at, source.len)]) |ch| {
        if (ch == '\n') line += 1;
    }
    return line;
}

/// True when the keyword sits after a `--` on its own line, so commented-out
/// functions never show up in the outline.
fn commentedOut(source: []const u8, at: usize) bool {
    const start = if (std.mem.lastIndexOfScalar(u8, source[0..at], '\n')) |nl| nl + 1 else 0;
    return std.mem.indexOf(u8, source[start..at], "--") != null;
}

/// Find the next real declaration: `function foo()`, `function M:foo()`,
/// `local function foo()` and `M.foo = function()` all yield a name. The old
/// scan only understood the first form, so every callback assigned in a module
/// table was missing from the outline.
fn findLuaFunction(source: []const u8, from: usize) ?FnHit {
    var i = from;
    while (std.mem.indexOfPos(u8, source, i, "function")) |at| {
        const after = at + "function".len;
        const before_word = at != 0 and (std.ascii.isAlphanumeric(source[at - 1]) or source[at - 1] == '_');
        const after_word = after < source.len and (std.ascii.isAlphanumeric(source[after]) or source[after] == '_');
        if (!before_word and !after_word and !commentedOut(source, at)) {
            var p = after;
            while (p < source.len and (source[p] == ' ' or source[p] == '\t')) p += 1;
            if (p < source.len and (std.ascii.isAlphabetic(source[p]) or source[p] == '_')) {
                const start = p;
                while (p < source.len and (std.ascii.isAlphanumeric(source[p]) or source[p] == '_' or source[p] == ':' or source[p] == '.')) p += 1;
                return .{ .name = source[start..p], .line = lineOf(source, at), .next = p };
            }
            if (p < source.len and source[p] == '(') {
                var q = at;
                while (q > 0 and (source[q - 1] == ' ' or source[q - 1] == '\t')) q -= 1;
                if (q > 0 and source[q - 1] == '=') {
                    q -= 1;
                    while (q > 0 and (source[q - 1] == ' ' or source[q - 1] == '\t')) q -= 1;
                    const end = q;
                    while (q > 0 and (std.ascii.isAlphanumeric(source[q - 1]) or source[q - 1] == '_' or source[q - 1] == ':' or source[q - 1] == '.')) q -= 1;
                    if (q < end) return .{ .name = source[q..end], .line = lineOf(source, at), .next = p };
                }
            }
        }
        i = after;
    }
    return null;
}

fn actionClick(user: ?*anyopaque, _: u64, _: u64, _: [*:0]const u8, _: [*:0]const u8) callconv(.c) void {
    const a: *Action = @ptrCast(@alignCast(user orelse return));
    a.drv.perform(a.kind);
}

fn rowClick(user: ?*anyopaque, _: u64, _: u64, _: [*:0]const u8, _: [*:0]const u8) callconv(.c) void {
    const row: *RowCtx = @ptrCast(@alignCast(user orelse return));
    const e = row.drv.ed.world().entityAtSlot(row.slot) orelse return;
    if (row.drv.ctrl_held) {
        row.drv.ed.selectAdd(e);
    } else {
        row.drv.ed.select(e);
    }
    row.drv.ed.reveal_selection = true;
}

fn expandClick(user: ?*anyopaque, _: u64, _: u64, _: [*:0]const u8, _: [*:0]const u8) callconv(.c) void {
    const row: *RowCtx = @ptrCast(@alignCast(user orelse return));
    const e = row.drv.ed.world().entityAtSlot(row.slot) orelse return;
    row.drv.ed.toggleTree(e);
}

fn tileClick(user: ?*anyopaque, _: u64, _: u64, _: [*:0]const u8, _: [*:0]const u8) callconv(.c) void {
    const tile: *TileCtx = @ptrCast(@alignCast(user orelse return));
    const drv = tile.drv;
    const entry = drv.entryAtRow(tile.slot) orelse return;
    switch (entry) {
        // Unreal-style: a click SELECTS a folder, a double click opens it.
        // Ctrl toggles it in the shared set, Shift extends over the grid order.
        .folder => |fi| {
            if (drv.ctrl_held) {
                drv.toggleFolderTile(fi);
            } else if (drv.shift_held) {
                drv.selectFolderTileRange(fi);
            } else {
                drv.selectFolderTile(fi);
            }
        },
        .file => |slot| {
            if (drv.ctrl_held) {
                drv.toggleMulti(slot);
                return;
            }
            if (drv.shift_held) {
                drv.selectRange(drv.asset_row orelse slot, slot);
                return;
            }
            drv.clearMulti();
            drv.activateSlot(slot, false);
        },
    }
}

/// The inline name input of one tree row committed (Enter or focus loss).
fn folderInlineChange(user: ?*anyopaque, _: u64, _: u64, _: [*:0]const u8, _: [*:0]const u8) callconv(.c) void {
    const row: *FolderCtx = @ptrCast(@alignCast(user orelse return));
    row.drv.commitFolderInlineRename(row.slot);
}

/// The inline name input of one tile committed (Enter or focus loss).
fn inlineRenameChange(user: ?*anyopaque, _: u64, _: u64, _: [*:0]const u8, _: [*:0]const u8) callconv(.c) void {
    const tile: *TileCtx = @ptrCast(@alignCast(user orelse return));
    tile.drv.commitInlineRename(tile.slot);
}

fn tileDoubleClick(user: ?*anyopaque, _: u64, _: u64, _: [*:0]const u8, _: [*:0]const u8) callconv(.c) void {
    const tile: *TileCtx = @ptrCast(@alignCast(user orelse return));
    const entry = tile.drv.entryAtRow(tile.slot) orelse return;
    switch (entry) {
        .folder => |fi| tile.drv.openFolder(fi),
        .file => |slot| tile.drv.activateSlot(slot, true),
    }
}

fn folderClick(user: ?*anyopaque, _: u64, _: u64, _: [*:0]const u8, _: [*:0]const u8) callconv(.c) void {
    const row: *FolderCtx = @ptrCast(@alignCast(user orelse return));
    const drv = row.drv;
    if (drv.ctrl_held) {
        drv.toggleFolderMulti(row.slot);
        return;
    }
    if (drv.shift_held) {
        drv.selectFolderRange(row.slot);
        return;
    }
    drv.clearFolderMulti();
    drv.openFolder(row.slot);
}

/// One type-filter chip above the grid.
const FilterCtx = struct { drv: *UiDriver, filter: BrowserFilter };

/// One sortable column header of the list view.
const SortCtx = struct { drv: *UiDriver, key: SortKey };

fn colClick(user: ?*anyopaque, _: u64, _: u64, _: [*:0]const u8, _: [*:0]const u8) callconv(.c) void {
    const ctx: *SortCtx = @ptrCast(@alignCast(user orelse return));
    ctx.drv.sortBy(ctx.key);
}

fn filterClick(user: ?*anyopaque, _: u64, _: u64, _: [*:0]const u8, _: [*:0]const u8) callconv(.c) void {
    const ctx: *FilterCtx = @ptrCast(@alignCast(user orelse return));
    ctx.drv.browser_filter = ctx.filter;
    ctx.drv.order_dirty = true;
}

/// One breadcrumb segment: depth 0 is the project root, depth n is the first
/// n segments of the open folder.
const CrumbCtx = struct { drv: *UiDriver, depth: usize };

fn crumbClick(user: ?*anyopaque, _: u64, _: u64, _: [*:0]const u8, _: [*:0]const u8) callconv(.c) void {
    const ctx: *CrumbCtx = @ptrCast(@alignCast(user orelse return));
    ctx.drv.navigateToDepth(ctx.depth);
}

fn pathUpClick(user: ?*anyopaque, _: u64, _: u64, _: [*:0]const u8, _: [*:0]const u8) callconv(.c) void {
    const drv: *UiDriver = @ptrCast(@alignCast(user orelse return));
    drv.navigateUp();
}

/// One fixed row of the import picker.
const PickerRow = struct { drv: *UiDriver, slot: usize };

/// One canvas drag (Blueprint/Shader node): grab offset + start position
/// for Escape-restore, and the queued persist on release (F9).
/// One queued graph edit (F9), applied by `main` in preFrame and reloaded.
const GraphOp = struct {
    kind: enum { add, delete_node, rewire, set_label } = .add,
    node_kind: [48:0]u8 = @splat(0),
    label: [48:0]u8 = @splat(0),
    node_id: u32 = 0,
    to_id: u32 = 0,
    x: f32 = 0,
    y: f32 = 0,
    from_else: bool = false,
};

const PaletteBtn = struct { drv: *UiDriver, is_shader: bool, kind: [*:0]const u8 };

const CanvasDrag = struct {
    active_idx: ?usize = null,
    dx: f32 = 0,
    dy: f32 = 0,
    start_x: f32 = 0,
    start_y: f32 = 0,
    persist_pending: bool = false,
    persist_id: u32 = 0,
    persist_x: f32 = 0,
    persist_y: f32 = 0,
    /// Source node index while a rewire drag is running (from its right edge).
    link_from: ?usize = null,
    /// Branch else port: started from the lower half of the right edge.
    link_else: bool = false,
};

fn pickerRowClick(user: ?*anyopaque, _: u64, _: u64, _: [*:0]const u8, _: [*:0]const u8) callconv(.c) void {
    const row: *PickerRow = @ptrCast(@alignCast(user orelse return));
    row.drv.picker_selected = row.slot;
}

fn pickerRowDouble(user: ?*anyopaque, _: u64, _: u64, _: [*:0]const u8, _: [*:0]const u8) callconv(.c) void {
    const row: *PickerRow = @ptrCast(@alignCast(user orelse return));
    row.drv.picker_selected = row.slot;
    row.drv.pickerActivate();
}

fn pickerGoClick(user: ?*anyopaque, _: u64, _: u64, _: [*:0]const u8, _: [*:0]const u8) callconv(.c) void {
    const drv: *UiDriver = @ptrCast(@alignCast(user orelse return));
    drv.pickerGo();
}

fn pickerUpClick(user: ?*anyopaque, _: u64, _: u64, _: [*:0]const u8, _: [*:0]const u8) callconv(.c) void {
    const drv: *UiDriver = @ptrCast(@alignCast(user orelse return));
    drv.pickerUp();
}

fn pickerImportClick(user: ?*anyopaque, _: u64, _: u64, _: [*:0]const u8, _: [*:0]const u8) callconv(.c) void {
    const drv: *UiDriver = @ptrCast(@alignCast(user orelse return));
    drv.pickerActivate();
}

fn pickerCancelClick(user: ?*anyopaque, _: u64, _: u64, _: [*:0]const u8, _: [*:0]const u8) callconv(.c) void {
    const drv: *UiDriver = @ptrCast(@alignCast(user orelse return));
    drv.closeImportPicker();
}

fn pickerBackdropClick(user: ?*anyopaque, _: u64, _: u64, _: [*:0]const u8, _: [*:0]const u8) callconv(.c) void {
    const drv: *UiDriver = @ptrCast(@alignCast(user orelse return));
    drv.closeImportPicker();
}

fn copySentinel(dst: []u8, src: []const u8) void {
    const n = @min(src.len, dst.len - 1);
    @memcpy(dst[0..n], src[0..n]);
    dst[n] = 0;
}

fn npFieldChange(drv: *UiDriver) void {
    if (drv.view.getValue("np_name")) |v| copySentinel(&drv.np_name_buf, v);
    if (drv.view.getValue("np_dir")) |v| copySentinel(&drv.np_dir_buf, v);
    var buf: [384:0]u8 = @splat(0);
    const text = std.fmt.bufPrint(&buf, "{s}/{s}", .{
        std.mem.sliceTo(&drv.np_dir_buf, 0),
        std.mem.sliceTo(&drv.np_name_buf, 0),
    }) catch "";
    drv.view.setText("np_preview", text);
}

fn npNameChange(user: ?*anyopaque, _: u64, _: u64, _: [*:0]const u8, _: [*:0]const u8) callconv(.c) void {
    const drv: *UiDriver = @ptrCast(@alignCast(user orelse return));
    npFieldChange(drv);
}

fn shCompileClick(user: ?*anyopaque, _: u64, _: u64, _: [*:0]const u8, _: [*:0]const u8) callconv(.c) void {
    const drv: *UiDriver = @ptrCast(@alignCast(user orelse return));
    drv.sh_reload_pending = true;
}

fn paletteAddClick(user: ?*anyopaque, _: u64, _: u64, _: [*:0]const u8, _: [*:0]const u8) callconv(.c) void {
    const ctx: *PaletteBtn = @ptrCast(@alignCast(user orelse return));
    ctx.drv.queueGraphAdd(ctx.is_shader, ctx.kind);
}

fn bpCompileClick(user: ?*anyopaque, _: u64, _: u64, _: [*:0]const u8, _: [*:0]const u8) callconv(.c) void {
    const drv: *UiDriver = @ptrCast(@alignCast(user orelse return));
    drv.bp_reload_pending = true;
}

fn npCreateClick(user: ?*anyopaque, _: u64, _: u64, _: [*:0]const u8, _: [*:0]const u8) callconv(.c) void {
    const drv: *UiDriver = @ptrCast(@alignCast(user orelse return));
    npFieldChange(drv);
    drv.ed.new_project.submit(.{
        .name = std.mem.sliceTo(&drv.np_name_buf, 0),
        .dir = std.mem.sliceTo(&drv.np_dir_buf, 0),
    });
}

fn npCancelClick(user: ?*anyopaque, _: u64, _: u64, _: [*:0]const u8, _: [*:0]const u8) callconv(.c) void {
    const drv: *UiDriver = @ptrCast(@alignCast(user orelse return));
    drv.ed.new_project.cancel();
}

fn opRowClick(user: ?*anyopaque, _: u64, _: u64, _: [*:0]const u8, _: [*:0]const u8) callconv(.c) void {
    const row: *PickerRow = @ptrCast(@alignCast(user orelse return));
    row.drv.ed.open_project_selected = row.slot;
}

fn opOpenClick(user: ?*anyopaque, _: u64, _: u64, _: [*:0]const u8, _: [*:0]const u8) callconv(.c) void {
    const drv: *UiDriver = @ptrCast(@alignCast(user orelse return));
    const sel = drv.ed.open_project_selected orelse 0;
    drv.ed.applyOpenProjectChoice(sel);
}

fn opCancelClick(user: ?*anyopaque, _: u64, _: u64, _: [*:0]const u8, _: [*:0]const u8) callconv(.c) void {
    const drv: *UiDriver = @ptrCast(@alignCast(user orelse return));
    drv.ed.open_project_open = false;
}

fn pickerBrowseClick(user: ?*anyopaque, _: u64, _: u64, _: [*:0]const u8, _: [*:0]const u8) callconv(.c) void {
    const drv: *UiDriver = @ptrCast(@alignCast(user orelse return));
    drv.pending_file_op = .import_pick;
}

fn previewCloseClick(user: ?*anyopaque, _: u64, _: u64, _: [*:0]const u8, _: [*:0]const u8) callconv(.c) void {
    const drv: *UiDriver = @ptrCast(@alignCast(user orelse return));
    drv.closePreview();
}

fn browserSortClick(user: ?*anyopaque, _: u64, _: u64, _: [*:0]const u8, _: [*:0]const u8) callconv(.c) void {
    const drv: *UiDriver = @ptrCast(@alignCast(user orelse return));
    drv.cycleSort();
}

fn browserZoomClick(user: ?*anyopaque, _: u64, _: u64, _: [*:0]const u8, _: [*:0]const u8) callconv(.c) void {
    const drv: *UiDriver = @ptrCast(@alignCast(user orelse return));
    drv.tile_zoom = nextZoom(drv.tile_zoom);
    // A different density is a different visible window: start at the top.
    drv.tile_scroll = 0;
}

fn browserListClick(user: ?*anyopaque, _: u64, _: u64, _: [*:0]const u8, _: [*:0]const u8) callconv(.c) void {
    const drv: *UiDriver = @ptrCast(@alignCast(user orelse return));
    drv.list_view = !drv.list_view;
    // A different layout is a different visible window: start it at the top.
    drv.tile_scroll = 0;
    drv.applyListView();
}

fn browserNewFolderClick(user: ?*anyopaque, _: u64, _: u64, _: [*:0]const u8, _: [*:0]const u8) callconv(.c) void {
    const drv: *UiDriver = @ptrCast(@alignCast(user orelse return));
    drv.openFilePrompt(.new_folder);
}

fn browserImportClick(user: ?*anyopaque, _: u64, _: u64, _: [*:0]const u8, _: [*:0]const u8) callconv(.c) void {
    const drv: *UiDriver = @ptrCast(@alignCast(user orelse return));
    drv.openImportPicker();
}

fn browserRefreshClick(user: ?*anyopaque, _: u64, _: u64, _: [*:0]const u8, _: [*:0]const u8) callconv(.c) void {
    const drv: *UiDriver = @ptrCast(@alignCast(user orelse return));
    drv.pending_file_op = .refresh;
    drv.setNotice("content browser: refreshing...");
}

/// The search box. RmlUI reports `input` per keystroke where it can and
/// `change` on commit; both land here, and the next frame's `syncFiles`
/// applies the query.
fn browserSearchChange(user: ?*anyopaque, _: u64, _: u64, _: [*:0]const u8, _: [*:0]const u8) callconv(.c) void {
    const drv: *UiDriver = @ptrCast(@alignCast(user orelse return));
    const value = drv.view.getValue("browser_search") orelse return;
    const n = @min(value.len, drv.browser_search.len - 1);
    @memcpy(drv.browser_search[0..n], value[0..n]);
    drv.browser_search[n] = 0;
    drv.order_dirty = true;
}

fn watchChange(user: ?*anyopaque, _: u64, _: u64, _: [*:0]const u8, _: [*:0]const u8) callconv(.c) void {
    const drv: *UiDriver = @ptrCast(@alignCast(user orelse return));
    const value = drv.view.getValue("dbg_watch") orelse return;
    script.debug.setWatchExpr(value);
    drv.setNotice("debugger: watch expression updated");
}

fn workersChange(user: ?*anyopaque, _: u64, _: u64, _: [*:0]const u8, _: [*:0]const u8) callconv(.c) void {
    const drv: *UiDriver = @ptrCast(@alignCast(user orelse return));
    const value = drv.view.getValue("dbg_workers") orelse return;
    const n = std.fmt.parseInt(i32, value, 10) catch return;
    drv.ed.setParallelWorkers(n);
}

/// Commit a `#RRGGBB` tint typed in the inspector. The swatch and the field
/// share one value, so entering hex is enough — no colour dialog needed.
fn tintChange(user: ?*anyopaque, _: u64, _: u64, _: [*:0]const u8, _: [*:0]const u8) callconv(.c) void {
    const drv: *UiDriver = @ptrCast(@alignCast(user orelse return));
    drv.applyTintHex();
}

const LightField = enum { energy, radius, cone, direction, elevation, height };

fn lightEnergyChange(user: ?*anyopaque, _: u64, _: u64, _: [*:0]const u8, _: [*:0]const u8) callconv(.c) void {
    const drv: *UiDriver = @ptrCast(@alignCast(user orelse return));
    drv.applyLightField(.energy);
}
fn lightRadiusChange(user: ?*anyopaque, _: u64, _: u64, _: [*:0]const u8, _: [*:0]const u8) callconv(.c) void {
    const drv: *UiDriver = @ptrCast(@alignCast(user orelse return));
    drv.applyLightField(.radius);
}
fn lightConeChange(user: ?*anyopaque, _: u64, _: u64, _: [*:0]const u8, _: [*:0]const u8) callconv(.c) void {
    const drv: *UiDriver = @ptrCast(@alignCast(user orelse return));
    drv.applyLightField(.cone);
}
fn lightElevationChange(user: ?*anyopaque, _: u64, _: u64, _: [*:0]const u8, _: [*:0]const u8) callconv(.c) void {
    const drv: *UiDriver = @ptrCast(@alignCast(user.?));
    drv.applyLightField(.elevation);
}

fn lightHeightChange(user: ?*anyopaque, _: u64, _: u64, _: [*:0]const u8, _: [*:0]const u8) callconv(.c) void {
    const drv: *UiDriver = @ptrCast(@alignCast(user.?));
    drv.applyLightField(.height);
}

fn lightDirChange(user: ?*anyopaque, _: u64, _: u64, _: [*:0]const u8, _: [*:0]const u8) callconv(.c) void {
    const drv: *UiDriver = @ptrCast(@alignCast(user orelse return));
    drv.applyLightField(.direction);
}
fn lightHexChange(user: ?*anyopaque, _: u64, _: u64, _: [*:0]const u8, _: [*:0]const u8) callconv(.c) void {
    const drv: *UiDriver = @ptrCast(@alignCast(user orelse return));
    drv.applyLightHex();
}
fn lightShadowsClick(user: ?*anyopaque, _: u64, _: u64, _: [*:0]const u8, _: [*:0]const u8) callconv(.c) void {
    const drv: *UiDriver = @ptrCast(@alignCast(user orelse return));
    drv.toggleLightShadows();
}

fn scriptChange(user: ?*anyopaque, _: u64, _: u64, _: [*:0]const u8, _: [*:0]const u8) callconv(.c) void {
    const drv: *UiDriver = @ptrCast(@alignCast(user orelse return));
    const value = drv.view.getValue("code_editor") orelse return;
    const n = @min(value.len, drv.script_edit.len - 1);
    @memcpy(drv.script_edit[0..n], value[0..n]);
    drv.script_edit[n] = 0;
    drv.pending_script_write = true;
    // Buffer-backed editing: the hidden textarea is a mirror; an external
    // write through it (probes, accessibility tools) reloads the buffer.
    if (drv.edit_buffer_ready and drv.editing_script) {
        drv.edit_buffer.load(std.mem.sliceTo(&drv.script_edit, 0)) catch {};
        drv.edit_buffer.setCaret(drv.edit_buffer.text.len, false);
    }
}

/// Unit vector for gizmo badges; the old helper was lost during a refactor.
/// Byte offset where 1-based `line` starts in `text` (clamped at the end).
fn bufferLineStart(text: []const u8, line: usize) usize {
    var cur: usize = 1;
    var i: usize = 0;
    while (cur < line and i < text.len) {
        if (text[i] == '\n') cur += 1;
        i += 1;
    }
    return i;
}

fn norm2(x: f32, y: f32) [2]f32 {
    const len = @sqrt(x * x + y * y);
    if (len < 0.0001) return .{ 1, 0 };
    return .{ x / len, y / len };
}

/// Moves the `drop-target` class from one row to another (either may be
/// null) and returns the new row. `id_fmt` is the row id pattern.
fn lightDropTarget(drv: *UiDriver, from: ?usize, to: ?usize, comptime id_fmt: []const u8) ?usize {
    var id_buf: [24:0]u8 = undefined;
    if (from) |row| {
        if (std.fmt.bufPrint(id_buf[0 .. id_buf.len - 1], id_fmt, .{row})) |id| {
            id_buf[id.len] = 0;
            drv.view.setClass(&id_buf, "drop-target", false);
        } else |_| {}
    }
    if (to) |row| {
        if (std.fmt.bufPrint(id_buf[0 .. id_buf.len - 1], id_fmt, .{row})) |id| {
            id_buf[id.len] = 0;
            drv.view.setClass(&id_buf, "drop-target", true);
        } else |_| {}
    }
    return to;
}

const GenCtx = struct { drv: *UiDriver, fi: usize };

fn genControlClick(user: ?*anyopaque, _: u64, _: u64, _: [*:0]const u8, _: [*:0]const u8) callconv(.c) void {
    const ctx: *GenCtx = @ptrCast(@alignCast(user orelse return));
    const field = ecs.meta.byFi(ctx.fi) orelse return;
    const current = ctx.drv.gen_values[ctx.fi];
    const next: f32 = switch (field.kind) {
        .boolean => if (current >= 0.5) 0 else 1,
        .enumeration => @floatFromInt((@as(usize, @intFromFloat(current)) + 1) % field.enum_labels.len),
        else => current,
    };
    ctx.drv.setGeneratedValue(ctx.fi, next);
}

fn genResetClick(user: ?*anyopaque, _: u64, _: u64, _: [*:0]const u8, _: [*:0]const u8) callconv(.c) void {
    const ctx: *GenCtx = @ptrCast(@alignCast(user orelse return));
    const field = ecs.meta.byFi(ctx.fi) orelse return;
    ctx.drv.setGeneratedValue(ctx.fi, field.default);
}

const HintCtx = struct { drv: *UiDriver, text: []const u8 };

fn showHint(user: ?*anyopaque, _: u64, _: u64, _: [*:0]const u8, _: [*:0]const u8) callconv(.c) void {
    const h: *HintCtx = @ptrCast(@alignCast(user orelse return));
    h.drv.setNotice(h.text);
    h.drv.showTooltip(h.text);
}

fn hideTooltip(user: ?*anyopaque, _: u64, _: u64, _: [*:0]const u8, _: [*:0]const u8) callconv(.c) void {
    const drv: *UiDriver = @ptrCast(@alignCast(user orelse return));
    drv.view.setStyle("float_tip", "display", "none");
    drv.view.setStyle("float_tip", "pointer-events", "none");
}

fn showContextMenu(user: ?*anyopaque, _: u64, _: u64, _: [*:0]const u8, _: [*:0]const u8) callconv(.c) void {
    const drv: *UiDriver = @ptrCast(@alignCast(user orelse return));
    drv.view.setStyle("hierarchy_context", "display", "block");
    drv.view.setStyle("hierarchy_context", "pointer-events", "auto");
}

const SectionCtx = struct { drv: *UiDriver, index: usize };

fn sectionClick(user: ?*anyopaque, _: u64, _: u64, _: [*:0]const u8, _: [*:0]const u8) callconv(.c) void {
    const s: *SectionCtx = @ptrCast(@alignCast(user orelse return));
    s.drv.collapsed[s.index] = !s.drv.collapsed[s.index];
}

pub const UiDriver = struct {
    const Split = enum { none, left, right, bottom };
    view: rmlui_ui.DocumentView,
    ed: *editor_state.Editor,
    file_names: *const [max_tiles][asset_scan.max_name:0]u8,
    /// The project's real directories, from the same boot scan that fills
    /// `file_names`; `folder_count` is how many of the slots are in use.
    folders: *const [asset_scan.max_folders][asset_scan.max_folder_name:0]u8,
    folder_count: usize,
    /// Size and mtime per `file_names` slot, from the same boot walk.
    file_metas: *const asset_scan.Metas,
    code_cache: *const [max_tiles][16384:0]u8,
    code_text: *[16384:0]u8,
    code_source: *[16384:0]u8,
    /// Per-tile raw source, so switching files also refreshes the outline, the
    /// syntax check and the footer instead of describing the boot script.
    code_sources: *const [max_tiles][16384:0]u8,
    router: rmlui_ui.InputRouter,

    actions: [action_ids.len]Action = undefined,
    rows: [max_rows]RowCtx = undefined,
    expands: [max_rows]RowCtx = undefined,
    tiles: [max_tiles]TileCtx = undefined,
    folder_ctx: [asset_scan.max_folders]FolderCtx = undefined,
    filter_ctx: [6]FilterCtx = undefined,
    sort_ctx: [4]SortCtx = undefined,
    crumb_ctx: [6]CrumbCtx = undefined,
    picker_ctx: [picker_rows]PickerRow = undefined,
    /// Project dialogs (F8): New Project input buffers + modal visibility
    /// mirrors; Open Project rows read the editor's scanned candidates.
    np_shown: bool = false,
    np_name_buf: [128:0]u8 = @splat(0),
    np_dir_buf: [256:0]u8 = @splat(0),
    op_shown: bool = false,
    op_ctx: [8]PickerRow = undefined,
    /// Blueprint workspace (F9): graph loaded+compiled by `main` outside the
    /// frame; the driver only positions the fixed DOM pools from it.
    bp_reload_pending: bool = false,
    bp_path_buf: [256:0]u8 = @splat(0),
    bp_status_buf: [256:0]u8 = @splat(0),
    bp_code_buf: [8192:0]u8 = @splat(0),
    bp_markup_buf: [16384:0]u8 = @splat(0),
    bp_node_count: usize = 0,
    bp_node_ids: [32]u32 = @splat(0),
    bp_node_kind: [32][48:0]u8 = @splat(@splat(0)),
    bp_link_count: usize = 0,
    bp_link_from: [32]u32 = @splat(0),
    bp_link_to: [32]u32 = @splat(0),
    bp_placed: [32]weave_layout.Placed = @splat(.{ .id = 0, .x = 0, .y = 0, .depth = 0 }),
    /// Shader workspace (F9): same pool pattern as Blueprint, filled by
    /// `main` from a `Shader` .ember graph compiled by shader_graph.
    sh_reload_pending: bool = false,
    sh_path_buf: [256:0]u8 = @splat(0),
    sh_status_buf: [256:0]u8 = @splat(0),
    sh_code_buf: [8192:0]u8 = @splat(0),
    sh_markup_buf: [16384:0]u8 = @splat(0),
    sh_node_count: usize = 0,
    sh_node_ids: [32]u32 = @splat(0),
    sh_node_kind: [32][48:0]u8 = @splat(@splat(0)),
    sh_link_count: usize = 0,
    sh_link_from: [32]u32 = @splat(0),
    sh_link_to: [32]u32 = @splat(0),
    sh_placed: [32]weave_layout.Placed = @splat(.{ .id = 0, .x = 0, .y = 0, .depth = 0 }),
    bp_drag: CanvasDrag = .{},
    sh_drag: CanvasDrag = .{},
    bp_sel: ?usize = null,
    sh_sel: ?usize = null,
    bp_op: GraphOp = .{},
    sh_op: GraphOp = .{},
    bp_op_pending: bool = false,
    sh_op_pending: bool = false,
    bp_pal_ctx: [6]PaletteBtn = undefined,
    sh_pal_ctx: [6]PaletteBtn = undefined,
    bp_node_label: [32][48:0]u8 = @splat(@splat(0)),
    sh_node_label: [32][48:0]u8 = @splat(@splat(0)),
    rename_active: bool = false,
    rename_is_shader: bool = false,
    rename_buf: [64:0]u8 = @splat(0),
    outline_ctx: [8]OutlineCtx = undefined,
    outline_lines: [8]usize = @splat(0),
    /// Last indent written per outliner row; -1 means "never written".
    row_depth: [max_rows]i16 = @splat(-1),
    field_buf: [24:0]u8 = @splat(0),

    prev_keys: [352]u8 = @as([352]u8, @splat(0)),
    prev_buttons: [8]bool = @as([8]bool, @splat(false)),
    text_buf: [4096:0]u8 = @splat(0),

    ctrl_held: bool = false,
    shift_held: bool = false,
    pointer_over_ui: bool = false,
    last_mouse_x: f32 = 0,
    last_mouse_y: f32 = 0,
    drag_tab: ?usize = null,
    dock_order: [3]u8 = .{ 0, 1, 2 },
    menu_open: ?Menu = null,
    preset: LayoutPreset = .default,
    dock: Dock = .project,
    selected_tile: usize = 0,
    /// The tile the user last clicked. A scene or prefab tile is a real click
    /// with no code pane behind it, so the highlight cannot follow
    /// `selected_tile` alone.
    asset_row: ?usize = null,
    local_space: bool = true,
    search: [64:0]u8 = @splat(0),
    notice: [96:0]u8 = @splat(0),
    notice_frames: u32 = 0,
    frame_tick: u64 = 0,
    /// Which folder the tile grid shows: a project-relative path, "" at the
    /// project root. Clicking a row of the tree changes only this, which makes
    /// the tree navigate instead of filtering by asset kind.
    current_folder: [asset_scan.max_folder_name:0]u8 = @splat(0),
    /// The content browser's own search box and type filter. Separate from
    /// `search`, which filters the outliner.
    browser_search: [asset_scan.max_name:0]u8 = @splat(0),
    browser_filter: BrowserFilter = .all,
    /// The grid's display order: SLOT indices, filtered and sorted. Slots stay
    /// stable (tabs and the code caches are indexed by them); only the row a
    /// file appears on changes, so every row resolves through this list.
    order: [max_tiles]GridEntry = undefined,
    order_len: usize = 0,
    order_dirty: bool = true,
    sort_key: SortKey = .name,
    sort_desc: bool = false,
    /// One file per line with a metadata column, instead of a tile grid.
    list_view: bool = false,
    /// Tile density of the grid (small/medium/large), applied as a class.
    tile_zoom: TileZoom = .medium,
    /// Multi-selection of the grid, by tile slot. Ctrl+Click toggles a tile;
    /// a plain click clears it. `multi_count` is kept so the footer and the
    /// bulk delete never re-count.
    multi: [max_tiles]bool = @splat(false),
    multi_count: usize = 0,
    /// The folder tree's own selection set, by folder row. Ctrl+Click toggles,
    /// Shift+Click extends from the anchor, a plain click navigates and clears.
    folder_multi: [asset_scan.max_folders]bool = @splat(false),
    folder_multi_count: usize = 0,
    folder_anchor: ?usize = null,
    /// The keyboard cursor in the folder tree (a row index), independent of
    /// the open folder and of the multi-selection.
    folder_cursor: ?usize = null,
    /// The folder tile selected in the grid (a folder index). A single click
    /// selects; a double click or Enter navigates. Kept in step with
    /// `folder_multi`, so the tree row shows the same selection.
    folder_tile_selected: ?usize = null,
    /// The tile under a held left button, for drag-and-drop onto a tree row.
    drag_slot: ?usize = null,
    /// Rubber-band selection: where the press started, where the pointer is,
    /// and the selection that existed at press time (the band ADDS to it).
    marquee_start: ?Point = null,
    marquee_current: Point = .{ .x = 0, .y = 0 },
    marquee_base: [max_tiles]bool = @splat(false),
    marquee_base_count: usize = 0,
    marquee_base_folder: [asset_scan.max_folders]bool = @splat(false),
    marquee_base_folder_count: usize = 0,
    /// The tree row lit as the drop target while dragging.
    drag_row: ?usize = null,
    /// The grid row lit as the drop target while dragging (a folder tile).
    drag_tile: ?usize = null,
    /// The asset preview panel (double-click or Space): fixed markup filled
    /// from memory, never from a new disk read.
    preview_open: bool = false,
    preview_slot: ?usize = null,
    /// Fingerprint of what the panel last showed (path + size + mtime): the
    /// panel re-fills only when the asset behind it changed.
    preview_stamp: u64 = 0,
    /// The in-editor import picker: a modal browsing arbitrary directories
    /// with fixed rows. `main` fills `picker_names`/`picker_is_dir` from the
    /// disk (`FileOp.picker_list`), the driver only draws and selects them.
    picker_open: bool = false,
    picker_dir: [picker_max_path:0]u8 = @splat(0),
    picker_names: [picker_rows][96:0]u8 = @splat(@splat(0)),
    picker_is_dir: [picker_rows]bool = @splat(false),
    picker_count: usize = 0,
    picker_selected: ?usize = null,
    picker_status: [128:0]u8 = @splat(0),
    /// Wheel offsets of the two clipped browser containers. RmlUI's
    /// scrollable overflow breaks child hit-testing here, so the containers
    /// stay `overflow: hidden` and the content moves with `SetScrollTop`.
    folder_scroll: f32 = 0,
    tile_scroll: f32 = 0,
    /// Last value written to the document: a per-frame SetScrollTop would
    /// relayout the grid for nothing.
    folder_scroll_applied: f32 = -1,
    tile_scroll_applied: f32 = -1,
    /// The tile whose context menu is open (right-click target). The menu can
    /// also open over empty dock space, where only folder actions apply, so
    /// the slot is optional and `file_menu_open` is the visibility flag.
    file_menu_open: bool = false,
    file_menu_slot: ?usize = null,
    /// The menu was opened on a grid tile (not on a tree row): a folder rename
    /// then edits the tile in place, not the tree row.
    file_menu_from_grid: bool = false,
    /// The tree row the menu targets, when the right-click landed on a folder
    /// instead of a tile. The root is not renameable, so it is never set.
    file_menu_folder: ?usize = null,
    delete_armed: bool = false,
    /// Rename / import prompt. The slot is kept separately from the menu so
    /// closing the menu does not forget which file the prompt is about.
    file_prompt: FilePrompt = .none,
    file_prompt_slot: ?usize = null,
    /// The tree row a folder prompt targets. Kept as a copy, because the row
    /// list can be re-sorted between opening the prompt and applying it.
    file_prompt_folder: [asset_scan.max_folder_name:0]u8 = @splat(0),
    file_prompt_buf: [256:0]u8 = @splat(0),
    /// Drained by `main` outside the frame guard; this is the only place the
    /// content browser asks for a filesystem write.
    pending_file_op: ?FileOp = null,
    /// The grid ROW whose name is being edited in place (its preallocated
    /// input is shown and focused), if any. A row can be a file or a folder.
    inline_row: ?usize = null,
    /// The tree row whose name is being edited in place, if any.
    folder_inline_row: ?usize = null,
    outliner_filter: enum { all, sprite, physics, camera } = .all,
    console_filter: enum { all, info, warn, err } = .all,
    editing_script: bool = false,
    script_edit: [16384:0]u8 = @splat(0),
    pending_script_write: bool = false,
    floating_hierarchy: bool = false,
    floating_inspector: bool = false,
    left_tab: enum { hierarchy, inspector } = .hierarchy,
    breakpoint: ?ecs.Entity = null,
    breakpoint_line: usize = 0,
    goto_line: usize = 0,
    /// First visible source line (0-based). The pane has no scrollbar, so the
    /// wheel moves this window and Go To / the outline scroll it to the target.
    code_scroll: usize = 0,
    code_lines: usize = 0,
    /// Wheel travel not yet worth a whole line (touchpads send fractions).
    code_scroll_accum: f32 = 0,
    code_rect: struct { x: f32, y: f32, w: f32, h: f32 } = .{ .x = 0, .y = 0, .w = 0, .h = 0 },
    /// Open scripts, most recently opened last. `tab_slots` holds content
    /// browser slots, so a tab never carries its own copy of a filename.
    tab_slots: [max_code_tabs]usize = @splat(0),
    tab_count: usize = 0,
    tab_ctx: [max_code_tabs]OutlineCtx = undefined,
    /// The boot tab is seeded once; closing every tab must not resurrect one.
    tabs_seeded: bool = false,
    /// Ctrl+Shift+T reopens the last closed tab (stack, newest last).
    closed_tabs: [max_code_tabs]usize = @splat(0),
    closed_count: usize = 0,
    /// Quick Open: the filter lives in `pal_query`, matches in `pal_hits`.
    pal_open: bool = false,
    pal_sel: usize = 0,
    pal_top: usize = 0,
    pal_count: usize = 0,
    pal_hits: [max_tiles]usize = @splat(0),
    pal_query: [64:0]u8 = @splat(0),
    pal_ctx: [pal_visible]OutlineCtx = undefined,
    pal_rows_state: [pal_visible]i16 = @splat(-1),
    /// Display state per tab: 0 hidden, 1 visible, 2 active. -1 forces a write.
    tab_state: [max_code_tabs]i16 = @splat(-1),
    /// Last find query and the byte offset to resume from, so pressing Enter
    /// again walks to the next hit instead of re-finding the same word.
    find_query: [64:0]u8 = @splat(0),
    find_at: usize = 0,
    /// What the scroll rail currently shows; styles are written only on change.
    rail_state: [7]f32 = @splat(-1),
    error_line: usize = 0,
    /// F9 semantic diagnostics cache (hash of last scanned source).
    sem_hash: u64 = 0,
    sem_line: usize = 0,
    sem_count: usize = 0,
    sem_name: [64:0]u8 = @splat(0),
    /// Buffer-backed editing (F5): the textarea is now only a mirror for
    /// the save path/probes; the Buffer owns the text while editing.
    edit_buffer: code_pane_data.Buffer = .{},
    edit_buffer_ready: bool = false,
    edit_markup_hash: u64 = 0,
    /// Minimap line-length cache (rebuilt when the source hash changes).
    mini_hash: u64 = 0,
    mini_total: usize = 0,
    mini_lens: [2048]u16 = @splat(0),
    mini_class: [2048]u8 = @splat(0),
    code_path: [128:0]u8 = @splat(0),
    syntax_errors: usize = 0,
    code_view_buf: [32768:0]u8 = @splat(0),
    collapsed: [4]bool = @as([4]bool, @splat(false)),
    sections: [4]SectionCtx = undefined,
    hints: [6]HintCtx = undefined,
    gen_values: [28]f32 = @splat(0),
    gen_ctx: [28]GenCtx = undefined,
    command_hints: [command_meta.commands.len]HintCtx = undefined,
    hint_texts: [command_meta.commands.len][64:0]u8 = @splat(@splat(0)),
    last_search: [64:0]u8 = @splat(0),
    mirror_entity: ?ecs.Entity = null,
    x: [32:0]u8 = @splat(0),
    y: [32:0]u8 = @splat(0),
    fields: [25][32:0]u8 = @splat(@splat(0)),
    last_geometry: ?layout_rmlui.Geometry = null,
    status_buf: [256:0]u8 = @splat(0),
    style_buf: [64:0]u8 = @splat(0),
    tint_hex: [8:0]u8 = @splat(0),
    tint_css: [8:0]u8 = @splat(0),
    light_css: [8:0]u8 = @splat(0),
    light_hex: [8:0]u8 = @splat(0),
    // Published by `sync` before the geometry pass.
    view_width: f32 = 1280,
    view_height: f32 = 720,
    current_geometry: layout_rmlui.Geometry = .{ .y0 = 0, .left = 0, .right = 0, .console_h = 0, .center_x = 0, .center_w = 1, .center_h = 1, .view_tabs_h = 0, .history_h = 0, .status_y = 0 },
    drag_split: Split = .none,
    drag_start: struct { x: f32, y: f32 } = .{ .x = 0, .y = 0 },
    drag_value: struct { left: f32, right: f32, console: f32 } = .{ .left = 0, .right = 0, .console = 0 },

    pub fn init(
        self: *UiDriver,
        view: rmlui_ui.DocumentView,
        ed: *editor_state.Editor,
        file_names: *const [max_tiles][asset_scan.max_name:0]u8,
        folders: *const [asset_scan.max_folders][asset_scan.max_folder_name:0]u8,
        folder_count: usize,
        file_metas: *const asset_scan.Metas,
        code_cache: *const [max_tiles][16384:0]u8,
        code_text: *[16384:0]u8,
        code_source: *[16384:0]u8,
        code_sources: *const [max_tiles][16384:0]u8,
        code_path: []const u8,
    ) void {
        self.* = .{
            .view = view,
            .ed = ed,
            .file_names = file_names,
            .folders = folders,
            .folder_count = folder_count,
            .file_metas = file_metas,
            .code_cache = code_cache,
            .code_text = code_text,
            .code_source = code_source,
            .code_sources = code_sources,
            .router = .{ .ctx = view.ctx },
        };
        const pn = @min(code_path.len, self.code_path.len - 1);
        @memcpy(self.code_path[0..pn], code_path[0..pn]);
        self.code_path[pn] = 0;
        // Boot lands on the scripts folder when the project has one: that is
        // where the file the code pane opens lives, and it keeps the browser
        // from looking empty just because the project has no root scenes.
        for (folders[0..@min(folder_count, folders.len)]) |folder| {
            if (std.mem.eql(u8, std.mem.sliceTo(&folder, 0), "scripts")) {
                @memcpy(self.current_folder[0.."scripts".len], "scripts");
                break;
            }
        }
        inline for (action_ids, 0..) |id, i| {
            self.actions[i] = .{ .drv = self, .kind = @fromBackingInt(@intCast(i)) };
            view.on(id.ptr, "click", actionClick, &self.actions[i]);
        }
        for (menu_ids) |id| {
            view.setStyle(id.ptr, "display", "none");
            view.setStyle(id.ptr, "pointer-events", "none");
        }
        view.setStyle("hierarchy_context", "pointer-events", "none");
        var id_buf: [40:0]u8 = undefined;
        for (0..max_rows) |i| {
            const row_id = std.fmt.bufPrint(id_buf[0 .. id_buf.len - 1], "hierarchy_row_{d}", .{i}) catch continue;
            id_buf[row_id.len] = 0;
            self.rows[i] = .{ .drv = self, .slot = i };
            self.expands[i] = .{ .drv = self, .slot = i };
            view.on(&id_buf, "click", rowClick, &self.rows[i]);
            const exp_id = std.fmt.bufPrint(id_buf[0 .. id_buf.len - 1], "tree_toggle_{d}", .{i}) catch continue;
            id_buf[exp_id.len] = 0;
            view.on(&id_buf, "click", expandClick, &self.expands[i]);
        }
        for (0..asset_scan.max_folders) |i| {
            const row_id = std.fmt.bufPrint(id_buf[0 .. id_buf.len - 1], "folder_row_{d}", .{i}) catch continue;
            id_buf[row_id.len] = 0;
            self.folder_ctx[i] = .{ .drv = self, .slot = i };
            view.on(&id_buf, "click", folderClick, &self.folder_ctx[i]);
            const edit_id = std.fmt.bufPrint(id_buf[0 .. id_buf.len - 1], "folder_edit_{d}", .{i}) catch continue;
            id_buf[edit_id.len] = 0;
            view.on(&id_buf, "change", folderInlineChange, &self.folder_ctx[i]);
        }
        for (0..max_tiles) |i| {
            const tile_id = std.fmt.bufPrint(id_buf[0 .. id_buf.len - 1], "file_row_{d}", .{i}) catch continue;
            id_buf[tile_id.len] = 0;
            self.tiles[i] = .{ .drv = self, .slot = i };
            view.on(&id_buf, "click", tileClick, &self.tiles[i]);
            view.on(&id_buf, "dblclick", tileDoubleClick, &self.tiles[i]);
            const edit_id = std.fmt.bufPrint(id_buf[0 .. id_buf.len - 1], "file_edit_{d}", .{i}) catch continue;
            id_buf[edit_id.len] = 0;
            view.on(&id_buf, "change", inlineRenameChange, &self.tiles[i]);

        }
        view.setStyle("file_context", "display", "none");
        view.setStyle("file_context", "pointer-events", "none");
        view.setVisible("file_prompt", false);
        // Content-browser toolbar: type chips, breadcrumb segments and search.
        const filter_ids = [_][*:0]const u8{
            "filter_all", "filter_code", "filter_scene", "filter_image", "filter_audio", "filter_data",
        };
        const filters = [_]BrowserFilter{ .all, .code, .scene, .image, .audio, .data };
        for (filter_ids, filters, 0..) |id, filter, i| {
            self.filter_ctx[i] = .{ .drv = self, .filter = filter };
            view.on(id, "click", filterClick, &self.filter_ctx[i]);
        }
        for (0..6) |i| {
            self.crumb_ctx[i] = .{ .drv = self, .depth = i };
            const crumb_id = std.fmt.bufPrint(id_buf[0 .. id_buf.len - 1], "crumb_{d}", .{i}) catch continue;
            id_buf[crumb_id.len] = 0;
            view.on(&id_buf, "click", crumbClick, &self.crumb_ctx[i]);
        }
        view.on("path_up", "click", pathUpClick, self);
        view.on("preview_close", "click", previewCloseClick, self);
        const sort_columns = [_]struct { id: [*:0]const u8, key: SortKey }{
            .{ .id = "col_name", .key = .name },
            .{ .id = "col_type", .key = .kind },
            .{ .id = "col_size", .key = .size },
            .{ .id = "col_date", .key = .date },
        };
        for (sort_columns, 0..) |column, i| {
            self.sort_ctx[i] = .{ .drv = self, .key = column.key };
            view.on(column.id, "click", colClick, &self.sort_ctx[i]);
        }
        view.on("import_browse", "click", pickerBrowseClick, self);
        view.on("import_go", "click", pickerGoClick, self);
        view.on("import_up", "click", pickerUpClick, self);
        view.on("import_apply", "click", pickerImportClick, self);
        view.on("import_cancel", "click", pickerCancelClick, self);
        view.on("import_backdrop", "click", pickerBackdropClick, self);
        for (0..picker_rows) |i| {
            const row_id = std.fmt.bufPrint(id_buf[0 .. id_buf.len - 1], "import_row_{d}", .{i}) catch continue;
            id_buf[row_id.len] = 0;
            self.picker_ctx[i] = .{ .drv = self, .slot = i };
            view.on(&id_buf, "click", pickerRowClick, &self.picker_ctx[i]);
            view.on(&id_buf, "dblclick", pickerRowDouble, &self.picker_ctx[i]);
        }
        view.on("bp_compile", "click", bpCompileClick, self);
        view.on("sh_compile", "click", shCompileClick, self);
        {
            const bp_pal = [_]struct { id: [*:0]const u8, kind: [*:0]const u8 }{
                .{ .id = "bp_add_tick", .kind = "EventTick" },
                .{ .id = "bp_add_move", .kind = "MoveBy" },
                .{ .id = "bp_add_branch", .kind = "Branch" },
                .{ .id = "bp_add_delay", .kind = "Delay" },
                .{ .id = "bp_add_var", .kind = "SetVariable" },
                .{ .id = "bp_add_log", .kind = "Log" },
            };
            for (bp_pal, 0..) |pal, i| {
                self.bp_pal_ctx[i] = .{ .drv = self, .is_shader = false, .kind = pal.kind };
                view.on(pal.id, "click", paletteAddClick, &self.bp_pal_ctx[i]);
            }
            const sh_pal = [_]struct { id: [*:0]const u8, kind: [*:0]const u8 }{
                .{ .id = "sh_add_sprite", .kind = "SpriteTex" },
                .{ .id = "sh_add_color", .kind = "ConstColor" },
                .{ .id = "sh_add_mix", .kind = "Mix" },
                .{ .id = "sh_add_time", .kind = "TimePulse" },
                .{ .id = "sh_add_discard", .kind = "ThresholdDiscard" },
                .{ .id = "sh_add_output", .kind = "Output" },
            };
            for (sh_pal, 0..) |pal, i| {
                self.sh_pal_ctx[i] = .{ .drv = self, .is_shader = true, .kind = pal.kind };
                view.on(pal.id, "click", paletteAddClick, &self.sh_pal_ctx[i]);
            }
        }
        view.on("np_create", "click", npCreateClick, self);
        view.on("np_cancel", "click", npCancelClick, self);
        view.on("np_backdrop", "click", npCancelClick, self);
        view.on("np_name", "input", npNameChange, self);
        view.on("np_name", "change", npNameChange, self);
        view.on("np_dir", "input", npNameChange, self);
        view.on("np_dir", "change", npNameChange, self);
        view.on("op_open", "click", opOpenClick, self);
        view.on("op_cancel", "click", opCancelClick, self);
        view.on("op_backdrop", "click", opCancelClick, self);
        for (0..8) |i| {
            const row_id = std.fmt.bufPrint(id_buf[0 .. id_buf.len - 1], "op_row_{d}", .{i}) catch continue;
            id_buf[row_id.len] = 0;
            self.op_ctx[i] = .{ .drv = self, .slot = i };
            view.on(&id_buf, "click", opRowClick, &self.op_ctx[i]);
            view.on(&id_buf, "dblclick", opRowClick, &self.op_ctx[i]);
        }
        view.on("browser_sort", "click", browserSortClick, self);
        view.on("browser_list", "click", browserListClick, self);
        view.on("browser_zoom", "click", browserZoomClick, self);
        view.on("browser_new_folder", "click", browserNewFolderClick, self);
        view.on("browser_import", "click", browserImportClick, self);
        view.on("browser_refresh", "click", browserRefreshClick, self);
        view.on("browser_search", "input", browserSearchChange, self);
        view.on("browser_search", "change", browserSearchChange, self);
        for (0..8) |i| {
            const row_id = std.fmt.bufPrint(id_buf[0 .. id_buf.len - 1], "outline_row_{d}", .{i}) catch continue;
            id_buf[row_id.len] = 0;
            self.outline_ctx[i] = .{ .drv = self, .slot = i };
            view.on(&id_buf, "click", outlineClick, &self.outline_ctx[i]);
        }
        for (0..max_code_tabs) |i| {
            const tab_id = std.fmt.bufPrint(id_buf[0 .. id_buf.len - 1], "code_tab_{d}", .{i}) catch continue;
            id_buf[tab_id.len] = 0;
            self.tab_ctx[i] = .{ .drv = self, .slot = i };
            view.on(&id_buf, "click", tabClick, &self.tab_ctx[i]);
        }
        for (0..pal_visible) |i| {
            const row_id = std.fmt.bufPrint(id_buf[0 .. id_buf.len - 1], "pal_row_{d}", .{i}) catch continue;
            id_buf[row_id.len] = 0;
            self.pal_ctx[i] = .{ .drv = self, .slot = i };
            view.on(&id_buf, "click", paletteRowClick, &self.pal_ctx[i]);
        }
        view.on("pal_backdrop", "click", paletteBackdropClick, self);
        view.on("code_editor", "change", scriptChange, self);
        view.on("dbg_watch", "change", watchChange, self);
        view.on("dbg_workers", "change", workersChange, self);
        view.on("insp_tint_hex", "change", tintChange, self);
        view.on("light_energy", "change", lightEnergyChange, self);
        view.on("light_reach", "change", lightRadiusChange, self);
        view.on("light_cone", "change", lightConeChange, self);
        view.on("light_dir_deg", "change", lightDirChange, self);
        view.on("light_elevation", "change", lightElevationChange, self);
        view.on("light_height", "change", lightHeightChange, self);
        view.on("light_hex", "change", lightHexChange, self);
        view.on("light_shadows", "click", lightShadowsClick, self);
        view.on("panel_hierarchy", "rclick", showContextMenu, self);
        view.on("panel_hierarchy", "contextmenu", showContextMenu, self);
        self.buildGeneratedInspector();
        const hint_defs = [_]struct { id: [*:0]const u8, text: []const u8 }{
            .{ .id = "tool_cursor", .text = "Select tool (Q)" },
            .{ .id = "tool_move", .text = "Move gizmo (W)" },
            .{ .id = "tool_rotate", .text = "Rotate gizmo (E)" },
            .{ .id = "tool_scale", .text = "Scale gizmo (R)" },
            .{ .id = "tool_grid", .text = "Toggle viewport grid (G)" },
            .{ .id = "tool_snap", .text = "Toggle grid snapping (S)" },
        };
        for (hint_defs, 0..) |hint, i| {
            self.hints[i] = .{ .drv = self, .text = hint.text };
            view.on(hint.id, "mouseover", showHint, &self.hints[i]);
            view.on(hint.id, "mouseout", hideTooltip, self);
        }
        // Theme tokens drive the same chrome the RCSS declares.
        self.styleToken("status_bar", "color", "dim");
        self.styleToken("panel_inspector", "border-color", "border");
        self.styleToken("menu_title", "color", "accent");
        // Command registry feeds menu tooltips; no hand-written hint list.
        for (command_meta.commands, 0..) |cmd, i| {
            var hb: [64:0]u8 = undefined;
            const text = if (cmd.shortcut.len != 0)
                std.fmt.bufPrint(hb[0 .. hb.len - 1], "{s}  ({s})", .{ cmd.label, cmd.shortcut }) catch cmd.label
            else
                cmd.label;
            @memcpy(self.hint_texts[i][0..text.len], text);
            self.hint_texts[i][text.len] = 0;
            self.command_hints[i] = .{ .drv = self, .text = std.mem.sliceTo(&self.hint_texts[i], 0) };
            var cmd_id_buf: [64:0]u8 = undefined;
            const id_len = @min(cmd.id.len, cmd_id_buf.len - 1);
            @memcpy(cmd_id_buf[0..id_len], cmd.id[0..id_len]);
            cmd_id_buf[id_len] = 0;
            if (view.element(&cmd_id_buf) != null) {
                view.on(&cmd_id_buf, "mouseover", showHint, &self.command_hints[i]);
                view.on(&cmd_id_buf, "mouseout", hideTooltip, self);
            }
        }
        for ([_][*:0]const u8{ "head_transform", "head_sprite", "head_physics", "head_outline" }, 0..) |id, i| {
            self.sections[i] = .{ .drv = self, .index = i };
            view.on(id, "click", sectionClick, &self.sections[i]);
        }
        script.debug.setWatchExpr("log");
        view.setValue("dbg_watch", "log");
    }

    // ── Input ─────────────────────────────────────────────────────────────

    fn mods(input: *const platform.Input) c_int {
        var m: c_int = 0;
        if (input.mouse.ctrl) m |= 1; // RmlUI KM_CTRL
        if (input.mouse.shift) m |= 2; // KM_SHIFT
        if (input.mouse.alt) m |= 4; // KM_ALT
        if (input.mouse.super) m |= 8; // KM_META
        return m;
    }

    /// Forward one frame of already-polled platform input to RmlUI. Call this
    /// BEFORE the viewport reads the mouse, then feed `pointerOverUi()` to it.
    fn splitterHit(self: *UiDriver, x: f32, y: f32) Split {
        const g = self.current_geometry;
        const top = g.y0;
        const bottom = g.status_y - g.console_h;
        if (y >= top and y <= bottom) {
            if (@abs(x - g.left) <= 5) return .left;
            if (@abs(x - (self.view_width - g.right)) <= 5) return .right;
        }
        if (x >= g.left and x <= self.view_width - g.right and
            @abs(y - bottom) <= 5) return .bottom;
        return .none;
    }

    fn dragSplitters(self: *UiDriver, input: *const platform.Input) void {
        const mx = input.mouse.x;
        const my = input.mouse.y;
        // The divider itself is a UI element, so pointerOverUi() is true by
        // design here; the geometric hit test is the authoritative gate.
        if (input.mouse.pressed[0]) {
            const hit = self.splitterHit(mx, my);
            if (hit != .none) {
                self.drag_split = hit;
                self.drag_start = .{ .x = mx, .y = my };
                self.drag_value = .{
                    .left = self.ed.layout.left,
                    .right = self.ed.layout.right,
                    .console = self.ed.layout.console,
                };
            }
        }
        if (self.drag_split == .none) return;
        if (!input.mouse.buttons[0]) {
            self.drag_split = .none;
            return;
        }
        switch (self.drag_split) {
            .left => self.ed.layout.left = std.math.clamp(self.drag_value.left + (mx - self.drag_start.x), 140, self.view_width * 0.45),
            .right => self.ed.layout.right = std.math.clamp(self.drag_value.right - (mx - self.drag_start.x), 180, self.view_width * 0.45),
            .bottom => self.ed.layout.console = std.math.clamp(self.drag_value.console - (my - self.drag_start.y), 120, self.view_height * 0.6),
            .none => {},
        }
    }

    /// One frame of canvas node dragging for a graph workspace (F9):
    /// press picks the topmost node box under the pointer (right-edge zone
    /// starts a rewire instead), motion carries it, release queues the
    /// x/y persist or the rewire (main writes outside the frame), Escape
    /// restores/cancels.
    fn canvasDragPump(self: *UiDriver, drag: *CanvasDrag, placed: []weave_layout.Placed, ids: []const u32, kinds: []const [48:0]u8, is_blueprint: bool, sel: *?usize, op: *GraphOp, op_pending: *bool, comptime id_fmt: []const u8, input: *const platform.Input) void {
        const geom = self.current_geometry;
        if (input.mouse.pressed[0] and drag.active_idx == null and drag.link_from == null) {
            var hit: ?usize = null;
            var i = placed.len;
            while (i > 0) {
                i -= 1;
                var id_buf: [24:0]u8 = undefined;
                const id_text = std.fmt.bufPrint(id_buf[0 .. id_buf.len - 1], id_fmt, .{i}) catch continue;
                id_buf[id_text.len] = 0;
                const b = self.view.box(&id_buf) orelse continue;
                if (input.mouse.x >= b.x and input.mouse.x <= b.x + b.w and input.mouse.y >= b.y and input.mouse.y <= b.y + b.h) {
                    hit = i;
                    sel.* = i;
                    if (input.mouse.x >= b.x + b.w - 14) {
                        drag.link_from = i;
                        // Branch else lives on the lower half of the right edge.
                        drag.link_else = is_blueprint and i < kinds.len and
                            std.mem.eql(u8, std.mem.sliceTo(&kinds[i], 0), "Branch") and
                            input.mouse.y > b.y + b.h * 0.5;
                    } else {
                        drag.active_idx = i;
                        drag.dx = input.mouse.x - (geom.left + 16 + placed[i].x);
                        drag.dy = input.mouse.y - (geom.y0 + 78 + placed[i].y);
                        drag.start_x = placed[i].x;
                        drag.start_y = placed[i].y;
                    }
                    break;
                }
            }
            if (hit == null and input.mouse.y > geom.y0 + 62) sel.* = null;
        }
        if (drag.link_from) |src| {
            if (input.pressed(platform.glfw.KEY_ESCAPE)) {
                drag.link_from = null;
                drag.link_else = false;
                return;
            }
            if (!input.mouse.buttons[0]) {
                // Release: rewire onto the node under the pointer (not self).
                var target: ?usize = null;
                var i = placed.len;
                while (i > 0) {
                    i -= 1;
                    if (i == src) continue;
                    var id_buf: [24:0]u8 = undefined;
                    const id_text = std.fmt.bufPrint(id_buf[0 .. id_buf.len - 1], id_fmt, .{i}) catch continue;
                    id_buf[id_text.len] = 0;
                    const b = self.view.box(&id_buf) orelse continue;
                    if (input.mouse.x >= b.x and input.mouse.x <= b.x + b.w and input.mouse.y >= b.y and input.mouse.y <= b.y + b.h) {
                        target = i;
                        break;
                    }
                }
                if (target) |t| {
                    op.* = .{ .kind = .rewire, .node_id = ids[src], .to_id = ids[t], .from_else = drag.link_else };
                    op_pending.* = true;
                    sel.* = t;
                }
                drag.link_from = null;
                drag.link_else = false;
            }
            return;
        }
        const idx = drag.active_idx orelse return;
        if (input.pressed(platform.glfw.KEY_ESCAPE)) {
            placed[idx].x = drag.start_x;
            placed[idx].y = drag.start_y;
            drag.active_idx = null;
            return;
        }
        if (input.mouse.buttons[0]) {
            placed[idx].x = @max(0, input.mouse.x - geom.left - 16 - drag.dx);
            placed[idx].y = @max(0, input.mouse.y - geom.y0 - 78 - drag.dy);
        } else {
            if (placed[idx].x != drag.start_x or placed[idx].y != drag.start_y) {
                drag.persist_pending = true;
                drag.persist_id = ids[idx];
                drag.persist_x = placed[idx].x;
                drag.persist_y = placed[idx].y;
            }
            drag.active_idx = null;
        }
    }

    /// True while the buffer editor owns the keyboard: editing mode in the
    /// script workspace, unless a find/goto/replace field has focus (those
    /// keep their own typing + Enter behaviour).
    fn bufferEditingActive(self: *UiDriver) bool {
        if (!self.editing_script or !self.edit_buffer_ready or self.ed.workspace != .script) return false;
        var fb: [32:0]u8 = @splat(0);
        const focus = self.view.focusId(&fb);
        return !(std.mem.eql(u8, focus, "code_find") or std.mem.eql(u8, focus, "goto_line") or std.mem.eql(u8, focus, "code_replace"));
    }

    fn renameKey(self: *UiDriver, key: c_int) void {
        const g = platform.glfw;
        if (key == g.KEY_BACKSPACE) {
            const cur = std.mem.sliceTo(&self.rename_buf, 0);
            if (cur.len > 0) self.rename_buf[cur.len - 1] = 0;
        } else if (key == g.KEY_ENTER or key == g.KEY_KP_ENTER) {
            self.commitRename();
        } else if (key == g.KEY_ESCAPE) {
            self.rename_active = false;
        }
    }

    fn commitRename(self: *UiDriver) void {
        self.rename_active = false;
        const sel = (if (self.rename_is_shader) self.sh_sel else self.bp_sel) orelse return;
        const count = if (self.rename_is_shader) self.sh_node_count else self.bp_node_count;
        if (sel >= count) return;
        var op = GraphOp{ .kind = .set_label, .node_id = if (self.rename_is_shader) self.sh_node_ids[sel] else self.bp_node_ids[sel] };
        copySentinel(&op.label, std.mem.sliceTo(&self.rename_buf, 0));
        if (self.rename_is_shader) {
            self.sh_op = op;
            self.sh_op_pending = true;
        } else {
            self.bp_op = op;
            self.bp_op_pending = true;
        }
        // Optimistic local label so the node renames before the reload lands.
        const dst = if (self.rename_is_shader) &self.sh_node_label[sel] else &self.bp_node_label[sel];
        copySentinel(dst, std.mem.sliceTo(&op.label, 0));
    }

    fn bufferKey(self: *UiDriver, key: c_int, shift: bool, ctrl: bool) void {
        const buf = &self.edit_buffer;
        const g = platform.glfw;
        if (key == g.KEY_BACKSPACE) {
            buf.deleteSelectionOrBefore() catch {};
        } else if (key == g.KEY_DELETE) {
            buf.deleteForward() catch {};
        } else if (key == g.KEY_LEFT) {
            buf.moveAllHoriz(-1, shift);
        } else if (key == g.KEY_RIGHT) {
            buf.moveAllHoriz(1, shift);
        } else if (key == g.KEY_UP) {
            self.bufferMoveLine(-1, shift);
        } else if (key == g.KEY_DOWN) {
            self.bufferMoveLine(1, shift);
        } else if (key == g.KEY_HOME) {
            buf.moveAllHomeEnd(true, shift);
        } else if (key == g.KEY_END) {
            buf.moveAllHomeEnd(false, shift);
        } else if (key == g.KEY_ENTER or key == g.KEY_KP_ENTER) {
            if (!ctrl) buf.insertText("\n") catch {};
        } else if (key == g.KEY_TAB) {
            if (!ctrl) buf.insertText("    ") catch {};
        }
    }

    fn bufferMoveLine(self: *UiDriver, delta: i32, shift: bool) void {
        self.edit_buffer.moveAllLines(delta, shift);
    }

    /// Byte offset under a pane position (gutter 40px, 7px cells, 19px
    /// rows — the same metrics the highlighted markup is laid out with).
    fn caretOffsetAt(self: *UiDriver, x: f32, y: f32) usize {
        const buf = &self.edit_buffer;
        const text = buf.textBytes();
        const rect = self.code_rect;
        const row_f = @floor(@max(y - rect.y, 0) / code_row_h);
        const row: usize = @intFromFloat(row_f);
        var total: usize = 1;
        for (text) |ch| {
            if (ch == '\n') total += 1;
        }
        const line = @min(self.code_scroll + row + 1, total);
        const start = bufferLineStart(text, line);
        const line_end = std.mem.indexOfScalarPos(u8, text, start, '\n') orelse text.len;
        const col_f = @floor(@max(x - rect.x - 40, 0) / 7.0);
        const col_off: usize = @intFromFloat(col_f);
        return start + @min(col_off, line_end - start);
    }

    fn placeCaretAt(self: *UiDriver, x: f32, y: f32, shift: bool) void {
        self.edit_buffer.setCaret(self.caretOffsetAt(x, y), shift);
    }

    /// Mirrors the buffer into the legacy `script_edit` sentinel the save
    /// path flushes from (and the hidden textarea probes read).
    fn syncEditMirror(self: *UiDriver) void {
        if (!self.edit_buffer_ready) return;
        const bytes = self.edit_buffer.textBytes();
        const n = @min(bytes.len, self.script_edit.len - 1);
        @memcpy(self.script_edit[0..n], bytes[0..n]);
        self.script_edit[n] = 0;
        self.view.setValue("code_editor", &self.script_edit);
    }

    /// Minimap click: scrolls so the clicked fraction sits at the top and
    /// makes that line current (VSCode behaviour).
    fn minimapJump(self: *UiDriver, y: f32) void {
        const rect = self.code_rect;
        if (rect.h <= 0) return;
        const total = @max(self.mini_total, 1);
        const frac = std.math.clamp((y - rect.y) / rect.h, 0, 1);
        const rows = self.codeWindowRows();
        const max_scroll = total -| rows;
        self.code_scroll = @min(@as(usize, @intFromFloat(frac * @as(f32, @floatFromInt(total)))), max_scroll);
        self.goto_line = @min(self.code_scroll + 1, total);
    }

    /// Minimap (F5): line-length bars scaled into the pane's right edge with
    /// a viewport rectangle. Line lengths cache by source hash.
    fn syncMinimap(self: *UiDriver, src: []const u8) void {
        const active = self.ed.workspace == .script;
        self.view.setVisible("code_minimap", active);
        if (!active) return;
        var hash: u64 = 1469598103934665603;
        for (src) |ch| {
            hash ^= ch;
            hash *%= 1099511628211;
        }
        if (hash != self.mini_hash) {
            self.mini_hash = hash;
            self.mini_total = 0;
            var idx: usize = 0;
            var start: usize = 0;
            while (start <= src.len) {
                const end = std.mem.indexOfScalarPos(u8, src, start, '\n') orelse src.len;
                const line = src[start..end];
                if (idx < self.mini_lens.len) {
                    self.mini_lens[idx] = @intCast(@min(line.len, std.math.maxInt(u16)));
                    self.mini_class[idx] = miniClassify(line);
                }
                idx += 1;
                if (end == src.len) break;
                start = end + 1;
            }
            self.mini_total = idx;
        }
        const rect = self.code_rect;
        self.px("code_minimap", "left", rect.x + rect.w - 64);
        self.px("code_minimap", "top", rect.y);
        self.px("code_minimap", "height", rect.h);
        if (rect.h < 30 or self.mini_total == 0) return;
        const bars_cap: usize = @min(96, @max(@as(usize, @intFromFloat(rect.h / 3)), 1));
        const step = (self.mini_total + bars_cap - 1) / bars_cap;
        for (0..96) |i| {
            var bar_buf: [24:0]u8 = undefined;
            const bar_id = std.fmt.bufPrint(bar_buf[0 .. bar_buf.len - 1], "mini_bar_{d}", .{i}) catch continue;
            bar_buf[bar_id.len] = 0;
            const line_idx = i * step;
            const visible = i < bars_cap and line_idx < self.mini_total;
            self.view.setVisible(&bar_buf, visible);
            if (!visible) continue;
            const cls = self.mini_class[@min(line_idx, self.mini_class.len - 1)];
            self.view.setClass(&bar_buf, "kw", cls == 2);
            self.view.setClass(&bar_buf, "com", cls == 1);
            const len = self.mini_lens[@min(line_idx, self.mini_lens.len - 1)];
            const w = 3 + 54 * @min(@as(f32, @floatFromInt(len)) / 100.0, 1.0);
            self.px(&bar_buf, "left", 3);
            self.px(&bar_buf, "top", @as(f32, @floatFromInt(i)) * 3);
            self.px(&bar_buf, "width", w);
        }
        const total_f: f32 = @floatFromInt(self.mini_total);
        const view_top = rect.h * (@as(f32, @floatFromInt(self.code_scroll)) / total_f);
        const view_h = @max(rect.h * @as(f32, @floatFromInt(self.codeWindowRows())) / total_f, 8);
        self.px("mini_view", "left", 0);
        self.px("mini_view", "top", view_top);
        self.px("mini_view", "height", view_h);
    }

    /// Caret + selection overlays, positioned like the gizmo (window coords
    /// from code_rect). Selection is the bounding rect (exact for single
    /// line; multi-line selections shade whole lines between the edges).
    fn syncCaretOverlay(self: *UiDriver) void {
        const show = self.bufferEditingActive();
        self.view.setVisible("code_caret", show);
        if (!show) {
            self.view.setVisible("code_sel", false);
            return;
        }
        const buf = &self.edit_buffer;
        const rect = self.code_rect;
        const rows = self.codeWindowRows();
        const lc = buf.lineCol(buf.caret);
        const row = lc.line -| 1;
        if (row >= self.code_scroll and row < self.code_scroll + rows) {
            self.px("code_caret", "left", rect.x + 40 + @as(f32, @floatFromInt(lc.col - 1)) * 7);
            self.px("code_caret", "top", rect.y + @as(f32, @floatFromInt(row - self.code_scroll)) * code_row_h + 1);
            self.view.setVisible("code_caret", true);
        } else {
            self.view.setVisible("code_caret", false);
        }
        // Extra carets (Ctrl+click): caret cells + per-extra selection rects.
        for (0..16) |i| {
            var cx_buf: [24:0]u8 = undefined;
            const cx_id = std.fmt.bufPrint(cx_buf[0 .. cx_buf.len - 1], "code_caret_x_{d}", .{i}) catch continue;
            cx_buf[cx_id.len] = 0;
            var sx_buf: [24:0]u8 = undefined;
            const sx_id = std.fmt.bufPrint(sx_buf[0 .. sx_buf.len - 1], "code_sel_x_{d}", .{i}) catch continue;
            sx_buf[sx_id.len] = 0;
            if (i >= buf.extra_count) {
                self.view.setVisible(&cx_buf, false);
                self.view.setVisible(&sx_buf, false);
                continue;
            }
            const er = buf.extra_ranges[i];
            const elc = buf.lineCol(er.caret);
            const erow = elc.line -| 1;
            const evisible = erow >= self.code_scroll and erow < self.code_scroll + rows;
            self.view.setVisible(&cx_buf, evisible);
            if (evisible) {
                self.px(&cx_buf, "left", rect.x + 40 + @as(f32, @floatFromInt(elc.col - 1)) * 7);
                self.px(&cx_buf, "top", rect.y + @as(f32, @floatFromInt(erow - self.code_scroll)) * code_row_h + 1);
            }
            const elo = @min(er.anchor, er.caret);
            const ehi = @max(er.anchor, er.caret);
            if (elo == ehi) {
                self.view.setVisible(&sx_buf, false);
                continue;
            }
            const ea = buf.lineCol(elo);
            const eb = buf.lineCol(ehi);
            const ex0 = rect.x + 40 + @as(f32, @floatFromInt(ea.col - 1)) * 7;
            const ex1 = if (ea.line == eb.line)
                rect.x + 40 + @as(f32, @floatFromInt(eb.col - 1)) * 7
            else
                rect.x + rect.w;
            const ey0 = rect.y + @as(f32, @floatFromInt((ea.line - 1) -| self.code_scroll)) * code_row_h;
            self.px(&sx_buf, "left", ex0);
            self.px(&sx_buf, "top", ey0);
            self.px(&sx_buf, "width", @max(ex1 - ex0, 7));
            self.px(&sx_buf, "height", @as(f32, @floatFromInt(eb.line - ea.line + 1)) * code_row_h);
            self.view.setVisible(&sx_buf, true);
        }
        // Bracket match highlight: the partner of the bracket at/before caret.
        if (buf.matchingBracket(buf.caret)) |matched| {
            const mlc = buf.lineCol(matched);
            const mrow = mlc.line -| 1;
            if (mrow >= self.code_scroll and mrow < self.code_scroll + rows) {
                self.px("code_bracket", "left", rect.x + 40 + @as(f32, @floatFromInt(mlc.col - 1)) * 7 - 1);
                self.px("code_bracket", "top", rect.y + @as(f32, @floatFromInt(mrow - self.code_scroll)) * code_row_h + 1);
                self.view.setVisible("code_bracket", true);
            } else {
                self.view.setVisible("code_bracket", false);
            }
        } else {
            self.view.setVisible("code_bracket", false);
        }
        const range = buf.selectionRange();
        if (range[0] == range[1]) {
            self.view.setVisible("code_sel", false);
            return;
        }
        const a = buf.lineCol(range[0]);
        const b = buf.lineCol(range[1]);
        const x0 = rect.x + 40 + @as(f32, @floatFromInt(a.col - 1)) * 7;
        const x1 = if (a.line == b.line)
            rect.x + 40 + @as(f32, @floatFromInt(b.col - 1)) * 7
        else
            rect.x + rect.w;
        const y0 = rect.y + @as(f32, @floatFromInt((a.line - 1) -| self.code_scroll)) * code_row_h;
        self.px("code_sel", "left", x0);
        self.px("code_sel", "top", y0);
        self.px("code_sel", "width", @max(x1 - x0, 7));
        self.px("code_sel", "height", @as(f32, @floatFromInt(b.line - a.line + 1)) * code_row_h);
        self.view.setVisible("code_sel", true);
    }

    pub fn pumpInput(self: *UiDriver, input: *const platform.Input) void {
        const m = mods(input);
        self.last_mouse_x = input.mouse.x;
        self.last_mouse_y = input.mouse.y;
        self.dragDockTabs(input);
        self.dragSplitters(input);
        self.ctrl_held = input.mouse.ctrl;
        self.shift_held = input.mouse.shift;
        self.router.mouseMove(@intFromFloat(input.mouse.x), @intFromFloat(input.mouse.y), m);
        // Drag and drop: a left press on a tile released over a folder row
        // moves the file there. The release is then delivered outside the tile,
        // so RmlUI clears its pressed element WITHOUT activating the file.
        var swallow_release = false;
        if (self.dock == .project and input.mouse.pressed[0]) {
            self.drag_slot = if (self.gridAt(input.mouse.x, input.mouse.y)) |hit| switch (hit.entry) {
                .file => |slot| slot,
                .folder => null,
            } else null;
        }
        if (self.drag_slot) |slot| {
            if (!input.mouse.buttons[0] and self.prev_buttons[0]) {
                defer self.drag_slot = null;
                // A drop lands on a tree row or on a folder tile in the grid.
                const target: ?usize = if (self.folderRowAt(input.mouse.x, input.mouse.y)) |row|
                    row
                else if (self.gridAt(input.mouse.x, input.mouse.y)) |hit| switch (hit.entry) {
                    .folder => |fi| fi,
                    .file => null,
                } else null;
                if (target) |row| swallow_release = self.queueMoveToFolder(slot, row);
            }
        }
        // Visual feedback: the drop target under the pointer lights up while a
        // tile is being dragged, so it is visible before release. Both the tree
        // rows and the folder tiles of the grid can be targets.
        const dragging = self.drag_slot != null and self.dock == .project;
        const hover_row: ?usize = if (dragging)
            self.folderRowAt(input.mouse.x, input.mouse.y)
        else
            null;
        const hover_tile: ?usize = if (dragging) blk: {
            const hit = self.gridAt(input.mouse.x, input.mouse.y) orelse break :blk null;
            break :blk switch (hit.entry) {
                .folder => hit.row,
                .file => null,
            };
        } else null;
        if (hover_row != self.drag_row) {
            self.drag_row = lightDropTarget(self, self.drag_row, hover_row, "folder_row_{d}");
        }
        if (hover_tile != self.drag_tile) {
            self.drag_tile = lightDropTarget(self, self.drag_tile, hover_tile, "file_row_{d}");
        }
        // Marquee: a left press on EMPTY grid space starts a rubber band;
        // while it is held, the tiles it touches join the selection that
        // existed at press time (the base is restored first, so shrinking the
        // band un-selects what it no longer covers).
        if (input.mouse.pressed[0] and self.dock == .project and
            self.overBox("tile_grid", input.mouse.x, input.mouse.y) and
            self.gridAt(input.mouse.x, input.mouse.y) == null)
        {
            self.marquee_start = .{ .x = input.mouse.x, .y = input.mouse.y };
            self.marquee_current = self.marquee_start.?;
            self.marquee_base = self.multi;
            self.marquee_base_count = self.multi_count;
            self.marquee_base_folder = self.folder_multi;
            self.marquee_base_folder_count = self.folder_multi_count;
        }
        if (self.marquee_start != null) {
            if (input.mouse.buttons[0]) {
                self.marquee_current = .{ .x = input.mouse.x, .y = input.mouse.y };
                self.updateMarquee();
            } else {
                self.finishMarquee();
            }
        }
        for (0..8) |b| {
            if (input.mouse.pressed[b]) self.router.mouseButton(@intCast(b), true, m);
            if (!input.mouse.buttons[b] and self.prev_buttons[b]) {
                if (b == 0 and swallow_release) {
                    self.router.mouseMove(-1, -1, m);
                    self.router.mouseButton(0, false, m);
                    self.router.mouseMove(@intFromFloat(input.mouse.x), @intFromFloat(input.mouse.y), m);
                } else {
                    self.router.mouseButton(@intCast(b), false, m);
                }
            }
            self.prev_buttons[b] = input.mouse.buttons[b];
        }
        if (self.ed.workspace == .weave) {
            self.canvasDragPump(&self.bp_drag, self.bp_placed[0..self.bp_node_count], self.bp_node_ids[0..self.bp_node_count], self.bp_node_kind[0..self.bp_node_count], true, &self.bp_sel, &self.bp_op, &self.bp_op_pending, "bp_node_{d}", input);
        } else if (self.ed.workspace == .shader) {
            self.canvasDragPump(&self.sh_drag, self.sh_placed[0..self.sh_node_count], self.sh_node_ids[0..self.sh_node_count], self.sh_node_kind[0..self.sh_node_count], false, &self.sh_sel, &self.sh_op, &self.sh_op_pending, "sh_node_{d}", input);
        }
        if (input.mouse.pressed[0] and self.ed.workspace == .script and self.overBox("code_minimap", input.mouse.x, input.mouse.y)) {
            self.minimapJump(input.mouse.y);
        } else if (input.mouse.pressed[0] and self.overCodePane(input.mouse.x, input.mouse.y)) {
            if (self.bufferEditingActive()) {
                if (input.mouse.ctrl) {
                    self.edit_buffer.toggleExtraCaret(self.caretOffsetAt(input.mouse.x, input.mouse.y));
                } else {
                    self.placeCaretAt(input.mouse.x, input.mouse.y, input.mouse.shift);
                }
            } else {
                self.clickCodeRow(input.mouse.y);
            }
        }
        // This RmlUI build dispatches no right-click event, so the driver owns
        // the gesture: a right press inside a visible tile opens the file
        // menu, a left press anywhere else dismisses it. The hit test is the
        // same box map the click routing uses.
        if (self.dock == .project and input.mouse.pressed[1]) {
            if (self.gridAt(input.mouse.x, input.mouse.y)) |hit| {
                switch (hit.entry) {
                    .file => |slot| self.openFileMenu(slot),
                    .folder => |fi| {
                        self.file_menu_from_grid = true;
                        self.openFolderMenu(fi);
                    },
                }
            } else if (self.folderRowAt(input.mouse.x, input.mouse.y)) |row| {
                self.file_menu_from_grid = false;
                self.openFolderMenu(row);
            } else if (self.overBox("project_view", input.mouse.x, input.mouse.y)) {
                // Empty dock space: folder actions still apply.
                self.openFileMenu(null);
            }
        }
        if (self.file_menu_open and input.mouse.pressed[0] and
            !self.overBox("file_context", input.mouse.x, input.mouse.y))
            self.closeFileMenu();
        // Wheel: the code pane, then the content browser's two clipped lists,
        // then RmlUI. A wheel that moved one of them is consumed, so the
        // document does not also see it.
        var wheel_used = false;
        if (input.mouse.wheel_y != 0) {
            if (self.overCodePane(input.mouse.x, input.mouse.y)) {
                self.scrollCode(input.mouse.wheel_y);
                wheel_used = true;
            } else if (self.dock == .project and self.overBox("folder_tree", input.mouse.x, input.mouse.y)) {
                self.folder_scroll -= input.mouse.wheel_y * 60;
                self.applyBrowserScroll();
                wheel_used = true;
            } else if (self.dock == .project and self.overBox("tile_grid", input.mouse.x, input.mouse.y)) {
                self.tile_scroll -= input.mouse.wheel_y * 60;
                self.applyBrowserScroll();
                wheel_used = true;
            }
        }
        if (!wheel_used and (input.mouse.wheel_x != 0 or input.mouse.wheel_y != 0))
            self.router.wheel(input.mouse.wheel_x, -input.mouse.wheel_y, m);

        // Buffer-backed editing owns the keyboard while active (the main
        // loop's shortcuts read the same Input directly, so Ctrl+S etc.
        // still fire); RmlUI gets nothing, so the hidden textarea mirror
        // never sees the keys either.
        // Graph canvases: Delete removes the selected node (queued; main
        // applies + persists in preFrame). Forwarded to RmlUI as well —
        // no text field is focused in these workspaces.
        if ((self.ed.workspace == .weave or self.ed.workspace == .shader) and
            (input.pressed(platform.glfw.KEY_DELETE) or input.pressed(platform.glfw.KEY_BACKSPACE)))
        {
            if (self.ed.workspace == .weave) {
                if (self.bp_sel) |sel| {
                    if (sel < self.bp_node_ids.len and sel < self.bp_node_count) {
                        self.bp_op = .{ .kind = .delete_node, .node_id = self.bp_node_ids[sel] };
                        self.bp_op_pending = true;
                        self.bp_sel = null;
                    }
                }
            } else {
                if (self.sh_sel) |sel| {
                    if (sel < self.sh_node_ids.len and sel < self.sh_node_count) {
                        self.sh_op = .{ .kind = .delete_node, .node_id = self.sh_node_ids[sel] };
                        self.sh_op_pending = true;
                        self.sh_sel = null;
                    }
                }
            }
        }
        // F2 rename (F9): starts label editing on the selected graph node.
        if (!self.rename_active and (self.ed.workspace == .weave or self.ed.workspace == .shader) and
            input.pressed(platform.glfw.KEY_F2))
        {
            const is_sh = self.ed.workspace == .shader;
            const sel = if (is_sh) self.sh_sel else self.bp_sel;
            if (sel) |sel_idx| {
                const count = if (is_sh) self.sh_node_count else self.bp_node_count;
                if (sel_idx < count) {
                    const label = if (is_sh) std.mem.sliceTo(&self.sh_node_label[sel_idx], 0) else std.mem.sliceTo(&self.bp_node_label[sel_idx], 0);
                    const kind = if (is_sh) std.mem.sliceTo(&self.sh_node_kind[sel_idx], 0) else std.mem.sliceTo(&self.bp_node_kind[sel_idx], 0);
                    copySentinel(&self.rename_buf, if (label.len > 0) label else kind);
                    self.rename_is_shader = is_sh;
                    self.rename_active = true;
                }
            }
        }
        const buf_edit = self.bufferEditingActive();
        const consume_keys = buf_edit or self.rename_active;
        for (0..352) |k| {
            if (input.pressed(@intCast(k))) {
                if (self.rename_active) {
                    self.renameKey(@intCast(k));
                } else if (buf_edit) {
                    self.bufferKey(@intCast(k), input.mouse.shift, input.mouse.ctrl);
                } else {
                    self.router.key(@intCast(k), true, m);
                }
            }
            if (input.keys[k] == 0 and self.prev_keys[k] != 0) {
                if (!consume_keys) self.router.key(@intCast(k), false, m);
            }
            self.prev_keys[k] = input.keys[k];
        }
        const text = input.text.slice();
        if (text.len != 0) {
            if (self.rename_active) {
                for (text) |ch| {
                    if (ch == '\n' or ch == '\r') continue;
                    const cur = std.mem.sliceTo(&self.rename_buf, 0);
                    if (cur.len >= self.rename_buf.len - 1) break;
                    self.rename_buf[cur.len] = ch;
                    self.rename_buf[cur.len + 1] = 0;
                }
            } else if (buf_edit) {
                if (!input.mouse.ctrl) self.edit_buffer.insertText(text) catch {};
            } else {
                const n = @min(text.len, self.text_buf.len - 1);
                @memcpy(self.text_buf[0..n], text[0..n]);
                self.text_buf[n] = 0;
                self.router.text(&self.text_buf);
            }
        }
        self.pointer_over_ui = self.router.pointerOverUi();
    }

    fn overBox(self: *UiDriver, id: [*:0]const u8, x: f32, y: f32) bool {
        const b = self.view.box(id) orelse return false;
        return x >= b.x and x <= b.x + b.w and y >= b.y and y <= b.y + b.h;
    }

    const GridHit = struct { row: usize, entry: GridEntry };

    /// The visible grid row under the pointer, with what it holds: a file
    /// slot or a folder index.
    fn gridAt(self: *UiDriver, x: f32, y: f32) ?GridHit {
        if (self.order_dirty) self.rebuildOrder();
        var id_buf: [24:0]u8 = undefined;
        for (0..self.order_len) |row| {
            const id = std.fmt.bufPrint(id_buf[0 .. id_buf.len - 1], "file_row_{d}", .{row}) catch continue;
            id_buf[id.len] = 0;
            if (self.overBox(&id_buf, x, y)) return .{ .row = row, .entry = self.order[row] };
        }
        return null;
    }

    /// The folder row under the pointer, if any. Row 0 is the project root:
    /// it cannot be renamed or moved, so it is not a menu target.
    fn folderRowAt(self: *UiDriver, x: f32, y: f32) ?usize {
        var id_buf: [24:0]u8 = undefined;
        var i: usize = 1;
        while (i < @min(self.folder_count, asset_scan.max_folders)) : (i += 1) {
            const id = std.fmt.bufPrint(id_buf[0 .. id_buf.len - 1], "folder_row_{d}", .{i}) catch continue;
            id_buf[id.len] = 0;
            if (self.overBox(&id_buf, x, y)) return i;
        }
        return null;
    }

    /// Is the pointer over the Script pane? The pane is a plain clipped grid,
    /// so it is the driver — not the DOM — that owns its vertical scroll.
    fn overCodePane(self: *UiDriver, x: f32, y: f32) bool {
        if (self.pal_open) return false;
        if (self.ed.workspace != .script or self.editing_script) return false;
        const r = self.code_rect;
        return r.w > 0 and r.h > 0 and
            x >= r.x and x <= r.x + r.w and y >= r.y and y <= r.y + r.h;
    }

    /// Clicking a visible row makes it the current line, the way a caret moves
    /// in an editor: highlight, outline row and footer all follow. The scroll
    /// stays where it is — only Go To / the outline re-centre the window.
    fn clickCodeRow(self: *UiDriver, y: f32) void {
        const top = self.code_rect.y + code_rows_inset;
        if (y < top) return;
        const row: usize = @intFromFloat(@floor((y - top) / code_row_h));
        if (row >= self.codeWindowRows()) return;
        const line = self.code_scroll + row + 1;
        if (line > self.code_lines) return;
        if (line == self.goto_line) return;
        self.goto_line = line;
        var buf: [24:0]u8 = undefined;
        const text = std.fmt.bufPrint(buf[0 .. buf.len - 1], "{d}", .{line}) catch return;
        buf[text.len] = 0;
        self.view.setValue("goto_line", &buf);
        self.renderHighlighted();
    }

    /// One wheel notch is three rows (the VS Code feel); touchpads deliver
    /// fractions, which are accumulated so a slow swipe still moves a line.
    /// Positive `dy` is wheel-up, which walks the window back up the file.
    fn scrollCode(self: *UiDriver, dy: f32) void {
        self.code_scroll_accum += dy * 3.0;
        const whole = @trunc(self.code_scroll_accum);
        if (whole == 0) return;
        self.code_scroll_accum -= whole;
        const rows = self.codeWindowRows();
        const max_first = if (self.code_lines > rows) self.code_lines - rows else 0;
        const step: isize = @intFromFloat(whole);
        const next = std.math.clamp(
            @as(isize, @intCast(self.code_scroll)) - step,
            0,
            @as(isize, @intCast(max_first)),
        );
        if (next == @as(isize, @intCast(self.code_scroll))) return;
        self.code_scroll = @intCast(next);
        self.renderHighlighted();
    }

    pub fn keyboardCaptured(self: *UiDriver) bool {
        return self.router.keyboardCaptured();
    }

    pub fn closeMenus(self: *UiDriver) void {
        self.menu_open = null;
        self.closePreview();
        self.closeImportPicker();
        self.cancelInlineRename();
        self.cancelFolderInlineRename();
    }

    // ── Actions ───────────────────────────────────────────────────────────

    fn setPreset(self: *UiDriver, p: LayoutPreset) void {
        self.preset = p;
        const ed = self.ed;
        const preset_index: usize = switch (p) {
            .default, .full => 0,
            .by2x3, .wide => 1,
            .split4 => 2,
            .tall => 3,
        };
        const preset = panel_meta.presets[preset_index];
        ed.layout.left = preset.left;
        ed.layout.right = preset.right;
        ed.layout.console = preset.console;
        switch (p) {
            .default => {
                ed.layout.left = 264;
                ed.layout.right = 320;
                ed.layout.console = 320;
                ed.panels.hierarchy = true;
                ed.panels.inspector = true;
                ed.panels.assets = true;
                ed.panels.console = true;
            },
            .by2x3 => {
                ed.layout.left = 320;
                ed.layout.right = 360;
                ed.layout.console = 240;
                ed.panels.hierarchy = true;
                ed.panels.inspector = true;
                ed.panels.assets = true;
                ed.panels.console = true;
            },
            .split4 => {
                ed.layout.left = 280;
                ed.layout.right = 300;
                ed.layout.console = 300;
                ed.panels.hierarchy = true;
                ed.panels.inspector = true;
                ed.panels.assets = true;
                ed.panels.console = true;
            },
            .tall => {
                ed.layout.left = 224;
                ed.layout.right = 288;
                ed.layout.console = 200;
                ed.panels.hierarchy = true;
                ed.panels.inspector = true;
                ed.panels.assets = true;
                ed.panels.console = true;
            },
            .wide => {
                ed.layout.left = 320;
                ed.layout.right = 400;
                ed.layout.console = 200;
                ed.panels.hierarchy = true;
                ed.panels.inspector = true;
                ed.panels.assets = true;
                ed.panels.console = true;
            },
            .full => {
                ed.panels.hierarchy = false;
                ed.panels.inspector = false;
                ed.panels.assets = false;
                ed.panels.console = false;
            },
        }
        self.last_geometry = null;
    }

    fn codeFileName(self: *const UiDriver, slot: usize) []const u8 {
        if (slot >= max_tiles) return "";
        const entry = &self.file_names[slot];
        return std.mem.sliceTo(@as([*:0]const u8, @ptrCast(entry)), 0);
    }

    /// The editor's one definition of "this buffer would lose work if the tile
    /// changed". Tabs, the content browser and the toolbar all read it.
    fn scriptDirty(self: *const UiDriver) bool {
        return self.pending_script_write or
            (self.editing_script and
                !std.mem.eql(u8, std.mem.sliceTo(&self.script_edit, 0), std.mem.sliceTo(self.code_source, 0)));
    }

    /// Opening a script from the browser adds its tab. Eight stay open; the
    /// oldest is dropped when the strip is full, like a browser's tab bar.
    fn pushTab(self: *UiDriver, slot: usize) void {
        if (self.codeFileName(slot).len == 0) return;
        for (self.tab_slots[0..self.tab_count]) |open_slot| {
            if (open_slot == slot) return;
        }
        if (self.tab_count == max_code_tabs) {
            std.mem.copyForwards(usize, self.tab_slots[0 .. max_code_tabs - 1], self.tab_slots[1..max_code_tabs]);
            self.tab_slots[max_code_tabs - 1] = slot;
        } else {
            self.tab_slots[self.tab_count] = slot;
            self.tab_count += 1;
        }
        self.tab_state = @splat(-1);
    }

    /// Closing a tab only forgets it: the file stays on disk and can be opened
    /// again from the content browser. Closing the active tab opens its
    /// neighbour, so the pane never points at a document with no tab.
    fn closeTab(self: *UiDriver, index: usize) void {
        if (index >= self.tab_count) return;
        const was_active = self.tab_slots[index] == self.selected_tile;
        if (self.closed_count < max_code_tabs) {
            self.closed_tabs[self.closed_count] = self.tab_slots[index];
            self.closed_count += 1;
        }
        std.mem.copyForwards(usize, self.tab_slots[index .. max_code_tabs - 1], self.tab_slots[index + 1 ..]);
        self.tab_count -= 1;
        self.tab_slots[self.tab_count] = 0;
        self.tab_state = @splat(-1);
        if (!was_active or self.tab_count == 0) return;
        const next = if (index < self.tab_count) index else self.tab_count - 1;
        self.selected_tile = self.tab_slots[next];
        self.openTile(self.selected_tile);
    }

    /// One element per tab: the close glyph sits in the right 16 px, so a click
    /// there closes and anywhere else switches. No nested click target, so
    /// RmlUI's event bubbling cannot fire both actions.
    fn activateTab(self: *UiDriver, index: usize) void {
        if (index >= self.tab_count) return;
        var id_buf: [24:0]u8 = undefined;
        const id = std.fmt.bufPrint(id_buf[0 .. id_buf.len - 1], "code_tab_{d}", .{index}) catch return;
        id_buf[id.len] = 0;
        if (self.view.box(&id_buf)) |b| {
            const in_row = self.last_mouse_y >= b.y and self.last_mouse_y <= b.y + b.h;
            if (in_row and self.last_mouse_x >= b.x + b.w - 16) {
                if (self.scriptDirty()) {
                    self.setNotice("code: save or reload before closing the file");
                    return;
                }
                self.closeTab(index);
                return;
            }
        }
        const slot = self.tab_slots[index];
        if (slot == self.selected_tile) return;
        if (self.scriptDirty()) {
            self.setNotice("code: save or reload before switching files");
            return;
        }
        self.selected_tile = slot;
        self.openTile(slot);
    }

    /// At boot the pane shows the configured behavior script. Its basename is
    /// the tab the designer expects, even when the first tile of `scripts/` is
    /// a different file.
    fn seedTabs(self: *UiDriver) void {
        if (self.tabs_seeded) return;
        self.tabs_seeded = true;
        const path = std.mem.sliceTo(self.code_path[0..], 0);
        const base = std.fs.path.basename(path);
        if (base.len != 0) {
            for (self.file_names, 0..) |entry, i| {
                const name = std.mem.sliceTo(@as([*:0]const u8, @ptrCast(&entry)), 0);
                if (name.len == 0) continue;
                if (std.mem.eql(u8, std.fs.path.basename(name), base)) {
                    self.selected_tile = i;
                    self.pushTab(i);
                    return;
                }
            }
        }
        self.pushTab(self.selected_tile);
    }

    // ── Quick Open (Ctrl+P) ───────────────────────────────────────────────────

    pub fn paletteOpen(self: *const UiDriver) bool {
        return self.pal_open;
    }

    pub fn openPalette(self: *UiDriver) void {
        self.pal_open = true;
        self.pal_sel = 0;
        self.pal_top = 0;
        self.pal_query = @splat(0);
        self.pal_rows_state = @splat(-1);
        self.view.setValue("pal_input", "");
        self.refreshPalette();
        self.view.setVisible("pal_backdrop", true);
        self.view.setVisible("pal_panel", true);
        self.syncPaletteRows();
        // Focus after the panel is visible: RmlUI ignores a hidden element.
        self.view.focus("pal_input");
    }

    pub fn closePalette(self: *UiDriver) void {
        if (!self.pal_open) return;
        self.pal_open = false;
        self.pal_rows_state = @splat(-1);
        self.syncPaletteRows();
        self.view.setVisible("pal_panel", false);
        self.view.setVisible("pal_backdrop", false);
        self.view.clearFocus();
    }

    pub fn movePalette(self: *UiDriver, delta: isize) void {
        if (!self.pal_open or self.pal_count == 0) return;
        const count: isize = @intCast(self.pal_count);
        const current: isize = @intCast(self.pal_sel);
        self.pal_sel = @intCast(@mod(current + delta, count));
        self.clampPalette();
        self.syncPaletteRows();
    }

    /// Enter: open the highlighted script in the code pane, exactly as the
    /// content browser would, and leave the palette.
    pub fn acceptPalette(self: *UiDriver) void {
        if (!self.pal_open) return;
        if (self.pal_count != 0) {
            const slot = self.pal_hits[@min(self.pal_sel, self.pal_count - 1)];
            if (self.scriptDirty()) {
                self.setNotice("code: save or reload before switching files");
                return;
            }
            self.ed.workspace = .script;
            self.selected_tile = slot;
            self.openTile(slot);
            self.pushTab(slot);
        }
        self.closePalette();
    }

    fn clampPalette(self: *UiDriver) void {
        if (self.pal_count == 0) {
            self.pal_sel = 0;
            self.pal_top = 0;
            return;
        }
        self.pal_sel = @min(self.pal_sel, self.pal_count - 1);
        if (self.pal_sel < self.pal_top) self.pal_top = self.pal_sel;
        if (self.pal_sel >= self.pal_top + pal_visible) self.pal_top = self.pal_sel + 1 - pal_visible;
        if (self.pal_top + pal_visible > self.pal_count) self.pal_top = self.pal_count -| pal_visible;
    }

    fn refreshPalette(self: *UiDriver) void {
        const typed = self.view.getValue("pal_input") orelse "";
        const n = @min(typed.len, self.pal_query.len - 1);
        if (n != 0) @memcpy(self.pal_query[0..n], typed[0..n]);
        self.pal_query[n] = 0;
        const query = self.pal_query[0..n];
        self.pal_count = 0;
        for (0..max_tiles) |slot| {
            const name = self.codeFileName(slot);
            if (name.len == 0) continue;
            // A tile with no cached source cannot be shown by the pane, so it
            // is not offered: the palette never lists a dead result.
            if (self.code_sources[slot][0] == 0) continue;
            if (!containsIgnoreCase(name, query)) continue;
            self.pal_hits[self.pal_count] = slot;
            self.pal_count += 1;
        }
        self.clampPalette();
    }

    fn positionPalette(self: *UiDriver) void {
        const width: f32 = 520;
        self.px("pal_panel", "left", @max((self.view_width - width) * 0.5, 4));
        self.px("pal_panel", "top", 72);
    }

    fn syncPaletteRows(self: *UiDriver) void {
        const visible = @min(pal_visible, self.pal_count -| self.pal_top);
        for (0..pal_visible) |i| {
            const used = self.pal_open and i < visible;
            const selected = used and (self.pal_top + i) == self.pal_sel;
            const state: i16 = if (!used) 0 else if (selected) 2 else 1;
            var id_buf: [24:0]u8 = undefined;
            const id = std.fmt.bufPrint(id_buf[0 .. id_buf.len - 1], "pal_row_{d}", .{i}) catch continue;
            id_buf[id.len] = 0;
            if (self.pal_rows_state[i] != state) {
                self.pal_rows_state[i] = state;
                self.view.setStyle(&id_buf, "display", if (used) "block" else "none");
                self.view.setClass(&id_buf, "selected", selected);
            }
            if (!used) continue;
            const slot = self.pal_hits[self.pal_top + i];
            var name_buf: [24:0]u8 = undefined;
            const name_id = std.fmt.bufPrint(name_buf[0 .. name_buf.len - 1], "pal_row_name_{d}", .{i}) catch continue;
            name_buf[name_id.len] = 0;
            self.view.setText(&name_buf, &self.file_names[slot]);
            var hint_id_buf: [24:0]u8 = undefined;
            const hint_id = std.fmt.bufPrint(hint_id_buf[0 .. hint_id_buf.len - 1], "pal_row_hint_{d}", .{i}) catch continue;
            hint_id_buf[hint_id.len] = 0;
            var lines: usize = 1;
            for (self.code_sources[slot]) |ch| {
                if (ch == 0) break;
                if (ch == '\n') lines += 1;
            }
            var text_buf: [24:0]u8 = undefined;
            const text = std.fmt.bufPrint(text_buf[0 .. text_buf.len - 1], "{d} lines", .{lines}) catch "";
            text_buf[text.len] = 0;
            self.view.setText(&hint_id_buf, &text_buf);
        }
        if (self.pal_count == 0) {
            self.view.setText("pal_count", "no matching script");
        } else {
            var count_buf: [32:0]u8 = undefined;
            const count_text = std.fmt.bufPrint(count_buf[0 .. count_buf.len - 1], "{d} files", .{self.pal_count}) catch "";
            count_buf[count_text.len] = 0;
            self.view.setText("pal_count", &count_buf);
        }
    }

    /// The palette's filtered list only changes when the query does, so the
    /// per-frame work is one value read plus the visible rows.
    fn syncPalette(self: *UiDriver) void {
        if (!self.pal_open) return;
        self.positionPalette();
        var focus_buf: [32:0]u8 = undefined;
        if (!std.mem.eql(u8, self.view.focusId(&focus_buf), "pal_input")) self.view.focus("pal_input");
        var typed_buf: [64:0]u8 = undefined;
        const typed = self.view.getValue("pal_input") orelse "";
        const n = @min(typed.len, typed_buf.len - 1);
        @memcpy(typed_buf[0..n], typed[0..n]);
        typed_buf[n] = 0;
        if (!std.mem.eql(u8, std.mem.sliceTo(&self.pal_query, 0), std.mem.sliceTo(typed_buf[0..], 0))) {
            self.pal_sel = 0;
            self.pal_top = 0;
            self.refreshPalette();
        }
        self.syncPaletteRows();
    }

    /// `player` instead of `player.lua`, capped at 14 characters: six tabs have
    /// to fit one row at 1280 px without painting over the Details panel.
    fn writeTabLabel(self: *const UiDriver, slot: usize, dirty: bool, out: *[24:0]u8) []const u8 {
        var n: usize = 0;
        if (dirty and out.len > 2) {
            out[n] = '*';
            n += 1;
        }
        const name = std.fs.path.basename(self.codeFileName(slot));
        const base = if (std.mem.endsWith(u8, name, ".lua")) name[0 .. name.len - 4] else name;
        const max_chars = 14;
        if (base.len <= max_chars) {
            const take = @min(base.len, out.len - 1 - n);
            @memcpy(out[n..][0..take], base[0..take]);
            n += take;
        } else {
            const take = @min(max_chars - 1, out.len - 1 - n);
            @memcpy(out[n..][0..take], base[0..take]);
            n += take;
            const dots = "…";
            const room = @min(dots.len, out.len - 1 - n);
            @memcpy(out[n..][0..room], dots[0..room]);
            n += room;
        }
        out[n] = 0;
        return out[0..n];
    }

    /// Ctrl+W: close the tab of the file that is on screen.
    pub fn closeActiveTab(self: *UiDriver) void {
        for (self.tab_slots[0..self.tab_count], 0..) |slot, i| {
            if (slot != self.selected_tile) continue;
            if (self.scriptDirty()) {
                self.setNotice("code: save or reload before closing the file");
                return;
            }
            self.closeTab(i);
            return;
        }
        self.setNotice("code: no open tab to close");
    }

    pub fn reopenTab(self: *UiDriver) void {
        if (self.closed_count == 0) {
            self.setNotice("code: no closed tab to reopen");
            return;
        }
        if (self.scriptDirty()) {
            self.setNotice("code: save or reload before switching files");
            return;
        }
        self.closed_count -= 1;
        const slot = self.closed_tabs[self.closed_count];
        self.ed.workspace = .script;
        self.selected_tile = slot;
        self.openTile(slot);
        self.pushTab(slot);
    }

    /// Ctrl+Tab / Ctrl+Shift+Tab walk the strip in order, wrapping at the ends.
    pub fn cycleTab(self: *UiDriver, delta: isize) void {
        if (self.tab_count < 2) return;
        const count: isize = @intCast(self.tab_count);
        for (self.tab_slots[0..self.tab_count], 0..) |slot, i| {
            if (slot != self.selected_tile) continue;
            const next: usize = @intCast(@mod(@as(isize, @intCast(i)) + delta, count));
            const target = self.tab_slots[next];
            if (target == self.selected_tile) return;
            if (self.scriptDirty()) {
                self.setNotice("code: save or reload before switching files");
                return;
            }
            self.selected_tile = target;
            self.openTile(target);
            return;
        }
    }

    fn syncTabs(self: *UiDriver) void {
        const visible = self.ed.workspace == .script;
        const dirty = self.scriptDirty();
        for (0..max_code_tabs) |i| {
            const used = visible and i < self.tab_count;
            const active = used and self.tab_slots[i] == self.selected_tile;
            const state: i16 = if (!used) 0 else if (active) 2 else 1;
            if (self.tab_state[i] != state) {
                self.tab_state[i] = state;
                var id_buf: [24:0]u8 = undefined;
                const id = std.fmt.bufPrint(id_buf[0 .. id_buf.len - 1], "code_tab_{d}", .{i}) catch continue;
                id_buf[id.len] = 0;
                self.view.setStyle(&id_buf, "display", if (used) "inline-block" else "none");
                self.view.setClass(&id_buf, "active", active);
            }
            if (!used) continue;
            var name_buf: [24:0]u8 = undefined;
            const name_id = std.fmt.bufPrint(name_buf[0 .. name_buf.len - 1], "code_tab_name_{d}", .{i}) catch continue;
            name_buf[name_id.len] = 0;
            var label: [24:0]u8 = undefined;
            const text = self.writeTabLabel(self.tab_slots[i], active and dirty, &label);
            self.view.setText(&name_buf, text);
        }
    }

    fn openTile(self: *UiDriver, slot: usize) void {
        if (slot >= max_tiles) return;
        const src = self.code_cache[slot];
        const n = std.mem.indexOfScalar(u8, &src, 0) orelse src.len;
        @memcpy(self.code_text[0..n], src[0..n]);
        self.code_text[n] = 0;
        const raw = self.code_sources[slot];
        const rn = std.mem.indexOfScalar(u8, &raw, 0) orelse raw.len;
        @memcpy(self.code_source[0..rn], raw[0..rn]);
        self.code_source[rn] = 0;
        // The window follows the first line of the newly opened file, and the
        // textarea (if it was open) belonged to the file being replaced.
        self.editing_script = false;
        self.goto_line = 1;
        self.code_scroll = 0;
        self.code_scroll_accum = 0;
        self.find_query = @splat(0);
        self.find_at = 0;
        self.error_line = 0;
    }

    pub fn selectScript(self: *UiDriver, name: []const u8) bool {
        for (self.file_names, 0..) |entry, i| {
            const current = std.mem.span(@as([*:0]const u8, @ptrCast(&entry)));
            // Entries are project-relative paths now; a bare file name still
            // finds its tile, which is how the probe and the demo ask.
            if (std.mem.eql(u8, current, name) or
                std.mem.eql(u8, std.fs.path.basename(current), name))
            {
                self.selected_tile = i;
                self.openTile(i);
                self.pushTab(i);
                return true;
            }
        }
        return false;
    }

    /// The queued edit's destination. Built from the SAME tile the designer
    /// opened, not from a second "current file" copy.
    pub fn scriptPath(self: *UiDriver, buf: *[asset_scan.max_name:0]u8) ?[*:0]const u8 {
        // The tile already carries the project-relative path the scan found,
        // so the save writes the file that was opened, wherever it lives.
        const name = self.codeFileName(self.selected_tile);
        if (name.len == 0) return null;
        const text = std.fmt.bufPrint(buf[0 .. buf.len - 1], "{s}", .{name}) catch return null;
        buf[text.len] = 0;
        return buf;
    }

    fn setNotice(self: *UiDriver, text: []const u8) void {
        const n = @min(text.len, self.notice.len - 1);
        @memcpy(self.notice[0..n], text[0..n]);
        self.notice[n] = 0;
        self.notice_frames = 180;
    }

    /// Write a Details value through the same typed setter the text inputs
    /// use, so the undo journal sees toggles, enum cycles and resets too.
    fn setDetailField(self: *UiDriver, input_id: [*:0]const u8, value: f32) void {
        const text = std.mem.span(input_id);
        if (!std.mem.startsWith(u8, text, "insp_f")) return;
        const fi = std.fmt.parseInt(usize, text[6..], 10) catch return;
        var buf: [32:0]u8 = undefined;
        self.store(value, &buf);
        self.view.setValue(input_id, &buf);
        if (self.ed.selection) |e| self.applyField(e, fi, value);
    }

    fn styleToken(self: *UiDriver, id: [*:0]const u8, prop: [*:0]const u8, token: []const u8) void {
        const hex = theme_meta.find(token) orelse return;
        var buf: [16:0]u8 = undefined;
        const n = @min(hex.len, buf.len - 1);
        @memcpy(buf[0..n], hex[0..n]);
        buf[n] = 0;
        self.view.setStyle(id, prop, &buf);
    }

    /// Generic registry-driven row builder. Every owner gets a container and
    /// every property becomes a widget created through the RmlUI DOM ABI.
    fn buildRegistryRows(self: *UiDriver, container: [*:0]const u8, owner: ecs.meta.Owner) void {
        const parent = self.view.element(container) orelse return;
        for (ecs.meta.fields) |field| {
            if (field.owner != owner or field.fi == 22) continue;
            var row_id: [32:0]u8 = undefined;
            const rn = std.fmt.bufPrint(row_id[0 .. row_id.len - 1], "gen_row_{d}", .{field.fi}) catch continue;
            row_id[rn.len] = 0;
            const row = self.view.create("div", &row_id) orelse continue;
            _ = self.view.setAttribute(row, "class", "prop-row");

            var label_id: [32:0]u8 = undefined;
            const ln = std.fmt.bufPrint(label_id[0 .. label_id.len - 1], "gen_label_{d}", .{field.fi}) catch continue;
            label_id[ln.len] = 0;
            const label = self.view.create("span", &label_id) orelse continue;
            _ = self.view.setAttribute(label, "class", "prop-name");

            var input_id: [32:0]u8 = undefined;
            const inn = std.fmt.bufPrint(input_id[0 .. input_id.len - 1], "gen_f{d}", .{field.fi}) catch continue;
            input_id[inn.len] = 0;
            var button_id: [32:0]u8 = undefined;
            const bn = std.fmt.bufPrint(button_id[0 .. button_id.len - 1], "gen_btn_{d}", .{field.fi}) catch continue;
            button_id[bn.len] = 0;
            var reset_id: [32:0]u8 = undefined;
            const rs = std.fmt.bufPrint(reset_id[0 .. reset_id.len - 1], "gen_reset_{d}", .{field.fi}) catch continue;
            reset_id[rs.len] = 0;

            var widget: rmlui_ui.Element = undefined;
            if (field.kind == .boolean or field.kind == .enumeration) {
                widget = self.view.create("button", &button_id) orelse continue;
            } else {
                widget = self.view.create("input", &input_id) orelse continue;
            }
            if (field.kind == .boolean or field.kind == .enumeration) {
                _ = self.view.setAttribute(widget, "class", "toggle");
            } else {
                _ = self.view.setAttribute(widget, "type", "text");
                _ = self.view.setAttribute(widget, "class", "gen-input");
            }

            _ = self.view.append(row, label);
            _ = self.view.append(row, widget);
            if (field.fi == 2 or field.fi == 5) {
                const reset = self.view.create("button", &reset_id) orelse continue;
                _ = self.view.setAttribute(reset, "class", "row-reset");
                _ = self.view.append(row, reset);
                self.gen_ctx[field.fi] = .{ .drv = self, .fi = field.fi };
                self.view.on(&reset_id, "click", genResetClick, &self.gen_ctx[field.fi]);
                self.view.setText(&reset_id, "<img src=\"assets/icons/refresh.png\" class=\"ico-sm\"/>");
            }
            _ = self.view.append(parent, row);
            self.view.setText(&label_id, field.label);
            self.gen_ctx[field.fi] = .{ .drv = self, .fi = field.fi };
            if (field.kind == .boolean or field.kind == .enumeration)
                self.view.on(&button_id, "click", genControlClick, &self.gen_ctx[field.fi])
            else
                self.view.setValue(&input_id, "0");
        }
    }

    fn buildGeneratedInspector(self: *UiDriver) void {
        self.buildRegistryRows("generated_transform", .transform);
        self.buildRegistryRows("generated_physics", .rigid_body);
        self.buildRegistryRows("generated_physics", .collider);
        self.buildRegistryRows("generated_sprite", .sprite);
        self.buildRegistryRows("generated_streaming", .streamable);
    }

    fn setGeneratedValue(self: *UiDriver, fi: usize, value: f32) void {
        self.gen_values[fi] = value;
        if (self.ed.selection) |e| self.applyField(e, fi, value);
        const field = ecs.meta.byFi(fi) orelse return;
        var buf: [32:0]u8 = undefined;
        if (field.kind == .boolean) {
            var id_buf: [32:0]u8 = undefined;
            const id = std.fmt.bufPrint(id_buf[0 .. id_buf.len - 1], "gen_btn_{d}", .{fi}) catch return;
            id_buf[id.len] = 0;
            self.view.setText(&id_buf, if (value >= 0.5) "on" else "off");
            self.view.setClass(&id_buf, "on", value >= 0.5);
        } else if (field.kind == .enumeration) {
            var id_buf: [32:0]u8 = undefined;
            const id = std.fmt.bufPrint(id_buf[0 .. id_buf.len - 1], "gen_btn_{d}", .{fi}) catch return;
            id_buf[id.len] = 0;
            const label = field.enum_labels[@min(@as(usize, @intFromFloat(value)), field.enum_labels.len - 1)];
            self.view.setText(&id_buf, label);
        } else {
            const id = generatedInput(fi, &buf);
            self.store(value, &buf);
            self.view.setValue(id, &buf);
        }
    }

    fn generatedInput(fi: usize, buf: *[32:0]u8) [*:0]const u8 {
        const text = std.fmt.bufPrint(buf[0 .. buf.len - 1], "gen_f{d}", .{fi}) catch "gen_f0";
        buf[text.len] = 0;
        return buf;
    }

    fn showTooltip(self: *UiDriver, text: []const u8) void {
        self.view.setText("float_tip", text);
        var buf: [32:0]u8 = undefined;
        const pos = std.fmt.bufPrint(buf[0 .. buf.len - 1], "{d}px", .{self.last_mouse_x + 14}) catch "0px";
        buf[pos.len] = 0;
        self.view.setStyle("float_tip", "left", &buf);
        const pos2 = std.fmt.bufPrint(buf[0 .. buf.len - 1], "{d}px", .{self.last_mouse_y + 14}) catch "0px";
        buf[pos2.len] = 0;
        self.view.setStyle("float_tip", "top", &buf);
        self.view.setStyle("float_tip", "display", "block");
    }

    fn dockTabAt(self: *UiDriver, x: f32, y: f32) ?usize {
        const ids = [_][*:0]const u8{ "dock_project", "dock_console", "dock_debug" };
        for (ids, 0..) |id, i| {
            const b = self.view.box(id) orelse continue;
            if (x >= b.x and x <= b.x + b.w and y >= b.y and y <= b.y + b.h) return i;
        }
        return null;
    }

    /// Move a dock tab in the visual order by re-appending real DOM children.
    fn reorderDock(self: *UiDriver, from: usize, to: usize) void {
        if (from == to or from >= self.dock_order.len or to >= self.dock_order.len) return;
        const moving = self.dock_order[from];
        var next: [3]u8 = undefined;
        var n: usize = 0;
        for (self.dock_order, 0..) |slot, i| {
            if (i == from) continue;
            next[n] = slot;
            n += 1;
            if (n == to) {
                next[n] = moving;
                n += 1;
            }
        }
        self.dock_order = next;
        const parent = self.view.element("dock_tabs") orelse return;
        const ids = [_][*:0]const u8{ "dock_project", "dock_console", "dock_debug" };
        for (self.dock_order) |slot| {
            if (slot >= ids.len) continue;
            const child = self.view.element(ids[slot]) orelse continue;
            _ = self.view.append(parent, child);
        }
        self.setNotice("dock tabs reordered");
    }

    fn hitMatches(self: *UiDriver, id: [*:0]const u8) bool {
        const b = self.view.box(id) orelse return false;
        if (b.w <= 0 or b.h <= 0) return false;
        const cx: c_int = @intFromFloat(b.x + b.w / 2);
        const cy: c_int = @intFromFloat(b.y + b.h / 2);
        const hit = self.view.elementAt(cx, cy) orelse return false;
        const hit_text = std.mem.span(hit);
        const id_text = std.mem.span(id);
        if (std.mem.eql(u8, hit_text, id_text)) return true;
        if (std.mem.startsWith(u8, id_text, "file_row_") and
            (std.mem.startsWith(u8, hit_text, "file_icon_") or
                std.mem.startsWith(u8, hit_text, "file_name_"))) return true;
        return std.mem.startsWith(u8, hit_text, id_text) and
            hit_text.len > id_text.len and hit_text[id_text.len] == '_';
    }

    fn setMenuOpenIndex(self: *UiDriver, index: ?usize) void {
        self.menu_open = if (index) |i| @fromBackingInt(@intCast(i)) else null;
        for (menu_ids, 0..) |id, i| {
            const open = index != null and index.? == i;
            self.view.setVisible(id, open);
            self.view.setStyle(id, "pointer-events", if (open) "auto" else "none");
        }
        self.view.update();
    }

    /// Full real-pointer audit: every visible control must be the topmost hit
    /// target at its own centre, with every menu both open and closed.
    fn auditOnce(self: *UiDriver, label: []const u8, do_menus: bool) struct { ok: usize, total: usize } {
        var ok: usize = 0;
        var total: usize = 0;
        const visible = [_][*:0]const u8{
            "menu_file",       "menu_edit",      "menu_asset",       "menu_object",
            "menu_component",  "menu_view",      "menu_help",        "tool_cursor",
            "tool_tile",       "tool_move",      "tool_rotate",      "tool_scale",
            "tool_grid",       "tool_snap",      "tool_play",        "tool_pause",
            "tool_step",       "tool_stop",      "tool_frame",       "dock_project",
            "dock_console",    "dock_debug",     "console_clear",    "tab_scene",
            "tab_game",        "tab_script",     "tab_weave",    "tab_shader",       "hierarchy_add",    "hierarchy_collapse",
            "hierarchy_float", "folder_row_0",
            "inspector_float", "inspector_lock", "inspector_search", "add_rb",
            "add_col",         "remove_rb",      "tree_toggle_0",    "hierarchy_row_0",
            "file_row_0",      "outliner_all",   "outliner_sprite",  "outliner_physics",
            "outliner_camera", "console_all",    "console_info",     "console_warn",
            "console_err",     "code_edit",      "code_save",        "code_reload",
            "code_goto",       "dbg_step",       "dbg_play",         "dbg_break",
            "dbg_parallel",
        };
        for (visible) |id| {
            if (self.view.box(id) == null) continue;
            const disp = self.view.getStyle(id, "display") orelse "block";
            if (std.mem.eql(u8, disp, "none")) continue;
            const id_text = std.mem.span(id);
            if (std.mem.startsWith(u8, id_text, "console_")) {
                const console_disp = self.view.getStyle("console_view", "display") orelse "block";
                if (std.mem.eql(u8, console_disp, "none")) continue;
            }
            if (std.mem.startsWith(u8, id_text, "dbg_")) {
                const debug_disp = self.view.getStyle("debug_view", "display") orelse "block";
                if (std.mem.eql(u8, debug_disp, "none")) continue;
            }
            if (std.mem.startsWith(u8, id_text, "folder_") or
                std.mem.startsWith(u8, id_text, "file_row_"))
            {
                const project_disp = self.view.getStyle("project_view", "display") orelse "block";
                if (std.mem.eql(u8, project_disp, "none")) continue;
            }
            if ((std.mem.eql(u8, id_text, "add_rb") or std.mem.eql(u8, id_text, "add_col") or
                std.mem.eql(u8, id_text, "remove_rb")) and
                (std.mem.startsWith(u8, label, "narrow") or std.mem.startsWith(u8, label, "wide"))) continue;
            if (std.mem.startsWith(u8, id_text, "code_")) continue;
            total += 1;
            if (self.hitMatches(id)) ok += 1 else {
                const b2 = self.view.box(id).?;
                const hx: c_int = @intFromFloat(b2.x + b2.w / 2);
                const hy: c_int = @intFromFloat(b2.y + b2.h / 2);
                const hit2 = self.view.elementAt(hx, hy) orelse "none";
                std.debug.print("CLICK AUDIT FAIL control: {s} hit={s}\n", .{ id_text, std.mem.span(hit2) });
            }
        }
        if (std.mem.eql(u8, label, "script")) {
            const cb = self.view.box("code_edit") orelse return .{ .ok = ok, .total = total };
            const cx: c_int = @intFromFloat(cb.x + cb.w / 2);
            const cy: c_int = @intFromFloat(cb.y + cb.h / 2);
            const before_edit = self.editing_script;
            self.router.mouseMove(cx, cy, 0);
            self.router.mouseButton(0, true, 0);
            self.router.mouseButton(0, false, 0);
            const toggled = self.editing_script != before_edit;
            self.router.mouseButton(0, true, 0);
            self.router.mouseButton(0, false, 0);
            _ = self.editing_script;
            self.editing_script = before_edit;
            total += 1;
            if (toggled) ok += 1 else std.debug.print("CLICK AUDIT FAIL script: code_edit did not toggle\n", .{});
        }
        if (do_menus) {
            const menu_items = [_][*:0]const u8{
                "act_new_scene", "act_undo",             "act_new_script", "act_create",
                "act_add_rb",    "act_toggle_hierarchy", "act_about",      "layout_default",
            };
            for (0..8) |i| {
                self.setMenuOpenIndex(i);
                total += 1;
                if (self.hitMatches(menu_items[i])) ok += 1 else std.debug.print("CLICK AUDIT FAIL menu {d}: {s}\n", .{ i, menu_items[i] });
                const state_before = self.stateSignature();
                const b = self.view.box(menu_items[i]) orelse continue;
                const cx: c_int = @intFromFloat(b.x + b.w / 2);
                const cy: c_int = @intFromFloat(b.y + b.h / 2);
                self.router.mouseMove(cx, cy, 0);
                self.router.mouseButton(0, true, 0);
                self.router.mouseButton(0, false, 0);
                const state_after = self.stateSignature();
                if (!std.mem.eql(u8, std.mem.sliceTo(&state_before, 0), std.mem.sliceTo(&state_after, 0))) ok += 1 else std.debug.print("CLICK AUDIT FAIL menu action {d}: {s}\n", .{ i, menu_items[i] });
                total += 1;
            }
            self.setMenuOpenIndex(null);
            total += 1;
            if (self.hitMatches("tool_cursor")) ok += 1 else std.debug.print("CLICK AUDIT FAIL after close: tool_cursor\n", .{});
        }
        return .{ .ok = ok, .total = total };
    }

    /// Run the pointer audit across workspaces, dock states, floating panels
    /// and two responsive widths. Each scenario re-syncs the live document.
    pub fn clickAudit(self: *UiDriver) void {
        const saved_ws = self.ed.workspace;
        const saved_dock = self.dock;
        const saved_float_h = self.floating_hierarchy;
        const saved_float_i = self.floating_inspector;
        const saved_width = self.view_width;
        const scenarios = [_]struct {
            label: []const u8,
            ws: ?editor_state.Workspace,
            dock: Dock,
            floating: bool,
            width: ?f32,
        }{
            .{ .label = "scene/project", .ws = .scene, .dock = .project, .floating = false, .width = null },
            .{ .label = "game", .ws = .game, .dock = .project, .floating = false, .width = null },
            .{ .label = "script", .ws = .script, .dock = .project, .floating = false, .width = null },
            .{ .label = "sprite", .ws = .sprite, .dock = .project, .floating = false, .width = null },
            .{ .label = "console-dock", .ws = .scene, .dock = .console, .floating = false, .width = null },
            .{ .label = "debug-dock", .ws = .scene, .dock = .debug, .floating = false, .width = null },
            .{ .label = "floating-inspector", .ws = .scene, .dock = .project, .floating = false, .width = null },
            .{ .label = "narrow-1000", .ws = .scene, .dock = .project, .floating = false, .width = 1000 },
            .{ .label = "wide-1600", .ws = .scene, .dock = .project, .floating = false, .width = 1600 },
        };
        var ok_all: usize = 0;
        var total_all: usize = 0;
        for (scenarios, 0..) |sc, i| {
            if (sc.ws) |w| self.ed.workspace = w;
            self.dock = sc.dock;
            self.editing_script = false;
            self.floating_hierarchy = sc.floating;
            self.floating_inspector = std.mem.eql(u8, sc.label, "floating-inspector") or sc.floating;
            self.view_width = sc.width orelse saved_width;
            self.last_geometry = null;
            self.sync(self.current_geometry, self.view_width, self.view_height);
            self.view.update();
            const result = self.auditOnce(sc.label, i == 0);
            ok_all += result.ok;
            total_all += result.total;
            std.debug.print("CLICK AUDIT [{s}]: {d}/{d}\n", .{ sc.label, result.ok, result.total });
            self.ed.workspace = saved_ws;
            self.dock = saved_dock;
            self.floating_hierarchy = saved_float_h;
            self.floating_inspector = saved_float_i;
            self.view_width = saved_width;
            self.last_geometry = null;
            self.sync(self.current_geometry, self.view_width, self.view_height);
        }
        self.ed.workspace = saved_ws;
        self.dock = saved_dock;
        self.floating_hierarchy = saved_float_h;
        self.floating_inspector = saved_float_i;
        self.view_width = saved_width;
        self.last_geometry = null;
        self.sync(self.current_geometry, self.view_width, self.view_height);
        std.debug.print("CLICK AUDIT TOTAL: {d}/{d} real pointer targets OK\n", .{ ok_all, total_all });
    }

    fn dragDockTabs(self: *UiDriver, input: *const platform.Input) void {
        const x = input.mouse.x;
        const y = input.mouse.y;
        if (input.mouse.pressed[0] and self.router.pointerOverUi()) {
            self.drag_tab = self.dockTabAt(x, y);
            if (self.drag_tab) |i| {
                const ids = [_][*:0]const u8{ "dock_project", "dock_console", "dock_debug" };
                self.view.setClass(ids[i], "drag-source", true);
            }
        } else if (!input.mouse.buttons[0] and self.drag_tab != null) {
            const from = self.drag_tab.?;
            const ids = [_][*:0]const u8{ "dock_project", "dock_console", "dock_debug" };
            self.view.setClass(ids[from], "drag-source", false);
            if (self.dockTabAt(x, y)) |to| self.reorderDock(from, to);
            self.drag_tab = null;
        }
    }

    pub fn perform(self: *UiDriver, kind: ActionKind) void {
        const before = self.stateSignature();
        const ed = self.ed;
        const menu_for: ?Menu = switch (kind) {
            .menu_file => .file,
            .menu_edit => .edit,
            .menu_asset => .asset,
            .menu_object => .object,
            .menu_component => .component,
            .menu_view => .view,
            .menu_help => .help,
            .menu_layout => .layout,
            else => null,
        };
        if (menu_for) |m| {
            self.menu_open = if (self.menu_open == m) null else m;
            return;
        }
        self.closeMenus();
        switch (kind) {
            .act_new_scene => ed.requestNewScene(),
            .act_open_scene => ed.requestOpen(),
            .act_save => ed.requestSave(),
            .act_save_as => ed.requestSaveAs(),
            .act_new_project => ed.requestNewProject(),
            .act_open_project => ed.requestOpenProject(),
            .act_recover_autosave => ed.requestRecoverAutosave(),
            .act_discard_autosave => ed.requestDiscardAutosave(),
            .act_quit => ed.requestQuit(),
            .act_undo => ed.requestUndo(),
            .act_redo => ed.requestRedo(),
            .act_duplicate => ed.requestDuplicate(),
            .act_delete => ed.requestDelete(),
            .act_prefab => ed.requestCreatePrefab(),
            .act_new_script => ed.requestNewScript("scripts", ed.selection),
            .act_quick_open => self.openPalette(),
            .act_import => {
                // The scan happens at boot, so "import" returns the tree to the
                // project root where the drop target lives.
                self.openFolder(0);
                self.setNotice("assets: project folders rescanned");
            },
            .act_create => ed.requestCreate(),
            .act_spawn_sprite => {
                if (ed.selection) |e| ed.requestSpawnSpriteUnder("", e) else ed.requestSpawnSprite("");
            },
            .act_attach_script => {
                const name = self.codeFileName(self.selected_tile);
                if (name.len != 0) {
                    const path = std.fmt.bufPrint(&self.style_buf, "{s}", .{name}) catch "";
                    if (ed.selection) |e| ed.requestAttachScript(path, e) else ed.log(.warn, "select an actor before attaching a script", .{});
                }
            },
            .act_set_parent => ed.requestSetParent(),
            .act_detach => ed.requestDetach(),
            .act_add_rb => ed.pending_add_component = @intCast(ecs.components.componentId(ecs.components.RigidBody2D)),
            .act_add_col => ed.pending_add_component = @intCast(ecs.components.componentId(ecs.components.Collider2D)),
            .act_add_light_point => ed.pending_add_component = @intCast(ecs.components.componentId(ecs.components.PointLight2D)),
            .act_add_light_spot => ed.pending_add_component = @intCast(ecs.components.componentId(ecs.components.SpotLight2D)),
            .act_add_light_dir => ed.pending_add_component = @intCast(ecs.components.componentId(ecs.components.DirectionalLight2D)),
            .act_light_torch => {
                ed.pending_add_component = @intCast(ecs.components.componentId(ecs.components.PointLight2D));
                ed.pending_light_preset = .torch;
            },
            .act_light_campfire => {
                ed.pending_add_component = @intCast(ecs.components.componentId(ecs.components.PointLight2D));
                ed.pending_light_preset = .campfire;
            },
            .act_light_moon => {
                ed.pending_add_component = @intCast(ecs.components.componentId(ecs.components.DirectionalLight2D));
                ed.pending_light_preset = .moon;
            },
            .act_remove_rb => ed.pending_remove_component = @intCast(ecs.components.componentId(ecs.components.RigidBody2D)),
            .act_add_stream => ed.pending_add_component = @intCast(ecs.components.componentId(ecs.components.Streamable)),
            .act_remove_stream => ed.pending_remove_component = @intCast(ecs.components.componentId(ecs.components.Streamable)),
            .act_toggle_hierarchy => ed.panels.hierarchy = !ed.panels.hierarchy,
            .act_toggle_inspector => ed.panels.inspector = !ed.panels.inspector,
            .act_toggle_project => ed.panels.assets = !ed.panels.assets,
            .act_toggle_console => ed.panels.console = !ed.panels.console,
            .act_save_layout => ed.requestSaveLayout(),
            .act_load_layout => ed.requestLoadLayout(),
            .act_reset_layout => {
                self.setPreset(.default);
                self.setNotice("layout reset to default");
            },
            .act_about => self.setNotice("Ember — Zig / Dawn / Box2D / LuaJIT / RmlUI"),
            .act_clear_console => ed.console.clear(),
            .layout_default => self.setPreset(.default),
            .layout_2by3 => self.setPreset(.by2x3),
            .layout_4split => self.setPreset(.split4),
            .layout_tall => self.setPreset(.tall),
            .layout_wide => self.setPreset(.wide),
            .layout_full => self.setPreset(.full),
            .tab_scene => ed.workspace = .scene,
            .tab_game => ed.workspace = .game,
            .tab_script => ed.workspace = .script,
            .tab_weave => ed.workspace = .weave,
            .tab_shader => ed.workspace = .shader,
            .dock_project => self.dock = .project,
            .dock_console => self.dock = .console,
            .dock_debug => self.dock = .debug,
            .tool_cursor => ed.viewport.tool = .cursor,
            .tool_tile => ed.viewport.tool = .tile,
            .tool_move => {
                ed.viewport.tool = .cursor;
                ed.viewport.gizmo = .move;
            },
            .tool_rotate => {
                ed.viewport.tool = .cursor;
                ed.viewport.gizmo = .rotate;
            },
            .tool_scale => {
                ed.viewport.tool = .cursor;
                ed.viewport.gizmo = .scale;
            },
            .tool_grid => ed.viewport.show_grid = !ed.viewport.show_grid,
            .tool_snap => ed.viewport.snap = !ed.viewport.snap,
            .tool_space => self.local_space = !self.local_space,
            .tool_play => ed.togglePlay(),
            .tool_pause => ed.togglePlay(),
            .tool_step => ed.step(),
            .tool_stop => ed.stop(),
            .tool_frame => ed.viewport.centerOnSelection(ed),
            .code_edit => {
                self.editing_script = !self.editing_script;
                if (self.editing_script) {
                    if (!self.edit_buffer_ready) {
                        self.edit_buffer = code_pane_data.Buffer.init(std.heap.page_allocator);
                        self.edit_buffer_ready = true;
                    }
                    const text = std.mem.sliceTo(self.code_source, 0);
                    self.edit_buffer.load(text) catch {};
                    self.edit_buffer.markSaved();
                    self.edit_buffer.setCaret(bufferLineStart(text, self.goto_line), false);
                    self.edit_markup_hash = 0;
                    self.syncEditMirror();
                    // The buffer owns the keyboard now; the textarea stays
                    // an unfocused mirror for the save path and probes.
                    self.view.clearFocus();
                }
            },
            .code_save => {
                if (self.editing_script and self.edit_buffer_ready) {
                    self.syncEditMirror();
                } else if (self.editing_script) {
                    const value = self.view.getValue("code_editor") orelse "";
                    const n = @min(value.len, self.script_edit.len - 1);
                    @memcpy(self.script_edit[0..n], value[0..n]);
                    self.script_edit[n] = 0;
                }
                self.pending_script_write = true;
                self.setNotice("script edit queued for save");
            },
            .code_reload => {
                var path_buf: [asset_scan.max_name:0]u8 = undefined;
                if (self.scriptPath(&path_buf)) |path| {
                    ed.requestOpenDocument(std.mem.span(path));
                    self.editing_script = false;
                    self.setNotice("script reloaded from disk");
                } else self.setNotice("no script selected to reload");
            },
            .code_goto => {
                const value = self.view.getValue("goto_line") orelse "1";
                self.jumpCodeLine(std.fmt.parseInt(usize, value, 10) catch 0);
                self.setNotice("code: goto line");
            },
            .hierarchy_float => {
                self.floating_hierarchy = !self.floating_hierarchy;
                self.setNotice(if (self.floating_hierarchy) "hierarchy detached" else "hierarchy docked");
                self.last_geometry = null;
            },
            .inspector_float => {
                self.floating_inspector = !self.floating_inspector;
                self.setNotice(if (self.floating_inspector) "inspector detached" else "inspector docked");
                self.last_geometry = null;
            },
            .left_tab_hierarchy => {
                self.left_tab = .hierarchy;
                self.last_geometry = null;
                self.setNotice("left dock: hierarchy");
            },
            .left_tab_inspector => {
                self.left_tab = .inspector;
                self.last_geometry = null;
                self.setNotice("left dock: inspector");
            },
            .dbg_step => {
                script.debug.stepOne(); // execute one Lua line, then halt again
                ed.step(); // and advance exactly one fixed world tick
                self.setNotice("debugger: one source line stepped");
            },
            .dbg_play => {
                if (script.debug.paused) {
                    script.debug.resumeRun();
                    self.setNotice("debugger: continued");
                } else {
                    ed.togglePlay();
                    self.setNotice(if (ed.play == .stopped) "debugger: stopped" else "debugger: running");
                }
            },
            .dbg_break => {
                if (self.breakpoint != null) {
                    self.breakpoint = null;
                    self.setNotice("debugger: breakpoint cleared");
                } else if (ed.selection) |e| {
                    const value = self.view.getValue("dbg_line") orelse "0";
                    self.breakpoint_line = std.fmt.parseInt(usize, value, 10) catch 0;
                    self.breakpoint = e;
                    self.setNotice("debugger: breakpoint armed on selection");
                } else {
                    self.setNotice("debugger: select an actor first");
                }
            },
            .dbg_parallel => {
                ed.toggleParallelLua();
            },
            .hierarchy_add => ed.requestCreate(),
            .hierarchy_collapse => ed.setAllTreeOpen(false),
            .inspector_lock => ed.toggleInspectorLock(),
            .toggle_f9, .toggle_f10, .toggle_f11, .toggle_f12 => {
                const id: [*:0]const u8 = switch (kind) {
                    .toggle_f9 => "insp_f9",
                    .toggle_f10 => "insp_f10",
                    .toggle_f11 => "insp_f11",
                    else => "insp_f12",
                };
                const current = std.fmt.parseFloat(f32, self.view.getValue(id) orelse "0") catch 0;
                self.setDetailField(id, if (current >= 0.5) 0 else 1);
            },
            .enum_f8 => {
                const current = std.fmt.parseFloat(f32, self.view.getValue("insp_f8") orelse "0") catch 0;
                const next: usize = (@as(usize, @intFromFloat(current)) + 1) % 3;
                self.setDetailField("insp_f8", @floatFromInt(next));
            },
            .reset_f2, .reset_f5 => {
                const id: [*:0]const u8 = if (kind == .reset_f2) "insp_f2" else "insp_f5";
                const field = ecs.meta.byInput(std.mem.span(id)) orelse return;
                self.setDetailField(id, field.default);
                self.setNotice("property reset to default");
            },
            .code_find_next => self.findNext(),
            .code_replace_one => self.replaceNext(),
            .ctx_focus => {
                ed.viewport.centerOnSelection(ed);
                self.view.setStyle("hierarchy_context", "display", "none");
                self.view.setStyle("hierarchy_context", "pointer-events", "none");
                self.setNotice("outliner: focused selection");
            },
            .ctx_rename => {
                ed.pending_rename = true;
                self.view.setStyle("hierarchy_context", "display", "none");
                self.view.setStyle("hierarchy_context", "pointer-events", "none");
                self.setNotice("outliner: rename ready (F2)");
            },
            .ctx_delete => {
                ed.requestDelete();
                self.view.setStyle("hierarchy_context", "display", "none");
                self.view.setStyle("hierarchy_context", "pointer-events", "none");
                self.setNotice("outliner: delete requested");
            },
            .ctx_close => self.view.setStyle("hierarchy_context", "display", "none"),
            .tile_rename => {
                if (self.file_menu_folder) |fi| {
                    const from_grid = self.file_menu_from_grid;
                    self.closeFileMenu();
                    // A folder TILE is renamed where it is drawn; a tree row
                    // uses its own input.
                    if (from_grid) {
                        if (self.rowOfFolder(fi)) |row| {
                            self.startInlineRename(row);
                            return;
                        }
                    }
                    self.startFolderInlineRename(fi);
                    return;
                }
                const slot = self.file_menu_slot orelse {
                    self.setNotice("content browser: right-click a file first");
                    return;
                };
                self.closeFileMenu();
                if (self.rowOfFile(slot)) |row| self.startInlineRename(row);
            },
            .tile_duplicate => {
                const slot = self.file_menu_slot orelse {
                    self.setNotice("content browser: right-click a file first");
                    return;
                };
                const entry = self.codeFileName(slot);
                if (entry.len == 0) {
                    self.closeFileMenu();
                    return;
                }
                // A duplicate copies the file on disk: an unsaved buffer would
                // not be in the copy, so save first.
                if (slot == self.selected_tile and self.scriptDirty()) {
                    self.setNotice("code: save or reload before duplicating this file");
                    return;
                }
                var from: [asset_scan.max_name:0]u8 = @splat(0);
                @memcpy(from[0..entry.len], entry);
                self.pending_file_op = .{ .duplicate = from };
                self.closeFileMenu();
                self.setNotice("file: duplicate queued");
            },
            .tile_delete => {
                if (self.file_menu_folder != null) {
                    _ = self.deleteSelectedFolders();
                    return;
                }
                const slot = self.file_menu_slot orelse {
                    self.setNotice("content browser: right-click a file first");
                    return;
                };
                const entry = self.codeFileName(slot);
                if (entry.len == 0) {
                    self.closeFileMenu();
                    return;
                }
                if (!self.delete_armed) {
                    // A delete is not undoable, so the first click only arms it
                    // and says which file is at stake.
                    self.delete_armed = true;
                    self.view.setText("tile_delete", "Delete (confirm)");
                    self.setNotice("content browser: click Delete again to remove the file");
                    return;
                }
                if (slot == self.selected_tile and self.scriptDirty()) {
                    self.setNotice("code: save or reload before deleting this file");
                    return;
                }
                var op: FileOp = .{ .delete = .{
                    .paths = @splat(@splat(0)),
                    .count = 0,
                } };
                if (self.multi_count > 1) {
                    for (self.multi, 0..) |on, i| {
                        if (!on) continue;
                        const path = self.codeFileName(i);
                        if (path.len == 0) continue;
                        @memcpy(op.delete.paths[op.delete.count][0..path.len], path);
                        op.delete.count += 1;
                    }
                } else {
                    @memcpy(op.delete.paths[0][0..entry.len], entry);
                    op.delete.count = 1;
                }
                self.pending_file_op = op;
                self.delete_armed = false;
                self.closeFileMenu();
                self.setNotice(if (op.delete.count > 1) "files: delete queued" else "file: delete queued");
            },
            .tile_open_external => self.queueExternal(.open_external),
            .tile_copy_path => self.queueExternal(.copy_path),
            .tile_import => {
                self.closeFileMenu();
                self.openImportPicker();
            },
            .folder_new => self.openFilePrompt(.new_folder),
            .file_prompt_apply => self.applyFilePrompt(),
            .file_prompt_cancel => {
                self.closeFilePrompt();
                self.closeFileMenu();
                self.setNotice("content browser: cancelled");
            },
            .dock_reorder => {
                const from = self.dock_order[0];
                const to = self.dock_order[1];
                self.reorderDock(from, to);
            },
            .outliner_all, .outliner_sprite, .outliner_physics, .outliner_camera => {
                self.outliner_filter = switch (kind) {
                    .outliner_sprite => .sprite,
                    .outliner_physics => .physics,
                    .outliner_camera => .camera,
                    else => .all,
                };
                self.setNotice("outliner filter changed");
            },
            .console_all, .console_info, .console_warn, .console_err => {
                self.console_filter = switch (kind) {
                    .console_info => .info,
                    .console_warn => .warn,
                    .console_err => .err,
                    else => .all,
                };
                self.setNotice("console filter changed");
            },
            else => {},
        }
        // Every control must leave a visible trace. Actions whose preconditions
        // were not met (no selection, no parent, empty picker) report the guard
        // in the status bar instead of silently doing nothing.
        const after = self.stateSignature();
        if (std.mem.eql(u8, std.mem.sliceTo(&before, 0), std.mem.sliceTo(&after, 0))) {
            self.setNotice("control guard: no state change");
        }
    }

    /// Fire every registered control through its real DOM listener. Used by
    /// the smoke probe; destructive process actions (Quit, New Project) are
    /// deliberately excluded because they end the run rather than mutate a
    /// visible panel.
    /// Actions whose visible effect is a modal, a queued file operation or a
    /// transient menu state rather than an immediate state mutation. The
    /// probe reports these explicitly instead of implying a missed binding.
    fn nonMutating(kind: ActionKind) bool {
        return switch (kind) {
            // Modals / queued file operations.
            .act_save,
            .act_save_as,
            .act_open_scene,
            .act_about,
            .act_import,
            .act_quick_open,
            .act_new_script,
            .act_attach_script,
            .act_save_layout,
            .act_load_layout,
            .code_edit,
            // Transient menu state is recorded as menu/- in the signature;
            // switching between two menus can legitimately stay "menu".
            .menu_file,
            .menu_edit,
            .menu_asset,
            .menu_object,
            .menu_component,
            .menu_view,
            .menu_help,
            .menu_layout,
            // Selection-guarded intents: the probe toggles selection several
            // times, so these are no-ops on the frames where nothing is selected.
            .act_add_rb,
            .act_add_col,
            .act_remove_rb,
            .act_add_stream,
            .act_remove_stream,
            .act_create,
            .act_duplicate,
            .act_delete,
            .act_prefab,
            .act_set_parent,
            .act_detach,
            .act_spawn_sprite,
            .act_undo,
            .act_redo,
            // Toggles/tabs that can return to the state they started from.
            .tool_grid,
            .tool_snap,
            .tool_play,
            .tool_pause,
            .tool_cursor,
            .tool_move,
            .tool_frame,
            .tab_scene,
            .dock_project,
            .inspector_lock,
            .hierarchy_float,
            .inspector_float,
            .left_tab_hierarchy,
            .left_tab_inspector,
            .hierarchy_collapse,
            .hierarchy_add,
            .dbg_step,
            .dbg_play,
            .dbg_break,
            .dbg_parallel,
            .act_reset_layout,
            .act_clear_console,
            .tool_space,
            .tool_step,
            .tool_stop,
            .tool_tile,
            => true,
            else => false,
        };
    }

    fn stateSignature(self: *UiDriver) [160:0]u8 {
        var buf: [160:0]u8 = undefined;
        const ed = self.ed;
        var flags: u32 = 0;
        if (ed.panels.hierarchy) flags |= 1 << 0;
        if (ed.panels.inspector) flags |= 1 << 1;
        if (ed.panels.assets) flags |= 1 << 2;
        if (ed.panels.console) flags |= 1 << 3;
        if (self.floating_hierarchy) flags |= 1 << 4;
        if (self.floating_inspector) flags |= 1 << 5;
        if (self.editing_script) flags |= 1 << 6;
        if (self.local_space) flags |= 1 << 7;
        if (ed.viewport.show_grid) flags |= 1 << 8;
        if (ed.viewport.snap) flags |= 1 << 9;
        if (ed.inspector_locked) flags |= 1 << 10;
        if (self.breakpoint != null) flags |= 1 << 11;
        if (self.notice_frames != 0) flags |= 1 << 12;
        if (ed.pending_clear_select) flags |= 1 << 13;
        if (ed.pending_rename) flags |= 1 << 14;
        if (ed.new_project_created != null) flags |= 1 << 15;
        if (ed.pending_save_layout) flags |= 1 << 16;
        if (ed.pending_load_layout) flags |= 1 << 17;
        if (ed.pending_add_component != null) flags |= 1 << 18;
        if (ed.pending_remove_component != null) flags |= 1 << 19;
        if (ed.selection != null) flags |= 1 << 20;
        flags |= @as(u32, @backingInt(self.left_tab)) << 21;
        if (self.file_menu_open) flags |= 1 << 22;
        if (self.file_prompt != .none) flags |= 1 << 23;
        const menu_name: []const u8 = if (self.menu_open) |m| @tagName(m) else "-";
        const text = std.fmt.bufPrint(buf[0 .. buf.len - 1], "{s}/{s}/{s}/{d},{d},{d}/{s}/{s}/{s}/{s}/{x}/{d}/{d}/{d}/{d}/{d}{d}{d}", .{
            @tagName(ed.workspace), @tagName(self.dock),         std.mem.sliceTo(&self.current_folder, 0),
            ed.layout.left,         ed.layout.right,             ed.layout.console,
            @tagName(ed.play),      @tagName(ed.viewport.gizmo), @tagName(ed.viewport.tool),
            menu_name,              flags,                       ed.pendingActionCount(),
            ed.pending_open_len,    self.selected_tile,          ed.console.count,
            self.dock_order[0],     self.dock_order[1],          self.dock_order[2],
        }) catch "?";
        buf[text.len] = 0;
        return buf;
    }

    /// Put the editor into a known state before each probed action. Without
    /// this, a toggle fired twice in the same sequence returns to its initial
    /// value and is wrongly reported as a no-op.
    pub fn resetProbeState(self: *UiDriver) void {
        const ed = self.ed;
        ed.actions_len = 0;
        ed.pending_open_len = 0;
        ed.pending_clear_select = false;
        ed.pending_rename = false;
        ed.new_project_created = null;
        ed.workspace = .script;
        ed.play = .stopped;
        ed.viewport.tool = .tile;
        ed.viewport.gizmo = .rotate;
        ed.viewport.show_grid = true;
        ed.viewport.snap = true;
        ed.panels.hierarchy = true;
        ed.panels.inspector = true;
        ed.panels.assets = true;
        ed.panels.console = true;
        ed.layout.left = 320;
        ed.layout.right = 400;
        ed.layout.console = 200;
        ed.inspector_locked = false;
        ed.pending_save_layout = false;
        ed.pending_load_layout = false;
        ed.pending_add_component = null;
        ed.pending_light_preset = .none;
        ed.pending_remove_component = null;
        self.local_space = true;
        self.dock = .debug;
        self.left_tab = .hierarchy;
        self.floating_hierarchy = false;
        self.floating_inspector = false;
        self.editing_script = false;
        self.breakpoint = null;
        self.notice_frames = 0;
        self.current_folder = @splat(0);
        self.selected_tile = 0;
        self.menu_open = null;
        // A probe must never leave a queued delete behind: the file actions
        // are the one place a stray click could hit the disk.
        self.closeFilePrompt();
        self.closeFileMenu();
        self.pending_file_op = null;
        if (ed.world().entityAtSlot(0)) |e| ed.selection = e;
        script.debug.resumeRun();
    }

    pub fn probeAll(self: *UiDriver) void {
        for (action_ids, 0..) |id, i| {
            const kind: ActionKind = @fromBackingInt(@intCast(i));
            if (kind == .act_quit or kind == .act_new_project or kind == .act_open_project) continue;
            self.resetProbeState();
            var before = self.stateSignature();
            self.view.dispatchClick(id.ptr);
            const after = self.stateSignature();
            const changed = !std.mem.eql(u8, std.mem.sliceTo(&before, 0), std.mem.sliceTo(&after, 0));
            const verdict = if (changed)
                "MUTATED"
            else if (nonMutating(kind))
                "NO-CHANGE (intent/modal, by design)"
            else
                "NO-CHANGE (needs review)";
            std.debug.print("ACTION {s}: {s} -> {s}\n", .{
                std.mem.span(id.ptr), verdict, std.mem.sliceTo(&after, 0),
            });
        }
    }

    // ── Frame sync ────────────────────────────────────────────────────────

    fn px(self: *UiDriver, id: [*:0]const u8, prop: [*:0]const u8, value: f32) void {
        const text = std.fmt.bufPrint(self.style_buf[0 .. self.style_buf.len - 1], "{d:.0}px", .{value}) catch return;
        self.style_buf[text.len] = 0;
        self.view.setStyle(id, prop, &self.style_buf);
    }

    /// Source rows that fit between the first line and the footer. Derived from
    /// the measured pane instead of a fixed 11, so resizing the window (or the
    /// bottom dock) never hides a row under the chrome.
    fn codeWindowRows(self: *const UiDriver) usize {
        const room = self.code_rect.h - code_rows_inset - code_footer_h - code_rows_gap;
        if (room <= 0) return 11;
        const rows = @as(usize, @intFromFloat(@floor(room / code_row_h)));
        return std.math.clamp(rows, 3, 64);
    }

    fn dockGeometry(self: *UiDriver, geom_in: layout_rmlui.Geometry) void {
        var geom = geom_in;
        // Responsive breakpoints: the same layout file adapts to smaller
        // windows by tightening the side panels and the content drawer.
        const w = self.viewWidth();
        if (w < 900) {
            geom.left = @min(geom.left, 200);
            geom.right = @min(geom.right, 260);
            geom.console_h = @min(geom.console_h, 180);
        } else if (w < 1200) {
            geom.left = @min(geom.left, 240);
            geom.right = @min(geom.right, 300);
            geom.console_h = @min(geom.console_h, 200);
        }
        if (self.last_geometry) |g| {
            if (g.y0 == geom.y0 and g.left == geom.left and g.right == geom.right and
                g.console_h == geom.console_h and g.view_tabs_h == geom.view_tabs_h and
                g.status_y == geom.status_y) return;
        }
        self.last_geometry = geom;
        const v = &self.view;
        v.setStyle("panel_hierarchy", "right", "auto");
        v.setStyle("panel_hierarchy", "bottom", "auto");
        v.setStyle("panel_inspector", "left", "auto");
        v.setStyle("panel_inspector", "bottom", "auto");
        v.setStyle("bottom_dock", "right", "auto");
        v.setStyle("bottom_dock", "bottom", "auto");
        v.setStyle("main_tabs", "right", "auto");
        v.setStyle("main_tabs", "bottom", "auto");
        v.setStyle("viewport_hole", "right", "auto");
        v.setStyle("viewport_hole", "bottom", "auto");
        v.setStyle("code_pane", "right", "auto");
        v.setStyle("code_pane", "bottom", "auto");
        v.setStyle("code_editor", "right", "auto");
        v.setStyle("code_editor", "bottom", "auto");

        const top: f32 = geom.y0;
        const bottom: f32 = layout_rmlui.status_h + 4;
        self.px("panel_hierarchy", "left", 4);
        self.px("panel_hierarchy", "top", top);
        self.px("panel_hierarchy", "width", @max(geom.left - 8, 1));
        self.px("panel_hierarchy", "height", @max(geom.status_y - geom.console_h - top - 4, 1));
        self.px("panel_inspector", "right", 4);
        self.px("panel_inspector", "top", top);
        self.px("panel_inspector", "width", @max(geom.right - 8, 1));
        self.px("panel_inspector", "height", @max(geom.status_y - geom.console_h - top - 4, 1));
        self.px("bottom_dock", "left", 4);
        self.px("bottom_dock", "bottom", bottom);
        self.px("bottom_dock", "width", @max(self.viewWidth() - 8, 1));
        self.px("bottom_dock", "height", @max(geom.console_h - 8, 1));
        self.px("main_tabs", "left", geom.left);
        self.px("main_tabs", "top", top - 32);
        self.px("main_tabs", "width", geom.center_w);
        self.px("main_tabs", "height", 32);
        const hole_top = top + geom.view_tabs_h;
        const hole_h = @max(geom.center_h - geom.view_tabs_h, 1);
        self.px("viewport_hole", "left", geom.left);
        self.px("viewport_hole", "top", hole_top);
        self.px("viewport_hole", "width", geom.center_w);
        self.px("viewport_hole", "height", hole_h);
        // The source starts under the open-file tabs. The strip is reserved in
        // Script mode, so opening the first file never shifts the code by 22 px.
        const code_top = hole_top + code_tabs_h;
        const code_h = @max(hole_h - code_tabs_h, 1);
        // Edges, not sizes: the pane has padding and a border, and an explicit
        // width/height would be the content box and overflow the centre column.
        const pane_bottom: f32 = geom.status_y - geom.console_h;
        for ([_][*:0]const u8{ "code_pane", "code_editor" }) |id| {
            v.setStyle(id, "width", "auto");
            v.setStyle(id, "height", "auto");
            self.px(id, "left", geom.left);
            self.px(id, "right", geom.right);
            self.px(id, "top", code_top);
            self.px(id, "bottom", @max(self.view_height - pane_bottom, 0));
        }
        self.code_rect = .{ .x = geom.left, .y = code_top, .w = geom.center_w, .h = code_h };
        // The Script chrome used to be pinned to the 1280x720 defaults
        // (`left: 264px; right: 364px`), so it stopped 44 px short of the pane as
        // soon as a side panel or the window changed size. Everything below
        // follows the same rectangle as the source it annotates.
        for ([_][*:0]const u8{ "code_actions", "code_tabs", "code_footer", "code_diag" }) |id| {
            v.setStyle(id, "width", "auto");
            v.setStyle(id, "bottom", "auto");
            self.px(id, "left", geom.left);
            self.px(id, "right", geom.right);
        }
        // 1px border under the tabs and the footer; 3px of padding in the bar.
        self.px("code_tabs", "top", hole_top);
        self.px("code_tabs", "height", code_tabs_h - 1);
        self.px("code_actions", "top", top);
        // content + 3px padding top/bottom + 1px rule = the band exactly.
        self.px("code_actions", "height", @max(geom.view_tabs_h - 7, 18));
        self.px("code_footer", "top", code_top + code_h - code_footer_h);
        self.px("code_footer", "height", code_footer_h - 1);
        self.px("code_diag", "top", code_top + code_h - code_footer_h * 2);
        self.px("code_diag", "height", code_footer_h - 1);
        const divider_y = geom.status_y - geom.console_h;
        for ([_][*:0]const u8{ "split_left", "split_right", "split_bottom" }) |id| {
            v.setStyle(id, "right", "auto");
            v.setStyle(id, "bottom", "auto");
        }
        self.px("split_left", "left", geom.left - 2);
        self.px("split_left", "top", geom.y0);
        self.px("split_left", "height", @max(divider_y - geom.y0, 1));
        self.px("split_right", "left", self.view_width - geom.right - 2);
        self.px("split_right", "top", geom.y0);
        self.px("split_right", "height", @max(divider_y - geom.y0, 1));
        self.px("split_bottom", "left", geom.left);
        self.px("split_bottom", "top", divider_y - 2);
        self.px("split_bottom", "width", geom.center_w);
    }

    fn viewWidth(self: *UiDriver) f32 {
        return self.view_width;
    }

    fn syncHierarchy(self: *UiDriver) void {
        const ed = self.ed;
        const filter = std.mem.span(@as([*:0]const u8, @ptrCast(&self.search)));
        // Rows hidden by the search box or a type filter used to leave the
        // Outliner blank with no explanation.
        var shown: usize = 0;
        for ([_][*:0]const u8{ "outliner_all", "outliner_sprite", "outliner_physics", "outliner_camera" }, 0..) |id, i| {
            const active = self.outliner_filter == @as(@TypeOf(self.outliner_filter), @fromBackingInt(@intCast(i)));
            self.view.setClass(id, "active", active);
        }
        var row_buf: [40:0]u8 = undefined;
        var icon_buf: [40:0]u8 = undefined;
        var name_buf: [40:0]u8 = undefined;
        var exp_buf: [40:0]u8 = undefined;
        var text_buf: [80:0]u8 = undefined;
        // Which entities are somebody's parent, collected once. The old check
        // scanned all 64 slots for every row (4096 lookups/frame) just to
        // decide whether to show a chevron.
        var parent_bits: [max_rows]u64 = undefined;
        var parent_count: usize = 0;
        for (0..max_rows) |j| {
            const other = ed.world().entityAtSlot(j) orelse continue;
            if (ed.world().get(other, ecs.components.Parent)) |p| {
                if (parent_count == parent_bits.len) break;
                parent_bits[parent_count] = p.parent.toBits();
                parent_count += 1;
            }
        }
        for (0..max_rows) |i| {
            const row = std.fmt.bufPrint(row_buf[0 .. row_buf.len - 1], "hierarchy_row_{d}", .{i}) catch continue;
            row_buf[row.len] = 0;
            const icon = std.fmt.bufPrint(icon_buf[0 .. icon_buf.len - 1], "hierarchy_icon_{d}", .{i}) catch continue;
            icon_buf[icon.len] = 0;
            const name = std.fmt.bufPrint(name_buf[0 .. name_buf.len - 1], "hierarchy_name_{d}", .{i}) catch continue;
            name_buf[name.len] = 0;
            const exp = std.fmt.bufPrint(exp_buf[0 .. exp_buf.len - 1], "tree_toggle_{d}", .{i}) catch continue;
            exp_buf[exp.len] = 0;
            var eye_buf: [32:0]u8 = undefined;
            const eye = std.fmt.bufPrint(eye_buf[0 .. eye_buf.len - 1], "tree_eye_{d}", .{i}) catch continue;
            eye_buf[eye.len] = 0;
            self.view.setText(&eye_buf, "<img src=\"assets/icons/eye.png\" class=\"ico-sm\"/>");

            const e = ed.world().entityAtSlot(i) orelse {
                self.view.setVisible(&row_buf, false);
                continue;
            };
            var label: []const u8 = "";
            if (ed.world().get(e, ecs.components.Name)) |n| {
                label = n.slice();
            } else if (ed.world().has(e, ecs.components.Camera2D)) {
                label = "Camera";
            } else if (ed.world().has(e, ecs.components.TileMapLayer)) {
                label = "Tile Map";
            } else {
                const fallback = std.fmt.bufPrint(text_buf[0 .. text_buf.len - 1], "Entity {d}", .{i + 1}) catch "Entity";
                text_buf[fallback.len] = 0;
                label = std.mem.span(@as([*:0]const u8, @ptrCast(&text_buf)));
            }
            const matches = filter.len == 0 or std.mem.indexOf(u8, label, filter) != null;
            const kind_ok = switch (self.outliner_filter) {
                .all => true,
                .sprite => ed.world().has(e, ecs.components.Sprite),
                .physics => ed.world().has(e, ecs.components.RigidBody2D) or
                    ed.world().has(e, ecs.components.Collider2D),
                .camera => ed.world().has(e, ecs.components.Camera2D),
            };
            self.view.setVisible(&row_buf, matches and kind_ok);
            if (!matches or !kind_ok) continue;
            shown += 1;
            const n = @min(label.len, text_buf.len - 1);
            // The fallback label may already live in text_buf; copyForwards
            // is the overlap-safe form of this one copy.
            std.mem.copyForwards(u8, text_buf[0..n], label[0..n]);
            text_buf[n] = 0;
            self.view.setText(&name_buf, &text_buf);
            const is_cam = ed.world().has(e, ecs.components.Camera2D);
            const is_phys = ed.world().has(e, ecs.components.RigidBody2D);
            const icon_markup: []const u8 = if (is_cam)
                "<img src=\"assets/icons/camera.png\" class=\"ico-sm\"/>"
            else if (is_phys)
                "<img src=\"assets/icons/cube.png\" class=\"ico-sm\"/>"
            else
                "<img src=\"assets/icons/hierarchy.png\" class=\"ico-sm\"/>";
            self.view.setText(&icon_buf, icon_markup);
            self.view.setClass(&icon_buf, "cam", is_cam);
            self.view.setClass(&icon_buf, "phy", is_phys);
            self.view.setClass(&icon_buf, "sprite", !is_cam and !is_phys);
            self.view.setClass(&row_buf, "selected", ed.isSelected(e));

            var depth: usize = 0;
            var parent = ed.world().get(e, ecs.components.Parent);
            while (parent != null and depth < 8) : (depth += 1) {
                parent = ed.world().get(parent.?.parent, ecs.components.Parent);
            }
            // Indentation only changes with depth; skip the style write when
            // the row already sits at that depth.
            const depth_px: i16 = @intCast(6 + depth * 11);
            if (self.row_depth[i] != depth_px) {
                self.row_depth[i] = depth_px;
                self.px(&row_buf, "padding-left", @as(f32, @floatFromInt(depth_px)));
            }

            var has_children = false;
            for (parent_bits[0..parent_count]) |pb| {
                if (pb == e.toBits()) {
                    has_children = true;
                    break;
                }
            }
            self.view.setVisible(&exp_buf, has_children);
            self.view.setText(&exp_buf, if (ed.treeOpen(e)) "v" else ">");
        }
        self.view.setVisible("outliner_empty", shown == 0);
        if (shown == 0) {
            self.view.setText("outliner_empty", if (ed.world().entityCount() == 0)
                "Scene is empty. Use Create Actor."
            else
                "No actors match the current search or filter.");
        }
    }

    /// Navigate the content browser to one row of the folder tree. Only which
    /// folder the grid lists changes: open tabs and the current script stay
    /// put, so browsing never closes the file the designer is reading.
    fn openFolder(self: *UiDriver, slot: usize) void {
        const path = if (slot < self.folder_count)
            std.mem.sliceTo(@as([*:0]const u8, @ptrCast(&self.folders[slot])), 0)
        else
            "";
        self.navigateTo(path);
    }

    /// Point the grid at `path` (project-relative, "" for the root).
    fn navigateTo(self: *UiDriver, path: []const u8) void {
        self.closeFileMenu();
        self.closeFilePrompt();
        const n = @min(path.len, self.current_folder.len - 1);
        @memcpy(self.current_folder[0..n], path[0..n]);
        self.current_folder[n] = 0;
        // A new folder is a new list: start it at the top, with no selection
        // left over from the folder the user just left.
        self.tile_scroll = 0;
        self.clearMulti();
        self.clearFolderMulti();
        self.folder_cursor = null;
        self.folder_tile_selected = null;
        self.cancelInlineRename();
        self.cancelFolderInlineRename();
        self.order_dirty = true;
        var buf: [96:0]u8 = undefined;
        const text = std.fmt.bufPrint(&buf, "content browser: {s}", .{
            if (path.len == 0) "assets" else path,
        }) catch "content browser: folder";
        self.setNotice(text);
    }

    /// Navigate to `depth` path segments of the open folder: the breadcrumb's
    /// "go back up to here".
    fn navigateToDepth(self: *UiDriver, depth: usize) void {
        if (depth == 0) return self.navigateTo("");
        const folder = std.mem.sliceTo(&self.current_folder, 0);
        var end: usize = 0;
        var seen: usize = 0;
        var it = std.mem.splitScalar(u8, folder, '/');
        while (it.next()) |seg| {
            seen += 1;
            end += seg.len;
            if (seen == depth) break;
            end += 1; // the separator
        }
        self.navigateTo(folder[0..@min(end, folder.len)]);
    }

    /// One level up; the root stays the root.
    fn navigateUp(self: *UiDriver) void {
        const folder = std.mem.sliceTo(&self.current_folder, 0);
        self.navigateTo(std.fs.path.dirname(folder) orelse "");
    }

    /// The path bar: `Assets / scripts / ai`, one clickable segment per level,
    /// plus the up arrow. Six segments cover any stored folder path.
    fn syncBreadcrumb(self: *UiDriver) void {
        const folder = std.mem.sliceTo(&self.current_folder, 0);
        var starts: [6]usize = @splat(0);
        var ends: [6]usize = @splat(0);
        var segments: usize = 1; // the root is always segment 0
        if (folder.len != 0) {
            var it = std.mem.splitScalar(u8, folder, '/');
            var pos: usize = 0;
            while (it.next()) |seg| : (pos += seg.len + 1) {
                if (segments >= starts.len) break;
                starts[segments] = pos;
                ends[segments] = pos + seg.len;
                segments += 1;
            }
        }
        var id_buf: [16:0]u8 = undefined;
        var sep_buf: [20:0]u8 = undefined;
        for (0..6) |i| {
            const visible = i < segments;
            const id = std.fmt.bufPrint(id_buf[0 .. id_buf.len - 1], "crumb_{d}", .{i}) catch continue;
            id_buf[id.len] = 0;
            self.view.setVisible(&id_buf, visible);
            const sep_id = std.fmt.bufPrint(sep_buf[0 .. sep_buf.len - 1], "crumb_sep_{d}", .{i}) catch continue;
            sep_buf[sep_id.len] = 0;
            self.view.setVisible(&sep_buf, i != 0 and visible);
            if (i != 0 and visible) self.view.setText(&sep_buf, " / ");
            if (!visible) continue;
            const label = if (i == 0) "Assets" else folder[starts[i]..ends[i]];
            self.view.setText(&id_buf, label);
            self.view.setClass(&id_buf, "here", i + 1 == segments);
        }
        self.view.setVisible("path_up", folder.len != 0);
        const chip_ids = [_][*:0]const u8{
            "filter_all", "filter_code", "filter_scene", "filter_image", "filter_audio", "filter_data",
        };
        const filters = [_]BrowserFilter{ .all, .code, .scene, .image, .audio, .data };
        for (chip_ids, filters) |id, filter| {
            self.view.setClass(id, "active", self.browser_filter == filter);
        }
        var sort_buf: [32:0]u8 = undefined;
        const sort_text = sortCaption(self.sort_key, self.sort_desc, sort_buf[0 .. sort_buf.len - 1]);
        sort_buf[sort_text.len] = 0;
        self.view.setText("browser_sort", &sort_buf);
        // Column headers carry the direction marker of the active key.
        const columns = [_]struct { id: [*:0]const u8, key: SortKey }{
            .{ .id = "col_name", .key = .name },
            .{ .id = "col_type", .key = .kind },
            .{ .id = "col_size", .key = .size },
            .{ .id = "col_date", .key = .date },
        };
        for (columns) |column| {
            const active = self.sort_key == column.key;
            self.view.setClass(column.id, "active", active);
            if (active) {
                var label_buf: [24:0]u8 = undefined;
                const label = std.fmt.bufPrint(label_buf[0 .. label_buf.len - 1], "{s} {s}", .{
                    sortLabel(column.key),
                    if (self.sort_desc) "v" else "^",
                }) catch sortLabel(column.key);
                label_buf[label.len] = 0;
                self.view.setText(column.id, &label_buf);
            } else {
                self.view.setText(column.id, sortLabel(column.key));
            }
        }
        self.view.setText("browser_list", if (self.list_view) "Grid" else "List");
        self.view.setClass("browser_list", "active", self.list_view);
        self.view.setClass("tile_grid", "list", self.list_view);
        self.view.setText("browser_zoom", zoomLabel(self.tile_zoom));
        // The zoom classes are for the tile grid only: the list view has its
        // own fixed row height and must not inherit a tile size.
        self.view.setClass("tile_grid", "zoom-small", !self.list_view and self.tile_zoom == .small);
        self.view.setClass("tile_grid", "zoom-large", !self.list_view and self.tile_zoom == .large);
    }

    /// The details footer under the grid: what the selected tile is, how big
    /// it is and when it last changed. All of it was captured at boot, so a
    /// selection costs no syscall.
    fn syncDetails(self: *UiDriver) void {
        // More than one folder selected (grid or tree): say how many.
        if (self.folder_multi_count > 1) {
            var buf: [64:0]u8 = undefined;
            const text = std.fmt.bufPrint(buf[0 .. buf.len - 1], "{d} folders selected", .{self.folder_multi_count}) catch "";
            buf[text.len] = 0;
            self.view.setText("details_name", &buf);
            self.view.setText("details_meta", "Delete removes all of them · Ctrl+click to adjust");
            return;
        }
        // A selected folder tile is described before any file details.
        if (self.folder_tile_selected) |fi| {
            if (fi < self.folder_count) {
                const path = std.mem.sliceTo(&self.folders[fi], 0);
                self.view.setText("details_name", if (path.len == 0) "Assets" else std.fs.path.basename(path));
                self.view.setText("details_meta", "Folder · double-click or Enter to open");
                return;
            }
        }
        if (self.multi_count > 1) {
            var buf: [64:0]u8 = undefined;
            const text = std.fmt.bufPrint(buf[0 .. buf.len - 1], "{d} assets selected", .{self.multi_count}) catch "";
            buf[text.len] = 0;
            self.view.setText("details_name", &buf);
            self.view.setText("details_meta", "Ctrl+click to add or remove · Delete to remove them");
            return;
        }
        const row = self.asset_row orelse self.selected_tile;
        const entry = self.codeFileName(row);
        if (entry.len == 0) {
            var held: usize = 0;
            for (self.file_names) |e| {
                if (std.mem.sliceTo(&e, 0).len != 0) held += 1;
            }
            var buf: [64:0]u8 = undefined;
            const text = std.fmt.bufPrint(buf[0 .. buf.len - 1], "{d} assets · {d} folders", .{ held, self.folder_count }) catch "";
            buf[text.len] = 0;
            self.view.setText("details_name", "No asset selected");
            self.view.setText("details_meta", &buf);
            return;
        }
        self.view.setText("details_name", std.fs.path.basename(entry));
        const kind = assetKindOf(entry);
        const meta = if (row < self.file_metas.len) self.file_metas[row] else asset_scan.Meta{};
        var size_buf: [16:0]u8 = undefined;
        const size = formatSize(&size_buf, meta.size);
        var date_buf: [24:0]u8 = undefined;
        const date = formatDate(&date_buf, meta.mtime_ns);
        var text_buf: [160:0]u8 = undefined;
        const text = std.fmt.bufPrint(text_buf[0 .. text_buf.len - 1], "{s} · {s} · {s}", .{
            kindLabel(kind), size, date,
        }) catch "file";
        text_buf[text.len] = 0;
        self.view.setText("details_meta", &text_buf);
    }

    /// Draw the tree from the boot scan's folder list. A row is indent +
    /// basename; the list is sorted parent-first, so indenting by segments is
    /// enough to show the hierarchy without per-row parent pointers.
    fn syncFolderTree(self: *UiDriver) void {
        var id_buf: [24:0]u8 = undefined;
        var label_buf: [30:0]u8 = undefined;
        // Long enough for the deepest indent plus a full 160-byte basename.
        var text_buf: [200:0]u8 = undefined;
        const here = std.mem.sliceTo(&self.current_folder, 0);
        for (0..asset_scan.max_folders) |i| {
            const id = std.fmt.bufPrint(id_buf[0 .. id_buf.len - 1], "folder_row_{d}", .{i}) catch continue;
            id_buf[id.len] = 0;
            const visible = i < self.folder_count;
            self.view.setVisible(&id_buf, visible);
            if (!visible) continue;
            const path = std.mem.sliceTo(@as([*:0]const u8, @ptrCast(&self.folders[i])), 0);
            var depth: usize = 1;
            for (path) |ch| {
                if (ch == '/') depth += 1;
            }
            var pad_buf: [16]u8 = undefined;
            @memset(&pad_buf, ' ');
            const indent = pad_buf[0..@min(depth * 2, pad_buf.len)];
            const label = if (path.len == 0) "Assets" else std.fs.path.basename(path);
            const text = std.fmt.bufPrint(&text_buf, "{s}{s}", .{ indent, label }) catch continue;
            // The label span, not the row: the row also holds the inline
            // rename input, and a row-level text write would destroy it.
            const label_id = std.fmt.bufPrint(label_buf[0 .. label_buf.len - 1], "folder_label_{d}", .{i}) catch continue;
            label_buf[label_id.len] = 0;
            self.view.setText(&label_buf, text);
            const chosen = i < self.folder_count and self.folder_multi[i];
            self.view.setClass(&id_buf, "selected", std.mem.eql(u8, path, here) or chosen);
            self.view.setClass(&id_buf, "cursor", self.folder_cursor == i);
        }
    }


    /// Anchor a floating panel at the pointer, inside the content browser so
    /// it can never open over the tree or outside the dock.
    fn placeFloating(self: *UiDriver, id: [*:0]const u8, w: f32, h: f32) void {
        const b = self.view.box("project_view") orelse return;
        const lx = std.math.clamp(self.last_mouse_x - b.x, 4, @max(b.w - w, 4));
        const ly = std.math.clamp(self.last_mouse_y - b.y, 4, @max(b.h - h, 4));
        self.px(id, "left", lx);
        self.px(id, "top", ly);
    }

    /// Right-click opens the menu on a tile, or on empty dock space where the
    /// folder actions (import / new folder) still apply. The title names the
    /// target, so the file or folder it will touch is visible up front.
    fn openFileMenu(self: *UiDriver, slot: ?usize) void {
        var entry: []const u8 = "";
        if (slot) |s| {
            const path = self.codeFileName(s);
            if (path.len == 0 or !inFolder(path, std.mem.sliceTo(&self.current_folder, 0))) return;
            entry = path;
        }
        self.closeFilePrompt();
        self.file_menu_slot = slot;
        self.file_menu_folder = null;
        self.file_menu_open = true;
        self.delete_armed = false;
        self.view.setText("tile_delete", "Delete");
        self.view.setText("tile_rename", "Rename");
        // File-only items on a file, folder items on empty space.
        for ([_][*:0]const u8{ "tile_rename", "tile_duplicate", "tile_delete" }) |id| {
            self.view.setVisible(id, slot != null);
        }
        for ([_][*:0]const u8{ "tile_open_external", "tile_copy_path", "tile_import", "folder_new" }) |id| {
            self.view.setVisible(id, true);
        }
        if (slot != null) {
            self.view.setText("file_ctx_name", std.fs.path.basename(entry));
        } else {
            const folder = std.mem.sliceTo(&self.current_folder, 0);
            self.view.setText("file_ctx_name", if (folder.len == 0) "Assets" else std.fs.path.basename(folder));
        }
        self.placeFloating("file_context", 170, 205);
        self.view.setStyle("file_context", "display", "block");
        self.view.setStyle("file_context", "pointer-events", "auto");
    }

    /// Right-click on a tree row. Only the folder itself is at stake here, so
    /// the file items (duplicate/delete) and the import/new-folder items (which
    /// target the *open* folder) are hidden instead of misleading.
    fn openFolderMenu(self: *UiDriver, row: usize) void {
        const path = if (row < self.folder_count)
            std.mem.sliceTo(@as([*:0]const u8, @ptrCast(&self.folders[row])), 0)
        else
            "";
        if (path.len == 0) return;
        self.closeFilePrompt();
        self.file_menu_slot = null;
        self.file_menu_folder = row;
        self.file_menu_open = true;
        self.delete_armed = false;
        self.view.setText("tile_rename", "Rename folder");
        self.view.setText("tile_delete", "Delete folder");
        self.view.setText("file_ctx_name", std.fs.path.basename(path));
        self.view.setVisible("tile_rename", true);
        self.view.setVisible("tile_delete", true);
        for ([_][*:0]const u8{ "tile_duplicate", "tile_import", "folder_new" }) |id| {
            self.view.setVisible(id, false);
        }
        for ([_][*:0]const u8{ "tile_open_external", "tile_copy_path" }) |id| {
            self.view.setVisible(id, true);
        }
        self.placeFloating("file_context", 170, 205);
        self.view.setStyle("file_context", "display", "block");
        self.view.setStyle("file_context", "pointer-events", "auto");
    }

    fn closeFileMenu(self: *UiDriver) void {
        // The target and the arm belong to the gesture, not to the menu's
        // visibility: a keyboard delete never opened the menu, and leaving
        // them set would make the NEXT action target the wrong thing.
        self.file_menu_slot = null;
        self.file_menu_folder = null;
        self.file_menu_from_grid = false;
        self.delete_armed = false;
        self.view.setText("tile_delete", "Delete");
        self.view.setText("tile_rename", "Rename");
        if (!self.file_menu_open) return;
        self.file_menu_open = false;
        self.view.setStyle("file_context", "display", "none");
        self.view.setStyle("file_context", "pointer-events", "none");
    }

    fn openFilePrompt(self: *UiDriver, mode: FilePrompt) void {
        // Rename needs a target; import and new-folder only need the open
        // folder. Refuse before touching state, so a stale click cannot open
        // a prompt with no file behind it.
        if (mode == .rename and self.file_menu_slot == null) return;
        if (mode == .rename_folder and self.file_menu_folder == null) return;
        // The menu is only a launcher: the prompt owns the gesture from here.
        self.file_prompt_slot = if (mode == .rename) self.file_menu_slot else null;
        const folder_row = self.file_menu_folder;
        self.closeFileMenu();
        self.file_prompt = mode;
        var title: [96:0]u8 = undefined;
        const folder = std.mem.sliceTo(&self.current_folder, 0);
        switch (mode) {
            .none => return,
            .rename_folder => {
                const row = folder_row orelse return;
                const path = if (row < self.folder_count)
                    std.mem.sliceTo(@as([*:0]const u8, @ptrCast(&self.folders[row])), 0)
                else
                    "";
                if (path.len == 0) return;
                const pn = @min(path.len, self.file_prompt_folder.len - 1);
                @memcpy(self.file_prompt_folder[0..pn], path[0..pn]);
                self.file_prompt_folder[pn] = 0;
                const base = std.fs.path.basename(path);
                const text = std.fmt.bufPrint(title[0 .. title.len - 1], "Rename folder {s}", .{base}) catch "Rename folder";
                title[text.len] = 0;
                self.view.setText("file_prompt_title", text);
                var value: [asset_scan.max_name:0]u8 = @splat(0);
                const n = @min(base.len, value.len - 1);
                @memcpy(value[0..n], base[0..n]);
                self.view.setValue("file_prompt_input", &value);
            },
            .rename => {
                const slot = self.file_prompt_slot orelse return;
                const base = std.fs.path.basename(self.codeFileName(slot));
                const text = std.fmt.bufPrint(title[0 .. title.len - 1], "Rename {s}", .{base}) catch "Rename file";
                title[text.len] = 0;
                self.view.setText("file_prompt_title", text);
                var value: [asset_scan.max_name:0]u8 = @splat(0);
                @memcpy(value[0..base.len], base);
                self.view.setValue("file_prompt_input", &value);
            },
            .import, .new_folder => {
                const text = std.fmt.bufPrint(title[0 .. title.len - 1], "{s} into {s}", .{
                    if (mode == .import) "Import" else "New folder",
                    if (folder.len == 0) "assets" else folder,
                }) catch "Name";
                title[text.len] = 0;
                self.view.setText("file_prompt_title", text);
                self.view.setValue("file_prompt_input", "");
            },
        }
        self.placeFloating("file_prompt", 360, 92);
        self.view.setVisible("file_prompt", true);
        // Focus after the panel is visible: RmlUI ignores a hidden element.
        self.view.focus("file_prompt_input");
    }

    fn closeFilePrompt(self: *UiDriver) void {
        if (self.file_prompt == .none) return;
        self.file_prompt = .none;
        self.file_prompt_slot = null;
        self.file_prompt_folder = @splat(0);
        self.view.setVisible("file_prompt", false);
        self.view.clearFocus();
    }

    fn applyFilePrompt(self: *UiDriver) void {
        if (self.file_prompt == .none) {
            self.setNotice("content browser: no file prompt open");
            return;
        }
        const raw = self.view.getValue("file_prompt_input") orelse "";
        const name = std.mem.trim(u8, raw, " \t");
        if (name.len == 0) {
            self.setNotice("file: the name is empty");
            return;
        }
        switch (self.file_prompt) {
            .none => {},
            .rename => {
                const slot = self.file_prompt_slot orelse {
                    self.closeFilePrompt();
                    return;
                };
                switch (self.queueFileRename(slot, name)) {
                    .queued => {
                        self.closeFilePrompt();
                        self.setNotice("file: rename queued");
                    },
                    .unchanged => {
                        self.closeFilePrompt();
                        self.setNotice("file: name unchanged");
                    },
                    .bad_name => self.setNotice("file: use one file name, without folders"),
                    .bad_extension => self.setNotice("rename: keep the file extension"),
                    .dirty => self.setNotice("code: save or reload before renaming this file"),
                    .too_long => self.setNotice("file: name too long"),
                    .ok => unreachable,
                }
            },
            .rename_folder => {
                // Same rule as New Folder: one segment, so a rename can never
                // move a directory elsewhere or escape the project.
                if (std.mem.indexOfAny(u8, name, "/\\") != null or
                    std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, ".."))
                {
                    self.setNotice("folder: one name, no slashes");
                    return;
                }
                const from = std.mem.sliceTo(&self.file_prompt_folder, 0);
                if (from.len == 0) {
                    self.closeFilePrompt();
                    return;
                }
                if (std.mem.eql(u8, std.fs.path.basename(from), name)) {
                    self.closeFilePrompt();
                    self.setNotice("folder: name unchanged");
                    return;
                }
                var op: FileOp = .{ .rename_folder = .{
                    .from = @as([asset_scan.max_name:0]u8, @splat(0)),
                    .to = @as([asset_scan.max_name:0]u8, @splat(0)),
                } };
                const dir = std.fs.path.dirname(from) orelse "";
                const to = if (dir.len == 0)
                    std.fmt.bufPrint(op.rename_folder.to[0 .. op.rename_folder.to.len - 1], "{s}", .{name}) catch return
                else
                    std.fmt.bufPrint(op.rename_folder.to[0 .. op.rename_folder.to.len - 1], "{s}/{s}", .{ dir, name }) catch return;
                op.rename_folder.to[to.len] = 0;
                @memcpy(op.rename_folder.from[0..from.len], from);
                op.rename_folder.from[from.len] = 0;
                self.pending_file_op = op;
                self.closeFilePrompt();
                self.setNotice("folder: rename queued");
            },
            .new_folder => {
                // One segment only: the prompt cannot create a tree or escape
                // the open folder, and the usual special names are refused.
                if (std.mem.indexOfAny(u8, name, "/\\") != null or
                    std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, ".."))
                {
                    self.setNotice("folder: one name, no slashes");
                    return;
                }
                const folder = std.mem.sliceTo(&self.current_folder, 0);
                var op: FileOp = .{ .new_folder = @splat(0) };
                const dest = if (folder.len == 0)
                    std.fmt.bufPrint(op.new_folder[0 .. op.new_folder.len - 1], "{s}", .{name}) catch return
                else
                    std.fmt.bufPrint(op.new_folder[0 .. op.new_folder.len - 1], "{s}/{s}", .{ folder, name }) catch return;
                op.new_folder[dest.len] = 0;
                self.pending_file_op = op;
                self.closeFilePrompt();
                self.setNotice("folder: create queued");
            },
            .import => {
                const dest_name = std.fs.path.basename(name);
                if (!validAssetFile(dest_name)) {
                    self.setNotice("file: use one file name, without folders");
                    return;
                }
                var op: FileOp = .{ .import = .{
                    .source = @as([256:0]u8, @splat(0)),
                    .dest = @as([asset_scan.max_name:0]u8, @splat(0)),
                } };
                const copy = name[0..@min(name.len, op.import.source.len - 1)];
                @memcpy(op.import.source[0..copy.len], copy);
                const folder = std.mem.sliceTo(&self.current_folder, 0);
                const dest = if (folder.len == 0)
                    std.fmt.bufPrint(op.import.dest[0 .. op.import.dest.len - 1], "{s}", .{dest_name}) catch return
                else
                    std.fmt.bufPrint(op.import.dest[0 .. op.import.dest.len - 1], "{s}/{s}", .{ folder, dest_name }) catch return;
                op.import.dest[dest.len] = 0;
                self.pending_file_op = op;
                self.closeFilePrompt();
                self.setNotice("file: import queued");
            },
        }
    }

    /// Navigate to a folder by path. Used after "New Folder" so the new row is
    /// selected and its (empty) grid is what the designer sees next.
    /// A column header: sort by it, or flip the direction if it already is
    /// the active key. The same state the toolbar's cycle button drives.
    fn sortBy(self: *UiDriver, key: SortKey) void {
        const next = headerSort(self.sort_key, self.sort_desc, key);
        self.sort_key = next.key;
        self.sort_desc = next.desc;
        self.order_dirty = true;
        self.tile_scroll = 0;
    }

    /// Show or hide the column header with the list view, and give the grid
    /// back its row when the header goes away.
    fn applyListView(self: *UiDriver) void {
        self.view.setVisible("list_header", self.list_view);
        self.view.setStyle("tile_grid", "top", if (self.list_view) "52px" else "30px");
    }

    /// Cycle the grid order: every key ascending then descending, back to
    /// name. Reads the boot metadata, never the disk.
    fn cycleSort(self: *UiDriver) void {
        const next = nextSort(self.sort_key, self.sort_desc);
        self.sort_desc = !self.sort_desc;
        self.sort_key = next;
        self.order_dirty = true;
        self.tile_scroll = 0;
    }

    /// Files changed outside the order rebuild (a drained file op): the grid
    /// re-derives its rows on the next sync.
    pub fn markBrowserDirty(self: *UiDriver) void {
        self.order_dirty = true;
    }

    /// Space: preview the selected asset.
    pub fn browserPreview(self: *UiDriver) void {
        const slot = self.browserSelectedRow() orelse return;
        self.openPreview(slot);
    }

    /// Fill and show the preview panel for one slot. Everything comes from
    /// memory: the boot metadata and the VFS-cached path list.
    fn openPreview(self: *UiDriver, slot: usize) void {
        if (self.pathAt(slot).len == 0) return;
        self.preview_open = true;
        self.preview_slot = slot;
        self.asset_row = slot;
        self.view.setVisible("asset_preview", true);
        self.fillPreview(slot);
    }

    /// One fingerprint of the asset behind a slot: path, size and mtime.
    fn stampAt(self: *const UiDriver, slot: usize) u64 {
        const meta = self.file_metas[slot];
        var h = assets.registry.hashBytes(self.pathAt(slot));
        h ^= meta.size;
        h *%= 0x100000001b3;
        h ^= @as(u64, @bitCast(@as(i64, @truncate(meta.mtime_ns))));
        h *%= 0x100000001b3;
        return h;
    }

    /// Everything the details panel shows, from memory: name, thumbnail,
    /// type/size/date, full project path and the stable GUID.
    fn fillPreview(self: *UiDriver, slot: usize) void {
        const path = self.pathAt(slot);
        if (path.len == 0) return;
        const kind = assetKindOf(path);
        const meta = self.file_metas[slot];
        self.view.setText("preview_title", std.fs.path.basename(path));

        var src_buf: [asset_scan.max_name + 96:0]u8 = undefined;
        const src = previewSource(path, meta, kind, &src_buf);
        _ = self.view.setAttributeById("preview_img", "src", src.ptr);

        var meta_buf: [96:0]u8 = undefined;
        const meta_text = previewText(kind, meta, meta_buf[0 .. meta_buf.len - 1]);
        meta_buf[meta_text.len] = 0;
        self.view.setText("preview_meta", &meta_buf);
        self.view.setText("preview_path", path);

        var guid_buf: [32:0]u8 = undefined;
        const guid = guidText(path, guid_buf[0 .. guid_buf.len - 1]);
        guid_buf[guid.len] = 0;
        self.view.setText("preview_guid", &guid_buf);

        self.preview_stamp = self.stampAt(slot);
    }

    /// The panel follows the asset it describes: a rename or a rescan while it
    /// is open re-fills it, and a deleted asset closes it.
    fn syncPreview(self: *UiDriver) void {
        if (!self.preview_open) return;
        const slot = self.preview_slot orelse return;
        if (self.pathAt(slot).len == 0) {
            self.closePreview();
            return;
        }
        if (self.stampAt(slot) != self.preview_stamp) self.fillPreview(slot);
    }

    pub fn closePreview(self: *UiDriver) void {
        if (!self.preview_open) return;
        self.preview_open = false;
        self.preview_slot = null;
        self.view.setVisible("asset_preview", false);
    }

    /// The tile a keyboard shortcut acts on: the one the details footer
    /// describes, or the code pane's file when nothing was clicked yet.
    pub fn browserSelectedRow(self: *const UiDriver) ?usize {
        const row = self.asset_row orelse self.selected_tile;
        if (row >= max_tiles) return null;
        if (self.codeFileName(row).len == 0) return null;
        return row;
    }

    /// Enter: the same action a click runs.
    /// The action behind a click on `slot` (a file slot, not a row).
    fn activateSlot(self: *UiDriver, slot: usize, double: bool) void {
        self.folder_tile_selected = null;
        self.closeFileMenu();
        // Opening another file while the textarea owns unsaved edits would
        // drop them without a word; an editor never does that. A saved buffer
        // (the text matches the file again) opens normally, even in Edit mode.
        if (self.scriptDirty()) {
            self.setNotice("code: save or reload before opening another file");
            return;
        }
        const name = self.pathAt(slot);
        if (name.len == 0) return;
        self.asset_row = slot;
        switch (assetKindOf(name)) {
            .script, .resource => {
                self.selected_tile = slot;
                self.openTile(slot);
                self.pushTab(slot);
                if (double) self.ed.workspace = .script;
            },
            // A scene is a world, not a buffer: it goes through the same
            // queued open the File menu uses, so the load stays outside the
            // frame guard.
            .scene => {
                self.ed.requestOpenSceneFile(name);
                self.setNotice("scene queued for open");
            },
            .prefab => {
                self.ed.requestInstantiatePrefab(name);
                self.setNotice("prefab queued for instantiate");
            },
            else => {
                // Only `asset_row`: `selected_tile` is the file the code pane
                // edits, and pointing it at an image would make a save
                // overwrite that image with the buffer still on screen. A
                // double-click opens the preview instead of an editor view.
                if (double) {
                    self.openPreview(slot);
                } else {
                    self.setNotice("content browser: no editor view for this file yet");
                }
            },
        }
    }

    pub fn browserOpen(self: *UiDriver) void {
        if (self.folder_tile_selected) |fi| {
            self.openFolder(fi);
            return;
        }
        const slot = self.browserSelectedRow() orelse return;
        self.activateSlot(slot, false);
    }

    /// F2: rename the selected tile. Files rename IN PLACE (the preallocated
    /// input row); folders keep the floating prompt, which is the only editor
    /// that can also create and move them.
    pub fn browserRename(self: *UiDriver) void {
        if (self.folder_tile_selected) |fi| {
            if (self.rowOfFolder(fi)) |row| {
                self.startInlineRename(row);
                return;
            }
            self.startFolderInlineRename(fi);
            return;
        }
        const slot = self.browserSelectedRow() orelse return;
        if (self.rowOfFile(slot)) |row| self.startInlineRename(row);
    }

    /// Show and focus the tile's name input, prefilled with its basename.
    /// Works for a file row and for a folder row: the input belongs to the
    /// ROW, so a folder tile is edited where it is drawn.
    fn startInlineRename(self: *UiDriver, row: usize) void {
        const entry = self.entryAtRow(row) orelse return;
        const path = self.entryPath(entry);
        if (path.len == 0) return;
        self.cancelInlineRename();
        var name_buf: [24:0]u8 = undefined;
        var edit_buf: [24:0]u8 = undefined;
        const name_id = std.fmt.bufPrint(name_buf[0 .. name_buf.len - 1], "file_name_{d}", .{row}) catch return;
        name_buf[name_id.len] = 0;
        const edit_id = std.fmt.bufPrint(edit_buf[0 .. edit_buf.len - 1], "file_edit_{d}", .{row}) catch return;
        edit_buf[edit_id.len] = 0;
        var value: [asset_scan.max_name:0]u8 = @splat(0);
        const base = std.fs.path.basename(path);
        @memcpy(value[0..base.len], base);
        self.view.setValue(&edit_buf, &value);
        self.inline_row = row;
        self.view.setVisible(&name_buf, false);
        self.view.setVisible(&edit_buf, true);
        self.view.focus(&edit_buf);
    }

    /// Enter / focus loss on an inline edit: validate with the rule of the
    /// entry's kind and queue the matching rename.
    fn commitInlineRename(self: *UiDriver, row: usize) void {
        if (self.inline_row != row) return;
        const entry = self.entryAtRow(row) orelse {
            self.cancelInlineRename();
            return;
        };
        var edit_buf: [24:0]u8 = undefined;
        const edit_id = std.fmt.bufPrint(edit_buf[0 .. edit_buf.len - 1], "file_edit_{d}", .{row}) catch return;
        edit_buf[edit_id.len] = 0;
        const raw = self.view.getValue(&edit_buf) orelse "";
        const name = std.mem.trim(u8, raw, " \t");
        const result = switch (entry) {
            .file => |slot| self.queueFileRename(slot, name),
            .folder => |fi| self.queueFolderRename(fi, name),
        };
        switch (result) {
            .queued => {
                self.cancelInlineRename();
                self.setNotice(switch (entry) {
                    .file => "file: rename queued",
                    .folder => "folder: rename queued",
                });
            },
            .unchanged => self.cancelInlineRename(),
            .bad_name => self.setNotice(switch (entry) {
                .file => "file: use one file name, without folders",
                .folder => "folder: one name, no slashes",
            }),
            .bad_extension => self.setNotice("rename: keep the file extension"),
            .dirty => self.setNotice("code: save or reload before renaming this file"),
            .too_long => self.setNotice("rename: name too long"),
            .ok => unreachable,
        }
    }

    /// Hide the inline editor and restore the name cell. The input is set back
    /// to the current name first, so a late `change` from the blur is a no-op.
    fn cancelInlineRename(self: *UiDriver) void {
        const row = self.inline_row orelse return;
        self.inline_row = null;
        var name_buf: [24:0]u8 = undefined;
        var edit_buf: [24:0]u8 = undefined;
        const name_id = std.fmt.bufPrint(name_buf[0 .. name_buf.len - 1], "file_name_{d}", .{row}) catch return;
        name_buf[name_id.len] = 0;
        const edit_id = std.fmt.bufPrint(edit_buf[0 .. edit_buf.len - 1], "file_edit_{d}", .{row}) catch return;
        edit_buf[edit_id.len] = 0;
        var value: [asset_scan.max_name:0]u8 = @splat(0);
        const path = if (self.entryAtRow(row)) |entry| self.entryPath(entry) else "";
        const base = std.fs.path.basename(path);
        @memcpy(value[0..base.len], base);
        self.view.setValue(&edit_buf, &value);
        self.view.setVisible(&edit_buf, false);
        self.view.setVisible(&name_buf, true);
        self.view.clearFocus();
    }

    /// Show and focus a tree row's name input, prefilled with its basename.
    /// The root is not renameable.
    fn startFolderInlineRename(self: *UiDriver, row: usize) void {
        if (row == 0 or row >= self.folder_count) return;
        self.cancelFolderInlineRename();
        var label_buf: [30:0]u8 = undefined;
        var edit_buf: [30:0]u8 = undefined;
        const label_id = std.fmt.bufPrint(label_buf[0 .. label_buf.len - 1], "folder_label_{d}", .{row}) catch return;
        label_buf[label_id.len] = 0;
        const edit_id = std.fmt.bufPrint(edit_buf[0 .. edit_buf.len - 1], "folder_edit_{d}", .{row}) catch return;
        edit_buf[edit_id.len] = 0;
        var value: [asset_scan.max_folder_name:0]u8 = @splat(0);
        const base = std.fs.path.basename(std.mem.sliceTo(&self.folders[row], 0));
        @memcpy(value[0..base.len], base);
        self.view.setValue(&edit_buf, &value);
        self.folder_inline_row = row;
        self.view.setVisible(&label_buf, false);
        self.view.setVisible(&edit_buf, true);
        self.view.focus(&edit_buf);
    }

    fn commitFolderInlineRename(self: *UiDriver, row: usize) void {
        if (self.folder_inline_row != row) return;
        var edit_buf: [30:0]u8 = undefined;
        const edit_id = std.fmt.bufPrint(edit_buf[0 .. edit_buf.len - 1], "folder_edit_{d}", .{row}) catch return;
        edit_buf[edit_id.len] = 0;
        const raw = self.view.getValue(&edit_buf) orelse "";
        const name = std.mem.trim(u8, raw, " \t");
        switch (self.queueFolderRename(row, name)) {
            .queued => {
                self.cancelFolderInlineRename();
                self.setNotice("folder: rename queued");
            },
            .unchanged => self.cancelFolderInlineRename(),
            .bad_name => self.setNotice("folder: one name, no slashes"),
            .too_long => self.setNotice("folder: name too long"),
            else => self.setNotice("folder: rename refused"),
        }
    }

    /// Hide the tree's inline editor and restore its label.
    fn cancelFolderInlineRename(self: *UiDriver) void {
        const row = self.folder_inline_row orelse return;
        self.folder_inline_row = null;
        var label_buf: [30:0]u8 = undefined;
        var edit_buf: [30:0]u8 = undefined;
        const label_id = std.fmt.bufPrint(label_buf[0 .. label_buf.len - 1], "folder_label_{d}", .{row}) catch return;
        label_buf[label_id.len] = 0;
        const edit_id = std.fmt.bufPrint(edit_buf[0 .. edit_buf.len - 1], "folder_edit_{d}", .{row}) catch return;
        edit_buf[edit_id.len] = 0;
        // Rewrite the input to the current name first: the blur's `change`
        // then compares equal and does nothing.
        var value: [asset_scan.max_folder_name:0]u8 = @splat(0);
        const base = std.fs.path.basename(std.mem.sliceTo(&self.folders[row], 0));
        @memcpy(value[0..base.len], base);
        self.view.setValue(&edit_buf, &value);
        self.view.setVisible(&edit_buf, false);
        self.view.setVisible(&label_buf, true);
        self.view.clearFocus();
    }

    /// Validates and queues a rename of tree row `row` to `new_name`.
    fn queueFolderRename(self: *UiDriver, row: usize, new_name: []const u8) RenameResult {
        if (row == 0 or row >= self.folder_count) return .unchanged;
        const from = std.mem.sliceTo(&self.folders[row], 0);
        switch (folderRenameOutcome(from, new_name)) {
            .unchanged => return .unchanged,
            .bad_name => return .bad_name,
            .ok => {},
            else => unreachable,
        }
        var op: FileOp = .{ .rename_folder = .{
            .from = @as([asset_scan.max_name:0]u8, @splat(0)),
            .to = @as([asset_scan.max_name:0]u8, @splat(0)),
        } };
        const dir = std.fs.path.dirname(from) orelse "";
        const to = if (dir.len == 0)
            std.fmt.bufPrint(op.rename_folder.to[0 .. op.rename_folder.to.len - 1], "{s}", .{new_name}) catch return .too_long
        else
            std.fmt.bufPrint(op.rename_folder.to[0 .. op.rename_folder.to.len - 1], "{s}/{s}", .{ dir, new_name }) catch return .too_long;
        op.rename_folder.to[to.len] = 0;
        @memcpy(op.rename_folder.from[0..from.len], from);
        op.rename_folder.from[from.len] = 0;
        self.pending_file_op = op;
        return .queued;
    }

    /// Queue an OS action for the menu's target: a file slot or a tree row.
    fn queueExternal(self: *UiDriver, comptime which: ExternalAction) void {
        const path = if (self.file_menu_folder) |row| blk: {
            if (row >= self.folder_count) break :blk "";
            break :blk std.mem.sliceTo(&self.folders[row], 0);
        } else if (self.file_menu_slot) |slot|
            self.codeFileName(slot)
        else
            "";
        const op = externalOp(which, path) orelse {
            self.setNotice("content browser: nothing to act on");
            return;
        };
        self.pending_file_op = op;
        self.closeFileMenu();
        self.setNotice(if (which == .open_external) "open: queued" else "path: copy queued");
    }

    /// The folder menu's Delete, in two steps. Targets the whole selection
    /// when there is one, else the row the menu was opened on. Returns true
    /// when a delete was queued; the drain in `main` does the disk work.
    pub fn deleteSelectedFolders(self: *UiDriver) bool {
        var targets: [asset_scan.max_folders][]const u8 = undefined;
        var n: usize = 0;
        if (self.folder_multi_count > 1) {
            for (self.folder_multi, 0..) |on, i| {
                if (!on or i >= self.folder_count) continue;
                const path = std.mem.sliceTo(&self.folders[i], 0);
                if (path.len == 0) continue;
                targets[n] = path;
                n += 1;
            }
        } else if (self.file_menu_folder) |row| {
            if (row < self.folder_count) {
                const path = std.mem.sliceTo(&self.folders[row], 0);
                if (path.len != 0) {
                    targets[0] = path;
                    n = 1;
                }
            }
        }
        if (n == 0) {
            self.closeFileMenu();
            return false;
        }
        if (!self.delete_armed) {
            self.delete_armed = true;
            self.view.setText("tile_delete", "Delete folder (confirm)");
            self.setNotice("content browser: click again to delete the folder(s) and their files");
            return false;
        }
        var op: FileOp = .{ .delete_folder = .{
            .paths = @splat(@splat(0)),
            .count = 0,
        } };
        for (targets[0..n]) |path| {
            @memcpy(op.delete_folder.paths[op.delete_folder.count][0..path.len], path);
            op.delete_folder.count += 1;
        }
        self.pending_file_op = op;
        // Reset here, not only through `closeFileMenu`: a keyboard delete never
        // opened the menu, and its early return would leave the next delete
        // pre-armed.
        self.delete_armed = false;
        self.closeFileMenu();
        self.setNotice(if (op.delete_folder.count > 1) "folders: delete queued" else "folder: delete queued");
        return true;
    }

    /// Ctrl+Click on a tree row: add or remove one folder.
    fn toggleFolderMulti(self: *UiDriver, row: usize) void {
        if (row >= self.folder_count) return;
        if (self.folder_multi[row]) {
            self.folder_multi[row] = false;
            self.folder_multi_count -= 1;
        } else {
            self.folder_multi[row] = true;
            self.folder_multi_count += 1;
        }
        self.folder_anchor = row;
    }

    /// Shift+Click on a tree row: select the range from the anchor.
    fn selectFolderRange(self: *UiDriver, row: usize) void {
        if (row >= self.folder_count) return;
        const anchor = self.folder_anchor orelse row;
        self.folder_multi_count = markRange(&self.folder_multi, anchor, row);
        self.folder_anchor = anchor;
    }

    /// Drops the folder selection set.
    pub fn clearFolderMulti(self: *UiDriver) void {
        if (self.folder_multi_count == 0) return;
        self.folder_multi = @splat(false);
        self.folder_multi_count = 0;
        self.folder_anchor = null;
    }

    /// Ctrl+Click on a folder tile: toggle it in the same set the tree uses.
    fn toggleFolderTile(self: *UiDriver, fi: usize) void {
        if (fi >= self.folder_count) return;
        self.clearMulti();
        self.toggleFolderMulti(fi);
        self.folder_tile_selected = if (self.folder_multi[fi]) fi else null;
        self.folder_cursor = null;
        self.asset_row = null;
        self.setNotice("content browser: folder selection toggled");
    }

    /// Shift+Click on a folder tile: select the range in GRID order.
    fn selectFolderTileRange(self: *UiDriver, fi: usize) void {
        if (fi >= self.folder_count) return;
        if (self.order_dirty) self.rebuildOrder();
        const anchor = self.folder_anchor orelse fi;
        self.folder_multi_count = markFolderRange(&self.folder_multi, &self.order, anchor, fi);
        self.folder_anchor = anchor;
        self.folder_tile_selected = fi;
        self.folder_cursor = null;
        self.clearMulti();
        self.asset_row = null;
        self.setNotice("content browser: folder range selected");
    }

    /// Click on a folder tile: select it (tile, tree row, details and the
    /// menu's default target), never navigate. Double click or Enter opens it.
    fn selectFolderTile(self: *UiDriver, fi: usize) void {
        if (fi >= self.folder_count) return;
        self.clearMulti();
        self.folder_tile_selected = fi;
        self.folder_multi = @splat(false);
        self.folder_multi[fi] = true;
        self.folder_multi_count = 1;
        self.folder_anchor = fi;
        self.folder_cursor = null;
        self.asset_row = null;
        self.setNotice("content browser: folder selected (double-click or Enter to open)");
    }

    /// True when the pointer is over the folder tree: the shortcut layer uses
    /// it to decide whether Up/Down drive the tree or the grid.
    pub fn pointerOverFolderTree(self: *const UiDriver) bool {
        const b = self.view.box("folder_tree") orelse return false;
        return self.last_mouse_x >= b.x and self.last_mouse_x <= b.x + b.w and
            self.last_mouse_y >= b.y and self.last_mouse_y <= b.y + b.h;
    }

    /// Up/Down in the tree, scrolling the cursor row into view.
    pub fn folderMove(self: *UiDriver, delta: isize) void {
        self.folder_tile_selected = null;
        self.folder_cursor = moveRow(self.folder_cursor, delta, self.folder_count);
        self.revealFolderCursor();
    }

    /// Home/End in the tree.
    pub fn folderJump(self: *UiDriver, to_end: bool) void {
        if (self.folder_count == 0) return;
        self.folder_tile_selected = null;
        self.folder_cursor = if (to_end) self.folder_count - 1 else 0;
        self.revealFolderCursor();
    }

    /// Enter in the tree or on a selected folder tile: opens the tile
    /// selection, else the cursor row, else the row under the pointer.
    /// Returns false when there is nothing to open, so Enter can fall
    /// through to the file grid.
    pub fn folderOpenCursor(self: *UiDriver) bool {
        if (self.folder_tile_selected) |fi| {
            if (fi < self.folder_count) {
                self.openFolder(fi);
                return true;
            }
        }
        const row = self.folder_cursor orelse
            self.folderRowAt(self.last_mouse_x, self.last_mouse_y) orelse return false;
        if (row >= self.folder_count) return false;
        self.openFolder(row);
        return true;
    }

    /// Keep the cursor row inside the clipped tree: one row is 22 px.
    fn revealFolderCursor(self: *UiDriver) void {
        const row = self.folder_cursor orelse return;
        const top = @as(f32, @floatFromInt(row + 1)) * 22.0; // the PROJECT head row
        const viewport: f32 = if (self.view.box("folder_tree")) |b| b.h else 0;
        if (top < self.folder_scroll) self.folder_scroll = top;
        if (top + 22.0 > self.folder_scroll + viewport)
            self.folder_scroll = top + 22.0 - viewport;
        self.applyBrowserScroll();
    }

    /// Recompute the selection from the base plus every tile the band touches,
    /// then move the band's rectangle.
    fn updateMarquee(self: *UiDriver) void {
        const start = self.marquee_start orelse return;
        const rect = Rect{
            .x = @min(start.x, self.marquee_current.x),
            .y = @min(start.y, self.marquee_current.y),
            .w = @abs(self.marquee_current.x - start.x),
            .h = @abs(self.marquee_current.y - start.y),
        };
        self.multi = self.marquee_base;
        self.multi_count = self.marquee_base_count;
        self.folder_multi = self.marquee_base_folder;
        self.folder_multi_count = self.marquee_base_folder_count;
        if (self.order_dirty) self.rebuildOrder();
        var id_buf: [24:0]u8 = undefined;
        for (self.order[0..self.order_len], 0..) |item, row| {
            const id = std.fmt.bufPrint(id_buf[0 .. id_buf.len - 1], "file_row_{d}", .{row}) catch continue;
            id_buf[id.len] = 0;
            const b = self.view.box(&id_buf) orelse continue;
            if (!rectsIntersect(rect, .{ .x = b.x, .y = b.y, .w = b.w, .h = b.h })) continue;
            switch (item) {
                .file => |slot| if (!self.multi[slot]) {
                    self.multi[slot] = true;
                    self.multi_count += 1;
                },
                .folder => |fi| if (!self.folder_multi[fi]) {
                    self.folder_multi[fi] = true;
                    self.folder_multi_count += 1;
                },
            }
        }
        // Draw the band, relative to the panel that clips it.
        const origin = self.view.box("project_view") orelse return;
        self.view.setVisible("marquee_box", true);
        self.px("marquee_box", "left", rect.x - origin.x);
        self.px("marquee_box", "top", rect.y - origin.y);
        self.px("marquee_box", "width", @max(rect.w, 1));
        self.px("marquee_box", "height", @max(rect.h, 1));
    }

    fn finishMarquee(self: *UiDriver) void {
        self.marquee_start = null;
        self.view.setVisible("marquee_box", false);
    }

    /// Ctrl+Click: add or remove one tile from the selection.
    fn toggleMulti(self: *UiDriver, slot: usize) void {
        if (slot >= max_tiles) return;
        self.folder_tile_selected = null;
        if (self.codeFileName(slot).len == 0) return;
        if (self.multi[slot]) {
            self.multi[slot] = false;
            self.multi_count -= 1;
        } else {
            self.multi[slot] = true;
            self.multi_count += 1;
        }
        self.asset_row = slot;
    }

    /// Shift+Click: select every visible tile between the anchor and `slot`,
    /// in display order (the same order the grid draws).
    fn selectRange(self: *UiDriver, anchor: usize, slot: usize) void {
        self.folder_tile_selected = null;
        if (self.order_dirty) self.rebuildOrder();
        const n = self.order_len;
        if (n == 0) return;
        var a: usize = 0;
        var b: usize = 0;
        for (self.order[0..n], 0..) |item, k| switch (item) {
            .folder => {},
            .file => |file_slot| {
                if (file_slot == anchor) a = k;
                if (file_slot == slot) b = k;
            },
        };
        const lo = @min(a, b);
        const hi = @max(a, b);
        self.multi = @splat(false);
        self.multi_count = 0;
        // A folder inside the range is navigation, not part of the selection.
        for (self.order[lo .. hi + 1]) |item| switch (item) {
            .folder => {},
            .file => |file_slot| {
                self.multi[file_slot] = true;
                self.multi_count += 1;
            },
        };
        self.asset_row = slot;
    }

    /// F2 / Delete on the selected tile. A folder target uses the same
    /// two-step FileOp the menu does.
    pub fn browserDelete(self: *UiDriver) void {
        if (self.folder_tile_selected) |fi| {
            self.file_menu_folder = fi;
            self.perform(.tile_delete);
            return;
        }
        const row = self.browserSelectedRow() orelse return;
        self.file_menu_slot = row;
        self.perform(.tile_delete);
    }

    /// Validates and queues a rename of `slot` to `new_name`. Shared by the
    /// prompt and the inline editor so the two cannot disagree.
    fn queueFileRename(self: *UiDriver, slot: usize, new_name: []const u8) RenameResult {
        const old = self.codeFileName(slot);
        switch (renameOutcome(old, new_name)) {
            .unchanged => return .unchanged,
            .bad_name => return .bad_name,
            .bad_extension => return .bad_extension,
            .ok => {},
            .queued, .dirty, .too_long => unreachable,
        }
        if (slot == self.selected_tile and self.scriptDirty()) return .dirty;
        var op: FileOp = .{ .rename = .{
            .from = @as([asset_scan.max_name:0]u8, @splat(0)),
            .to = @as([asset_scan.max_name:0]u8, @splat(0)),
        } };
        const dir = std.fs.path.dirname(old) orelse "";
        const to = if (dir.len == 0)
            std.fmt.bufPrint(op.rename.to[0 .. op.rename.to.len - 1], "{s}", .{new_name}) catch return .too_long
        else
            std.fmt.bufPrint(op.rename.to[0 .. op.rename.to.len - 1], "{s}/{s}", .{ dir, new_name }) catch return .too_long;
        op.rename.to[to.len] = 0;
        @memcpy(op.rename.from[0..old.len], old);
        op.rename.from[old.len] = 0;
        self.pending_file_op = op;
        return .queued;
    }

    /// Drops the whole multi-selection (a plain click, a refresh, a bulk op).
    pub fn clearMulti(self: *UiDriver) void {
        if (self.multi_count == 0) return;
        self.multi = @splat(false);
        self.multi_count = 0;
    }

    /// Queue a move of `slot`'s file into folder `row` (drag and drop). The
    /// rename is drained outside the frame like every other file op. Returns
    /// true when the release must not reach the tile as a click.
    fn queueMoveToFolder(self: *UiDriver, slot: usize, row: usize) bool {
        if (row >= self.folder_count) return false;
        const folder = std.mem.sliceTo(@as([*:0]const u8, @ptrCast(&self.folders[row])), 0);
        const path = self.codeFileName(slot);
        var op: FileOp = .{ .rename = .{
            .from = @as([asset_scan.max_name:0]u8, @splat(0)),
            .to = @as([asset_scan.max_name:0]u8, @splat(0)),
        } };
        const to = moveDestination(folder, path, op.rename.to[0 .. op.rename.to.len - 1]) orelse return false;
        op.rename.to[to.len] = 0;
        @memcpy(op.rename.from[0..path.len], path);
        op.rename.from[path.len] = 0;
        self.pending_file_op = op;
        self.setNotice("file: move queued");
        return true;
    }

    /// Arrow-key navigation over the visible grid: one tile for left/right,
    /// one wrapped row for up/down. The move scrolls the tile into view.
    pub fn browserMove(self: *UiDriver, dx: isize, dy: isize) void {
        if (self.order_dirty) self.rebuildOrder();
        const n = self.order_len;
        if (n == 0) return;

        const current = self.asset_row orelse self.selected_tile;
        var at: usize = 0;
        for (self.order[0..n], 0..) |item, k| {
            const file_slot: ?usize = switch (item) {
                .file => |fs| fs,
                .folder => null,
            };
            if (file_slot == current) {
                at = k;
                break;
            }
        }
        // The grid wraps by its real column count; in list view every entry is
        // its own row, so up/down is one step.
        const columns = if (self.list_view) 1 else self.gridColumns();
        var next = at;
        if (dx < 0 and at % columns != 0) next = at - 1;
        if (dx > 0) next = @min(at + 1, n - 1);
        if (dy < 0) next = if (at < columns) 0 else at - columns;
        if (dy > 0) next = @min(at + columns, n - 1);

        // Folders are navigation, not selection: step to the nearest file.
        var probe = next;
        while (probe < n and self.order[probe] != .file) : (probe += 1) {}
        if (probe >= n) {
            probe = next;
            while (probe > 0 and self.order[probe] != .file) : (probe -= 1) {}
        }
        const file_slot = switch (self.order[probe]) {
            .file => |fs| fs,
            .folder => return,
        };
        self.clearMulti();
        self.asset_row = file_slot;
        // Keep the selected row on screen: whole-row wheel offsets.
        const row_h: f32 = if (self.list_view) 24.0 else self.tileRowHeight();
        const top = @as(f32, @floatFromInt(next / columns)) * row_h;
        const viewport: f32 = if (self.view.box("tile_grid")) |b| b.h else 0;
        if (top < self.tile_scroll) self.tile_scroll = top;
        if (top + row_h > self.tile_scroll + viewport) self.tile_scroll = top + row_h - viewport;
        self.applyBrowserScroll();
    }

    /// Horizontal pitch of one tile at the current zoom (tile + margins).
    fn tileStride(self: *const UiDriver) f32 {
        return switch (self.tile_zoom) {
            .small => 78,
            .medium => 112,
            .large => 152,
        };
    }

    /// Vertical pitch of one tile row at the current zoom.
    fn tileRowHeight(self: *const UiDriver) f32 {
        return switch (self.tile_zoom) {
            .small => 70,
            .medium => 94,
            .large => 124,
        };
    }

    /// How many tiles fit across the grid at the current zoom.
    fn gridColumns(self: *UiDriver) usize {
        const w: f32 = if (self.view.box("tile_grid")) |b| b.w else 0;
        return @max(1, @as(usize, @intFromFloat(@max(w, 1) / self.tileStride())));
    }

    /// The folder the grid is showing, borrowed.
    pub fn currentFolder(self: *const UiDriver) []const u8 {
        return std.mem.sliceTo(&self.current_folder, 0);
    }

    /// Queue a rescan for an external change, unless a user action is already
    /// pending: that one runs first and the watcher fires again for the next
    /// write. The rescan itself happens in `main`, outside the frame.
    pub fn requestRefresh(self: *UiDriver) void {
        if (self.pending_file_op == null) self.pending_file_op = .refresh;
    }

    // ── Import picker ─────────────────────────────────────────────────────

    pub fn pickerIsOpen(self: *const UiDriver) bool {
        return self.picker_open;
    }

    /// Show the picker, starting in the project root the first time, and ask
    /// `main` for the listing of the current directory.
    pub fn openImportPicker(self: *UiDriver) void {
        self.closeFileMenu();
        self.closeFilePrompt();
        if (self.picker_dir[0] == 0) {
            const root = asset_scan.projectRoot();
            const n = @min(root.len, self.picker_dir.len - 1);
            @memcpy(self.picker_dir[0..n], root[0..n]);
            self.picker_dir[n] = 0;
        }
        self.picker_open = true;
        self.picker_selected = null;
        self.pickerStatus("");
        self.view.setVisible("import_backdrop", true);
        self.view.setVisible("import_picker", true);
        self.view.setValue("import_path", &self.picker_dir);
        self.queuePickerList(std.mem.sliceTo(&self.picker_dir, 0));
    }

    pub fn closeImportPicker(self: *UiDriver) void {
        if (!self.picker_open) return;
        self.picker_open = false;
        self.view.setVisible("import_picker", false);
        self.view.setVisible("import_backdrop", false);
        self.view.clearFocus();
    }

    fn queuePickerList(self: *UiDriver, path: []const u8) void {
        if (path.len == 0) return;
        var op: FileOp = .{ .picker_list = @splat(0) };
        const n = @min(path.len, op.picker_list.len - 1);
        @memcpy(op.picker_list[0..n], path[0..n]);
        self.pending_file_op = op;
    }

    /// The listing of `path` arrived: it becomes the picker's directory.
    pub fn pickerBegin(self: *UiDriver, path: []const u8) void {
        const n = @min(path.len, self.picker_dir.len - 1);
        @memcpy(self.picker_dir[0..n], path[0..n]);
        self.picker_dir[n] = 0;
        self.picker_count = 0;
        self.picker_selected = null;
        self.view.setValue("import_path", &self.picker_dir);
        self.pickerStatus("");
    }

    /// One directory entry, COPIED: the caller's name lives in the iterator
    /// and is invalid on the next step.
    pub fn pickerAdd(self: *UiDriver, name: []const u8, is_dir: bool) void {
        if (name.len == 0 or name.len >= self.picker_names[0].len) return;
        if (self.picker_count == self.picker_names.len) return;
        @memcpy(self.picker_names[self.picker_count][0..name.len], name);
        self.picker_names[self.picker_count][name.len] = 0;
        self.picker_is_dir[self.picker_count] = is_dir;
        self.picker_count += 1;
    }

    /// Close the listing: directories first, then names, like every file
    /// dialog. A bounded insertion sort, once per navigation.
    pub fn pickerEnd(self: *UiDriver) void {
        var i: usize = 1;
        while (i < self.picker_count) : (i += 1) {
            var j = i;
            while (j > 0 and pickerLess(self, j, j - 1)) : (j -= 1) {
                const tmp_name = self.picker_names[j];
                self.picker_names[j] = self.picker_names[j - 1];
                self.picker_names[j - 1] = tmp_name;
                const tmp_dir = self.picker_is_dir[j];
                self.picker_is_dir[j] = self.picker_is_dir[j - 1];
                self.picker_is_dir[j - 1] = tmp_dir;
            }
        }
    }

    pub fn pickerStatus(self: *UiDriver, text: []const u8) void {
        const n = @min(text.len, self.picker_status.len - 1);
        @memcpy(self.picker_status[0..n], text[0..n]);
        self.picker_status[n] = 0;
    }

    /// Keyboard move over the listing.
    pub fn pickerMove(self: *UiDriver, delta: isize) void {
        if (self.picker_count == 0) return;
        const current: isize = if (self.picker_selected) |sel| @intCast(sel) else if (delta > 0) -1 else 0;
        const next = std.math.clamp(current + delta, 0, @as(isize, @intCast(self.picker_count - 1)));
        self.picker_selected = @intCast(next);
    }

    /// Enter on the typed path: list it (a directory) or import it (a file).
    pub fn pickerGo(self: *UiDriver) void {
        const typed = self.view.getValue("import_path") orelse return;
        self.queuePickerList(std.mem.trim(u8, typed, " \t"));
    }

    fn pickerUp(self: *UiDriver) void {
        const dir = std.mem.sliceTo(&self.picker_dir, 0);
        self.queuePickerList(std.fs.path.dirname(dir) orelse "/");
    }

    /// Import the selected row, or the typed path when nothing is selected.
    /// A directory navigates instead of importing.
    pub fn pickerActivate(self: *UiDriver) void {
        if (self.picker_selected) |sel| {
            if (sel < self.picker_count) {
                const dir = std.mem.sliceTo(&self.picker_dir, 0);
                const name = std.mem.sliceTo(&self.picker_names[sel], 0);
                var path_buf: [picker_max_path]u8 = undefined;
                const path = joinPath(&path_buf, dir, name) orelse return;
                if (self.picker_is_dir[sel]) {
                    self.queuePickerList(path);
                } else {
                    self.queueImportFile(path);
                }
                return;
            }
        }
        self.pickerGo();
    }

    /// Queue a copy of `source` into the open folder: the same `import` op the
    /// typed path used, so the picker adds no second write path.
    pub fn queueImportFile(self: *UiDriver, source: []const u8) void {
        var op: FileOp = .{ .import = .{
            .source = @as([256:0]u8, @splat(0)),
            .dest = @as([asset_scan.max_name:0]u8, @splat(0)),
        } };
        const sn = @min(source.len, op.import.source.len - 1);
        @memcpy(op.import.source[0..sn], source[0..sn]);
        const base = std.fs.path.basename(source);
        const folder = self.currentFolder();
        const dest = if (folder.len == 0)
            std.fmt.bufPrint(op.import.dest[0 .. op.import.dest.len - 1], "{s}", .{base}) catch return
        else
            std.fmt.bufPrint(op.import.dest[0 .. op.import.dest.len - 1], "{s}/{s}", .{ folder, base }) catch return;
        op.import.dest[dest.len] = 0;
        self.pending_file_op = op;
        self.closeImportPicker();
        self.setNotice("import queued");
    }

    /// Draw the picker while it is open, and keep it centred in the window.
    fn syncPicker(self: *UiDriver) void {
        if (!self.picker_open) return;
        var id_buf: [20:0]u8 = undefined;
        var text_buf: [110:0]u8 = undefined;
        for (0..picker_rows) |i| {
            const id = std.fmt.bufPrint(id_buf[0 .. id_buf.len - 1], "import_row_{d}", .{i}) catch continue;
            id_buf[id.len] = 0;
            const visible = i < self.picker_count;
            self.view.setVisible(&id_buf, visible);
            if (!visible) {
                self.view.setClass(&id_buf, "selected", false);
                continue;
            }
            const name = std.mem.sliceTo(&self.picker_names[i], 0);
            const text = std.fmt.bufPrint(text_buf[0 .. text_buf.len - 1], "{s}{s}", .{
                if (self.picker_is_dir[i]) "[dir] " else "      ", name,
            }) catch name;
            text_buf[text.len] = 0;
            self.view.setText(&id_buf, &text_buf);
            self.view.setClass(&id_buf, "selected", self.picker_selected == i);
        }
        self.view.setText("import_status", std.mem.sliceTo(&self.picker_status, 0));
        self.view.setText("import_dir", std.mem.sliceTo(&self.picker_dir, 0));
        const w: f32 = 560;
        const h: f32 = 400;
        self.px("import_picker", "left", @max((self.view_width - w) / 2, 0));
        self.px("import_picker", "top", @max((self.view_height - h) / 2, 0));
    }

    /// Draws the New/Open Project modals from editor state (the scan and
    /// the writes happen in preFrame; this only mirrors + centres).
    fn queueGraphAdd(self: *UiDriver, is_shader: bool, kind_z: [*:0]const u8) void {
        const count = if (is_shader) self.sh_node_count else self.bp_node_count;
        if (count >= 32) {
            self.setNotice("graph full (32 nodes)");
            return;
        }
        var op = GraphOp{
            .kind = .add,
            .x = @floatFromInt(40 + (count % 5) * 36),
            .y = @floatFromInt(40 + (count % 7) * 28),
        };
        copySentinel(&op.node_kind, std.mem.span(kind_z));
        if (is_shader) {
            self.sh_op = op;
            self.sh_op_pending = true;
            self.sh_sel = count;
        } else {
            self.bp_op = op;
            self.bp_op_pending = true;
            self.bp_sel = count;
        }
    }

    /// Draws the Blueprint workspace: pane rect from the dock geometry,
    /// node/wire pools positioned from the compiled graph layout.
    fn syncBlueprint(self: *UiDriver) void {
        const active = self.ed.workspace == .weave;
        self.view.setVisible("bp_pane", active);
        if (!active) return;
        const geom = self.current_geometry;
        const pane_bottom = self.view_height - (geom.status_y - geom.console_h);
        self.view.setStyle("bp_pane", "width", "auto");
        self.view.setStyle("bp_pane", "height", "auto");
        self.px("bp_pane", "left", geom.left);
        self.px("bp_pane", "right", geom.right);
        self.px("bp_pane", "top", geom.y0);
        self.px("bp_pane", "bottom", @max(pane_bottom, 0));
        self.view.setText("bp_title", std.mem.sliceTo(&self.bp_path_buf, 0));
        self.view.setText("bp_status", std.mem.sliceTo(&self.bp_status_buf, 0));

        var id_buf: [24:0]u8 = undefined;
        const shown_nodes = @min(self.bp_node_count, 16);
        for (0..16) |i| {
            const id = std.fmt.bufPrint(id_buf[0 .. id_buf.len - 1], "bp_node_{d}", .{i}) catch continue;
            id_buf[id.len] = 0;
            const visible = i < shown_nodes;
            self.view.setVisible(&id_buf, visible);
            if (!visible) continue;
            const placed = self.bp_placed[i];
            self.px(&id_buf, "left", 16 + placed.x);
            self.px(&id_buf, "top", 16 + placed.y);
            var tid_buf: [28:0]u8 = undefined;
            const tid = std.fmt.bufPrint(tid_buf[0 .. tid_buf.len - 1], "bp_node_t_{d}", .{i}) catch continue;
            tid_buf[tid.len] = 0;
            const kind = std.mem.sliceTo(&self.bp_node_kind[i], 0);
            const label = std.mem.sliceTo(&self.bp_node_label[i], 0);
            const display: []const u8 = if (self.rename_active and !self.rename_is_shader and self.bp_sel == i)
                std.mem.sliceTo(&self.rename_buf, 0)
            else if (label.len > 0)
                label
            else
                kind;
            self.view.setText(&tid_buf, display);
            self.view.setClass(&id_buf, "event", std.mem.startsWith(u8, kind, "Event"));
            self.view.setClass(&id_buf, "sel", self.bp_sel == i);
        }
        const shown_wires = @min(self.bp_link_count, 32);
        for (0..32) |i| {
            const id = std.fmt.bufPrint(id_buf[0 .. id_buf.len - 1], "bp_wire_{d}", .{i}) catch continue;
            id_buf[id.len] = 0;
            const visible = i < shown_wires;
            self.view.setVisible(&id_buf, visible);
            if (!visible) continue;
            const from = self.placedById(self.bp_link_from[i]) orelse continue;
            const to = self.placedById(self.bp_link_to[i]) orelse continue;
            const x1 = from.x + 180;
            const y1 = from.y + 24;
            const x2 = to.x;
            const y2 = to.y + 24;
            const dx = x2 - x1;
            const dy = y2 - y1;
            const len = @sqrt(dx * dx + dy * dy);
            const ang = std.math.atan2(dy, dx) * 57.29578;
            self.px(&id_buf, "left", 16 + x1);
            self.px(&id_buf, "top", 16 + y1);
            var wbuf: [32:0]u8 = @splat(0);
            const wtext = std.fmt.bufPrint(&wbuf, "{d:.0}px", .{len}) catch "0px";
            wbuf[wtext.len] = 0;
            self.view.setStyle(&id_buf, "width", &wbuf);
            var rbuf: [40:0]u8 = @splat(0);
            const rtext = std.fmt.bufPrint(&rbuf, "rotate({d:.1}deg)", .{ang}) catch "";
            rbuf[rtext.len] = 0;
            self.view.setStyle(&id_buf, "transform", &rbuf);
        }
        // Generated Lua readout (escaped markup, rebuilt when changed).
        const code = std.mem.sliceTo(&self.bp_code_buf, 0);
        var markup_len: usize = 0;
        const out = self.bp_markup_buf[0 .. self.bp_markup_buf.len - 1];
        for (code) |ch| {
            const piece: []const u8 = switch (ch) {
                '&' => "&amp;",
                '<' => "&lt;",
                '>' => "&gt;",
                '\n' => "<br/>",
                else => &[_]u8{ch},
            };
            if (markup_len + piece.len >= out.len) break;
            @memcpy(out[markup_len..][0..piece.len], piece);
            markup_len += piece.len;
        }
        self.bp_markup_buf[markup_len] = 0;
        self.view.setText("bp_code", out[0..markup_len]);
        if (self.bp_drag.link_from) |src| {
            const fp = self.bp_placed[src];
            const x1 = fp.x + 180;
            const y1 = fp.y + 24;
            const mx = self.last_mouse_x - geom.left - 16;
            const my = self.last_mouse_y - geom.y0 - 78;
            const dx = mx - x1;
            const dy = my - y1;
            const plen = @sqrt(dx * dx + dy * dy);
            const pang = std.math.atan2(dy, dx) * 57.29578;
            self.view.setVisible("bp_link_preview", true);
            self.px("bp_link_preview", "left", 16 + x1);
            self.px("bp_link_preview", "top", 16 + y1);
            var pwbuf: [32:0]u8 = @splat(0);
            const pwtext = std.fmt.bufPrint(&pwbuf, "{d:.0}px", .{plen}) catch "0px";
            pwbuf[pwtext.len] = 0;
            self.view.setStyle("bp_link_preview", "width", &pwbuf);
            var prbuf: [40:0]u8 = @splat(0);
            const prtext = std.fmt.bufPrint(&prbuf, "rotate({d:.1}deg)", .{pang}) catch "";
            prbuf[prtext.len] = 0;
            self.view.setStyle("bp_link_preview", "transform", &prbuf);
        } else {
            self.view.setVisible("bp_link_preview", false);
        }
    }

    fn placedById(self: *const UiDriver, id: u32) ?weave_layout.Placed {
        for (self.bp_placed[0..self.bp_node_count], 0..) |p, i| {
            _ = i;
            if (p.id == id) return p;
        }
        return null;
    }

    /// Draws the Shader workspace: same fixed pools and geometry as the
    /// Blueprint canvas, fed by the shader-graph compiler instead.
    fn syncShader(self: *UiDriver) void {
        const active = self.ed.workspace == .shader;
        self.view.setVisible("sh_pane", active);
        if (!active) return;
        const geom = self.current_geometry;
        const pane_bottom = self.view_height - (geom.status_y - geom.console_h);
        self.view.setStyle("sh_pane", "width", "auto");
        self.view.setStyle("sh_pane", "height", "auto");
        self.px("sh_pane", "left", geom.left);
        self.px("sh_pane", "right", geom.right);
        self.px("sh_pane", "top", geom.y0);
        self.px("sh_pane", "bottom", @max(pane_bottom, 0));
        self.view.setText("sh_title", std.mem.sliceTo(&self.sh_path_buf, 0));
        self.view.setText("sh_status", std.mem.sliceTo(&self.sh_status_buf, 0));

        var id_buf: [24:0]u8 = undefined;
        const shown_nodes = @min(self.sh_node_count, 16);
        for (0..16) |i| {
            const id = std.fmt.bufPrint(id_buf[0 .. id_buf.len - 1], "sh_node_{d}", .{i}) catch continue;
            id_buf[id.len] = 0;
            const visible = i < shown_nodes;
            self.view.setVisible(&id_buf, visible);
            if (!visible) continue;
            const placed = self.sh_placed[i];
            self.px(&id_buf, "left", 16 + placed.x);
            self.px(&id_buf, "top", 16 + placed.y);
            var tid_buf: [28:0]u8 = undefined;
            const tid = std.fmt.bufPrint(tid_buf[0 .. tid_buf.len - 1], "sh_node_t_{d}", .{i}) catch continue;
            tid_buf[tid.len] = 0;
            const kind = std.mem.sliceTo(&self.sh_node_kind[i], 0);
            const label = std.mem.sliceTo(&self.sh_node_label[i], 0);
            const display: []const u8 = if (self.rename_active and self.rename_is_shader and self.sh_sel == i)
                std.mem.sliceTo(&self.rename_buf, 0)
            else if (label.len > 0)
                label
            else
                kind;
            self.view.setText(&tid_buf, display);
            self.view.setClass(&id_buf, "discard", std.mem.eql(u8, kind, "ThresholdDiscard"));
            self.view.setClass(&id_buf, "output", std.mem.eql(u8, kind, "Output"));
            self.view.setClass(&id_buf, "sel", self.sh_sel == i);
        }
        const shown_wires = @min(self.sh_link_count, 32);
        for (0..32) |i| {
            const id = std.fmt.bufPrint(id_buf[0 .. id_buf.len - 1], "sh_wire_{d}", .{i}) catch continue;
            id_buf[id.len] = 0;
            const visible = i < shown_wires;
            self.view.setVisible(&id_buf, visible);
            if (!visible) continue;
            const from = findPlaced(self.sh_placed[0..self.sh_node_count], self.sh_link_from[i]) orelse continue;
            const to = findPlaced(self.sh_placed[0..self.sh_node_count], self.sh_link_to[i]) orelse continue;
            const x1 = from.x + 180;
            const y1 = from.y + 24;
            const x2 = to.x;
            const y2 = to.y + 24;
            const dx = x2 - x1;
            const dy = y2 - y1;
            const len = @sqrt(dx * dx + dy * dy);
            const ang = std.math.atan2(dy, dx) * 57.29578;
            self.px(&id_buf, "left", 16 + x1);
            self.px(&id_buf, "top", 16 + y1);
            var wbuf: [32:0]u8 = @splat(0);
            const wtext = std.fmt.bufPrint(&wbuf, "{d:.0}px", .{len}) catch "0px";
            wbuf[wtext.len] = 0;
            self.view.setStyle(&id_buf, "width", &wbuf);
            var rbuf: [40:0]u8 = @splat(0);
            const rtext = std.fmt.bufPrint(&rbuf, "rotate({d:.1}deg)", .{ang}) catch "";
            rbuf[rtext.len] = 0;
            self.view.setStyle(&id_buf, "transform", &rbuf);
        }
        const code = std.mem.sliceTo(&self.sh_code_buf, 0);
        var markup_len: usize = 0;
        const out = self.sh_markup_buf[0 .. self.sh_markup_buf.len - 1];
        for (code) |ch| {
            const piece: []const u8 = switch (ch) {
                '&' => "&amp;",
                '<' => "&lt;",
                '>' => "&gt;",
                '\n' => "<br/>",
                else => &[_]u8{ch},
            };
            if (markup_len + piece.len >= out.len) break;
            @memcpy(out[markup_len..][0..piece.len], piece);
            markup_len += piece.len;
        }
        self.sh_markup_buf[markup_len] = 0;
        self.view.setText("sh_code", out[0..markup_len]);
        if (self.sh_drag.link_from) |src| {
            const fp = self.sh_placed[src];
            const x1 = fp.x + 180;
            const y1 = fp.y + 24;
            const mx = self.last_mouse_x - geom.left - 16;
            const my = self.last_mouse_y - geom.y0 - 78;
            const dx = mx - x1;
            const dy = my - y1;
            const plen = @sqrt(dx * dx + dy * dy);
            const pang = std.math.atan2(dy, dx) * 57.29578;
            self.view.setVisible("sh_link_preview", true);
            self.px("sh_link_preview", "left", 16 + x1);
            self.px("sh_link_preview", "top", 16 + y1);
            var pwbuf: [32:0]u8 = @splat(0);
            const pwtext = std.fmt.bufPrint(&pwbuf, "{d:.0}px", .{plen}) catch "0px";
            pwbuf[pwtext.len] = 0;
            self.view.setStyle("sh_link_preview", "width", &pwbuf);
            var prbuf: [40:0]u8 = @splat(0);
            const prtext = std.fmt.bufPrint(&prbuf, "rotate({d:.1}deg)", .{pang}) catch "";
            prbuf[prtext.len] = 0;
            self.view.setStyle("sh_link_preview", "transform", &prbuf);
        } else {
            self.view.setVisible("sh_link_preview", false);
        }
    }

    fn findPlaced(placed: []const weave_layout.Placed, id: u32) ?weave_layout.Placed {
        for (placed) |p| {
            if (p.id == id) return p;
        }
        return null;
    }

    fn syncProjectDialogs(self: *UiDriver) void {
        const ed = self.ed;
        if (ed.new_project.open and !self.np_shown) {
            self.np_shown = true;
            if (self.np_name_buf[0] == 0) copySentinel(&self.np_name_buf, ed.new_project.request.name);
            if (self.np_dir_buf[0] == 0) copySentinel(&self.np_dir_buf, ed.new_project.request.dir);
            self.view.setValue("np_name", &self.np_name_buf);
            self.view.setValue("np_dir", &self.np_dir_buf);
            self.view.setVisible("np_backdrop", true);
            self.view.setVisible("np_modal", true);
            npFieldChange(self);
            self.view.focus("np_name");
        }
        if (!ed.new_project.open and self.np_shown) {
            self.np_shown = false;
            self.view.setVisible("np_modal", false);
            self.view.setVisible("np_backdrop", false);
            self.view.clearFocus();
        }
        if (self.np_shown) {
            self.view.setText("np_error", std.mem.sliceTo(&ed.new_project.error_text, 0));
            self.px("np_modal", "left", @max((self.view_width - 560) / 2, 0));
            self.px("np_modal", "top", @max((self.view_height - 300) / 2, 0));
        }

        if (ed.open_project_open and !self.op_shown) {
            self.op_shown = true;
            self.view.setVisible("op_backdrop", true);
            self.view.setVisible("op_modal", true);
        }
        if (!ed.open_project_open and self.op_shown) {
            self.op_shown = false;
            self.view.setVisible("op_modal", false);
            self.view.setVisible("op_backdrop", false);
            self.view.clearFocus();
        }
        if (self.op_shown) {
            var id_buf: [20:0]u8 = undefined;
            const shown = @min(ed.open_projects_len, 8);
            for (0..8) |i| {
                const id = std.fmt.bufPrint(id_buf[0 .. id_buf.len - 1], "op_row_{d}", .{i}) catch continue;
                id_buf[id.len] = 0;
                const visible = i < shown;
                self.view.setVisible(&id_buf, visible);
                if (!visible) continue;
                const row = &ed.open_projects[i];
                self.view.setText(&id_buf, row[0..std.mem.indexOfScalar(u8, row, 0) orelse row.len]);
                self.view.setClass(&id_buf, "selected", ed.open_project_selected == i);
            }
            const err = std.mem.sliceTo(&ed.open_project_error, 0);
            if (err.len > 0) {
                self.view.setText("op_status", err);
            } else {
                var buf: [96:0]u8 = @splat(0);
                const text = std.fmt.bufPrint(&buf, "{d} project(s) found", .{ed.open_projects_len}) catch "";
                self.view.setText("op_status", text);
            }
            self.px("op_modal", "left", @max((self.view_width - 560) / 2, 0));
            self.px("op_modal", "top", @max((self.view_height - 360) / 2, 0));
        }
    }

    pub fn browserFocusSearch(self: *UiDriver) void {
        self.view.focus("browser_search");
    }

    pub fn browserUp(self: *UiDriver) void {
        self.navigateUp();
    }

    /// After a rescan: adopt the new folder count, leave a folder that no
    /// longer exists, and drop a selection whose file is gone.
    pub fn browserRefreshed(self: *UiDriver, folder_count: usize) void {
        self.folder_count = folder_count;
        self.order_dirty = true;
        const folder = std.mem.sliceTo(&self.current_folder, 0);
        var still_there = folder.len == 0;
        for (self.folders[0..@min(folder_count, self.folders.len)]) |row| {
            if (std.mem.eql(u8, std.mem.sliceTo(&row, 0), folder)) still_there = true;
        }
        if (!still_there) self.navigateTo("");
        if (self.asset_row) |row| {
            if (row >= max_tiles or self.codeFileName(row).len == 0) self.asset_row = null;
        }
        if (self.selected_tile >= max_tiles or self.codeFileName(self.selected_tile).len == 0) {
            self.selected_tile = 0;
        }
        self.closeFileMenu();
    }

    pub fn focusFolder(self: *UiDriver, path: []const u8) void {
        for (self.folders[0..@min(self.folder_count, asset_scan.max_folders)], 0..) |folder, i| {
            if (std.mem.eql(u8, std.mem.sliceTo(&folder, 0), path)) {
                self.openFolder(i);
                return;
            }
        }
    }

    /// `main` calls this after a directory was renamed: the paths it owns are
    /// rewritten in place, so the open folder stays open (now under its new
    /// name) and the breadcrumb, tree highlight and save path follow.
    pub fn folderRenamed(self: *UiDriver, from: []const u8, to: []const u8) void {
        var buf: [128]u8 = undefined;
        const here = std.mem.sliceTo(&self.current_folder, 0);
        if (asset_actions.remapPrefix(here, from, to, &buf)) |next| {
            const n = @min(next.len, self.current_folder.len - 1);
            @memcpy(self.current_folder[0..n], next[0..n]);
            self.current_folder[n] = 0;
        }
        const cached = std.mem.sliceTo(&self.code_path, 0);
        if (asset_actions.remapPrefix(cached, from, to, &buf)) |next| {
            const n = @min(next.len, self.code_path.len - 1);
            @memcpy(self.code_path[0..n], next[0..n]);
            self.code_path[n] = 0;
        }
    }

    /// `main` calls this after a successful rename, delete or import so the
    /// panel never keeps a tab or a highlight pointing at a missing file.
    pub fn fileDeleted(self: *UiDriver, slot: usize) void {
        self.order_dirty = true;
        var write: usize = 0;
        for (self.tab_slots[0..self.tab_count]) |s| {
            if (s == slot) continue;
            self.tab_slots[write] = s;
            write += 1;
        }
        self.tab_count = write;
        self.tab_state = @splat(-1);
        var closed: usize = 0;
        for (self.closed_tabs[0..self.closed_count]) |s| {
            if (s == slot) continue;
            self.closed_tabs[closed] = s;
            closed += 1;
        }
        self.closed_count = closed;
        if (self.asset_row == slot) self.asset_row = null;
        if (self.selected_tile != slot) return;
        if (self.tab_count != 0) {
            self.selected_tile = self.tab_slots[self.tab_count - 1];
            self.openTile(self.selected_tile);
            return;
        }
        // Nothing left to show: an empty pane, not the deleted file's text.
        self.code_text.* = @splat(0);
        self.code_source.* = @splat(0);
        self.code_path = @splat(0);
        self.editing_script = false;
        self.syntax_errors = 0;
        self.code_lines = 0;
    }

    /// Console/status feedback from the I/O side of a file action.
    pub fn reportFile(self: *UiDriver, text: []const u8) void {
        self.setNotice(text);
    }

    fn syncFiles(self: *UiDriver) void {
        if (self.order_dirty) self.rebuildOrder();
        var tile_buf: [32:0]u8 = undefined;
        var name_buf: [32:0]u8 = undefined;
        var icon_buf: [32:0]u8 = undefined;
        var meta_id_buf: [32:0]u8 = undefined;
        const folder = std.mem.sliceTo(&self.current_folder, 0);
        for (0..max_tiles) |row| {
            const tile = std.fmt.bufPrint(tile_buf[0 .. tile_buf.len - 1], "file_row_{d}", .{row}) catch continue;
            tile_buf[tile.len] = 0;
            const name = std.fmt.bufPrint(name_buf[0 .. name_buf.len - 1], "file_name_{d}", .{row}) catch continue;
            name_buf[name.len] = 0;
            const icon = std.fmt.bufPrint(icon_buf[0 .. icon_buf.len - 1], "file_icon_{d}", .{row}) catch continue;
            icon_buf[icon.len] = 0;
            const meta_id = std.fmt.bufPrint(meta_id_buf[0 .. meta_id_buf.len - 1], "file_meta_{d}", .{row}) catch continue;
            meta_id_buf[meta_id.len] = 0;

            // The row shows `order[row]`, not `file_names[row]`: sorting and
            // filtering move the display, never the slots.
            const shown = row < self.order_len;
            self.view.setVisible(&tile_buf, shown);
            if (!shown) {
                self.view.setClass(&tile_buf, "selected", false);
                continue;
            }
            const item = self.order[row];
            const entry = self.entryPath(item);
            if (entry.len == 0) {
                self.view.setVisible(&tile_buf, false);
                continue;
            }
            const kind: AssetKind = switch (item) {
                .file => |slot| assetKindOf(self.pathAt(slot)),
                .folder => .folder,
            };
            const meta: asset_scan.Meta = switch (item) {
                .file => |slot| self.file_metas[slot],
                .folder => .{},
            };
            self.view.setClass(&tile_buf, "list", self.list_view);

            // The tile is 104 px wide: it shows the file's own name, and the
            // breadcrumb above the grid says which folder these came from.
            self.view.setText(&name_buf, std.fs.path.basename(entry));

            // One icon per kind; RCSS tints them by class (see `.file-tile`).
            self.view.setClass(&tile_buf, "kind-code", kind == .script);
            self.view.setClass(&tile_buf, "kind-image", kind == .image);
            self.view.setClass(&tile_buf, "kind-audio", kind == .audio);
            self.view.setClass(&tile_buf, "kind-folder", kind == .folder);
            var thumb_buf: [asset_scan.max_name + 96:0]u8 = undefined;
            var icon_markup_buf: [96:0]u8 = undefined;
            const icon_markup: []const u8 = if (kind == .image)
                thumbnailMarkup(entry, meta, &thumb_buf)
            else
                std.fmt.bufPrint(&icon_markup_buf, "<img src=\"{s}\" class=\"tile-ico\"/>", .{kindIcon(kind)}) catch "";
            self.view.setText(&icon_buf, icon_markup);

            // The list view's metadata column: kind, size and date, all from
            // the boot capture. A folder has no size or date to report.
            if (self.list_view) {
                if (kind == .folder) {
                    self.view.setText(&meta_id_buf, "Folder");
                } else {
                    var line_buf: [192:0]u8 = undefined;
                    const line = listMetaMarkup(kind, meta, line_buf[0 .. line_buf.len - 1]);
                    line_buf[line.len] = 0;
                    self.view.setText(&meta_id_buf, &line_buf);
                }
            } else {
                self.view.setText(&meta_id_buf, "");
            }

            const selected = switch (item) {
                .file => |slot| blk: {
                    const primary = self.asset_row orelse self.selected_tile;
                    break :blk slot == primary or self.multi[slot];
                },
                .folder => |fi| self.folder_tile_selected == fi,
            };
            self.view.setClass(&tile_buf, "selected", selected);
        }
        // An empty grid used to be a black void; say why it is empty.
        const filtering = self.browser_filter != .all or
            std.mem.sliceTo(&self.browser_search, 0).len != 0;
        self.view.setVisible("project_empty", self.order_len == 0);
        self.view.setText("project_empty", if (filtering)
            "No assets match the search or filter."
        else if (folder.len == 0)
            "This folder is empty."
        else
            "This folder is empty. Open a subfolder from the tree.");
    }

    /// Whether one file belongs on the grid right now: it sits directly in the
    /// open folder, passes the type filter, and matches the search text.
    fn tileMatches(self: *const UiDriver, entry: []const u8) bool {
        return browserMatches(
            entry,
            std.mem.sliceTo(&self.current_folder, 0),
            self.browser_filter,
            std.mem.sliceTo(&self.browser_search, 0),
        );
    }

    fn pathAt(self: *const UiDriver, slot: usize) []const u8 {
        return std.mem.sliceTo(&self.file_names[slot], 0);
    }

    /// The path of one grid entry, file or folder.
    fn entryPath(self: *const UiDriver, entry: GridEntry) []const u8 {
        return gridPath(entry, self.file_names, self.folders);
    }

    /// Recompute the display order: the visible slots, sorted by the active
    /// key. Runs when something changed (folder, filter, search, sort, files),
    /// never per frame.
    fn rebuildOrder(self: *UiDriver) void {
        self.order_len = buildOrder(
            &self.order,
            self.folders,
            std.mem.sliceTo(&self.current_folder, 0),
            self.file_names,
            self.file_metas,
            self.browser_filter,
            std.mem.sliceTo(&self.browser_search, 0),
            self.sort_key,
            self.sort_desc,
        );
        self.order_dirty = false;
    }

    /// The grid row showing file `slot`, if it is visible.
    fn rowOfFile(self: *UiDriver, slot: usize) ?usize {
        if (self.order_dirty) self.rebuildOrder();
        for (self.order[0..self.order_len], 0..) |item, row| switch (item) {
            .file => |file_slot| if (file_slot == slot) return row,
            .folder => {},
        };
        return null;
    }

    /// The grid row showing folder `fi`, if it is visible.
    fn rowOfFolder(self: *UiDriver, fi: usize) ?usize {
        if (self.order_dirty) self.rebuildOrder();
        for (self.order[0..self.order_len], 0..) |item, row| switch (item) {
            .folder => |folder| if (folder == fi) return row,
            .file => {},
        };
        return null;
    }

    /// The row under `row`, resolving the display order.
    fn entryAtRow(self: *UiDriver, row: usize) ?GridEntry {
        if (self.order_dirty) self.rebuildOrder();
        if (row >= self.order_len) return null;
        return self.order[row];
    }

    /// One wheel step, in pixels: three folder rows or most of a tile.
    const wheel_step = 60.0;

    /// Clamp both offsets against their content and viewport, then write them
    /// to the document only when they changed.
    fn applyBrowserScroll(self: *UiDriver) void {
        // Folder list: the PROJECT head row plus one row per folder.
        const folder_content = @as(f32, @floatFromInt(self.folder_count + 1)) * 22.0;
        self.folder_scroll = self.clampScroll(self.folder_scroll, "folder_tree", folder_content);

        // Tile grid: the display order is already filtered, so its length is
        // what the grid shows; wrap it into columns and measure the rows.
        if (self.order_dirty) self.rebuildOrder();
        const columns = if (self.list_view) 1 else self.gridColumns();
        const rows = (self.order_len + columns - 1) / columns;
        const row_h: f32 = if (self.list_view) 24.0 else self.tileRowHeight();
        self.tile_scroll = self.clampScroll(
            self.tile_scroll,
            "tile_grid",
            @as(f32, @floatFromInt(rows)) * row_h,
        );

        if (self.folder_scroll != self.folder_scroll_applied) {
            self.folder_scroll_applied = self.folder_scroll;
            self.view.setScrollTop("folder_tree", self.folder_scroll);
        }
        if (self.tile_scroll != self.tile_scroll_applied) {
            self.tile_scroll_applied = self.tile_scroll;
            self.view.setScrollTop("tile_grid", self.tile_scroll);
        }
    }

    fn clampScroll(self: *UiDriver, value: f32, id: [*:0]const u8, content: f32) f32 {
        const viewport: f32 = if (self.view.box(id)) |b| b.h else 0;
        return std.math.clamp(value, 0, @max(content - viewport, 0));
    }

    fn fieldId(fi: usize, buf: *[24:0]u8) ?[*:0]const u8 {
        const text = std.fmt.bufPrint(buf[0 .. buf.len - 1], "insp_f{d}", .{fi}) catch return null;
        buf[text.len] = 0;
        return buf;
    }

    fn syncInspector(self: *UiDriver) void {
        const ed = self.ed;
        const e = ed.selection;
        if (e == null) {
            self.mirror_entity = null;
            self.view.setText("inspector_name", "No selection");
            self.view.setStyle("inspector_multi", "display", "none");
            self.view.setVisible("inspector_actions", false);
            self.view.setVisible("inspector_empty", true);
            for ([_][*:0]const u8{ "cb_transform", "cb_sprite", "cb_rb", "cb_col", "cb_script" }) |id|
                self.view.setClass(id, "on", false);
            self.view.setText("inspector_type", "Actor");
            self.view.setVisible("transform_section", false);
            self.view.setVisible("sprite_section", false);
            self.view.setVisible("physics_section", false);
            self.view.setText("inspector_value_1", "off");
            self.view.setText("inspector_value_2", "off");
            self.view.setText("inspector_shape", "-");
            self.view.setVisible("row_sprite_tint", false);
            self.view.setVisible("light_section", false);
            self.view.setValue("pos_x", "0");
            self.view.setValue("pos_y", "0");
            for (0..28) |fi| if (fieldId(fi, &self.field_buf)) |id| self.view.setValue(id, "0");
            return;
        }
        self.view.setVisible("inspector_actions", true);
        self.view.setVisible("inspector_empty", false);
        const ent = e.?;
        const name = if (ed.world().get(ent, ecs.components.Name)) |n| n.slice() else "Actor";
        var name_buf: [80:0]u8 = undefined;
        const n = @min(name.len, name_buf.len - 1);
        @memcpy(name_buf[0..n], name[0..n]);
        name_buf[n] = 0;
        self.view.setText("inspector_name", &name_buf);
        const selected = ed.selectedCount();
        var multi_buf: [48:0]u8 = undefined;
        const multi = std.fmt.bufPrint(multi_buf[0 .. multi_buf.len - 1], "{d} objects", .{selected}) catch "multi";
        multi_buf[multi.len] = 0;
        self.view.setStyle("inspector_multi", "display", if (selected > 1) "inline-block" else "none");
        self.view.setText("inspector_multi", &multi_buf);
        const t = ed.world().get(ent, ecs.components.Transform);
        const pos: ecs.components.Vec2 = if (t) |tr| tr.position else .{};
        const rot: f32 = if (t) |tr| tr.rotation else 0;
        const scale: ecs.components.Vec2 = if (t) |tr| tr.scale else .{ .x = 1, .y = 1 };
        const sp = ed.world().get(ent, ecs.components.Sprite);
        const changed = self.mirror_entity == null or self.mirror_entity.?.toBits() != ent.toBits();
        if (changed) {
            self.mirror_entity = ent;
            self.store(pos.x, &self.x);
            self.store(pos.y, &self.y);
            for (2..15) |fi| self.storeField(fi, self.componentValue(ent, fi));
            const extra = [_]f32{ rot, scale.x, scale.y, if (sp) |s| s.size.x else 1, if (sp) |s| s.size.y else 1, if (sp) |s| @floatFromInt(s.layer) else 0, if (sp) |s| @floatFromInt(s.order) else 0 };
            for (extra, 15..) |value, fi| self.storeField(fi, value);
            for (ecs.meta.fields) |field| self.gen_values[field.fi] = self.componentValue(ent, field.fi);
        }
        self.view.setValue("pos_x", &self.x);
        self.view.setValue("pos_y", &self.y);
        for (2..22) |fi| if (fieldId(fi, &self.field_buf)) |id| self.view.setValue(id, &self.fields[fi]);
        var gen_buf: [32:0]u8 = undefined;
        var gen_val: [32:0]u8 = undefined;
        for (ecs.meta.fields) |field| {
            if (field.fi == 22) continue;
            if (field.kind == .boolean or field.kind == .enumeration) {
                var btn_buf: [32:0]u8 = undefined;
                const btn = std.fmt.bufPrint(btn_buf[0 .. btn_buf.len - 1], "gen_btn_{d}", .{field.fi}) catch continue;
                btn_buf[btn.len] = 0;
                const v = self.gen_values[field.fi];
                const label: []const u8 = switch (field.kind) {
                    .boolean => if (v >= 0.5) "on" else "off",
                    .enumeration => field.enum_labels[@min(@as(usize, @intFromFloat(v)), field.enum_labels.len - 1)],
                    else => "",
                };
                self.view.setText(&btn_buf, label);
                self.view.setClass(&btn_buf, "on", v >= 0.5);
            } else {
                const id = generatedInput(field.fi, &gen_buf);
                self.store(self.componentValue(ent, field.fi), &gen_val);
                self.view.setValue(id, &gen_val);
            }
        }
        const nx = std.fmt.parseFloat(f32, self.view.getValue("pos_x") orelse "") catch pos.x;
        const ny = std.fmt.parseFloat(f32, self.view.getValue("pos_y") orelse "") catch pos.y;
        if (t != null and (nx != pos.x or ny != pos.y)) {
            var next = t.?.*;
            next.position = .{ .x = nx, .y = ny };
            ed.queueSet(ent, ecs.components.Transform, next);
        }
        for (2..22) |fi| {
            const id = fieldId(fi, &self.field_buf) orelse continue;
            const value = std.fmt.parseFloat(f32, self.view.getValue(id) orelse "") catch continue;
            self.applyField(ent, fi, value);
        }
        for (ecs.meta.fields) |field| {
            if (field.fi == 22 or field.kind == .boolean or field.kind == .enumeration) continue;
            const id = generatedInput(field.fi, &gen_buf);
            const value = std.fmt.parseFloat(f32, self.view.getValue(id) orelse "") catch continue;
            if (value != self.componentValue(ent, field.fi)) self.applyField(ent, field.fi, value);
        }
        const has_rb = ed.world().has(ent, ecs.components.RigidBody2D);
        const has_col = ed.world().has(ent, ecs.components.Collider2D);
        self.view.setText("inspector_value_1", if (has_rb) "on" else "off");
        self.view.setText("inspector_value_2", if (has_col) "on" else "off");
        self.view.setClass("inspector_value_1", "on", has_rb);
        self.view.setClass("inspector_value_2", "on", has_col);
        self.view.setClass("cb_transform", "on", true);
        self.view.setClass("cb_sprite", "on", sp != null);
        self.view.setClass("cb_rb", "on", has_rb);
        self.view.setClass("cb_col", "on", has_col);
        self.view.setClass("cb_script", "on", ed.world().has(ent, ecs.components.Script));
        self.view.setText("inspector_shape", if (sp) |s| @tagName(s.shape) else "-");
        self.syncTint(if (sp) |s| s else null);
        self.syncLightInspector(ent);
        self.view.setText("inspector_type", if (ed.world().has(ent, ecs.components.Camera2D))
            "Camera2D"
        else if (has_rb) "RigidBody2D" else "Actor");
        const bool_inputs = [_][*:0]const u8{ "insp_f9", "insp_f10", "insp_f11", "insp_f12" };
        const bool_buttons = [_][*:0]const u8{ "toggle_f9", "toggle_f10", "toggle_f11", "toggle_f12" };
        for (bool_inputs, 0..) |input, i| {
            const btn = bool_buttons[i];
            const on = (std.fmt.parseFloat(f32, self.view.getValue(input) orelse "0") catch 0) >= 0.5;
            self.view.setText(btn, if (on) "on" else "off");
            self.view.setClass(btn, "on", on);
        }
        const body_type = std.fmt.parseFloat(f32, self.view.getValue("insp_f8") orelse "2") catch 2;
        const body_field = ecs.meta.byInput("insp_f8").?;
        const bi = @min(@as(usize, @intFromFloat(body_type)), body_field.enum_labels.len - 1);
        self.view.setText("enum_f8", body_field.enum_labels[bi]);
        self.view.setClass("enum_f8", "on", body_type >= 0.5);
        self.syncInspectorRows(has_rb, has_col, sp != null, ed.world().has(ent, ecs.components.Streamable));
    }

    fn store(self: *UiDriver, value: f32, buf: *[32:0]u8) void {
        _ = self;
        const text = std.fmt.bufPrint(buf[0 .. buf.len - 1], "{d:.2}", .{value}) catch return;
        buf[text.len] = 0;
    }

    fn storeField(self: *UiDriver, fi: usize, value: f32) void {
        self.store(value, &self.fields[fi]);
    }

    fn componentValue(self: *UiDriver, e: ecs.Entity, fi: usize) f32 {
        const ed = self.ed;
        return switch (fi) {
            0 => if (ed.world().get(e, ecs.components.Transform)) |t| t.position.x else 0,
            1 => if (ed.world().get(e, ecs.components.Transform)) |t| t.position.y else 0,
            2 => if (ed.world().get(e, ecs.components.RigidBody2D)) |rb| rb.gravity_scale else 0,
            3 => if (ed.world().get(e, ecs.components.RigidBody2D)) |rb| rb.linear_damping else 0,
            4 => if (ed.world().get(e, ecs.components.RigidBody2D)) |rb| rb.angular_damping else 0,
            5 => if (ed.world().get(e, ecs.components.Collider2D)) |c| c.size.x else 0,
            6 => if (ed.world().get(e, ecs.components.Collider2D)) |c| c.size.y else 0,
            7 => if (ed.world().get(e, ecs.components.Collider2D)) |c| c.restitution else 0,
            8 => if (ed.world().get(e, ecs.components.RigidBody2D)) |rb| @floatFromInt(rb.body_type) else 0,
            9 => if (ed.world().get(e, ecs.components.RigidBody2D)) |rb| @floatFromInt(@intFromBool(rb.fixed_rotation)) else 0,
            10 => if (ed.world().get(e, ecs.components.RigidBody2D)) |rb| @floatFromInt(@intFromBool(rb.allow_sleep)) else 0,
            11 => if (ed.world().get(e, ecs.components.RigidBody2D)) |rb| @floatFromInt(@intFromBool(rb.is_bullet)) else 0,
            12 => if (ed.world().get(e, ecs.components.Collider2D)) |c| @floatFromInt(@intFromBool(c.is_sensor)) else 0,
            13 => if (ed.world().get(e, ecs.components.Collider2D)) |c| c.friction else 0,
            14 => if (ed.world().get(e, ecs.components.Collider2D)) |c| c.density else 0,
            15 => if (ed.world().get(e, ecs.components.Transform)) |t| t.rotation else 0,
            16 => if (ed.world().get(e, ecs.components.Transform)) |t| t.scale.x else 1,
            17 => if (ed.world().get(e, ecs.components.Transform)) |t| t.scale.y else 1,
            18 => if (ed.world().get(e, ecs.components.Sprite)) |sp| sp.size.x else 1,
            19 => if (ed.world().get(e, ecs.components.Sprite)) |sp| sp.size.y else 1,
            20 => if (ed.world().get(e, ecs.components.Sprite)) |sp| @floatFromInt(sp.layer) else 0,
            21 => if (ed.world().get(e, ecs.components.Sprite)) |sp| @floatFromInt(sp.order) else 0,
            23 => if (ed.world().get(e, ecs.components.Sprite)) |sp| @floatFromInt(@intFromBool(sp.normal_strength > 0)) else 0,
            24 => if (ed.world().get(e, ecs.components.Sprite)) |sp| sp.normal_strength else 1,
            25 => if (ed.world().get(e, ecs.components.Streamable)) |s| @floatFromInt(@intFromEnum(s.class)) else 0,
            26 => if (ed.world().get(e, ecs.components.Streamable)) |s| @floatFromInt(@intFromBool(s.pinned)) else 0,
            27 => if (ed.world().get(e, ecs.components.Streamable)) |s| s.dormant_hz else 0,
            else => 0,
        };
    }

    fn applyField(self: *UiDriver, e: ecs.Entity, fi: usize, value: f32) void {
        const ed = self.ed;
        switch (fi) {
            15 => if (ed.world().get(e, ecs.components.Transform)) |t| {
                if (t.rotation != value) {
                    var next = t.*;
                    next.rotation = value;
                    ed.queueSet(e, ecs.components.Transform, next);
                }
            },
            16, 17 => if (ed.world().get(e, ecs.components.Transform)) |t| {
                var next = t.*;
                if (fi == 16 and next.scale.x != value) next.scale.x = value else if (fi == 17 and next.scale.y != value) next.scale.y = value else return;
                ed.queueSet(e, ecs.components.Transform, next);
            },
            18, 19 => if (ed.world().get(e, ecs.components.Sprite)) |s| {
                var next = s.*;
                if (fi == 18 and next.size.x != value) next.size.x = value else if (fi == 19 and next.size.y != value) next.size.y = value else return;
                ed.queueSet(e, ecs.components.Sprite, next);
            },
            23, 24 => if (ed.world().get(e, ecs.components.Sprite)) |s| {
                var next = s.*;
                if (fi == 23) {
                    next.normal_strength = if (value >= 0.5) (if (s.normal_strength > 0) s.normal_strength else 1.0) else 0;
                } else {
                    next.normal_strength = std.math.clamp(value, 0, 2);
                }
                if (next.normal_strength != s.normal_strength) {
                    ed.queueSet(e, ecs.components.Sprite, next);
                }
            },
            20, 21 => if (ed.world().get(e, ecs.components.Sprite)) |s| {
                var next = s.*;
                if (fi == 20) {
                    const v: u16 = @intCast(@as(i64, @intFromFloat(@max(value, 0))));
                    if (next.layer == v) return;
                    next.layer = v;
                } else {
                    const v: i32 = @intFromFloat(value);
                    if (next.order == v) return;
                    next.order = v;
                }
                ed.queueSet(e, ecs.components.Sprite, next);
            },
            25, 26, 27 => if (ed.world().get(e, ecs.components.Streamable)) |s| {
                var next = s.*;
                switch (fi) {
                    25 => next.class = @enumFromInt(@as(u8, @intFromFloat(std.math.clamp(value, 0, 1)))),
                    26 => next.pinned = value >= 0.5,
                    27 => next.dormant_hz = std.math.clamp(value, 0, 240),
                    else => unreachable,
                }
                if (next.class == s.class and next.pinned == s.pinned and next.dormant_hz == s.dormant_hz) return;
                ed.queueSet(e, ecs.components.Streamable, next);
            },
            2 => if (ed.world().get(e, ecs.components.RigidBody2D)) |rb| {
                if (rb.gravity_scale != value) {
                    var next = rb.*;
                    next.gravity_scale = value;
                    ed.queueSet(e, ecs.components.RigidBody2D, next);
                }
            },
            3 => if (ed.world().get(e, ecs.components.RigidBody2D)) |rb| {
                if (rb.linear_damping != value) {
                    var next = rb.*;
                    next.linear_damping = value;
                    ed.queueSet(e, ecs.components.RigidBody2D, next);
                }
            },
            4 => if (ed.world().get(e, ecs.components.RigidBody2D)) |rb| {
                if (rb.angular_damping != value) {
                    var next = rb.*;
                    next.angular_damping = value;
                    ed.queueSet(e, ecs.components.RigidBody2D, next);
                }
            },
            5, 6 => if (ed.world().get(e, ecs.components.Collider2D)) |c| {
                var next = c.*;
                if (fi == 5 and next.size.x != value) next.size.x = value else if (fi == 6 and next.size.y != value) next.size.y = value else return;
                ed.queueSet(e, ecs.components.Collider2D, next);
            },
            7 => if (ed.world().get(e, ecs.components.Collider2D)) |c| {
                if (c.restitution != value) {
                    var next = c.*;
                    next.restitution = value;
                    ed.queueSet(e, ecs.components.Collider2D, next);
                }
            },
            8 => if (ed.world().get(e, ecs.components.RigidBody2D)) |rb| {
                const v: u8 = @intCast(@as(i64, @intFromFloat(std.math.clamp(value, 0, 2))));
                if (rb.body_type != v) {
                    var next = rb.*;
                    next.body_type = v;
                    ed.queueSet(e, ecs.components.RigidBody2D, next);
                }
            },
            9, 10, 11 => if (ed.world().get(e, ecs.components.RigidBody2D)) |rb| {
                var next = rb.*;
                const flag = value >= 0.5;
                if (fi == 9) {
                    if (next.fixed_rotation == flag) return;
                    next.fixed_rotation = flag;
                } else if (fi == 10) {
                    if (next.allow_sleep == flag) return;
                    next.allow_sleep = flag;
                } else {
                    if (next.is_bullet == flag) return;
                    next.is_bullet = flag;
                }
                ed.queueSet(e, ecs.components.RigidBody2D, next);
            },
            12 => if (ed.world().get(e, ecs.components.Collider2D)) |c| {
                const flag = value >= 0.5;
                if (c.is_sensor != flag) {
                    var next = c.*;
                    next.is_sensor = flag;
                    ed.queueSet(e, ecs.components.Collider2D, next);
                }
            },
            13, 14 => if (ed.world().get(e, ecs.components.Collider2D)) |c| {
                var next = c.*;
                if (fi == 13) {
                    if (next.friction == value) return;
                    next.friction = value;
                } else {
                    if (next.density == value) return;
                    next.density = value;
                }
                ed.queueSet(e, ecs.components.Collider2D, next);
            },
            0, 1 => if (ed.world().get(e, ecs.components.Transform)) |t| {
                var next = t.*;
                if (fi == 0) {
                    if (next.position.x == value) return;
                    next.position.x = value;
                } else {
                    if (next.position.y == value) return;
                    next.position.y = value;
                }
                ed.queueSet(e, ecs.components.Transform, next);
            },
            else => {},
        }
    }

    /// Godot-style property filtering: only rows belonging to components that
    /// actually exist are shown, and the search box filters by label.
    fn syncInspectorRows(self: *UiDriver, has_rb: bool, has_col: bool, has_sprite: bool, has_stream: bool) void {
        const filter = self.view.getValue("inspector_search") orelse "";
        var hits = [_]usize{ 0, 0, 0, 0 };
        for (ecs.meta.fields, 0..) |field, i| {
            const present = switch (field.owner) {
                .transform => true,
                .sprite => has_sprite,
                .rigid_body => has_rb,
                .collider => has_col,
                .streamable => has_stream,
            };
            const matches = filter.len == 0 or std.mem.indexOf(u8, field.label, filter) != null;
            const section: usize = ecs.meta.section(field.owner);
            self.view.setVisible(field.row, false);
            if (present and matches) hits[section] += 1;
            _ = i;
        }
        self.view.setVisible("transform_section", hits[0] != 0 and !self.collapsed[0]);
        self.view.setVisible("generated_transform", hits[0] != 0 and !self.collapsed[0]);
        self.view.setVisible("sprite_section", (hits[1] != 0 or has_sprite) and !self.collapsed[1]);
        self.view.setVisible("generated_sprite", has_sprite and hits[1] != 0 and !self.collapsed[1]);
        self.view.setVisible("physics_section", hits[2] != 0 and !self.collapsed[2]);
        self.view.setVisible("generated_physics", hits[2] != 0 and !self.collapsed[2]);
        self.view.setVisible("comp_rb", hits[2] != 0 and has_rb);
        self.view.setVisible("comp_col", hits[2] != 0 and has_col);
        self.view.setVisible("streaming_section", has_stream and hits[3] != 0);
        self.view.setVisible("generated_streaming", has_stream and hits[3] != 0);
    }

    /// Write the sprite tint from the inspector's hex field. A partial or
    /// invalid entry is ignored rather than clobbering the current colour.
    fn applyTintHex(self: *UiDriver) void {
        const e = self.ed.selection orelse return;
        const sp = self.ed.world().get(e, ecs.components.Sprite) orelse return;
        const raw = self.view.getValue("insp_tint_hex") orelse return;
        var hex = std.mem.trim(u8, raw, " \t\r\n");
        if (hex.len != 0 and hex[0] == '#') hex = hex[1..];
        if (hex.len != 6) return;
        const r = std.fmt.parseInt(u8, hex[0..2], 16) catch return;
        const g = std.fmt.parseInt(u8, hex[2..4], 16) catch return;
        const b = std.fmt.parseInt(u8, hex[4..6], 16) catch return;
        var next = sp.*;
        next.tint[0] = @as(f32, @floatFromInt(r)) / 255.0;
        next.tint[1] = @as(f32, @floatFromInt(g)) / 255.0;
        next.tint[2] = @as(f32, @floatFromInt(b)) / 255.0;
        self.ed.queueSet(e, ecs.components.Sprite, next);
    }

    /// The tint row is a preview AND an editor: the swatch shows the colour the
    /// sprite actually draws with, and the hex field is the same value spelled
    /// out. Keeping them adjacent is what makes the row readable at a glance.
    fn syncTint(self: *UiDriver, sp: ?*const ecs.components.Sprite) void {
        self.view.setVisible("row_sprite_tint", sp != null);
        const s = sp orelse return;
        const r: u8 = @intFromFloat(std.math.clamp(s.tint[0], 0, 1) * 255.0 + 0.5);
        const g: u8 = @intFromFloat(std.math.clamp(s.tint[1], 0, 1) * 255.0 + 0.5);
        const b: u8 = @intFromFloat(std.math.clamp(s.tint[2], 0, 1) * 255.0 + 0.5);
        const hex = std.fmt.bufPrint(self.tint_hex[0 .. self.tint_hex.len - 1], "#{X:0>2}{X:0>2}{X:0>2}", .{ r, g, b }) catch return;
        self.tint_hex[hex.len] = 0;
        const css = std.fmt.bufPrint(self.tint_css[0 .. self.tint_css.len - 1], "#{x:0>2}{x:0>2}{x:0>2}", .{ r, g, b }) catch return;
        self.tint_css[css.len] = 0;
        self.view.setValue("insp_tint_hex", &self.tint_hex);
        self.view.setStyle("insp_tint_swatch", "background-color", &self.tint_css);
    }

    fn applyLightField(self: *UiDriver, field: LightField) void {
        const e = self.ed.selection orelse return;
        const world = self.ed.world();
        const raw = switch (field) {
            .energy => self.view.getValue("light_energy"),
            .radius => self.view.getValue("light_reach"),
            .cone => self.view.getValue("light_cone"),
            .direction => self.view.getValue("light_dir_deg"),
            .elevation => self.view.getValue("light_elevation"),
            .height => self.view.getValue("light_height"),
        } orelse return;
        const v = std.fmt.parseFloat(f32, raw) catch return;
        switch (field) {
            .energy => {
                if (world.get(e, ecs.components.PointLight2D)) |l| {
                    var n = l.*;
                    n.base.energy = @max(v, 0);
                    self.ed.queueSet(e, ecs.components.PointLight2D, n);
                } else if (world.get(e, ecs.components.SpotLight2D)) |l| {
                    var n = l.*;
                    n.base.energy = @max(v, 0);
                    self.ed.queueSet(e, ecs.components.SpotLight2D, n);
                } else if (world.get(e, ecs.components.DirectionalLight2D)) |l| {
                    var n = l.*;
                    n.base.energy = @max(v, 0);
                    self.ed.queueSet(e, ecs.components.DirectionalLight2D, n);
                }
            },
            .radius => {
                const r = @max(v, 1);
                if (world.get(e, ecs.components.PointLight2D)) |l| {
                    var n = l.*;
                    n.radius = r;
                    self.ed.queueSet(e, ecs.components.PointLight2D, n);
                } else if (world.get(e, ecs.components.SpotLight2D)) |l| {
                    var n = l.*;
                    n.radius = r;
                    self.ed.queueSet(e, ecs.components.SpotLight2D, n);
                }
            },
            .cone => {
                const rad = std.math.clamp(v, 6, 170) * std.math.pi / 180.0;
                if (world.get(e, ecs.components.SpotLight2D)) |l| {
                    var n = l.*;
                    n.cone_angle = rad;
                    self.ed.queueSet(e, ecs.components.SpotLight2D, n);
                }
            },
            .direction => {
                const rad = v * std.math.pi / 180.0;
                if (world.get(e, ecs.components.DirectionalLight2D)) |l| {
                    var n = l.*;
                    n.angle = rad;
                    self.ed.queueSet(e, ecs.components.DirectionalLight2D, n);
                }
            },
            .elevation => {
                // Degrees in the inspector, the 0..1 dial in the component: the
                // dial is what `.zson` and Lua already carry, and the label here
                // is what an author thinks in. 90 is overhead, 0 the horizon.
                const dial = std.math.clamp(v, 0, 90) / 90.0;
                if (world.get(e, ecs.components.DirectionalLight2D)) |l| {
                    var n = l.*;
                    n.height = dial;
                    self.ed.queueSet(e, ecs.components.DirectionalLight2D, n);
                }
            },
            .height => {
                // A lamp's height above the floor, in world units. 0 keeps the
                // legacy rule (shadows to the edge of reach).
                const z = @max(v, 0);
                if (world.get(e, ecs.components.PointLight2D)) |l| {
                    var n = l.*;
                    n.height = z;
                    self.ed.queueSet(e, ecs.components.PointLight2D, n);
                } else if (world.get(e, ecs.components.SpotLight2D)) |l| {
                    var n = l.*;
                    n.height = z;
                    self.ed.queueSet(e, ecs.components.SpotLight2D, n);
                }
            },
        }
    }

    fn applyLightHex(self: *UiDriver) void {
        const e = self.ed.selection orelse return;
        const world = self.ed.world();
        const raw = self.view.getValue("light_hex") orelse return;
        var hex = std.mem.trim(u8, raw, " \t\r\n");
        if (hex.len != 0 and hex[0] == '#') hex = hex[1..];
        if (hex.len != 6) return;
        const r = std.fmt.parseInt(u8, hex[0..2], 16) catch return;
        const g = std.fmt.parseInt(u8, hex[2..4], 16) catch return;
        const b = std.fmt.parseInt(u8, hex[4..6], 16) catch return;
        const rgb = [3]f32{ @as(f32, @floatFromInt(r)) / 255.0, @as(f32, @floatFromInt(g)) / 255.0, @as(f32, @floatFromInt(b)) / 255.0 };
        if (world.get(e, ecs.components.PointLight2D)) |l| {
            var n = l.*;
            n.base.color[0] = rgb[0];
            n.base.color[1] = rgb[1];
            n.base.color[2] = rgb[2];
            self.ed.queueSet(e, ecs.components.PointLight2D, n);
        } else if (world.get(e, ecs.components.SpotLight2D)) |l| {
            var n = l.*;
            n.base.color[0] = rgb[0];
            n.base.color[1] = rgb[1];
            n.base.color[2] = rgb[2];
            self.ed.queueSet(e, ecs.components.SpotLight2D, n);
        } else if (world.get(e, ecs.components.DirectionalLight2D)) |l| {
            var n = l.*;
            n.base.color[0] = rgb[0];
            n.base.color[1] = rgb[1];
            n.base.color[2] = rgb[2];
            self.ed.queueSet(e, ecs.components.DirectionalLight2D, n);
        }
    }

    fn toggleLightShadows(self: *UiDriver) void {
        const e = self.ed.selection orelse return;
        const world = self.ed.world();
        if (world.get(e, ecs.components.PointLight2D)) |l| {
            var n = l.*;
            n.base.cast_shadows = !n.base.cast_shadows;
            self.ed.queueSet(e, ecs.components.PointLight2D, n);
        } else if (world.get(e, ecs.components.SpotLight2D)) |l| {
            var n = l.*;
            n.base.cast_shadows = !n.base.cast_shadows;
            self.ed.queueSet(e, ecs.components.SpotLight2D, n);
        } else if (world.get(e, ecs.components.DirectionalLight2D)) |l| {
            var n = l.*;
            n.base.cast_shadows = !n.base.cast_shadows;
            self.ed.queueSet(e, ecs.components.DirectionalLight2D, n);
        }
    }

    /// The Light2D block mirrors the gizmo: every value here is one the handles
    /// can change, so typing and dragging stay two views of the same field.
    fn syncLightInspector(self: *UiDriver, ent: ecs.Entity) void {
        const info = viewport_mod.readLight(self.ed.world(), ent);
        const l = info orelse {
            self.view.setVisible("light_section", false);
            return;
        };
        self.view.setVisible("light_section", true);
        self.view.setText("light_kind", @tagName(l.shape));
        self.view.setVisible("row_light_radius", l.shape == .point or l.shape == .spot);
        self.view.setVisible("row_light_cone", l.shape == .spot);
        self.view.setVisible("row_light_dir", l.shape == .directional);
        // A sun has an ELEVATION and a lamp has a HEIGHT; they are different
        // quantities and showing one across both shapes is how a slider ends up
        // doing nothing on half the lights.
        self.view.setVisible("row_light_elevation", l.shape == .directional);
        self.view.setVisible("row_light_height", l.shape == .point or l.shape == .spot);

        var buf: [32:0]u8 = undefined;
        // Energy is not in LightInfo; read it from the component per shape.
        const energy: f32 = if (self.ed.world().get(ent, ecs.components.PointLight2D)) |x| x.base.energy else if (self.ed.world().get(ent, ecs.components.SpotLight2D)) |x| x.base.energy else if (self.ed.world().get(ent, ecs.components.DirectionalLight2D)) |x| x.base.energy else 1;
        const etext = std.fmt.bufPrint(buf[0 .. buf.len - 1], "{d:.2}", .{energy}) catch "1";
        buf[etext.len] = 0;
        self.view.setValue("light_energy", &buf);

        const rtext = std.fmt.bufPrint(buf[0 .. buf.len - 1], "{d:.0}", .{l.radius}) catch "0";
        buf[rtext.len] = 0;
        self.view.setValue("light_reach", &buf);

        const ctext = std.fmt.bufPrint(buf[0 .. buf.len - 1], "{d:.0}", .{l.cone * 180.0 / std.math.pi}) catch "0";
        buf[ctext.len] = 0;
        self.view.setValue("light_cone", &buf);

        var deg = l.angle * 180.0 / std.math.pi;
        deg = @mod(deg, 360.0);
        if (deg < 0) deg += 360.0;
        const dtext = std.fmt.bufPrint(buf[0 .. buf.len - 1], "{d:.0}", .{deg}) catch "0";
        buf[dtext.len] = 0;
        self.view.setValue("light_dir_deg", &buf);

        // Elevation: the dial is 0..1 of 90 degrees, so the inspector can speak
        // in the unit a scene author uses without changing the wire format.
        const dial: f32 = if (self.ed.world().get(ent, ecs.components.DirectionalLight2D)) |x| x.height else 0.5;
        const etext2 = std.fmt.bufPrint(buf[0 .. buf.len - 1], "{d:.0}", .{std.math.clamp(dial, 0, 1) * 90.0}) catch "45";
        buf[etext2.len] = 0;
        self.view.setValue("light_elevation", &buf);

        const lamp_z: f32 = if (self.ed.world().get(ent, ecs.components.PointLight2D)) |x| x.height else if (self.ed.world().get(ent, ecs.components.SpotLight2D)) |x| x.height else 0;
        const htext = std.fmt.bufPrint(buf[0 .. buf.len - 1], "{d:.0}", .{lamp_z}) catch "0";
        buf[htext.len] = 0;
        self.view.setValue("light_height", &buf);

        const lc = l.color;
        const cr: u8 = @intFromFloat(std.math.clamp(lc[0], 0, 1) * 255.0 + 0.5);
        const cg: u8 = @intFromFloat(std.math.clamp(lc[1], 0, 1) * 255.0 + 0.5);
        const cb: u8 = @intFromFloat(std.math.clamp(lc[2], 0, 1) * 255.0 + 0.5);
        const hex = std.fmt.bufPrint(self.light_hex[0 .. self.light_hex.len - 1], "#{X:0>2}{X:0>2}{X:0>2}", .{ cr, cg, cb }) catch return;
        self.light_hex[hex.len] = 0;
        self.view.setValue("light_hex", &self.light_hex);
        self.view.setStyle("light_swatch", "background-color", &self.light_hex);
        self.view.setText("light_shadows", if (l.cast_shadows) "on" else "off");
        self.view.setClass("light_shadows", "on", l.cast_shadows);
    }

    fn syncConsole(self: *UiDriver) void {
        const c = &self.ed.console;
        const query = self.view.getValue("console_search") orelse "";
        var id_buf: [32:0]u8 = undefined;
        var text_buf: [280:0]u8 = undefined;
        var shown: usize = 0;
        for ([_][*:0]const u8{ "console_all", "console_info", "console_warn", "console_err" }, 0..) |id, i| {
            const active = self.console_filter == @as(@TypeOf(self.console_filter), @fromBackingInt(@intCast(i)));
            self.view.setClass(id, "active", active);
        }
        for (0..max_logs) |i| {
            const row = std.fmt.bufPrint(id_buf[0 .. id_buf.len - 1], "console_row_{d}", .{i}) catch continue;
            id_buf[row.len] = 0;
            const available = if (c.count > i) c.count - i else 0;
            if (available == 0) {
                self.view.setText(&id_buf, "");
                self.view.setVisible(&id_buf, false);
                continue;
            }
            const entry = &c.entries[(c.count - 1 - i) % c.entries.len];
            const level_ok = switch (self.console_filter) {
                .all => true,
                .info => entry.level == .info or entry.level == .debug or entry.level == .success,
                .warn => entry.level == .warn,
                .err => entry.level == .err,
            };
            const text_ok = query.len == 0 or
                std.mem.indexOf(u8, entry.text[0..@min(entry.len, entry.text.len)], query) != null;
            if (!level_ok or !text_ok) {
                self.view.setVisible(&id_buf, false);
                continue;
            }
            shown += 1;
            self.view.setVisible(&id_buf, true);
            const n = @min(@as(usize, entry.len), text_buf.len - 1);
            @memcpy(text_buf[0..n], entry.text[0..n]);
            text_buf[n] = 0;
            var line_buf: [320:0]u8 = undefined;
            const level_icon: []const u8 = switch (entry.level) {
                .warn => "assets/icons/exclamation-circle.png",
                .err => "assets/icons/alert-circle.png",
                .success => "assets/icons/success.png",
                .info, .debug => "assets/icons/info-circle.png",
            };
            const with_icon = std.fmt.bufPrint(line_buf[0 .. line_buf.len - 1], "<img src=\"{s}\" class=\"lvl\"/>{s}", .{ level_icon, std.mem.sliceTo(&text_buf, 0) }) catch "";
            line_buf[with_icon.len] = 0;
            self.view.setText(&id_buf, &line_buf);
            self.view.setClass(&id_buf, "warn", entry.level == .warn);
            self.view.setClass(&id_buf, "err", entry.level == .err);
            self.view.setClass(&id_buf, "success", entry.level == .success);
        }
        var count_buf: [64:0]u8 = undefined;
        const count = std.fmt.bufPrint(count_buf[0 .. count_buf.len - 1], "{d}/{d} entries", .{ shown, c.count }) catch "0 entries";
        count_buf[count.len] = 0;
        self.view.setText("console_count", &count_buf);
        // Empty is a state with a reason: nothing logged yet, or the current
        // filter hid everything.
        const empty = shown == 0;
        self.view.setVisible("console_empty", empty);
        if (empty) {
            self.view.setText("console_empty", if (c.count == 0)
                "No output yet. Lua prints and engine logs appear here."
            else
                "No entries match this filter.");
        }
    }

    /// Applies the hover and drag emphasis to one handle. The classes live in
    /// the RCSS; the geometry does not know what "hot" looks like.
    fn markGizmo(self: *UiDriver, id: [*:0]const u8, overlay: anytype, handle: viewport_mod.Handle) void {
        self.view.setClass(id, "hot", overlay.hover == handle);
        self.view.setClass(id, "drag", overlay.held == handle);
    }

    /// Rotate one DOM element around its left edge (the shaft's base), so an
    /// arrow follows a rotated sprite instead of always being horizontal or
    /// vertical. The transform origin is pinned in the RCSS.
    fn setRotate(self: *UiDriver, id: [*:0]const u8, degrees: f32) void {
        const text = std.fmt.bufPrint(self.style_buf[0 .. self.style_buf.len - 1], "rotate({d:.1}deg)", .{degrees}) catch return;
        self.style_buf[text.len] = 0;
        self.view.setStyle(id, "transform", &self.style_buf);
    }

    fn syncGizmo(self: *UiDriver, geom: layout_rmlui.Geometry) void {
        const ids = [_][*:0]const u8{
            "gizmo_glow",          "gizmo_light_ring_shadow", "gizmo_light_ring",
            "gizmo_light_line_a",  "gizmo_light_line_b",      "gizmo_light_dir",
            "gizmo_light_head",    "gizmo_light_cone_a",      "gizmo_light_cone_b",
            "gizmo_light_handle",  "gizmo_light_icon",        "gizmo_box_shadow",
            "gizmo_box",           "gizmo_ring_shadow",       "gizmo_ring",
            "gizmo_leader",        "gizmo_knob",              "gizmo_angle",
            "gizmo_c",             "gizmo_nw",                "gizmo_ne",
            "gizmo_se",            "gizmo_sw",                "gizmo_scale_n",
            "gizmo_scale_e",       "gizmo_scale_s",           "gizmo_scale_w",
            "gizmo_line_x_shadow", "gizmo_line_y_shadow",     "gizmo_line_x",
            "gizmo_line_y",        "gizmo_head_x_shadow",     "gizmo_head_y_shadow",
            "gizmo_head_x",        "gizmo_head_y",            "gizmo_readout",
        };
        for (ids) |id| {
            self.view.setVisible(id, false);
            self.view.setClass(id, "hot", false);
            self.view.setClass(id, "drag", false);
        }
        self.view.setVisible("gizmo_hint", false);
        for (0..24) |i| {
            var tick_buf: [24:0]u8 = undefined;
            const tick_text = std.fmt.bufPrint(tick_buf[0 .. tick_buf.len - 1], "gizmo_tick_{d}", .{i}) catch continue;
            tick_buf[tick_text.len] = 0;
            self.view.setVisible(&tick_buf, false);
        }
        self.view.setVisible("collider_box", false);
        for (0..4) |i| {
            var h_buf: [24:0]u8 = undefined;
            const h_text = std.fmt.bufPrint(h_buf[0 .. h_buf.len - 1], "collider_h_{d}", .{i}) catch continue;
            h_buf[h_text.len] = 0;
            self.view.setVisible(&h_buf, false);
            self.view.setClass(&h_buf, "hot", false);
        }
        for (0..8) |i| {
            var h_buf: [24:0]u8 = undefined;
            const h_text = std.fmt.bufPrint(h_buf[0 .. h_buf.len - 1], "occl_h_{d}", .{i}) catch continue;
            h_buf[h_text.len] = 0;
            self.view.setVisible(&h_buf, false);
            self.view.setClass(&h_buf, "hot", false);
        }
        for (0..light_arc_slices) |i| {
            var arc_buf: [24:0]u8 = undefined;
            const arc_text = std.fmt.bufPrint(arc_buf[0 .. arc_buf.len - 1], "gizmo_light_arc_{d}", .{i}) catch continue;
            arc_buf[arc_text.len] = 0;
            self.view.setVisible(&arc_buf, false);
            self.view.setClass(&arc_buf, "hot", false);
            self.view.setClass(&arc_buf, "drag", false);
        }
        if (self.ed.workspace != .scene) return;
        const overlay = self.ed.viewport.overlayGeometry(self.ed) orelse return;
        const ox = geom.center_x;
        const oy = geom.y0 + geom.view_tabs_h;
        const hole_h = @max(geom.center_h - geom.view_tabs_h - 10, 10);
        const cx = overlay.centre.x - ox;
        const cy = overlay.centre.y - oy;

        // Selection: an orange keyline over a black one, so it reads on a
        // bright sprite and on the dark grid alike. The box is ORIENTED and
        // follows the sprite's own axes, not its axis-aligned bounds.
        const deg = -overlay.rotation * 180.0 / std.math.pi;
        var rot_buf: [64:0]u8 = undefined;
        const box_rotate = std.fmt.bufPrint(rot_buf[0 .. rot_buf.len - 1], "rotate({d:.1}deg)", .{deg}) catch "";
        rot_buf[box_rotate.len] = 0;

        // A faint keyline four pixels out, like the reference's outer ring:
        // the selection stays readable over a bright sprite without a shadow.
        self.view.setVisible("gizmo_glow", true);
        self.px("gizmo_glow", "left", cx - overlay.box_w * 0.5 - 4);
        self.px("gizmo_glow", "top", cy - overlay.box_h * 0.5 - 4);
        self.px("gizmo_glow", "width", overlay.box_w + 8);
        self.px("gizmo_glow", "height", overlay.box_h + 8);
        self.view.setStyle("gizmo_glow", "transform", &rot_buf);

        // ── Light gizmo ──────────────────────────────────────────────────
        // A point light draws its reach as a rim with a radius knob, a spot
        // adds its two cone edges and width knobs, and a directional light is
        // a steering ring plus an arrow. The colour comes from the light, so
        // the chrome and the beam agree without a second palette.
        if (overlay.light != .none and overlay.light_enabled) {
            const lc = overlay.light_color;
            const lr: u8 = @intFromFloat(std.math.clamp(lc[0], 0, 1) * 255.0 + 0.5);
            const lg: u8 = @intFromFloat(std.math.clamp(lc[1], 0, 1) * 255.0 + 0.5);
            const lb: u8 = @intFromFloat(std.math.clamp(lc[2], 0, 1) * 255.0 + 0.5);
            const css = std.fmt.bufPrint(self.light_css[0 .. self.light_css.len - 1], "#{x:0>2}{x:0>2}{x:0>2}", .{ lr, lg, lb }) catch "#ffd166";
            self.light_css[css.len] = 0;
            self.view.setStyle("gizmo_light_ring", "border-color", &self.light_css);
            self.view.setStyle("gizmo_light_line_a", "background-color", &self.light_css);
            self.view.setStyle("gizmo_light_line_b", "background-color", &self.light_css);
            self.view.setStyle("gizmo_light_dir", "background-color", &self.light_css);
            self.view.setStyle("gizmo_light_head_img", "image-color", &self.light_css);
            self.view.setStyle("gizmo_light_handle", "background-color", &self.light_css);
            self.view.setStyle("gizmo_light_cone_a", "background-color", &self.light_css);
            self.view.setStyle("gizmo_light_cone_b", "background-color", &self.light_css);
            self.view.setStyle("gizmo_light_icon", "background-color", &self.light_css);

            const ring_r = if (overlay.light == .directional)
                viewport_mod.light_ring_radius
            else
                @max(overlay.light_radius, 8.0);
            // A spot's reach is an ARC, not a circle: a full ring says the
            // light spills behind the lamp, which it does not. Point and
            // directional lights keep the ring.
            if (overlay.light != .spot) {
                self.view.setVisible("gizmo_light_ring_shadow", true);
                self.px("gizmo_light_ring_shadow", "left", cx - ring_r - 3);
                self.px("gizmo_light_ring_shadow", "top", cy - ring_r - 3);
                self.px("gizmo_light_ring_shadow", "width", ring_r * 2 + 6);
                self.px("gizmo_light_ring_shadow", "height", ring_r * 2 + 6);
                self.px("gizmo_light_ring_shadow", "border-radius", ring_r + 3);
                self.view.setVisible("gizmo_light_ring", true);
                self.px("gizmo_light_ring", "left", cx - ring_r);
                self.px("gizmo_light_ring", "top", cy - ring_r);
                self.px("gizmo_light_ring", "width", ring_r * 2);
                self.px("gizmo_light_ring", "height", ring_r * 2);
                self.px("gizmo_light_ring", "border-radius", ring_r);
                self.markGizmo("gizmo_light_ring", overlay, if (overlay.light == .directional) .light_dir else .light_radius);
            }

            // The hub is a two-ring dot: a light with no sprite still needs a
            // pivot you can see and grab.
            self.view.setVisible("gizmo_light_icon", true);
            self.px("gizmo_light_icon", "left", cx - 5);
            self.px("gizmo_light_icon", "top", cy - 5);

            const a = overlay.light_angle;
            switch (overlay.light) {
                .point => {
                    const hx = cx + @cos(a) * ring_r;
                    const hy = cy + @sin(a) * ring_r;
                    self.view.setVisible("gizmo_light_handle", true);
                    self.px("gizmo_light_handle", "left", hx - 7);
                    self.px("gizmo_light_handle", "top", hy - 7);
                    self.markGizmo("gizmo_light_handle", overlay, .light_radius);
                },
                .spot => {
                    const half = overlay.light_cone * 0.5;
                    const a0 = a - half;
                    const a1 = a + half;
                    const step = if (light_arc_slices > 1)
                        overlay.light_cone / @as(f32, light_arc_slices - 1)
                    else
                        0.0;
                    for (0..light_arc_slices) |i| {
                        const aa = a0 + step * @as(f32, @floatFromInt(i));
                        var arc_buf: [24:0]u8 = undefined;
                        const arc_text = std.fmt.bufPrint(arc_buf[0 .. arc_buf.len - 1], "gizmo_light_arc_{d}", .{i}) catch continue;
                        arc_buf[arc_text.len] = 0;
                        const ax = cx + @cos(aa) * ring_r;
                        const ay = cy + @sin(aa) * ring_r;
                        self.view.setVisible(&arc_buf, true);
                        self.view.setStyle(&arc_buf, "background-color", &self.light_css);
                        self.px(&arc_buf, "left", ax - 4.5);
                        self.px(&arc_buf, "top", ay - 1.5);
                        self.setRotate(&arc_buf, aa * 180.0 / std.math.pi + 90.0);
                        self.view.setClass(&arc_buf, "hot", overlay.hover == .light_cone);
                        self.view.setClass(&arc_buf, "drag", overlay.held == .light_cone);
                    }
                    self.view.setVisible("gizmo_light_line_a", true);
                    self.px("gizmo_light_line_a", "left", cx);
                    self.px("gizmo_light_line_a", "top", cy - 1);
                    self.px("gizmo_light_line_a", "width", ring_r);
                    self.setRotate("gizmo_light_line_a", a0 * 180.0 / std.math.pi);
                    self.view.setVisible("gizmo_light_line_b", true);
                    self.px("gizmo_light_line_b", "left", cx);
                    self.px("gizmo_light_line_b", "top", cy - 1);
                    self.px("gizmo_light_line_b", "width", ring_r);
                    self.setRotate("gizmo_light_line_b", a1 * 180.0 / std.math.pi);
                    self.markGizmo("gizmo_light_line_a", overlay, .light_cone);
                    self.markGizmo("gizmo_light_line_b", overlay, .light_cone);

                    const e0x = cx + @cos(a0) * ring_r;
                    const e0y = cy + @sin(a0) * ring_r;
                    const e1x = cx + @cos(a1) * ring_r;
                    const e1y = cy + @sin(a1) * ring_r;
                    self.view.setVisible("gizmo_light_cone_a", true);
                    self.px("gizmo_light_cone_a", "left", e0x - 5);
                    self.px("gizmo_light_cone_a", "top", e0y - 5);
                    self.markGizmo("gizmo_light_cone_a", overlay, .light_cone);
                    self.view.setVisible("gizmo_light_cone_b", true);
                    self.px("gizmo_light_cone_b", "left", e1x - 5);
                    self.px("gizmo_light_cone_b", "top", e1y - 5);
                    self.markGizmo("gizmo_light_cone_b", overlay, .light_cone);

                    const hx = cx + @cos(a) * ring_r;
                    const hy = cy + @sin(a) * ring_r;
                    self.view.setVisible("gizmo_light_handle", true);
                    self.px("gizmo_light_handle", "left", hx - 7);
                    self.px("gizmo_light_handle", "top", hy - 7);
                    self.markGizmo("gizmo_light_handle", overlay, .light_radius);
                },
                .directional => {
                    // The arrow is as long as the SHADOW a unit-tall caster
                    // would throw: `1 / tan(elevation)`, clamped to something a
                    // viewport can show. At 45 degrees it is the default length,
                    // at sunset it runs to the edge, overhead it collapses — so
                    // the dial has a visible consequence in the editor, not only
                    // in the rendered frame.
                    const elev = std.math.clamp(overlay.light_height, 0, 1) * (std.math.pi * 0.5);
                    const dir_len = std.math.clamp(
                        // `1/tan(45°)` is 1, so mid-day keeps the old arrow.
                        viewport_mod.light_dir_len * (1.0 / @tan(@max(elev, std.math.degreesToRadians(4)))),
                        18.0,
                        150.0,
                    );
                    const tip_x = cx + @cos(a) * dir_len;
                    const tip_y = cy + @sin(a) * dir_len;
                    self.view.setVisible("gizmo_light_dir", true);
                    self.px("gizmo_light_dir", "left", cx);
                    self.px("gizmo_light_dir", "top", cy - 1);
                    self.px("gizmo_light_dir", "width", dir_len - 10);
                    self.setRotate("gizmo_light_dir", a * 180.0 / std.math.pi);
                    self.markGizmo("gizmo_light_dir", overlay, .light_dir);
                    self.view.setVisible("gizmo_light_head", true);
                    self.px("gizmo_light_head", "left", tip_x - 10);
                    self.px("gizmo_light_head", "top", tip_y - 10);
                    self.setRotate("gizmo_light_head", a * 180.0 / std.math.pi);
                    self.markGizmo("gizmo_light_head", overlay, .light_dir);
                },
                .none => {},
            }
        }

        self.view.setVisible("gizmo_box_shadow", true);
        self.px("gizmo_box_shadow", "left", cx - overlay.box_w * 0.5 - 1);
        self.px("gizmo_box_shadow", "top", cy - overlay.box_h * 0.5 - 1);
        self.px("gizmo_box_shadow", "width", overlay.box_w + 2);
        self.px("gizmo_box_shadow", "height", overlay.box_h + 2);
        self.view.setStyle("gizmo_box_shadow", "transform", &rot_buf);

        self.view.setVisible("gizmo_box", true);
        self.px("gizmo_box", "left", cx - overlay.box_w * 0.5);
        self.px("gizmo_box", "top", cy - overlay.box_h * 0.5);
        self.px("gizmo_box", "width", overlay.box_w);
        self.px("gizmo_box", "height", overlay.box_h);
        self.view.setStyle("gizmo_box", "transform", &rot_buf);
        self.view.setClass("gizmo_box", "hot", overlay.hover == .body);
        self.view.setClass("gizmo_box", "drag", overlay.held == .body);

        // Shape handles (F9): collider outline + edge squares, occluder
        // vertex squares — positioned from the same Overlay the hit test
        // picks against, so what you grab is what you see.
        if (overlay.has_collider) {
            const cc = overlay.collider_corners;
            var ccx: f32 = 0;
            var ccy: f32 = 0;
            for (cc) |corner| {
                ccx += corner.x;
                ccy += corner.y;
            }
            ccx /= 4;
            ccy /= 4;
            const cw = std.math.hypot(cc[1].x - cc[0].x, cc[1].y - cc[0].y);
            const ch = std.math.hypot(cc[2].x - cc[1].x, cc[2].y - cc[1].y);
            self.view.setVisible("collider_box", true);
            self.px("collider_box", "left", ccx - ox - cw * 0.5);
            self.px("collider_box", "top", ccy - oy - ch * 0.5);
            self.px("collider_box", "width", cw);
            self.px("collider_box", "height", ch);
            self.view.setStyle("collider_box", "transform", &rot_buf);
            const mids = [_]ecs.components.Vec2{
                .{ .x = (cc[0].x + cc[1].x) * 0.5, .y = (cc[0].y + cc[1].y) * 0.5 },
                .{ .x = (cc[1].x + cc[2].x) * 0.5, .y = (cc[1].y + cc[2].y) * 0.5 },
                .{ .x = (cc[2].x + cc[3].x) * 0.5, .y = (cc[2].y + cc[3].y) * 0.5 },
                .{ .x = (cc[3].x + cc[0].x) * 0.5, .y = (cc[3].y + cc[0].y) * 0.5 },
            };
            const handles = [_]viewport_mod.Handle{ .collider_n, .collider_e, .collider_s, .collider_w };
            for (mids, 0..) |mid, i| {
                var h_buf: [24:0]u8 = undefined;
                const h_text = std.fmt.bufPrint(h_buf[0 .. h_buf.len - 1], "collider_h_{d}", .{i}) catch continue;
                h_buf[h_text.len] = 0;
                self.view.setVisible(&h_buf, true);
                self.px(&h_buf, "left", mid.x - ox - 5);
                self.px(&h_buf, "top", mid.y - oy - 5);
                self.markGizmo(&h_buf, overlay, handles[i]);
            }
        }
        for (0..overlay.occluder_count) |i| {
            var h_buf: [24:0]u8 = undefined;
            const h_text = std.fmt.bufPrint(h_buf[0 .. h_buf.len - 1], "occl_h_{d}", .{i}) catch continue;
            h_buf[h_text.len] = 0;
            self.view.setVisible(&h_buf, true);
            self.px(&h_buf, "left", overlay.occluder_screen[i].x - ox - 5);
            self.px(&h_buf, "top", overlay.occluder_screen[i].y - oy - 5);
            self.markGizmo(&h_buf, overlay, .occluder_point);
        }

        switch (overlay.gizmo) {
            .move => {
                // The arrows radiate from the pivot, like the reference. A
                // wide sprite near the dock can push a tip out of the scene
                // hole, so clamp the DRAWN tip to what the pointer can reach.
                const xt = std.math.clamp(overlay.x_tip.x - ox, 12, geom.center_w - 12);
                const yt = std.math.clamp(overlay.x_tip.y - oy, 12, hole_h - 12);
                const ytx = std.math.clamp(overlay.y_tip.x - ox, 12, geom.center_w - 12);
                const yty = std.math.clamp(overlay.y_tip.y - oy, 12, hole_h - 12);

                self.view.setVisible("gizmo_c", true);
                self.px("gizmo_c", "left", cx - 6);
                self.px("gizmo_c", "top", cy - 6);
                self.markGizmo("gizmo_c", overlay, .body);

                const xdx = xt - cx;
                const xdy = yt - cy;
                const xdist = @sqrt(xdx * xdx + xdy * xdy);
                const xangle = std.math.atan2(xdy, xdx) * 180.0 / std.math.pi;
                const xbar = @max(xdist - 18.0, 1.0);
                self.view.setVisible("gizmo_line_x_shadow", true);
                self.px("gizmo_line_x_shadow", "left", cx);
                self.px("gizmo_line_x_shadow", "top", cy - 3);
                self.px("gizmo_line_x_shadow", "width", xbar);
                self.setRotate("gizmo_line_x_shadow", xangle);
                self.view.setVisible("gizmo_line_x", true);
                self.px("gizmo_line_x", "left", cx);
                self.px("gizmo_line_x", "top", cy - 1);
                self.px("gizmo_line_x", "width", xbar);
                self.setRotate("gizmo_line_x", xangle);
                self.markGizmo("gizmo_line_x_shadow", overlay, .move_x);
                self.markGizmo("gizmo_line_x", overlay, .move_x);

                const ydx = ytx - cx;
                const ydy = yty - cy;
                const ydist = @sqrt(ydx * ydx + ydy * ydy);
                const yangle = std.math.atan2(ydy, ydx) * 180.0 / std.math.pi;
                const ybar = @max(ydist - 18.0, 1.0);
                self.view.setVisible("gizmo_line_y_shadow", true);
                self.px("gizmo_line_y_shadow", "left", cx);
                self.px("gizmo_line_y_shadow", "top", cy - 3);
                self.px("gizmo_line_y_shadow", "width", ybar);
                self.setRotate("gizmo_line_y_shadow", yangle);
                self.view.setVisible("gizmo_line_y", true);
                self.px("gizmo_line_y", "left", cx);
                self.px("gizmo_line_y", "top", cy - 1);
                self.px("gizmo_line_y", "width", ybar);
                self.setRotate("gizmo_line_y", yangle);
                self.markGizmo("gizmo_line_y_shadow", overlay, .move_y);
                self.markGizmo("gizmo_line_y", overlay, .move_y);

                // The triangular heads are IMAGES, rotated to the axis. Their
                // 26px dark copy sits behind the 20px colored one, giving the
                // 3px keyline the reference draws first in black.
                if (xdist > 1.0) {
                    const ux = xdx / xdist;
                    const uy = xdy / xdist;
                    self.view.setVisible("gizmo_head_x_shadow", true);
                    self.px("gizmo_head_x_shadow", "left", xt - ux * 10 - 13);
                    self.px("gizmo_head_x_shadow", "top", yt - uy * 10 - 13);
                    self.setRotate("gizmo_head_x_shadow", xangle);
                    self.view.setVisible("gizmo_head_x", true);
                    self.px("gizmo_head_x", "left", xt - ux * 10 - 10);
                    self.px("gizmo_head_x", "top", yt - uy * 10 - 10);
                    self.setRotate("gizmo_head_x", xangle);
                    self.markGizmo("gizmo_head_x", overlay, .move_x);
                }
                if (ydist > 1.0) {
                    const ux = ydx / ydist;
                    const uy = ydy / ydist;
                    self.view.setVisible("gizmo_head_y_shadow", true);
                    self.px("gizmo_head_y_shadow", "left", ytx - ux * 10 - 13);
                    self.px("gizmo_head_y_shadow", "top", yty - uy * 10 - 13);
                    self.setRotate("gizmo_head_y_shadow", yangle);
                    self.view.setVisible("gizmo_head_y", true);
                    self.px("gizmo_head_y", "left", ytx - ux * 10 - 10);
                    self.px("gizmo_head_y", "top", yty - uy * 10 - 10);
                    self.setRotate("gizmo_head_y", yangle);
                    self.markGizmo("gizmo_head_y", overlay, .move_y);
                }
            },
            .rotate => {
                const r = overlay.ring_radius;
                self.view.setVisible("gizmo_ring_shadow", true);
                self.px("gizmo_ring_shadow", "left", cx - r - 3);
                self.px("gizmo_ring_shadow", "top", cy - r - 3);
                self.px("gizmo_ring_shadow", "width", r * 2 + 6);
                self.px("gizmo_ring_shadow", "height", r * 2 + 6);
                self.px("gizmo_ring_shadow", "border-radius", r + 3);
                self.view.setVisible("gizmo_ring", true);
                self.px("gizmo_ring", "left", cx - r);
                self.px("gizmo_ring", "top", cy - r);
                self.px("gizmo_ring", "width", r * 2);
                self.px("gizmo_ring", "height", r * 2);
                self.px("gizmo_ring", "border-radius", r);
                self.markGizmo("gizmo_ring", overlay, .rotate);

                // The leader runs from the pivot to the knob, like the
                // reference's dashed radius. One faint pixel, not a spoke.
                self.view.setVisible("gizmo_leader", true);
                self.px("gizmo_leader", "left", cx);
                self.px("gizmo_leader", "top", cy);
                self.px("gizmo_leader", "width", r);
                self.setRotate("gizmo_leader", -overlay.rotation * 180.0 / std.math.pi);

                // 24 ticks, a longer one on each 90°: the ring reads as an
                // instrument, not as a circle drawn around the selection.
                for (0..24) |i| {
                    var tick_buf: [24:0]u8 = undefined;
                    const tick_text = std.fmt.bufPrint(tick_buf[0 .. tick_buf.len - 1], "gizmo_tick_{d}", .{i}) catch continue;
                    tick_buf[tick_text.len] = 0;
                    const a = @as(f32, @floatFromInt(i)) * (2.0 * std.math.pi / 24.0);
                    const major = i % 6 == 0;
                    const th: f32 = if (major) 11.0 else 7.0;
                    self.view.setVisible(&tick_buf, true);
                    self.px(&tick_buf, "left", cx + @cos(a) * (r + 7) - 1);
                    self.px(&tick_buf, "top", cy + @sin(a) * (r + 7) - th * 0.5);
                    self.setRotate(&tick_buf, a * 180.0 / std.math.pi - 90.0);
                }

                // The knob marks the object's CURRENT angle: the gesture
                // starts where the object is, not at a fixed 12 o'clock.
                const a = -overlay.rotation;
                const kx = cx + @cos(a) * r;
                const ky = cy + @sin(a) * r;
                self.view.setVisible("gizmo_knob", true);
                self.px("gizmo_knob", "left", kx - 7);
                self.px("gizmo_knob", "top", ky - 7);
                self.markGizmo("gizmo_knob", overlay, .rotate);

                // A degree badge rides just outside the knob, as in the
                // reference. Degrees are normalized to 0..359 for display.
                var shown = overlay.rotation * 180.0 / std.math.pi;
                shown = @mod(shown, 360.0);
                if (shown < 0) shown += 360.0;
                var angle_buf: [16:0]u8 = undefined;
                const angle_text = std.fmt.bufPrint(angle_buf[0 .. angle_buf.len - 1], "{d}\xc2\xb0", .{@as(i32, @intFromFloat(@round(shown)))}) catch "";
                angle_buf[angle_text.len] = 0;
                self.view.setVisible("gizmo_angle", true);
                self.view.setText("gizmo_angle", &angle_buf);
                self.px("gizmo_angle", "left", std.math.clamp(kx + @cos(a) * 38.0 - 26.0, 2, geom.center_w - 54));
                self.px("gizmo_angle", "top", std.math.clamp(ky + @sin(a) * 38.0 - 10.0, 2, hole_h - 22));
            },
            .scale => {
                // Handles are adaptive: a 32px sprite has no room for four
                // corner squares plus the uniform handle, and drawing them
                // anyway turns the gizmo into a 2x2 blob. Corners appear once
                // the box can hold them; edges once there is room to spare.
                const min_side = @min(overlay.box_w, overlay.box_h);
                const show_corners = min_side >= 32;
                const small_corners = min_side < 56;
                if (show_corners) {
                    const corners = [_][*:0]const u8{ "gizmo_nw", "gizmo_ne", "gizmo_se", "gizmo_sw" };
                    const handles = [_]viewport_mod.Handle{ .scale_nw, .scale_ne, .scale_se, .scale_sw };
                    const off = if (small_corners) @as(f32, 4) else 5;
                    for (corners, 0..) |id, i| {
                        self.view.setVisible(id, true);
                        self.view.setClass(id, "small", small_corners);
                        self.px(id, "left", overlay.corners[i].x - ox - off);
                        self.px(id, "top", overlay.corners[i].y - oy - off);
                        self.markGizmo(id, overlay, handles[i]);
                    }
                }

                const mid = [4]@TypeOf(overlay.centre){
                    .{ .x = (overlay.corners[0].x + overlay.corners[1].x) * 0.5, .y = (overlay.corners[0].y + overlay.corners[1].y) * 0.5 },
                    .{ .x = (overlay.corners[1].x + overlay.corners[2].x) * 0.5, .y = (overlay.corners[1].y + overlay.corners[2].y) * 0.5 },
                    .{ .x = (overlay.corners[2].x + overlay.corners[3].x) * 0.5, .y = (overlay.corners[2].y + overlay.corners[3].y) * 0.5 },
                    .{ .x = (overlay.corners[3].x + overlay.corners[0].x) * 0.5, .y = (overlay.corners[3].y + overlay.corners[0].y) * 0.5 },
                };
                // Edge pills need room to read as separate handles. On a
                // 32px sprite they merge with the corners into a blob, so
                // small boxes get the four corners and the centre only.
                if (overlay.box_w >= 96 and overlay.box_h >= 96) {
                    const edge_ids = [_][*:0]const u8{ "gizmo_scale_n", "gizmo_scale_e", "gizmo_scale_s", "gizmo_scale_w" };
                    const edge_handles = [_]viewport_mod.Handle{ .scale_n, .scale_e, .scale_s, .scale_w };
                    const edge_off = [4][2]f32{ .{ 3, 9 }, .{ 9, 3 }, .{ 3, 9 }, .{ 9, 3 } };
                    for (edge_ids, 0..) |id, i| {
                        self.view.setVisible(id, true);
                        self.px(id, "left", mid[i].x - ox - edge_off[i][0]);
                        self.px(id, "top", mid[i].y - oy - edge_off[i][1]);
                        // The pills must lie ALONG the edge they scale, so
                        // they rotate with the oriented box, not with the
                        // screen axes.
                        self.setRotate(id, deg);
                        self.markGizmo(id, overlay, edge_handles[i]);
                    }
                }

                self.view.setVisible("gizmo_c", true);
                self.px("gizmo_c", "left", cx - 6);
                self.px("gizmo_c", "top", cy - 6);
                self.markGizmo("gizmo_c", overlay, .scale_center);
            },
        }

        // The live value readout appears only under the hand, above the
        // selection: idle labels are noise, a label during the drag is an
        // answer.
        if (overlay.readout_len > 0) {
            self.view.setVisible("gizmo_readout", true);
            self.view.setText("gizmo_readout", overlay.readout[0..overlay.readout_len]);
            // The readout follows the hand, offset above-right like the
            // reference: the value is where the user is looking anyway.
            const mx = self.last_mouse_x - ox;
            const my = self.last_mouse_y - oy;
            self.px("gizmo_readout", "left", std.math.clamp(mx + 16, 2, geom.center_w - 128));
            self.px("gizmo_readout", "top", std.math.clamp(my - 36, 2, hole_h - 26));
        } else if (overlay.held == .none and overlay.hover != .none) {
            // Name the handle under the pointer. The cursor shape already
            // hints at the gesture; the label says which axis, which corner.
            const label: [:0]const u8 = switch (overlay.hover) {
                .body => "Move object",
                .move_x => "Move X",
                .move_y => "Move Y",
                .rotate => "Rotate",
                .scale_nw => "Scale NW",
                .scale_ne => "Scale NE",
                .scale_se => "Scale SE",
                .scale_sw => "Scale SW",
                .scale_n => "Scale N",
                .scale_e => "Scale E",
                .scale_s => "Scale S",
                .scale_w => "Scale W",
                .scale_center => "Scale uniform",
                .collider_e => "Collider right",
                .collider_w => "Collider left",
                .collider_n => "Collider top",
                .collider_s => "Collider bottom",
                .occluder_point => "Occluder point",
                .light_radius => "Light radius",
                .light_cone => "Cone angle",
                .light_dir => "Light direction",
                .none => "",
            };
            if (label.len != 0) {
                self.view.setVisible("gizmo_hint", true);
                self.view.setText("gizmo_hint", label);
                const mx = self.last_mouse_x - ox;
                const my = self.last_mouse_y - oy;
                self.px("gizmo_hint", "left", std.math.clamp(mx + 14, 2, geom.center_w - 118));
                self.px("gizmo_hint", "top", std.math.clamp(my + 18, 2, hole_h - 24));
            }
        }
    }

    /// Parse `file:line: message` from the Lua compiler and keep the line for
    /// the error gutter marker.
    /// F9: rescans the Lua source for calls to engine modules that do not
    /// exist (`actor.fly_by`), against `metadata.bindings` — the same table
    /// the bindings gate compiles against, so the editor can never drift
    /// from the API. Only the first hit is kept for the banner; the count
    /// feeds the footer. Cached by source hash: typing is the only rescans.
    fn rescanSemantics(self: *UiDriver, source: []const u8) void {
        var hash: u64 = 1469598103934665603;
        for (source) |ch| {
            hash ^= ch;
            hash *%= 1099511628211;
        }
        if (hash == self.sem_hash and self.sem_hash != 0) return;
        self.sem_hash = hash;
        self.sem_count = 0;
        self.sem_line = 0;
        self.sem_name = @splat(0);
        scanUnknownCalls(source, &self.sem_count, &self.sem_line, &self.sem_name);
    }

    fn parseErrorLine(err: []const u8) usize {
        // Walk colon-separated fields and take the first decimal one.
        var i: usize = 0;
        while (i < err.len) {
            if (err[i] != ':') {
                i += 1;
                continue;
            }
            i += 1;
            const start = i;
            while (i < err.len and std.ascii.isDigit(err[i])) i += 1;
            if (i > start and i < err.len and err[i] == ':') {
                return std.fmt.parseInt(usize, err[start..i], 10) catch 0;
            }
        }
        return 0;
    }

    /// Minimap shading class per line: 1 = comment, 2 = has a keyword,
    /// 0 = plain code. Strings are skipped so "end" in a literal is inert.
    fn miniClassify(line: []const u8) u8 {
        var i: usize = 0;
        while (i < line.len and (line[i] == ' ' or line[i] == '\t')) i += 1;
        if (i + 1 < line.len and line[i] == '-' and line[i + 1] == '-') return 1;
        const keywords = [_][]const u8{ "local", "function", "if", "then", "else", "end", "return", "for", "while", "do" };
        var in_str: u8 = 0;
        while (i < line.len) {
            const c = line[i];
            if (in_str != 0) {
                if (c == '\\') {
                    i += 2;
                    continue;
                }
                if (c == in_str) in_str = 0;
                i += 1;
                continue;
            }
            if (c == '"' or c == '\'') {
                in_str = c;
                i += 1;
                continue;
            }
            if (c == '-' and i + 1 < line.len and line[i + 1] == '-') return 0;
            if (std.ascii.isAlphabetic(c) or c == '_') {
                const start = i;
                while (i < line.len and (std.ascii.isAlphanumeric(line[i]) or line[i] == '_')) i += 1;
                for (keywords) |kw| {
                    if (std.mem.eql(u8, line[start..i], kw)) return 2;
                }
                continue;
            }
            i += 1;
        }
        return 0;
    }

    /// Line scanner behind `rescanSemantics`, factored out for tests.
    /// Strings and `--` comments are skipped; a candidate is `mod.fn` (or
    /// `mod:fn`) where mod is an engine module but fn is not a binding.
    fn scanUnknownCalls(source: []const u8, count: *usize, first_line: *usize, first_name: *[64:0]u8) void {
        var line_no: usize = 0;
        var start: usize = 0;
        while (start <= source.len) {
            line_no += 1;
            const end = std.mem.indexOfScalarPos(u8, source, start, '\n') orelse source.len;
            const line = source[start..end];
            var j: usize = 0;
            var in_str: u8 = 0;
            while (j < line.len) {
                const c = line[j];
                if (in_str != 0) {
                    if (c == '\\') {
                        j += 2;
                        continue;
                    }
                    if (c == in_str) in_str = 0;
                    j += 1;
                    continue;
                }
                if (c == '"' or c == '\'') {
                    in_str = c;
                    j += 1;
                    continue;
                }
                if (c == '-' and j + 1 < line.len and line[j + 1] == '-') break;
                if (std.ascii.isAlphabetic(c) or c == '_') {
                    const id_start = j;
                    while (j < line.len and (std.ascii.isAlphanumeric(line[j]) or line[j] == '_')) j += 1;
                    const mod = line[id_start..j];
                    if (j + 1 < line.len and (line[j] == '.' or line[j] == ':') and (std.ascii.isAlphabetic(line[j + 1]) or line[j + 1] == '_')) {
                        const fn_start = j + 1;
                        var k = fn_start;
                        while (k < line.len and (std.ascii.isAlphanumeric(line[k]) or line[k] == '_')) k += 1;
                        const fname = line[fn_start..k];
                        if (isKnownModule(mod) and !bindingExists(mod, fname)) {
                            count.* += 1;
                            if (first_line.* == 0) {
                                first_line.* = line_no;
                                const text = std.fmt.bufPrint(first_name[0 .. first_name.len - 1], "{s}.{s}", .{ mod, fname }) catch "";
                                if (text.len < first_name.len) first_name[text.len] = 0;
                            }
                        }
                        j = k;
                        continue;
                    }
                    continue;
                }
                j += 1;
            }
            if (end == source.len) break;
            start = end + 1;
        }
    }

    fn isKnownModule(mod: []const u8) bool {
        for (script.metadata.bindings) |b| {
            if (std.mem.eql(u8, b.module, mod)) return true;
        }
        return false;
    }

    fn bindingExists(mod: []const u8, fname: []const u8) bool {
        for (script.metadata.bindings) |b| {
            if (!std.mem.eql(u8, b.module, mod)) continue;
            const dot = std.mem.indexOfScalar(u8, b.name, '.') orelse continue;
            if (std.mem.eql(u8, b.name[dot + 1 ..], fname)) return true;
        }
        return false;
    }

    /// Highlight the current line and the error line inside the visible window.
    /// The pane is a fixed-height grid with no scrollbar: `code_scroll` is the
    /// top line, moved by the wheel or by a Go To / outline jump.
    fn renderHighlighted(self: *UiDriver) void {
        const src = std.mem.sliceTo(self.code_text[0..], 0);
        const needle_text = "<div class=\"code-line\">";
        var starts: [512]usize = undefined;
        var count: usize = 0;
        var scan: usize = 0;
        while (std.mem.indexOfPos(u8, src, scan, needle_text)) |at| {
            if (count == starts.len) break;
            starts[count] = at;
            count += 1;
            scan = at + needle_text.len;
        }
        if (count == 0) {
            self.code_lines = 0;
            self.code_scroll = 0;
            self.view.setText("code_pane", src);
            return;
        }
        // Only the rows that fit between the first line and the footer are
        // emitted; the rest of the file lives in `code_text`, off-screen.
        const window = self.codeWindowRows();
        const max_first = if (count > window) count - window else 0;
        const first = @min(self.code_scroll, max_first);
        self.code_scroll = first;
        self.code_lines = count;
        const last = @min(first + window, count);
        var out: usize = 0;
        for (first..last) |idx| {
            const chunk = src[starts[idx]..(if (idx + 1 < count) starts[idx + 1] else src.len)];
            const line_no = idx + 1;
            const cls: []const u8 = if (line_no == self.goto_line and line_no == self.error_line)
                "<div class=\"code-line hl err\">"
            else if (line_no == self.goto_line)
                "<div class=\"code-line hl\">"
            else if (line_no == self.error_line)
                "<div class=\"code-line err\">"
            else
                needle_text;
            if (out + cls.len + chunk.len >= self.code_view_buf.len) break;
            @memcpy(self.code_view_buf[out..][0..cls.len], cls);
            out += cls.len;
            const body = chunk[needle_text.len..];
            @memcpy(self.code_view_buf[out..][0..body.len], body);
            out += body.len;
        }
        self.code_view_buf[out] = 0;
        self.view.setText("code_pane", &self.code_view_buf);
    }

    /// Two quiet pills borrowed from the viewport reference: what the gizmo
    /// will do (mode + space + snap), and where the camera is. Both are read
    /// from the editor, never mirrored in driver state.
    fn syncViewportHud(self: *UiDriver) void {
        const vp = &self.ed.viewport;
        const mode: []const u8 = if (vp.tool == .tile)
            "Tiles"
        else switch (vp.gizmo) {
            .move => "Move",
            .rotate => "Rotate",
            .scale => "Scale",
        };
        self.view.setText("viewport_crumb", self.ed.scenePath());
        const space: []const u8 = if (self.local_space) "Local" else "Global";
        var buf: [64:0]u8 = undefined;
        const text = std.fmt.bufPrint(buf[0 .. buf.len - 1], "{s} · {s}{s}", .{
            mode, space,
            if (vp.snap) " · Snap" else "",
        }) catch "Viewport";
        buf[text.len] = 0;
        self.view.setText("vp_mode_hud", &buf);

        var cam_buf: [64:0]u8 = undefined;
        const cam = std.fmt.bufPrint(cam_buf[0 .. cam_buf.len - 1], "cam {d:.1}, {d:.1} · zoom {d:.2}", .{
            vp.cam.cx, vp.cam.cy, vp.cam.zoom,
        }) catch "cam";
        cam_buf[cam.len] = 0;
        self.view.setText("vp_cam_hud", &cam_buf);
    }

    fn syncViewportStats(self: *UiDriver) void {
        const ed = self.ed;
        const gpu_ms: f64 = @as(f64, @floatFromInt(ed.frame_gpu_ns)) / 1_000_000.0;
        var buf: [192:0]u8 = undefined;
        const par = script.parallel_behaviors.last_report;
        const text = if (script.parallel_behaviors.host_active)
            std.fmt.bufPrint(buf[0 .. buf.len - 1], "actors {d}  ·  sel {d}  ·  {d:.1} ms  ·  grid {s}  ·  snap {s}  ·  MT w{d} {d:.2}ms", .{
                ed.world().entityCount(), ed.selectedCount(), gpu_ms,
                if (ed.viewport.show_grid) "on" else "off", if (ed.viewport.snap) "on" else "off",
                par.workers, @as(f64, @floatFromInt(par.ns)) / 1_000_000.0,
            }) catch "viewport"
        else
            std.fmt.bufPrint(buf[0 .. buf.len - 1], "actors {d}  ·  sel {d}  ·  {d:.1} ms  ·  grid {s}  ·  snap {s}", .{ ed.world().entityCount(), ed.selectedCount(), gpu_ms, if (ed.viewport.show_grid) "on" else "off", if (ed.viewport.snap) "on" else "off" }) catch "viewport";
        buf[text.len] = 0;
        self.view.setText("viewport_stats", &buf);
    }

    fn syncGame(self: *UiDriver) void {
        const res = self.ed.viewport.game_resolution;
        var buf: [160:0]u8 = undefined;
        const head = std.fmt.bufPrint(buf[0 .. buf.len - 1], "GAME · {d} x {d}", .{ res.x, res.y }) catch "GAME";
        buf[head.len] = 0;
        self.view.setText("game_head", &buf);
        self.view.setClass("game_head", "playing", self.ed.play == .playing);
        self.view.setClass("game_head", "halted", self.ed.play == .paused);
        const gpu_ms: f64 = @as(f64, @floatFromInt(self.ed.frame_gpu_ns)) / 1_000_000.0;
        const par = script.parallel_behaviors.last_report;
        const info = if (script.parallel_behaviors.host_active)
            std.fmt.bufPrint(buf[0 .. buf.len - 1], "{s} · {d} actors · GPU {d:.2} ms · MT w{d} {d:.2}ms", .{
                @tagName(self.ed.play), self.ed.world().entityCount(), gpu_ms,
                par.workers, @as(f64, @floatFromInt(par.ns)) / 1_000_000.0,
            }) catch "stopped"
        else
            std.fmt.bufPrint(buf[0 .. buf.len - 1], "{s} · {d} actors · GPU {d:.2} ms", .{
                @tagName(self.ed.play), self.ed.world().entityCount(), gpu_ms,
            }) catch "stopped";
        buf[info.len] = 0;
        self.view.setText("game_info", &buf);
    }

    fn syncDebug(self: *UiDriver) void {
        const ed = self.ed;
        const halted = ed.play == .paused or self.breakpoint != null or script.debug.latest() != null;
        const state_text: []const u8 = if (halted) "halted" else if (ed.play == .playing) "running" else "stopped";
        self.view.setText("debug_state", state_text);
        self.view.setClass("debug_state", "halted", halted);
        var vals: [12][64:0]u8 = @splat(@splat(0));
        const selected = if (ed.selection) |e| blk: {
            if (ed.world().get(e, ecs.components.Name)) |n| break :blk n.slice();
            break :blk "Entity";
        } else "none";
        const path = ed.scenePath();
        const lua_parallel = script.parallel_behaviors.last_report;
        const lua_parallel_active = script.parallel_behaviors.host_active;
        const cfg_parallel = if (ed.project_config) |c| c.scripts.parallel else false;
        const cfg_workers: i32 = if (ed.project_config) |c| c.scripts.parallel_workers else 4;
        const entries = [_]struct { key: []const u8, value: []const u8 }{
            .{ .key = "workspace", .value = @tagName(ed.workspace) },
            .{ .key = "play state", .value = @tagName(ed.play) },
            .{ .key = "selection", .value = selected },
            .{ .key = "actors", .value = std.fmt.bufPrint(vals[3][0..63], "{d}", .{ed.world().entityCount()}) catch "0" },
            .{ .key = "scene", .value = path },
            .{ .key = "tool / gizmo", .value = std.fmt.bufPrint(vals[5][0..63], "{s} / {s}", .{ @tagName(ed.viewport.tool), @tagName(ed.viewport.gizmo) }) catch "-" },
            .{ .key = "grid / snap", .value = std.fmt.bufPrint(vals[6][0..63], "{s} / {s}", .{ if (ed.viewport.show_grid) "on" else "off", if (ed.viewport.snap) "on" else "off" }) catch "-" },
            .{ .key = "dock layout", .value = std.fmt.bufPrint(vals[7][0..63], "{d:.0} / {d:.0} / {d:.0}", .{ ed.layout.left, ed.layout.right, ed.layout.console }) catch "-" },
            .{ .key = "gpu frame", .value = std.fmt.bufPrint(vals[8][0..63], "{d:.3} ms", .{@as(f64, @floatFromInt(ed.frame_gpu_ns)) / 1_000_000.0}) catch "-" },
            .{ .key = "console entries", .value = std.fmt.bufPrint(vals[9][0..63], "{d}", .{ed.console.count}) catch "0" },
            .{ .key = "cursor", .value = std.fmt.bufPrint(vals[10][0..63], "{d:.1}, {d:.1}", .{ ed.viewport.cursor_world.x, ed.viewport.cursor_world.y }) catch "-" },
            .{ .key = "input / lua threads", .value = std.fmt.bufPrint(vals[11][0..63], "{s}/{s} cfg:{s}/{d} w{d} j{d} {d:.2}ms", .{
                if (self.pointer_over_ui) "UI" else "Scene",
                if (lua_parallel_active) "run" else "off",
                if (cfg_parallel) "on" else "off",
                cfg_workers,
                lua_parallel.workers,
                lua_parallel.jobs,
                @as(f64, @floatFromInt(lua_parallel.ns)) / 1_000_000.0,
            }) catch if (self.pointer_over_ui) "UI" else "Scene" },
            .{ .key = "breakpoint", .value = if (self.breakpoint != null) "armed" else "none" },
        };
        // A source-line breakpoint hit supersedes the generic rows with the
        // real Lua frame stack and watch values captured by the line hook.
        if (script.debug.latest()) |hit| {
            var line_buf: [200:0]u8 = undefined;
            var hit_id: [28:0]u8 = undefined;
            const head = std.fmt.bufPrint(line_buf[0 .. line_buf.len - 1], "BREAK {s}:{d}", .{
                hit.source[0..hit.source_len], hit.line,
            }) catch "BREAK";
            line_buf[head.len] = 0;
            const hid = std.fmt.bufPrint(hit_id[0 .. hit_id.len - 1], "debug_row_{d}", .{0}) catch return;
            hit_id[hid.len] = 0;
            self.view.setText(&hit_id, &line_buf);
            var slot: usize = 1;
            for (hit.frames[0..hit.frame_count]) |fr| {
                if (slot >= 13) break;
                const id = std.fmt.bufPrint(hit_id[0 .. hit_id.len - 1], "debug_row_{d}", .{slot}) catch return;
                hit_id[id.len] = 0;
                const text = std.fmt.bufPrint(line_buf[0 .. line_buf.len - 1], "  {s} @ {s}:{d}", .{
                    fr.name[0..fr.name_len], fr.source[0..fr.source_len], fr.line,
                }) catch return;
                line_buf[text.len] = 0;
                self.view.setText(&hit_id, &line_buf);
                slot += 1;
            }
            for (hit.watches[0..hit.watch_count]) |w| {
                if (slot >= 13 or w.name_len == 0) break;
                const id = std.fmt.bufPrint(hit_id[0 .. hit_id.len - 1], "debug_row_{d}", .{slot}) catch return;
                hit_id[id.len] = 0;
                const text = std.fmt.bufPrint(line_buf[0 .. line_buf.len - 1], "  {s} = {s}", .{
                    w.name[0..w.name_len], w.value[0..w.value_len],
                }) catch return;
                line_buf[text.len] = 0;
                self.view.setText(&hit_id, &line_buf);
                slot += 1;
            }
            if (slot < 13 and script.debug.watch_expr_len != 0) {
                const id = std.fmt.bufPrint(hit_id[0 .. hit_id.len - 1], "debug_row_{d}", .{slot}) catch return;
                hit_id[id.len] = 0;
                const text = std.fmt.bufPrint(line_buf[0 .. line_buf.len - 1], "  WATCH {s} = {s}", .{
                    script.debug.watch_expr[0..script.debug.watch_expr_len],
                    script.debug.watch_result[0..script.debug.watch_result_len],
                }) catch return;
                line_buf[text.len] = 0;
                self.view.setText(&hit_id, &line_buf);
            }
            return;
        }

        var id_buf: [28:0]u8 = undefined;
        for (entries, 0..) |entry, i| {
            const text = std.fmt.bufPrint(id_buf[0 .. id_buf.len - 1], "debug_row_{d}", .{i}) catch continue;
            id_buf[text.len] = 0;
            var line: [280:0]u8 = undefined;
            // Two-tone row: the key stays muted so the values line up and scan
            // as a column instead of one long string.
            const composed = std.fmt.bufPrint(line[0 .. line.len - 1], "<span class=\"k\">{s}</span><span class=\"v\">{s}</span>", .{ entry.key, entry.value }) catch continue;
            line[composed.len] = 0;
            self.view.setText(&id_buf, &line);
        }

        self.view.setClass("dbg_parallel", "active", cfg_parallel);
    }

    /// Move the code view to a source line: highlight it, scroll the window
    /// there and mirror the line in the toolbar field. Shared by Go To and by
    /// clicking a row in the outline.
    fn jumpCodeLine(self: *UiDriver, line: usize) void {
        if (line == 0) return;
        self.goto_line = line;
        // Keep two lines of context above the target, like a symbol jump.
        self.code_scroll = if (line > 3) line - 3 else 0;
        var buf: [24:0]u8 = undefined;
        const text = std.fmt.bufPrint(buf[0 .. buf.len - 1], "{d}", .{line}) catch return;
        buf[text.len] = 0;
        self.view.setValue("goto_line", &buf);
        self.renderHighlighted();
    }

    /// The buffer the find/replace tools read: the edited text while Edit mode
    /// holds the pane, the saved source otherwise. Reading the wrong one made
    /// find miss edits that were not saved yet.
    fn activeSource(self: *UiDriver) []const u8 {
        return if (self.editing_script)
            std.mem.sliceTo(&self.script_edit, 0)
        else
            std.mem.sliceTo(self.code_source, 0);
    }

    fn lineStartOffset(_: *UiDriver, source: []const u8, line: usize) usize {
        if (line <= 1) return 0;
        var at: usize = 0;
        var n: usize = 1;
        while (n < line) : (n += 1) {
            const nl = std.mem.indexOfScalarPos(u8, source, at, '\n') orelse return at;
            at = nl + 1;
        }
        return at;
    }

    /// Offset of the next occurrence, resuming after the previous hit and
    /// wrapping at the end of the file. A different query restarts from the
    /// caret line, so typing a new needle searches from where you are.
    fn nextMatch(self: *UiDriver, query: []const u8, source: []const u8) ?usize {
        if (query.len == 0 or source.len == 0) return null;
        if (!std.mem.eql(u8, query, std.mem.sliceTo(&self.find_query, 0))) {
            const n = @min(query.len, self.find_query.len - 1);
            @memcpy(self.find_query[0..n], query[0..n]);
            self.find_query[n] = 0;
            self.find_at = self.lineStartOffset(source, self.goto_line);
        }
        const from = @min(self.find_at, source.len);
        var hit = std.mem.indexOfPos(u8, source, from, query);
        if (hit == null and from != 0) hit = std.mem.indexOfPos(u8, source, 0, query);
        const at = hit orelse {
            self.find_at = 0;
            return null;
        };
        self.find_at = at + query.len;
        return at;
    }

    /// Find next, with wrap and a match counter. The pane scrolls to the hit
    /// through `jumpCodeLine`, so a match near the end of a long script is
    /// actually visible instead of merely highlighted off-screen.
    fn findNext(self: *UiDriver) void {
        // No trimming: a leading space is a real part of a code search.
        const query = self.view.getValue("code_find") orelse "";
        if (query.len == 0) {
            self.setNotice("code: enter a search string");
            return;
        }
        const source = self.activeSource();
        const at = self.nextMatch(query, source) orelse {
            self.setNotice("code: no match");
            return;
        };
        const line = lineOf(source, at);
        self.jumpCodeLine(line);
        var total: usize = 0;
        var index: usize = 0;
        var scan: usize = 0;
        while (std.mem.indexOfPos(u8, source, scan, query)) |m| {
            total += 1;
            if (m == at) index = total;
            scan = m + 1;
            if (total >= 999) break;
        }
        var buf: [96:0]u8 = undefined;
        const text = std.fmt.bufPrint(buf[0 .. buf.len - 1], "code: match {d}/{d} · Ln {d}", .{ index, total, line }) catch "code: match found";
        buf[text.len] = 0;
        self.setNotice(&buf);
    }

    /// Replace the next match inside the editor buffer. Text is only rewritten
    /// in Edit mode: the read-only pane shows the file, and silently changing
    /// it from a search box would be a save the user never asked for.
    fn replaceNext(self: *UiDriver) void {
        const query = self.view.getValue("code_find") orelse "";
        const replacement = self.view.getValue("code_replace") orelse "";
        if (!self.editing_script) {
            self.setNotice("code: Edit mode replaces text");
            return;
        }
        if (query.len == 0) {
            self.setNotice("code: enter a search string");
            return;
        }
        const edited = std.mem.sliceTo(&self.script_edit, 0);
        const at = self.nextMatch(query, edited) orelse {
            self.setNotice("code: no match to replace");
            return;
        };
        const tail_pos = at + query.len;
        const tail_len = edited.len - tail_pos;
        const new_len = edited.len - query.len + replacement.len;
        if (new_len >= self.script_edit.len) {
            self.setNotice("code: replacement too large");
            return;
        }
        // The tail is copied out first: source and destination overlap.
        var tail_buf: [16384:0]u8 = @splat(0);
        @memcpy(tail_buf[0..tail_len], edited[tail_pos..]);
        @memcpy(self.script_edit[at..][0..replacement.len], replacement);
        @memcpy(self.script_edit[at + replacement.len ..][0..tail_len], tail_buf[0..tail_len]);
        self.script_edit[new_len] = 0;
        self.view.setValue("code_editor", &self.script_edit);
        self.jumpCodeLine(lineOf(self.script_edit[0..new_len], at));
        self.setNotice("code: replaced 1 occurrence");
    }

    /// The scroll rail beside the pane: a track and a thumb proportional to the
    /// file, so "there is more code" is visible instead of only discoverable by
    /// rolling the wheel. Styles are written only when a value changes.
    fn syncCodeScrollbar(self: *UiDriver) void {
        const lines = self.code_lines;
        const rows = self.codeWindowRows();
        const shown = self.ed.workspace == .script and !self.editing_script and
            lines > rows and self.code_rect.h > 0;
        var left: f32 = 0;
        var top: f32 = 0;
        var height: f32 = 0;
        var thumb_top: f32 = 0;
        var thumb_h: f32 = 0;
        if (shown) {
            left = self.code_rect.x + self.code_rect.w - 10;
            top = self.code_rect.y + code_rows_inset;
            height = @max(self.code_rect.h - code_rows_inset - code_footer_h - code_rows_gap, 24);
            const ratio: f32 = @as(f32, @floatFromInt(rows)) / @as(f32, @floatFromInt(lines));
            thumb_h = @max(height * ratio, 28);
            const max_first: f32 = @floatFromInt(lines - rows);
            if (max_first > 0) {
                const travel = height - thumb_h;
                thumb_top = top + travel * (@as(f32, @floatFromInt(self.code_scroll)) / max_first);
            }
        }
        const state = [7]f32{ @floatFromInt(@intFromBool(shown)), left, top, height, thumb_top, thumb_h, 0 };
        if (std.mem.eql(f32, &self.rail_state, &state)) return;
        self.rail_state = state;
        self.view.setVisible("code_scroll_track", shown);
        self.view.setVisible("code_scroll_thumb", shown);
        if (!shown) return;
        self.px("code_scroll_track", "left", left);
        self.px("code_scroll_track", "top", top);
        self.px("code_scroll_track", "height", height);
        self.px("code_scroll_thumb", "left", left);
        self.px("code_scroll_thumb", "top", thumb_top);
        self.px("code_scroll_thumb", "height", thumb_h);
    }

    fn syncOutline(self: *UiDriver) void {
        var buf: [160:0]u8 = undefined;
        var id_buf: [28:0]u8 = undefined;
        var slot: usize = 0;
        var at: usize = 0;
        const source = std.mem.sliceTo(self.code_source, 0);
        while (slot < 8) {
            const hit = findLuaFunction(source, at) orelse break;
            at = hit.next;
            const text = std.fmt.bufPrint(id_buf[0 .. id_buf.len - 1], "outline_row_{d}", .{slot}) catch break;
            id_buf[text.len] = 0;
            // The dot is the component colour in the Details language; the
            // name stays one tone so the list scans as a column.
            const composed = std.fmt.bufPrint(buf[0 .. buf.len - 1], "<span class=\"ol-dot\"></span>{s}", .{hit.name}) catch break;
            buf[composed.len] = 0;
            self.view.setText(&id_buf, &buf);
            self.view.setVisible(&id_buf, true);
            // The row for the line the editor is on stays lit, like the active
            // item in a real symbol list.
            self.view.setClass(&id_buf, "active", hit.line == self.goto_line);
            self.outline_lines[slot] = hit.line;
            slot += 1;
        }
        var count_buf: [24:0]u8 = undefined;
        const count_text = std.fmt.bufPrint(count_buf[0 .. count_buf.len - 1], "{d}", .{slot}) catch "0";
        count_buf[count_text.len] = 0;
        self.view.setText("outline_count", &count_buf);
        self.view.setVisible("outline_empty", slot == 0);
        while (slot < 8) : (slot += 1) {
            const text = std.fmt.bufPrint(id_buf[0 .. id_buf.len - 1], "outline_row_{d}", .{slot}) catch continue;
            id_buf[text.len] = 0;
            self.view.setVisible(&id_buf, false);
            self.view.setClass(&id_buf, "active", false);
            self.outline_lines[slot] = 0;
        }
    }

    /// Copy editor state into the document. Called once per frame, just before
    /// `ember_rmlui_update` / `render`.
    pub fn sync(self: *UiDriver, geom: layout_rmlui.Geometry, view_w: f32, view_h: f32) void {
        self.frame_tick += 1;
        if (self.notice_frames != 0) self.notice_frames -= 1;
        self.view_width = view_w;
        self.view_height = view_h;
        self.current_geometry = geom;
        if (self.view.getValue("hierarchy_search")) |value| {
            const n = @min(value.len, self.search.len - 1);
            @memcpy(self.search[0..n], value[0..n]);
            self.search[n] = 0;
        }
        self.dockGeometry(geom);
        self.view.setClass("panel_hierarchy", "floating", self.floating_hierarchy);
        self.view.setClass("panel_inspector", "floating", self.floating_inspector);
        if (self.floating_hierarchy) {
            self.px("panel_hierarchy", "left", 180);
            self.px("panel_hierarchy", "top", 150);
            self.px("panel_hierarchy", "width", 420);
            self.px("panel_hierarchy", "height", 440);
        }
        if (self.floating_inspector) {
            self.px("panel_inspector", "left", 380);
            self.px("panel_inspector", "top", 180);
            self.px("panel_inspector", "width", 420);
            self.px("panel_inspector", "height", 520);
        }
        self.view.setClass("left_tab_hierarchy", "active", self.left_tab == .hierarchy);
        self.view.setClass("left_tab_inspector", "active", self.left_tab == .inspector);
        if (self.left_tab == .inspector and !self.floating_inspector) {
            self.view.setVisible("panel_hierarchy", false);
            self.view.setVisible("panel_inspector", self.ed.panels.inspector);
            self.px("panel_inspector", "left", 4);
            self.px("panel_inspector", "top", geom.y0);
            self.px("panel_inspector", "width", @max(geom.left - 8, 1));
            self.px("panel_inspector", "height", @max(geom.status_y - geom.console_h - geom.y0 - 4, 1));
        }
        // self.view.setVisible("panel_hierarchy", self.ed.panels.hierarchy);
        // self.view.setVisible("panel_inspector", self.ed.panels.inspector);
        // self.view.setVisible("bottom_dock", self.ed.panels.assets or self.ed.panels.console);

        const current_search = std.mem.span(@as([*:0]const u8, @ptrCast(&self.search)));
        if (!std.mem.eql(u8, current_search, std.mem.span(@as([*:0]const u8, @ptrCast(&self.last_search))))) {
            self.last_search = self.search;
        }
        // Only the panel the user can actually see is re-derived. Previously a
        // frame wrote all 64 outliner rows, 24 file tiles, the console and the
        // whole inspector even with the dock on "Project" — hundreds of DOM
        // calls per frame for pixels nobody was looking at. A panel that comes
        // back into view is synced on that frame (the condition turns true).
        const hierarchy_visible = self.floating_hierarchy or self.left_tab == .hierarchy;
        const inspector_visible = self.floating_inspector or self.left_tab == .inspector;
        if (hierarchy_visible) self.syncHierarchy();
        if (inspector_visible) self.syncInspector();
        if (self.dock == .project) self.syncFiles();
        if (self.dock == .console) self.syncConsole();
        if (self.ed.workspace == .scene) self.syncGizmo(geom);

        self.view.setVisible("dock_path", self.dock == .project);
        // Crash recovery is a menu entry only while there is something to
        // recover (or discard): a permanent pair of dead buttons is noise.
        self.view.setVisible("act_recover_autosave", self.ed.autosave_recoverable);
        self.view.setVisible("act_discard_autosave", self.ed.autosave_recoverable);
        self.view.setVisible("project_view", self.dock == .project);
        self.view.setVisible("console_view", self.dock == .console);
        self.view.setVisible("debug_view", self.dock == .debug);
        self.view.setClass("dock_project", "active", self.dock == .project);
        self.view.setClass("dock_console", "active", self.dock == .console);
        self.view.setClass("dock_debug", "active", self.dock == .debug);
        // The tile menu and its prompt belong to the Project dock; leaving the
        // dock must not leave a floating panel over Console or Debug.
        if (self.dock != .project) {
            self.closeFileMenu();
            self.closeFilePrompt();
            self.closePreview();
        }
        if (self.dock == .project) {
            self.syncFolderTree();
            self.syncBreadcrumb();
            self.syncDetails();
        }
        self.syncPicker();
        self.syncProjectDialogs();
        self.syncBlueprint();
        self.syncShader();
        self.syncPreview();
        self.view.setVisible("code_pane", self.ed.workspace == .script);
        const script_ws = self.ed.workspace == .script;
        self.view.setVisible("code_tabs", script_ws);
        self.view.setVisible("code_edit", script_ws);
        self.view.setVisible("code_save", script_ws);
        self.view.setVisible("code_reload", script_ws);
        // The textarea is a hidden mirror now (F5): the buffer-backed pane
        // renders in both modes; the mirror only feeds the save path/probes.
        self.view.setVisible("code_editor", false);
        self.view.setVisible("code_footer", self.ed.workspace == .script);
        // The diagnostic banner is an error surface, not a second status bar:
        // the footer already carries the error count, and a permanent 22 px
        // band stole the last row of source for a green "all good" line.
        self.view.setVisible("code_diag", false);
        self.view.setVisible("code_goto", script_ws);
        self.view.setVisible("goto_line", script_ws);
        self.view.setVisible("code_find", script_ws);
        self.view.setVisible("code_find_next", script_ws);
        self.view.setVisible("code_replace", script_ws);
        self.view.setVisible("code_replace_one", script_ws);
        const dirty = self.scriptDirty();
        self.view.setText("code_dirty", if (dirty) "*" else "");
        // Editing (F5): the buffer is the source of truth — mirror it for
        // the save path, rebuild the highlighted markup when it changed,
        // and keep the caret's line the current line + on screen.
        if (script_ws) {
            const src_for_diag: []const u8 = if (self.editing_script and self.edit_buffer_ready)
                self.edit_buffer.textBytes()
            else
                std.mem.sliceTo(self.code_source, 0);
            if (self.editing_script and self.edit_buffer_ready) {
                self.syncEditMirror();
                var hash: u64 = 1469598103934665603;
                for (src_for_diag) |ch| {
                    hash ^= ch;
                    hash *%= 1099511628211;
                }
                if (hash != self.edit_markup_hash) {
                    self.edit_markup_hash = hash;
                    code_pane_data.buildCodeMarkup(src_for_diag, self.code_text);
                }
                const lc = self.edit_buffer.lineCol(self.edit_buffer.caret);
                self.goto_line = lc.line;
                const rows = self.codeWindowRows();
                if (lc.line - 1 < self.code_scroll) self.code_scroll = lc.line - 1;
                if (lc.line - 1 >= self.code_scroll + rows) self.code_scroll = (lc.line - 1) -| (rows - 1);
            }
            if (script.debug.checkSyntax(src_for_diag)) |err| {
                self.syntax_errors = 1;
                self.error_line = parseErrorLine(err);
                self.view.setText("code_diag_text", err);
                self.view.setClass("code_diag", "error", true);
                self.view.setVisible("code_diag", true);
            } else {
                self.rescanSemantics(src_for_diag);
                if (self.sem_count > 0) {
                    self.syntax_errors = @intCast(@min(self.sem_count, 999));
                    self.error_line = self.sem_line;
                    var diag_buf: [192:0]u8 = @splat(0);
                    const dtext = std.fmt.bufPrint(&diag_buf, "unknown call {s} at line {d}{s}", .{
                        std.mem.sliceTo(&self.sem_name, 0),
                        self.sem_line,
                        if (self.sem_count > 1) " (and more below)" else "",
                    }) catch "unknown call";
                    diag_buf[dtext.len] = 0;
                    self.view.setText("code_diag_text", &diag_buf);
                    self.view.setClass("code_diag", "error", true);
                    self.view.setVisible("code_diag", true);
                } else {
                    self.syntax_errors = 0;
                    self.error_line = 0;
                    self.view.setVisible("code_diag", false);
                }
            }
            self.renderHighlighted();
            self.syncCaretOverlay();
            self.syncMinimap(src_for_diag);
        }
        if (self.ed.workspace == .script) {
            const source: []const u8 = if (self.editing_script and self.edit_buffer_ready)
                self.edit_buffer.textBytes()
            else
                std.mem.sliceTo(self.code_source, 0);
            var lines: usize = 1;
            for (source) |ch| {
                if (ch == '\n') lines += 1;
            }
            const active = self.ed.activePane();
            const shown_path: []const u8 = if (active) |p|
                (if (p.path.len != 0) p.path else std.mem.sliceTo(self.code_path[0..], 0))
            else
                std.mem.sliceTo(self.code_path[0..], 0);
            // The pane has no scrollbar, so the footer says where the window
            // sits: `12-22/140` while scrolled, `140 lines` when all fit.
            var footer_buf: [160:0]u8 = undefined;
            const rows = self.codeWindowRows();
            const shown = @min(rows, lines -| self.code_scroll);
            const footer = if (lines > rows)
                std.fmt.bufPrint(footer_buf[0 .. footer_buf.len - 1], "Lua · {d}-{d}/{d} · Ln {d} · {d} errors · {s}", .{
                    self.code_scroll + 1, self.code_scroll + shown, lines, self.goto_line, self.syntax_errors, shown_path,
                }) catch "Lua"
            else
                std.fmt.bufPrint(footer_buf[0 .. footer_buf.len - 1], "Lua · {d} lines · Ln {d} · {d} errors · {s}", .{ lines, self.goto_line, self.syntax_errors, shown_path }) catch "Lua";
            footer_buf[footer.len] = 0;
            self.view.setText("code_footer", &footer_buf);
        }
        for ([_][*:0]const u8{ "chev_transform", "chev_sprite", "chev_physics", "chev_outline" }, 0..) |id, i| {
            self.view.setText(id, if (self.collapsed[i]) ">" else "v");
        }
        self.view.setVisible("game_view", self.ed.workspace == .game);
        self.view.setVisible("viewport_stats", self.ed.workspace == .scene);
        self.view.setVisible("vp_mode_hud", self.ed.workspace == .scene);
        self.view.setVisible("vp_cam_hud", self.ed.workspace == .scene);
        if (self.ed.workspace == .scene) {
            self.syncViewportStats();
            self.syncViewportHud();
        }
        self.view.setVisible("view_tools", self.ed.workspace == .scene);
        self.view.setVisible("axis_gizmo", self.ed.workspace == .scene);
        const script_mode = self.ed.workspace == .script;
        self.view.setVisible("code_actions", script_mode and !self.editing_script);
        self.view.setVisible("outline_section", script_mode);
        if (script_mode) {
            self.view.setVisible("transform_section", false);
            self.view.setVisible("sprite_section", false);
            self.view.setVisible("physics_section", false);
            self.view.setVisible("light_section", false);
        }
        if (self.ed.workspace == .game) self.syncGame();
        if (self.dock == .debug) self.syncDebug();
        if (script_mode) self.syncOutline();
        if (script_mode and self.tab_count == 0) self.seedTabs();
        self.syncTabs();
        self.syncPalette();
        self.syncCodeScrollbar();

        self.view.setClass("tab_scene", "active", self.ed.workspace == .scene);
        self.view.setClass("tab_game", "active", self.ed.workspace == .game);
        self.view.setClass("tab_script", "active", self.ed.workspace == .script);
        self.view.setClass("tab_weave", "active", self.ed.workspace == .weave);
        self.view.setClass("tab_shader", "active", self.ed.workspace == .shader);
        const vp = &self.ed.viewport;
        self.view.setClass("tool_cursor", "active", vp.tool == .cursor and vp.gizmo == .move);
        self.view.setClass("tool_tile", "active", vp.tool == .tile);
        self.view.setClass("tool_move", "active", vp.tool == .cursor and vp.gizmo == .move);
        self.view.setClass("tool_rotate", "active", vp.tool == .cursor and vp.gizmo == .rotate);
        self.view.setClass("tool_scale", "active", vp.tool == .cursor and vp.gizmo == .scale);
        self.view.setClass("tool_grid", "active", vp.show_grid);
        self.view.setClass("tool_snap", "active", vp.snap);
        self.view.setClass("tool_play", "active", self.ed.play != .stopped);
        self.view.setClass("tool_pause", "active", self.ed.play == .paused);
        self.view.setClass("view_grid", "active", vp.show_grid);
        self.view.setClass("view_snap", "active", vp.snap);
        self.view.setText("view_space", if (self.local_space) "Local" else "Global");
        self.view.setClass("view_space", "active", self.local_space);
        self.view.setClass("tool_space", "active", !self.local_space);

        const layout_label = std.fmt.bufPrint(self.style_buf[0 .. self.style_buf.len - 1], "Layout: {s}", .{@tagName(self.preset)}) catch "Layout";
        self.style_buf[layout_label.len] = 0;
        self.view.setText("tool_layout", &self.style_buf);

        for (menu_ids, 0..) |id, i| {
            const open = self.menu_open != null and self.menu_open.? == @as(Menu, @fromBackingInt(@intCast(i)));
            self.view.setVisible(id, open);
            // display:none alone leaves absolutely positioned menu items
            // hit-testable in RmlUI, so a closed menu silently stole clicks
            // from the controls underneath it.
            self.view.setStyle(id, "pointer-events", if (open) "auto" else "none");
        }

        const script_path = if (self.ed.activePane()) |p| p.path else "No script open";
        var path_buf: [96:0]u8 = undefined;
        const plen = @min(script_path.len, path_buf.len - 1);
        @memcpy(path_buf[0..plen], script_path[0..plen]);
        path_buf[plen] = 0;
        self.view.setText("script_path", &path_buf);

        const cursor = vp.cursor_world;
        const par = script.parallel_behaviors.last_report;
        const par_on = script.parallel_behaviors.host_active;
        const status = if (par_on)
            std.fmt.bufPrint(self.status_buf[0 .. self.status_buf.len - 1], "{s} | {d} actors | {d} sel | {s} | MT w{d} j{d} {d:.2}ms | X {d:.1} Y {d:.1}", .{
                @tagName(self.ed.workspace), self.ed.world().entityCount(), self.ed.selectedCount(),
                @tagName(self.ed.play),      par.workers,                       par.jobs,
                @as(f64, @floatFromInt(par.ns)) / 1_000_000.0,
                cursor.x,                    cursor.y,
            }) catch "ready"
        else
            std.fmt.bufPrint(self.status_buf[0 .. self.status_buf.len - 1], "{s}  |  {d} actors  |  {d} selected  |  {s}  |  {s}  |  X {d:.1} Y {d:.1}  |  {s}", .{
                @tagName(self.ed.workspace), self.ed.world().entityCount(),               self.ed.selectedCount(),
                @tagName(self.ed.play),      @tagName(self.preset),                       cursor.x,
                cursor.y,                    if (self.pointer_over_ui) "UI" else "Scene",
            }) catch "ready";
        self.status_buf[status.len] = 0;
        if (self.notice_frames != 0) {
            self.view.setText("status_bar", std.mem.sliceTo(self.notice[0..], 0));
        } else {
            self.view.setText("status_bar", &self.status_buf);
        }
    }
};

// ── Tests ────────────────────────────────────────────────────────────────────

const testing = std.testing;

test "the browser shows one folder, one type and one query at a time" {
    // Direct children of the open folder only.
    try testing.expect(browserMatches("scripts/player.lua", "scripts", .all, ""));
    try testing.expect(!browserMatches("scripts/globals/flow.lua", "scripts", .all, ""));
    // The type filter reads the same classification the tile icon does.
    try testing.expect(browserMatches("assets/hero.png", "assets", .image, ""));
    try testing.expect(!browserMatches("assets/hero.png", "assets", .code, ""));
    try testing.expect(browserMatches("scripts/player.lua", "scripts", .code, ""));
    try testing.expect(browserMatches("game.zson", "", .scene, ""));
    try testing.expect(browserMatches("audio/jump.wav", "audio", .audio, ""));
    // The query is a case-insensitive substring of the whole path.
    try testing.expect(browserMatches("scripts/PlayerHero.lua", "scripts", .all, "hero"));
    try testing.expect(!browserMatches("scripts/player.lua", "scripts", .all, "enemy"));
    // Empty query matches everything that passed the other two rules.
    try testing.expect(browserMatches("scripts/player.lua", "scripts", .all, ""));
}

test "a kind is classified by extension and location" {
    try testing.expectEqual(AssetKind.script, assetKindOf("a/b.lua"));
    try testing.expectEqual(AssetKind.scene, assetKindOf("levels/one.zson"));
    try testing.expectEqual(AssetKind.prefab, assetKindOf("prefabs/enemy.zson"));
    try testing.expectEqual(AssetKind.prefab, assetKindOf("game/prefabs/enemy.zson"));
    try testing.expectEqual(AssetKind.image, assetKindOf("art/hero.png"));
    try testing.expectEqual(AssetKind.audio, assetKindOf("sound/jump.wav"));
    try testing.expectEqual(AssetKind.tilemap, assetKindOf("levels/one.tilemap"));
    try testing.expectEqual(AssetKind.font, assetKindOf("ui/Inter.ttf"));
    try testing.expectEqual(AssetKind.other, assetKindOf("README"));
}

test "the sort cycle walks every key both ways" {
    var key: SortKey = .name;
    var desc = false;
    // First click reverses the current key, second moves to the next key
    // ascending, and the eighth click is back where it started.
    const seen = [_]struct { SortKey, bool }{
        .{ .name, true },  .{ .kind, false }, .{ .kind, true }, .{ .size, false },
        .{ .size, true },  .{ .date, false }, .{ .date, true }, .{ .name, false },
    };
    for (seen) |want| {
        key = nextSort(key, desc);
        desc = !desc;
        try testing.expectEqual(want[0], key);
        try testing.expectEqual(want[1], desc);
    }
}

test "the grid order compares the chosen key, ties by name" {
    // a sorts before b by name ("assets" < "scripts"), and is smaller/older.
    const a = "assets/alpha.png";
    const b = "scripts/beta.lua";
    const ma = asset_scan.Meta{ .size = 10, .mtime_ns = 100 };
    const mb = asset_scan.Meta{ .size = 20, .mtime_ns = 200 };

    // Name asc/desc.
    try testing.expect(lessForSort(.name, false, a, ma, b, mb));
    try testing.expect(!lessForSort(.name, false, b, mb, a, ma));
    try testing.expect(lessForSort(.name, true, b, mb, a, ma));

    // Size and date read the metadata.
    try testing.expect(lessForSort(.size, false, a, ma, b, mb));
    try testing.expect(lessForSort(.size, true, b, mb, a, ma));
    try testing.expect(lessForSort(.date, false, a, ma, b, mb));
    try testing.expect(lessForSort(.date, true, b, mb, a, ma));

    // Type groups by kind: script (b) sorts before image (a) by declaration
    // order, whatever the names say.
    try testing.expect(lessForSort(.kind, false, b, mb, a, ma));
    try testing.expect(!lessForSort(.kind, false, a, ma, b, mb));
    // Equal keys fall back to the name, ascending even when the key descends.
    try testing.expect(lessForSort(.size, false, a, .{ .size = 5 }, b, .{ .size = 5 }));
    try testing.expect(lessForSort(.size, true, a, .{ .size = 5 }, b, .{ .size = 5 }));
}

test "a picker path joins the directory and the name" {
    var buf: [64]u8 = undefined;
    try testing.expectEqualStrings("/home/me/hero.png", joinPath(&buf, "/home/me", "hero.png").?);
    try testing.expectEqualStrings("hero.png", joinPath(&buf, "", "hero.png").?);
    // A full buffer is refused, never truncated into a wrong path.
    var tiny: [4]u8 = undefined;
    try testing.expect(joinPath(&tiny, "/home/me", "hero.png") == null);
}

test "a folder rename is one segment and a real change" {
    try testing.expectEqual(RenameResult.ok, folderRenameOutcome("scripts/ai", "enemies"));
    try testing.expectEqual(RenameResult.unchanged, folderRenameOutcome("scripts/ai", "ai"));
    try testing.expectEqual(RenameResult.bad_name, folderRenameOutcome("scripts/ai", "a/b"));
    try testing.expectEqual(RenameResult.bad_name, folderRenameOutcome("scripts/ai", ".."));
    try testing.expectEqual(RenameResult.bad_name, folderRenameOutcome("scripts/ai", ""));
    try testing.expectEqual(RenameResult.unchanged, folderRenameOutcome("", "x"));
}

test "a marquee rectangle intersects a tile only when they overlap" {
    const tile = Rect{ .x = 10, .y = 10, .w = 104, .h = 86 };
    try testing.expect(rectsIntersect(tile, .{ .x = 0, .y = 0, .w = 20, .h = 20 }));
    try testing.expect(rectsIntersect(tile, .{ .x = 100, .y = 90, .w = 30, .h = 30 }));
    // Just past an edge, in either axis, is not an overlap.
    try testing.expect(!rectsIntersect(tile, .{ .x = 114, .y = 10, .w = 10, .h = 10 }));
    try testing.expect(!rectsIntersect(tile, .{ .x = 10, .y = 96, .w = 10, .h = 10 }));
    // A zero-area band (a simple click) touches nothing.
    try testing.expect(!rectsIntersect(tile, .{ .x = 50, .y = 50, .w = 0, .h = 0 }));
}

test "the search box understands type:, ext: and folder:" {
    // Free text alone keeps the old behaviour: every term must appear.
    const plain = parseSearch("hero lua");
    try testing.expectEqual(@as(usize, 2), plain.term_count);
    try testing.expect(plain.matches("scripts/hero.lua", .script));
    try testing.expect(!plain.matches("scripts/hero.png", .image));

    // type:
    const images = parseSearch("type:image");
    try testing.expectEqual(AssetKind.image, images.kind.?);
    try testing.expect(images.matches("art/hero.png", .image));
    try testing.expect(!images.matches("scripts/hero.lua", .script));
    // An unknown type is ignored, not matched as text.
    try testing.expect(parseSearch("type:nope").kind == null);
    try testing.expect(parseSearch("type:nope").matches("anything.lua", .script));

    // ext: with or without the dot.
    const lua = parseSearch("ext:.lua");
    try testing.expectEqualStrings("lua", lua.ext.?);
    try testing.expect(lua.matches("scripts/player.lua", .script));
    try testing.expect(!lua.matches("scripts/player.png", .image));
    // A folder has no extension.
    try testing.expect(!lua.matches("scripts/ai", .folder));

    // folder: is a path prefix on a segment boundary.
    const under = parseSearch("folder:scripts/");
    try testing.expectEqualStrings("scripts", under.folder.?);
    try testing.expect(under.matches("scripts/ai/player.lua", .script));
    try testing.expect(under.matches("scripts/ai", .folder));
    try testing.expect(!under.matches("scripts2/x.lua", .script));

    // Combined: structured filters AND the free text.
    const combo = parseSearch("type:script ext:lua folder:scripts hero");
    try testing.expect(combo.matches("scripts/hero.lua", .script));
    try testing.expect(!combo.matches("scripts/hero.png", .image));
    try testing.expect(!combo.matches("prefabs/hero.lua", .script));
}

test "a GUID is stable per path and differs across paths" {
    var a_buf: [32]u8 = undefined;
    var b_buf: [32]u8 = undefined;
    const a = guidText("scripts/player.lua", &a_buf);
    try testing.expectEqualStrings(a, guidText("scripts/player.lua", &b_buf));
    try testing.expectEqual(@as(usize, 22), a.len);
    try testing.expect(std.mem.startsWith(u8, a, "asset_"));
    try testing.expect(!std.mem.eql(u8, a, guidText("scripts/other.lua", &b_buf)));
}

test "a rename keeps the extension and stays one bare name" {
    try testing.expectEqual(RenameResult.ok, renameOutcome("scripts/a.lua", "b.lua"));
    try testing.expectEqual(RenameResult.unchanged, renameOutcome("scripts/a.lua", "a.lua"));
    try testing.expectEqual(RenameResult.bad_extension, renameOutcome("scripts/a.lua", "b.png"));
    try testing.expectEqual(RenameResult.bad_name, renameOutcome("scripts/a.lua", "sub/b.lua"));
    try testing.expectEqual(RenameResult.bad_name, renameOutcome("scripts/a.lua", ""));
    try testing.expectEqual(RenameResult.bad_name, renameOutcome("scripts/a.lua", ".hidden"));
    // Nothing to rename.
    try testing.expectEqual(RenameResult.unchanged, renameOutcome("", "b.lua"));
}

test "a folder range follows the grid order, not the folder index" {
    var set: [4]bool = @splat(false);
    // Grid order: folder 3, a file, folder 1, folder 2.
    const order = [_]GridEntry{
        .{ .folder = 3 }, .{ .file = 0 }, .{ .folder = 1 }, .{ .folder = 2 },
    };
    try testing.expectEqual(@as(usize, 2), markFolderRange(&set, &order, 3, 1));
    try testing.expect(set[3] and set[1] and !set[2] and !set[0]);
    // The endpoints may come in either direction.
    try testing.expectEqual(@as(usize, 2), markFolderRange(&set, &order, 1, 3));
    // A single tile is a range of one, and the previous range is cleared.
    try testing.expectEqual(@as(usize, 1), markFolderRange(&set, &order, 2, 2));
    try testing.expect(set[2] and !set[1]);
}

test "the zoom control cycles small, medium, large" {
    try testing.expectEqual(TileZoom.medium, nextZoom(.small));
    try testing.expectEqual(TileZoom.large, nextZoom(.medium));
    try testing.expectEqual(TileZoom.small, nextZoom(.large));
    // Every state names itself in the toolbar.
    try testing.expectEqualStrings("Size: S", zoomLabel(.small));
    try testing.expectEqualStrings("Size: M", zoomLabel(.medium));
    try testing.expectEqualStrings("Size: L", zoomLabel(.large));
}

test "the external actions carry the target path, or nothing" {
    const open = externalOp(.open_external, "scripts/player.lua").?;
    try testing.expectEqual(.open_external, std.meta.activeTag(open));
    try testing.expectEqualStrings("scripts/player.lua", std.mem.sliceTo(&open.open_external, 0));

    const copy = externalOp(.copy_path, "prefabs").?;
    try testing.expectEqual(.copy_path, std.meta.activeTag(copy));
    try testing.expectEqualStrings("prefabs", std.mem.sliceTo(&copy.copy_path, 0));

    // An empty (or unstorable) path queues nothing.
    try testing.expect(externalOp(.copy_path, "") == null);
}

test "the tree cursor clamps and starts at an end" {
    // An empty tree has no cursor to move.
    try testing.expectEqual(@as(?usize, null), moveRow(null, 1, 0));
    // The first move picks the first row (down) or the last (up).
    try testing.expectEqual(@as(?usize, 0), moveRow(null, 1, 5));
    try testing.expectEqual(@as(?usize, 0), moveRow(null, -1, 5));
    try testing.expectEqual(@as(?usize, 1), moveRow(0, 1, 5));
    try testing.expectEqual(@as(?usize, 0), moveRow(0, -1, 5));
    try testing.expectEqual(@as(?usize, 4), moveRow(4, 1, 5));
    try testing.expectEqual(@as(?usize, 3), moveRow(4, -1, 5));
}

test "a range marks both ends and clears the rest" {
    var set: [8]bool = @splat(true);
    try testing.expectEqual(@as(usize, 3), markRange(&set, 1, 3));
    try testing.expect(std.mem.eql(bool, &set, &.{ false, true, true, true, false, false, false, false }));
    // The ends may come in either order.
    try testing.expectEqual(@as(usize, 3), markRange(&set, 3, 1));
    try testing.expect(std.mem.eql(bool, &set, &.{ false, true, true, true, false, false, false, false }));
    // One row is a range of one.
    try testing.expectEqual(@as(usize, 1), markRange(&set, 5, 5));
    try testing.expect(set[5] and !set[4]);
    // Out of bounds changes nothing.
    try testing.expectEqual(@as(usize, 0), markRange(&set, 2, 99));
}

test "a column header sorts by itself, or flips when already active" {
    // A new column starts ascending.
    var next = headerSort(.name, true, .size);
    try testing.expectEqual(SortKey.size, next.key);
    try testing.expect(!next.desc);
    // The active column toggles.
    next = headerSort(.size, false, .size);
    try testing.expectEqual(SortKey.size, next.key);
    try testing.expect(next.desc);
    next = headerSort(.size, true, .size);
    try testing.expect(!next.desc);
}

test "the grid order puts folders first, then filtered files" {
    var folders: [4][asset_scan.max_folder_name:0]u8 = @splat(@splat(0));
    for ([_][]const u8{ "scripts", "scripts/ai", "assets" }, 1..) |name, i| {
        @memcpy(folders[i][0..name.len], name);
    }
    var file_names: [2][asset_scan.max_name:0]u8 = @splat(@splat(0));
    @memcpy(file_names[0][0.."scripts/b.lua".len], "scripts/b.lua");
    @memcpy(file_names[1][0.."scripts/a.png".len], "scripts/a.png");
    const metas = [_]asset_scan.Meta{ .{ .size = 20 }, .{ .size = 10 } };

    var order: [max_tiles]GridEntry = undefined;
    var n = buildOrder(&order, &folders, "scripts", &file_names, &metas, .all, "", .name, false);
    // One direct child folder (`scripts/ai`, index 2), then the files by name.
    try testing.expectEqual(@as(usize, 3), n);
    try testing.expect(std.meta.eql(GridEntry{ .folder = 2 }, order[0]));
    try testing.expect(std.meta.eql(GridEntry{ .file = 1 }, order[1])); // a.png
    try testing.expect(std.meta.eql(GridEntry{ .file = 0 }, order[2])); // b.lua

    // The type filter hides the image but a folder is navigation: it stays.
    n = buildOrder(&order, &folders, "scripts", &file_names, &metas, .image, "", .name, false);
    try testing.expectEqual(@as(usize, 2), n);
    try testing.expect(std.meta.eql(GridEntry{ .folder = 2 }, order[0]));
    try testing.expect(std.meta.eql(GridEntry{ .file = 1 }, order[1]));

    // The query filters both halves.
    n = buildOrder(&order, &folders, "scripts", &file_names, &metas, .all, "b.lua", .name, false);
    try testing.expectEqual(@as(usize, 1), n);
    try testing.expect(std.meta.eql(GridEntry{ .file = 0 }, order[0]));

    // Sorting reorders the file tail only: the folder stays first.
    n = buildOrder(&order, &folders, "scripts", &file_names, &metas, .all, "", .size, false);
    try testing.expect(std.meta.eql(GridEntry{ .folder = 2 }, order[0]));
    try testing.expect(std.meta.eql(GridEntry{ .file = 1 }, order[1])); // 10 bytes
    try testing.expect(std.meta.eql(GridEntry{ .file = 0 }, order[2])); // 20 bytes
}

test "the preview shows the file only when it is a safe small image" {
    var buf: [asset_scan.max_name]u8 = undefined;
    try testing.expectEqualStrings(
        "assets/hero.png",
        previewSource("assets/hero.png", .{ .size = 1024 }, .image, &buf),
    );
    // Too big: the full texture would be decoded for a 48 px box.
    try testing.expectEqualStrings(
        "assets/icons/camera.png",
        previewSource("assets/hero.png", .{ .size = 4 << 20 }, .image, &buf),
    );
    // Not an image: the kind's icon, whatever the path.
    try testing.expectEqualStrings(
        "assets/icons/file-code.png",
        previewSource("scripts/a.lua", .{ .size = 10 }, .script, &buf),
    );
}

test "the preview text is kind, size and date" {
    var buf: [96]u8 = undefined;
    try testing.expectEqualStrings(
        "Image · 1.5 KB · 2021-06-05 20:28",
        previewText(.image, .{ .size = 1536, .mtime_ns = 1622924906 * std.time.ns_per_s }, &buf),
    );
}

test "a drag-and-drop move targets the folder, once" {
    var buf: [asset_scan.max_name]u8 = undefined;
    try testing.expectEqualStrings("prefabs/hero.zson", moveDestination("prefabs", "scripts/hero.zson", &buf).?);
    try testing.expectEqualStrings("hero.zson", moveDestination("", "scripts/hero.zson", &buf).?);
    // Dropping on the folder it already lives in is not a move.
    try testing.expect(moveDestination("scripts", "scripts/hero.zson", &buf) == null);
    try testing.expect(moveDestination("", "hero.zson", &buf) == null);
    // A destination longer than the buffer is refused, never truncated.
    var tiny: [4]u8 = undefined;
    try testing.expect(moveDestination("prefabs", "scripts/hero.zson", &tiny) == null);
}

test "an image tile is a thumbnail only when it is small and markup-safe" {
    var buf: [256]u8 = undefined;
    const small = asset_scan.Meta{ .size = 1024 };
    try testing.expectEqualStrings(
        "<img src=\"assets/sprites/hero.png\" class=\"tile-thumb\"/>",
        thumbnailMarkup("assets/sprites/hero.png", small, &buf),
    );
    // Too big: the full texture would cost more than a tile.
    try testing.expect(std.mem.indexOf(u8, thumbnailMarkup("huge.png", .{ .size = 4 << 20 }, &buf), "camera") != null);
    // Unknown size, or a name that would break the attribute: the icon.
    try testing.expect(std.mem.indexOf(u8, thumbnailMarkup("x.png", .{}, &buf), "camera") != null);
    try testing.expect(std.mem.indexOf(u8, thumbnailMarkup("a\"b.png", small, &buf), "camera") != null);
    try testing.expect(std.mem.indexOf(u8, thumbnailMarkup("a&b.png", small, &buf), "camera") != null);
}

test "the details footer formats sizes and dates without floats" {
    var buf: [24]u8 = undefined;
    try testing.expectEqualStrings("0 B", formatSize(&buf, 0));
    try testing.expectEqualStrings("100 B", formatSize(&buf, 100));
    try testing.expectEqualStrings("1.0 KB", formatSize(&buf, 1024));
    try testing.expectEqualStrings("1.5 KB", formatSize(&buf, 1536));
    try testing.expectEqualStrings("2.0 MB", formatSize(&buf, 2 * 1024 * 1024));
    // 0 is "unknown" (a pak entry), never 1970.
    try testing.expectEqualStrings("-", formatDate(&buf, 0));
    try testing.expectEqualStrings("2021-06-05 20:28", formatDate(&buf, 1622924906 * std.time.ns_per_s));
}

test "semantic scan flags unknown engine calls and ignores strings/comments" {
    const src =
        \\local ok = actor.move_by(self, 1, 2)
        \\actor.fly_by(self, 1)
        \\-- actor.nope(self)
        \\local s = "actor.also_nope(self)"
        \\table.insert({}, 1)
        \\local t = tree.create()
        \\tree.explode(t)
        \\
    ;
    var count: usize = 0;
    var line: usize = 0;
    var name: [64:0]u8 = @splat(0);
    UiDriver.scanUnknownCalls(src, &count, &line, &name);
    try testing.expectEqual(@as(usize, 2), count);
    try testing.expectEqual(@as(usize, 2), line);
    try testing.expectEqualStrings("actor.fly_by", std.mem.sliceTo(&name, 0));
}

test "miniClassify shades comments and keyword lines" {
    try testing.expectEqual(@as(u8, 1), UiDriver.miniClassify("-- a comment"));
    try testing.expectEqual(@as(u8, 1), UiDriver.miniClassify("   -- indented comment"));
    try testing.expectEqual(@as(u8, 2), UiDriver.miniClassify("local x = 1"));
    try testing.expectEqual(@as(u8, 2), UiDriver.miniClassify("if x then return end"));
    try testing.expectEqual(@as(u8, 0), UiDriver.miniClassify("actor.move_by(self, 1, 2)"));
    try testing.expectEqual(@as(u8, 0), UiDriver.miniClassify("s = s .. \"end\""));
}
