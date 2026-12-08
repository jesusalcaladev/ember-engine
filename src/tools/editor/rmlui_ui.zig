//! `ember.ui` — typed facade over the RmlUI C ABI, editor side.
//!
//! The editor never names `Rml::*`; it asks this module for an element by id
//! and writes text/visibility through typed methods. This is the one place a
//! raw C ABI call is allowed in the editor's RMLUI chrome path.

const std = @import("std");

pub const Context = opaque {};
pub const Document = u64;
pub const Element = u64;

extern fn ember_rmlui_update(ctx: ?*Context, dt: f32) void;
extern fn ember_rmlui_element_at(ctx: ?*Context, x: c_int, y: c_int) ?[*:0]const u8;
extern fn ember_rmlui_element(ctx: ?*Context, doc: Document, id: [*:0]const u8) Element;
extern fn ember_rmlui_release(el: Element) void;
extern fn ember_rmlui_set_style(ctx: ?*Context, el: Element, prop: [*:0]const u8, value: [*:0]const u8) void;
extern fn ember_rmlui_get_value(ctx: ?*Context, el: Element) ?[*:0]const u8;
extern fn ember_rmlui_set_value(ctx: ?*Context, el: Element, value: [*:0]const u8) void;
extern fn ember_rmlui_get_text(ctx: ?*Context, el: Element) ?[*:0]const u8;
extern fn ember_rmlui_set_text(ctx: ?*Context, el: Element, text: [*:0]const u8) void;
extern fn ember_rmlui_text_by_id(ctx: ?*Context, doc: Document, id: [*:0]const u8, text: [*:0]const u8) c_int;
extern fn ember_rmlui_value_by_id(ctx: ?*Context, doc: Document, id: [*:0]const u8, value: [*:0]const u8) c_int;
extern fn ember_rmlui_class_by_id(ctx: ?*Context, doc: Document, id: [*:0]const u8, class: [*:0]const u8, on: c_int) c_int;
extern fn ember_rmlui_visible_by_id(ctx: ?*Context, doc: Document, id: [*:0]const u8, visible: c_int) c_int;
extern fn ember_rmlui_set_scroll_top_by_id(ctx: ?*Context, doc: Document, id: [*:0]const u8, top: f32) c_int;
extern fn ember_rmlui_scroll_top_by_id(ctx: ?*Context, doc: Document, id: [*:0]const u8) f32;
extern fn ember_rmlui_text_writes() u64;
extern fn ember_rmlui_text_skips() u64;
extern fn ember_rmlui_set_class(ctx: ?*Context, el: Element, class: [*:0]const u8, on: c_int) void;
extern fn ember_rmlui_set_visible(ctx: ?*Context, el: Element, visible: c_int) void;
extern fn ember_rmlui_set_checked(ctx: ?*Context, el: Element, checked: c_int) void;
extern fn ember_rmlui_get_checked(ctx: ?*Context, el: Element) c_int;
extern fn ember_rmlui_set_focus(ctx: ?*Context, el: Element) void;
extern fn ember_rmlui_focus_id(ctx: ?*Context, out: [*]u8, capacity: c_int) void;
extern fn ember_rmlui_clear_focus(ctx: ?*Context) void;
extern fn ember_rmlui_get_style(ctx: ?*Context, el: Element, prop: [*:0]const u8) ?[*:0]const u8;
extern fn ember_rmlui_element_box(ctx: ?*Context, el: Element, x: *f32, y: *f32, w: *f32, h: *f32) void;
extern fn ember_rmlui_create(ctx: ?*Context, doc: Document, tag: [*:0]const u8, id: [*:0]const u8) Element;
extern fn ember_rmlui_append(ctx: ?*Context, doc: Document, parent: Element, child: Element) c_int;
extern fn ember_rmlui_remove(ctx: ?*Context, doc: Document, child: Element) c_int;
extern fn ember_rmlui_set_attr(ctx: ?*Context, doc: Document, el: Element, name: [*:0]const u8, value: [*:0]const u8) c_int;
pub const EventFn = *const fn (user: ?*anyopaque, doc: Document, el: Element, kind: [*:0]const u8, detail: [*:0]const u8) callconv(.c) void;
extern fn ember_rmlui_dispatch_click(ctx: ?*Context, doc: Document, id: [*:0]const u8) void;
extern fn ember_rmlui_dispatch_event(ctx: ?*Context, doc: Document, id: [*:0]const u8, kind: [*:0]const u8) void;
extern fn ember_rmlui_on(ctx: ?*Context, doc: Document, id: [*:0]const u8, kind: [*:0]const u8, fn_ptr: EventFn, user: ?*anyopaque) void;

/// One loaded `.rml` document, addressed by stable element ids.
pub const DocumentView = struct {
    ctx: *Context,
    doc: Document,

    /// Missing elements are a normal result (a document may be reloading);
    /// callers keep running and the next frame can find them again.
    pub fn element(self: DocumentView, id: [*:0]const u8) ?Element {
        const el = ember_rmlui_element(self.ctx, self.doc, id);
        return if (el == 0) null else el;
    }

    /// Accepts borrowed slices (including DOM markup) and terminates them in
    /// a bounded buffer before crossing the C ABI.
    /// Id-keyed write: the shim skips identical text and keeps the DOM parse
    /// out of an idle frame. It is also allocation-free on the caller side.
    pub fn setText(self: DocumentView, id: [*:0]const u8, text: []const u8) void {
        var buf: [8192:0]u8 = undefined;
        const n = @min(text.len, buf.len - 1);
        @memcpy(buf[0..n], text[0..n]);
        buf[n] = 0;
        _ = ember_rmlui_text_by_id(self.ctx, self.doc, id, &buf);
    }

    /// Operational counters for the redundant-write regression test.
    pub fn textWrites(_: DocumentView) u64 {
        return ember_rmlui_text_writes();
    }

    pub fn textSkips(_: DocumentView) u64 {
        return ember_rmlui_text_skips();
    }

    pub fn getText(self: DocumentView, id: [*:0]const u8) ?[]const u8 {
        const el = self.element(id) orelse return null;
        defer ember_rmlui_release(el);
        const text = ember_rmlui_get_text(self.ctx, el) orelse return null;
        // The shim copies into a static string, so it outlives the handle.
        return std.mem.span(text);
    }

    pub fn getValue(self: DocumentView, id: [*:0]const u8) ?[]const u8 {
        const el = self.element(id) orelse return null;
        defer ember_rmlui_release(el);
        const value = ember_rmlui_get_value(self.ctx, el) orelse return null;
        return std.mem.span(value);
    }

    pub fn setValue(self: DocumentView, id: [*:0]const u8, value: [*:0]const u8) void {
        _ = ember_rmlui_value_by_id(self.ctx, self.doc, id, value);
    }

    pub fn setClass(self: DocumentView, id: [*:0]const u8, class: [*:0]const u8, enabled: bool) void {
        _ = ember_rmlui_class_by_id(self.ctx, self.doc, id, class, @intFromBool(enabled));
    }

    /// Id of the element that owns the keyboard, or `""` when nothing is
    /// focused. Lets a shortcut tell "Enter in the find box" from any other
    /// Enter without guessing.
    pub fn focusId(self: DocumentView, out: *[32:0]u8) []const u8 {
        ember_rmlui_focus_id(self.ctx, out, @intCast(out.len));
        return std.mem.sliceTo(out[0..], 0);
    }

    /// Binds a DOM event to a typed Zig callback. `user` must outlive the doc.
    pub fn on(self: DocumentView, id: [*:0]const u8, kind: [*:0]const u8, fn_ptr: EventFn, user: ?*anyopaque) void {
        ember_rmlui_on(self.ctx, self.doc, id, kind, fn_ptr, user);
    }

    /// Test/diagnostic hook: synthesise a click on an element.
    pub fn dispatchClick(self: DocumentView, id: [*:0]const u8) void {
        ember_rmlui_dispatch_click(self.ctx, self.doc, id);
    }

    pub fn dispatch(self: DocumentView, id: [*:0]const u8, kind: [*:0]const u8) void {
        ember_rmlui_dispatch_event(self.ctx, self.doc, id, kind);
    }

    pub fn setVisible(self: DocumentView, id: [*:0]const u8, visible: bool) void {
        _ = ember_rmlui_visible_by_id(self.ctx, self.doc, id, @intFromBool(visible));
    }

    /// Programmatic vertical scroll of a clipped container. `overflow: hidden`
    /// keeps RmlUI's hit-testing intact (scrollable overflow breaks it here),
    /// and the content still moves: this is what the content browser's wheel
    /// drives.
    pub fn setScrollTop(self: DocumentView, id: [*:0]const u8, top: f32) void {
        _ = ember_rmlui_set_scroll_top_by_id(self.ctx, self.doc, id, top);
    }

    pub fn scrollTop(self: DocumentView, id: [*:0]const u8) f32 {
        return ember_rmlui_scroll_top_by_id(self.ctx, self.doc, id);
    }

    /// A raw RCSS property. Used for dock geometry: the same numbers that size
    /// the scene render target also size the transparent hole in the document.
    pub fn setStyle(self: DocumentView, id: [*:0]const u8, prop: [*:0]const u8, value: [*:0]const u8) void {
        if (self.element(id)) |el| ember_rmlui_set_style(self.ctx, el, prop, value);
    }

    pub fn setChecked(self: DocumentView, id: [*:0]const u8, checked: bool) void {
        if (self.element(id)) |el| ember_rmlui_set_checked(self.ctx, el, @intFromBool(checked));
    }

    pub fn getChecked(self: DocumentView, id: [*:0]const u8) bool {
        const el = self.element(id) orelse return false;
        defer ember_rmlui_release(el);
        return ember_rmlui_get_checked(self.ctx, el) != 0;
    }

    pub fn getStyle(self: DocumentView, id: [*:0]const u8, prop: [*:0]const u8) ?[]const u8 {
        const el = self.element(id) orelse return null;
        defer ember_rmlui_release(el);
        const value = ember_rmlui_get_style(self.ctx, el, prop) orelse return null;
        return std.mem.span(value);
    }

    pub const Box = struct { x: f32, y: f32, w: f32, h: f32 };

    /// Absolute RCSS border box, used by tests to aim a real mouse event at a
    /// control rather than synthesising a click through the back door.
    /// Registry-driven panels create rows at runtime: no hardcoded RML per
    /// component. The returned handle is owned by the document after append.
    pub fn create(self: DocumentView, tag: [*:0]const u8, id: [*:0]const u8) ?Element {
        const el = ember_rmlui_create(self.ctx, self.doc, tag, id);
        return if (el == 0) null else el;
    }

    pub fn append(self: DocumentView, parent: Element, child: Element) bool {
        return ember_rmlui_append(self.ctx, self.doc, parent, child) != 0;
    }

    pub fn remove(self: DocumentView, child: Element) bool {
        return ember_rmlui_remove(self.ctx, self.doc, child) != 0;
    }

    pub fn setAttribute(self: DocumentView, el: Element, name: [*:0]const u8, value: [*:0]const u8) bool {
        return ember_rmlui_set_attr(self.ctx, self.doc, el, name, value) != 0;
    }

    /// Attribute write by element id: the handle is opened and released here,
    /// so a caller never owns a raw element pointer.
    pub fn setAttributeById(self: DocumentView, id: [*:0]const u8, name: [*:0]const u8, value: [*:0]const u8) bool {
        const el = self.element(id) orelse return false;
        defer ember_rmlui_release(el);
        return ember_rmlui_set_attr(self.ctx, self.doc, el, name, value) != 0;
    }

    pub fn update(self: DocumentView) void {
        ember_rmlui_update(self.ctx, 0);
    }

    pub fn elementAt(self: DocumentView, x: c_int, y: c_int) ?[*:0]const u8 {
        return ember_rmlui_element_at(self.ctx, x, y);
    }

    pub fn box(self: DocumentView, id: [*:0]const u8) ?Box {
        const el = self.element(id) orelse return null;
        defer ember_rmlui_release(el);
        var b: Box = .{ .x = 0, .y = 0, .w = 0, .h = 0 };
        ember_rmlui_element_box(self.ctx, el, &b.x, &b.y, &b.w, &b.h);
        return b;
    }

    /// Blur whatever owns the keyboard (overlay closing, focus traps).
    pub fn clearFocus(self: DocumentView) void {
        ember_rmlui_clear_focus(self.ctx);
    }

    pub fn focus(self: DocumentView, id: [*:0]const u8) void {
        const el = self.element(id) orelse return;
        defer ember_rmlui_release(el);
        ember_rmlui_set_focus(self.ctx, el);
    }
};

// ── Input router typed facade ────────────────────────────────────────────

extern fn ember_rmlui_input_mouse_move(ctx: ?*Context, x: c_int, y: c_int, mods: c_int) void;
extern fn ember_rmlui_input_mouse_button(ctx: ?*Context, button: c_int, down: c_int, mods: c_int) void;
extern fn ember_rmlui_input_wheel(ctx: ?*Context, dx: f32, dy: f32, mods: c_int) void;
extern fn ember_rmlui_input_key(ctx: ?*Context, glfw_key: c_int, down: c_int, mods: c_int) void;
extern fn ember_rmlui_input_text(ctx: ?*Context, utf8: [*:0]const u8) void;
extern fn ember_rmlui_pointer_over_ui(ctx: ?*Context) c_int;
extern fn ember_rmlui_keyboard_captured(ctx: ?*Context) c_int;

pub const InputRouter = struct {
    ctx: *Context,

    pub fn mouseMove(self: InputRouter, x: c_int, y: c_int, mods: c_int) void {
        ember_rmlui_input_mouse_move(self.ctx, x, y, mods);
    }
    pub fn mouseButton(self: InputRouter, button: c_int, down: bool, mods: c_int) void {
        ember_rmlui_input_mouse_button(self.ctx, button, @intFromBool(down), mods);
    }
    pub fn wheel(self: InputRouter, dx: f32, dy: f32, mods: c_int) void {
        ember_rmlui_input_wheel(self.ctx, dx, dy, mods);
    }
    pub fn key(self: InputRouter, glfw_key: c_int, down: bool, mods: c_int) void {
        ember_rmlui_input_key(self.ctx, glfw_key, @intFromBool(down), mods);
    }
    pub fn text(self: InputRouter, utf8: [*:0]const u8) void {
        ember_rmlui_input_text(self.ctx, utf8);
    }
    pub fn pointerOverUi(self: InputRouter) bool {
        return ember_rmlui_pointer_over_ui(self.ctx) != 0;
    }
    pub fn keyboardCaptured(self: InputRouter) bool {
        return ember_rmlui_keyboard_captured(self.ctx) != 0;
    }
};
