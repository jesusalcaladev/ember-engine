//! Platform layer: window + input (M0: Linux/X11 through GLFW 3.4).
//!
//! Contract with the rest of the engine:
//! - `poll()` once per frame; events fill `Input` (no allocations).
//! - The window owns a GL context when `gl_context` is set (Sokol backend).
//! - Nothing from this layer leaks into gameplay: only `Input` and sizes.

const std = @import("std");
/// The raw GLFW ABI: keycodes, mouse buttons, modifiers.
///
/// PUBIC because /ui needs the keycodes to map them to ImGui keys, and two
/// copies of "32 is space" is one copy too many. It is the only thing in this
/// module that re-exports another module's surface unchanged.
pub const glfw = @import("glfw_bindings.zig");

pub const log = @import("core").log.scoped("platform");


pub const WindowDesc = struct {
    width: u32 = 1280,
    height: u32 = 720,
    title: [:0]const u8 = "ember",
    resizable: bool = true,
    /// Create a real OpenGL 4.3 core context (the Sokol GL backend) instead
    /// of a NO_API window (the old Dawn surface). The context is made current
    /// here; `swapBuffers()` presents. GLSL 430 is the floor because the GPU
    /// particle simulation is a compute shader, and compute needs 4.3.
    gl_context: bool = false,
    /// Start maximized. The editor sets this so its fixed docks fill the
    /// monitor on the very first frame instead of opening at a fixed size.
    /// Default false keeps the runtime and ui_demo behaviour unchanged.
    maximized: bool = false,
};

/// The mouse, in a form that does not leak GLFW.
///
/// Split from `Input` because the two have different owners: `Input` is the
/// GAME's (actions, edges, no allocations) and this is the WINDOW's (a cursor
/// position is not a game concept). The editor's UI reads this one; the game
/// never sees it.
pub const Mouse = struct {
    /// Framebuffer pixels, origin top-left, which is what every ImGui
    /// coordinate in this engine is.
    x: f32 = 0,
    y: f32 = 0,
    /// Movement since the last frame. Kept because a drag needs the delta and
    /// recomputing it from positions is wrong as soon as a frame is dropped.
    dx: f32 = 0,
    dy: f32 = 0,
    /// Per-button state, indexed by GLFW's zero-based button number.
    buttons: [8]bool = @as([8]bool, @splat(false)),
    /// Per-button "went down this frame", same indexing.
    pressed: [8]bool = @as([8]bool, @splat(false)),
    /// Wheel clicks since the last frame. X is horizontal (trackpad swipe).
    wheel_x: f32 = 0,
    wheel_y: f32 = 0,
    /// Fractional scroll from a smooth/touchpad source, in device units.
    /// A mouse wheel reports exact +/-1 clicks; anything finer is a gesture.
    /// Both are delivered by the same GLFW callback, so the source is inferred
    /// from the magnitude until the backend exposes an explicit one.
    scroll_fine: bool = false,
    /// True while the cursor is inside the window. A drag that leaves the
    /// window and comes back is common, and without this the button is stuck
    /// down for the whole excursion.
    inside: bool = false,
    /// False when the window does not have keyboard focus. ImGui needs this
    /// because an unfocused window still receives key REPEATS, and a text field
    /// would fill itself with whatever was held down when focus was lost.
    focused: bool = true,
    shift: bool = false,
    ctrl: bool = false,
    alt: bool = false,
    super: bool = false,

    pub fn down(self: *const Mouse, button: usize) bool {
        return if (button < self.buttons.len) self.buttons[button] else false;
    }

    pub fn justPressed(self: *const Mouse, button: usize) bool {
        return if (button < self.pressed.len) self.pressed[button] else false;
    }

    /// One frame of the modifiers, as the four bits GLFW reports.
    pub fn mods(self: *const Mouse) u32 {
        var m: u32 = 0;
        if (self.shift) m |= glfw.MOD_SHIFT;
        if (self.ctrl) m |= glfw.MOD_CONTROL;
        if (self.alt) m |= glfw.MOD_ALT;
        if (self.super) m |= glfw.MOD_SUPER;
        return m;
    }
};

/// UTF-8 text typed this frame, accumulated from GLFW's codepoint callback.
///
/// A fixed capacity on purpose. It is drained once per frame by the UI, and a
/// burst of IME input is bounded in practice; when it overflows the excess is
/// DROPPED and the count below says so, which turns "some characters silently
/// vanish while pasting Japanese" into a number somebody can look at.
pub const TextInput = struct {
    buf: [4096]u8 = undefined,
    len: usize = 0,
    dropped: u32 = 0,

    pub fn slice(self: *const TextInput) []const u8 {
        return self.buf[0..self.len];
    }

    fn push(self: *TextInput, bytes: []const u8) void {
        if (self.len + bytes.len > self.buf.len) {
            self.dropped += 1;
            return;
        }
        @memcpy(self.buf[self.len..][0..bytes.len], bytes);
        self.len += bytes.len;
    }

    fn appendCodepoint(self: *TextInput, cp: u32) void {
        // Surrogates and out-of-range values are dropped rather than encoded:
        // a lone surrogate is not a character, and `utf8Encode` would refuse it
        // anyway — the cast is here so the refusal is a `catch` on a range we
        // can name, not a panic on a value that came from the window system.
        if (cp > 0x10FFFF or (cp >= 0xD800 and cp <= 0xDFFF)) return;
        var tmp: [4]u8 = undefined;
        const n = std.unicode.utf8Encode(@intCast(cp), &tmp) catch return;
        self.push(tmp[0..n]);
    }

    fn clear(self: *TextInput) void {
        self.len = 0;
        self.dropped = 0;
    }
};

pub const Input = struct {
    /// GLFW_KEY_LAST = 348 -> 352 for safety.
    keys: [352]u8 = @as([352]u8, @splat(0)),
    presses: [352]u8 = @as([352]u8, @splat(0)),
    /// The mouse and the typed text. See `Mouse` for why they are not folded
    /// into the two arrays above.
    mouse: Mouse = .{},
    text: TextInput = .{},
    /// Gamepad 1, polled once per frame alongside the keyboard. 16 buttons is
    /// the XInput set; a pad with more is clipped, not resized in a frame.
    joy_buttons: [16]u8 = @as([16]u8, @splat(0)),
    joy_presses: [16]u8 = @as([16]u8, @splat(0)),
    joy_count: usize = 0,

    const max_key: usize = 352;

    fn handleKey(self: *Input, key: c_int, action: c_int) void {
        if (key < 0 or @as(usize, @intCast(key)) >= max_key) return;
        const k: usize = @intCast(key);
        if (action == glfw.PRESS) {
            self.keys[k] = 1;
            self.presses[k] = 1;
        } else if (action == glfw.RELEASE) {
            self.keys[k] = 0;
        }
        // REPEAT: key stays down, pressed does not re-fire.
    }

    pub fn down(self: *const Input, key: c_int) bool {
        if (key < 0 or @as(usize, @intCast(key)) >= max_key) return false;
        return self.keys[@intCast(key)] != 0;
    }

    /// True only in the frame where it was pressed (edge, no repeat).
    pub fn pressed(self: *const Input, key: c_int) bool {
        if (key < 0 or @as(usize, @intCast(key)) >= max_key) return false;
        return self.presses[@intCast(key)] != 0;
    }

    /// Polls gamepad 1. Edges are derived here rather than in GLFW's callback
    /// model: the input pump reads them once per frame, the same way it reads
    /// keyboard edges. An unplugged pad clears its held state, so a button held
    /// at unplug time does not stay down forever.
    pub fn pollJoystick(self: *Input) void {
        @memset(&self.joy_presses, 0);
        var count: c_int = 0;
        const buttons = glfw.glfwGetJoystickButtons(glfw.JOYSTICK_1, &count) orelse {
            self.joy_count = 0;
            @memset(&self.joy_buttons, 0);
            return;
        };
        if (glfw.glfwJoystickPresent(glfw.JOYSTICK_1) == 0 or count <= 0) {
            self.joy_count = 0;
            @memset(&self.joy_buttons, 0);
            return;
        }
        const n = @min(@as(usize, @intCast(count)), self.joy_buttons.len);
        self.joy_count = n;
        for (0..n) |i| {
            const now = buttons[i];
            if (now != 0 and self.joy_buttons[i] == 0) self.joy_presses[i] = 1;
            self.joy_buttons[i] = now;
        }
        for (n..self.joy_buttons.len) |i| self.joy_buttons[i] = 0;
    }

    pub fn joyDown(self: *const Input, button: u8) bool {
        const i: usize = button;
        return i < self.joy_buttons.len and self.joy_buttons[i] != 0;
    }

    pub fn joyPressed(self: *const Input, button: u8) bool {
        const i: usize = button;
        return i < self.joy_presses.len and self.joy_presses[i] != 0;
    }

    pub fn shift(self: *const Input) bool {
        return self.mouse.shift;
    }
    pub fn ctrl(self: *const Input) bool {
        return self.mouse.ctrl;
    }
    pub fn alt(self: *const Input) bool {
        return self.mouse.alt;
    }

    /// Call ONCE at the end of the frame.
    pub fn endFrame(self: *Input) void {
        @memset(&self.presses, 0);
        @memset(&self.joy_presses, 0);
        self.mouse.pressed = @as([8]bool, @splat(false));
        self.mouse.wheel_x = 0;
        self.mouse.wheel_y = 0;
        self.mouse.scroll_fine = false;
        self.text.clear();
    }
};

/// Standard OS cursors the editor uses for scene gestures. GLFW has no
/// diagonal-resize cursor, so scale corners use the crosshair instead of a
/// cursor that promises the wrong axis.
pub const CursorShape = enum { arrow, crosshair, hand, resize_h, resize_v };

pub const Window = struct {
    handle: *glfw.GLFWwindow,
    input: Input = .{},
    fb_width: u32 = 0,
    fb_height: u32 = 0,
    /// Logical window size in screen points. GLFW reports cursor coordinates
    /// in these units but ImGui is fed framebuffer pixels, so the UI scales
    /// input by `dpiScale()` — and scales its fonts/padding by the same number.
    win_width: u32 = 0,
    win_height: u32 = 0,
    resized: bool = false,
    /// An explicit arrow cursor. `glfwSetInputMode(CURSOR_NORMAL)` alone leaves
    /// the shape up to the platform: under XWayland a focus cycle can end with
    /// no cursor assigned at all, and the pointer appears to vanish. Owning the
    /// object makes "visible arrow" a state we set, not a default we assume.
    cursors: [5]?*glfw.GLFWcursor = .{ null, null, null, null, null },
    cursor_shape: CursorShape = .arrow,

    pub fn create(desc: WindowDesc) !Window {
        if (desc.gl_context) {
            glfw.glfwWindowHint(glfw.CLIENT_API, glfw.OPENGL_API);
            glfw.glfwWindowHint(glfw.CONTEXT_VERSION_MAJOR, 4);
            glfw.glfwWindowHint(glfw.CONTEXT_VERSION_MINOR, 3);
            glfw.glfwWindowHint(glfw.OPENGL_PROFILE, glfw.OPENGL_CORE_PROFILE);
            glfw.glfwWindowHint(glfw.OPENGL_FORWARD_COMPAT, glfw.TRUE);
        } else {
            glfw.glfwWindowHint(glfw.CLIENT_API, glfw.NO_API);
        }
        glfw.glfwWindowHint(glfw.RESIZABLE, if (desc.resizable) glfw.TRUE else glfw.FALSE);
        glfw.glfwWindowHint(glfw.MAXIMIZED, if (desc.maximized) glfw.TRUE else glfw.FALSE);
        const handle = glfw.glfwCreateWindow(
            @intCast(desc.width),
            @intCast(desc.height),
            desc.title.ptr,
            null,
            null,
        ) orelse return error.WindowCreationFailed;

        var self = Window{ .handle = handle };
        var w: c_int = 0;
        var h: c_int = 0;
        glfw.glfwGetFramebufferSize(handle, &w, &h);
        self.fb_width = @intCast(w);
        self.fb_height = @intCast(h);
        glfw.glfwGetWindowSize(handle, &w, &h);
        self.win_width = @intCast(@max(1, w));
        self.win_height = @intCast(@max(1, h));

        if (desc.gl_context) glfw.glfwMakeContextCurrent(handle);

        _ = glfw.glfwSetKeyCallback(handle, keyCallback);
        _ = glfw.glfwSetFramebufferSizeCallback(handle, fbSizeCallback);
        _ = glfw.glfwSetWindowSizeCallback(handle, winSizeCallback);
        // The M5 set: everything the editor's UI needs that the game does not.
        // Installed here rather than by the UI layer on purpose — a second
        // owner calling `glfwSetCursorPosCallback` would silently REPLACE this
        // one, and the failure would be "the mouse stopped tracking" rather than
        // anything that names the cause.
        _ = glfw.glfwSetCursorPosCallback(handle, cursorPosCallback);
        _ = glfw.glfwSetMouseButtonCallback(handle, mouseButtonCallback);
        _ = glfw.glfwSetScrollCallback(handle, scrollCallback);
        _ = glfw.glfwSetCharCallback(handle, charCallback);
        _ = glfw.glfwSetCursorEnterCallback(handle, cursorEnterCallback);
        _ = glfw.glfwSetWindowFocusCallback(handle, focusCallback);
        // The OS pointer must stay visible: the editor has no platform backend
        // that draws one, so a hidden GLFW cursor means the user cannot see
        // where they are clicking. Set BOTH the mode and an explicit standard
        // arrow — the mode alone has been observed to leave an invisible
        // pointer after focus changes under Hyprland's XWayland.
        self.showCursor();
        return self;
    }

    /// Re-assert a visible cursor. Called on create, on focus and on enter —
    /// the three moments a window manager can drop the cursor — and safe to
    /// call any time (GLFW treats a repeated assignment as a no-op).
    pub fn showCursor(self: *Window) void {
        self.setCursor(.arrow);
        glfw.glfwSetInputMode(self.handle, glfw.CURSOR, glfw.CURSOR_NORMAL);
    }

    /// Switch the OS pointer shape. Cursors are created on first use and kept
    /// for the window's lifetime: switching is one `glfwSetCursor` call, not
    /// an allocation, and the scene can change shape every frame.
    pub fn setCursor(self: *Window, shape: CursorShape) void {
        if (self.cursor_shape == shape and self.cursors[@intFromEnum(shape)] != null) return;
        const idx = @intFromEnum(shape);
        if (self.cursors[idx] == null) {
            const glfw_shape: c_int = switch (shape) {
                .arrow => glfw.ARROW_CURSOR,
                .crosshair => glfw.CROSSHAIR_CURSOR,
                .hand => glfw.HAND_CURSOR,
                .resize_h => glfw.HRESIZE_CURSOR,
                .resize_v => glfw.VRESIZE_CURSOR,
            };
            self.cursors[idx] = glfw.glfwCreateStandardCursor(glfw_shape);
        }
        self.cursor_shape = shape;
        glfw.glfwSetInputMode(self.handle, glfw.CURSOR, glfw.CURSOR_NORMAL);
        glfw.glfwSetCursor(self.handle, self.cursors[idx]);
    }

    /// Runtime-mutable window state, driven by `project.config [display]`.
    /// GLFW fires the size callbacks on the next `poll()`, so `fb_width` and
    /// `resized` are updated there — never guessed here. A zero size is
    /// ignored: GLFW treats it as "minimise" on some platforms.
    pub fn setSize(self: *Window, width: u32, height: u32) void {
        if (width == 0 or height == 0) return;
        glfw.glfwSetWindowSize(self.handle, @intCast(width), @intCast(height));
    }

    pub fn setTitle(self: *Window, title: []const u8) void {
        var buf: [512:0]u8 = undefined;
        const n = @min(title.len, buf.len - 1);
        @memcpy(buf[0..n], title[0..n]);
        buf[n] = 0;
        glfw.glfwSetWindowTitle(self.handle, &buf);
    }

    /// Windowed ↔ fullscreen. The requested width/height are the GAME's, not
    /// necessarily the monitor's: in fullscreen GLFW wants a real mode, so the
    /// primary monitor's refresh rate is used and the size is clamped by GLFW.
    pub fn setFullscreen(self: *Window, enabled: bool, width: u32, height: u32) void {
        if (enabled) {
            const monitor = glfw.glfwGetPrimaryMonitor() orelse return;
            const refresh = if (glfw.glfwGetVideoMode(monitor)) |mode| mode.refreshRate else 0;
            glfw.glfwSetWindowMonitor(self.handle, monitor, 0, 0, @intCast(width), @intCast(height), refresh);
        } else {
            var x: c_int = 0;
            var y: c_int = 0;
            glfw.glfwGetWindowPos(self.handle, &x, &y);
            glfw.glfwSetWindowMonitor(self.handle, null, x, y, @intCast(width), @intCast(height), 0);
        }
    }

    /// The GLFW swap interval. Dawn's surface present mode is configured
    /// separately (`Backend.setVsync`); both are applied by the runtime so a
    /// config edit reaches every layer that understands it.
    pub fn setVsync(self: *Window, enabled: bool) void {
        _ = self;
        glfw.glfwSwapInterval(if (enabled) 1 else 0);
    }

    pub fn destroy(self: *Window) void {
        // GLFW owns no cursor for us: the object belongs to this window, and
        // destroying it after the window is still valid (it is a separate X
        // resource), so release both explicitly.
        for (&self.cursors) |*cursor| {
            if (cursor.*) |c| glfw.glfwDestroyCursor(c);
            cursor.* = null;
        }
        glfw.glfwDestroyWindow(self.handle);
    }

    /// HWND for the D3D11 backend's own DXGI swapchain. Only valid when the
    /// window was created without a GL context on Windows.
    pub fn win32Handle(self: *const Window) *anyopaque {
        return glfw.glfwGetWin32Window(self.handle) orelse @panic("no Win32 window handle");
    }

    /// Present the GL back buffer. The Sokol backend calls this from its
    /// `present()` vtable entry; GLFW's swap interval (set via `setVsync`)
    /// is what blocks here when vsync is on.
    pub fn swapBuffers(self: *Window) void {
        glfw.glfwSwapBuffers(self.handle);
    }

    pub fn shouldClose(self: *const Window) bool {
        return glfw.glfwWindowShouldClose(self.handle) != 0;
    }

    pub fn poll(self: *Window) void {
        glfw.glfwPollEvents();
        self.input.pollJoystick();
        self.syncMods();
    }

    /// Test-only entry into the REAL cursor callback (DPI conversion included).
    pub fn syntheticCursor(self: *Window, logical_x: f64, logical_y: f64) void {
        cursorPosCallback(self.handle, logical_x, logical_y);
    }

    /// Test-only entry into the REAL mouse-button callback.
    pub fn syntheticButton(self: *Window, button: c_int, down: bool) void {
        mouseButtonCallback(self.handle, button, if (down) glfw.PRESS else glfw.RELEASE, 0);
    }

    /// Resize through GLFW and pump events so the size callbacks really fire.
    pub fn syntheticResize(self: *Window, width: u32, height: u32) void {
        glfw.glfwSetWindowSize(self.handle, @intCast(width), @intCast(height));
        self.poll();
    }

    pub fn framebufferSize(self: *const Window) struct { w: u32, h: u32 } {
        return .{ .w = self.fb_width, .h = self.fb_height };
    }

    /// Framebuffer pixels per logical point. 1 on a normal display, 2 on a
    /// Retina one. Headless windows have no logical size and read as 1.
    pub fn dpiScale(self: *const Window) f32 {
        if (self.win_width == 0 or self.fb_width == 0) return 1.0;
        return std.math.clamp(
            @as(f32, @floatFromInt(self.fb_width)) / @as(f32, @floatFromInt(self.win_width)),
            1.0,
            4.0,
        );
    }

    fn keyCallback(win: ?*glfw.GLFWwindow, key: c_int, scancode: c_int, action: c_int, mods: c_int) callconv(.c) void {
        _ = scancode;
        _ = mods;
        // Recover the Window from the user pointer stored in create().
        const self: *Window = @ptrCast(@alignCast(userPointer(win) orelse return));
        self.input.handleKey(key, action);
        if (key == glfw.KEY_ESCAPE and action == glfw.PRESS) {
            glfw.glfwSetWindowShouldClose(self.handle, glfw.TRUE);
        }
    }

    fn fbSizeCallback(win: ?*glfw.GLFWwindow, w: c_int, h: c_int) callconv(.c) void {
        const self: *Window = @ptrCast(@alignCast(userPointer(win) orelse return));
        self.fb_width = @intCast(@max(1, w));
        self.fb_height = @intCast(@max(1, h));
        self.resized = true;
    }

    fn winSizeCallback(win: ?*glfw.GLFWwindow, w: c_int, h: c_int) callconv(.c) void {
        const self: *Window = @ptrCast(@alignCast(userPointer(win) orelse return));
        self.win_width = @intCast(@max(1, w));
        self.win_height = @intCast(@max(1, h));
        // Moving between monitors with different DPI changes the ratio without
        // changing the logical size. GLFW fires both callbacks in that case;
        // marking resized is what tells Context to re-apply the scaled theme.
        self.resized = true;
    }

    // ── M5: the input the editor's UI needs ──────────────────────────────
    //
    // Every one of these recovers the Window from the GLFW user pointer the
    // same way the key callback does, and none of them touches the game-facing
    // `Input` semantics above: the game still sees only `keys`/`presses`, and
    // the editor UI is what reads `mouse` and `text`.

    fn cursorPosCallback(win: ?*glfw.GLFWwindow, x: f64, y: f64) callconv(.c) void {
        const self: *Window = @ptrCast(@alignCast(userPointer(win) orelse return));
        const m = &self.input.mouse;
        // GLFW reports points; the whole UI — docks, viewport, pick rays — works
        // in framebuffer pixels. Convert at the boundary so hover, gizmos and
        // tile brushes all land under the real cursor on a HiDPI display.
        const dpi = self.dpiScale();
        const nx: f32 = @as(f32, @floatCast(x)) * dpi;
        const ny: f32 = @as(f32, @floatCast(y)) * dpi;
        m.dx += nx - m.x;
        m.dy += ny - m.y;
        m.x = nx;
        m.y = ny;
    }

    fn mouseButtonCallback(win: ?*glfw.GLFWwindow, button: c_int, action: c_int, mods: c_int) callconv(.c) void {
        if (button < 0 or @as(usize, @intCast(button)) >= 8) return;
        const self: *Window = @ptrCast(@alignCast(userPointer(win) orelse return));
        const b: usize = @intCast(button);
        const down = action == glfw.PRESS;
        self.input.mouse.buttons[b] = down;
        if (down) self.input.mouse.pressed[b] = true;
        updateMods(&self.input.mouse, mods);
    }

    fn scrollCallback(win: ?*glfw.GLFWwindow, xoff: f64, yoff: f64) callconv(.c) void {
        const self: *Window = @ptrCast(@alignCast(userPointer(win) orelse return));
        // GLFW's X11 backend reports wheel notches as exact +/-1.0. A touchpad
        // (or a smooth-scroll valuator from another backend) sends fractions;
        // keeping the raw value and the source flag lets the viewport apply a
        // different gesture without losing the wheel's old zoom behaviour.
        const ax = @abs(xoff);
        const ay = @abs(yoff);
        if ((ax > 0 and ax < 1.0) or (ay > 0 and ay < 1.0)) self.input.mouse.scroll_fine = true;
        self.input.mouse.wheel_x += @floatCast(xoff);
        self.input.mouse.wheel_y += @floatCast(yoff);
    }

    fn charCallback(win: ?*glfw.GLFWwindow, codepoint: c_uint) callconv(.c) void {
        const self: *Window = @ptrCast(@alignCast(userPointer(win) orelse return));
        // Control characters are key events wearing a codepoint costume; a text
        // field that received them would fill itself with newlines and DEL.
        if (codepoint < 0x20 or codepoint == 0x7f) return;
        self.input.text.appendCodepoint(codepoint);
    }

    fn cursorEnterCallback(win: ?*glfw.GLFWwindow, entered: c_int) callconv(.c) void {
        const self: *Window = @ptrCast(@alignCast(userPointer(win) orelse return));
        const m = &self.input.mouse;
        m.inside = entered != 0;
        if (m.inside) {
            // Re-show the arrow when the pointer comes back. Without a
            // platform ImGui backend there is nobody else that can do it.
            self.showCursor();
        } else {
            // Leaving the window RELEASES every button, which is the only way
            // a drag that ends outside the window ever ends.
            m.buttons = @as([8]bool, @splat(false));
        }
    }

    fn focusCallback(win: ?*glfw.GLFWwindow, focused: c_int) callconv(.c) void {
        const self: *Window = @ptrCast(@alignCast(userPointer(win) orelse return));
        const m = &self.input.mouse;
        m.focused = focused != 0;
        // A focus cycle can leave the pointer hidden if anything ever changed
        // the input mode. Reclaim a visible arrow on the way back in.
        if (m.focused) self.showCursor();
        if (!m.focused) {
            m.buttons = @as([8]bool, @splat(false));
            // Modifiers are the classic stuck-key bug: alt-tab away holding
            // Ctrl, come back, and every menu keeps opening shortcuts.
            m.shift = false;
            m.ctrl = false;
            m.alt = false;
            m.super = false;
        }
    }

    fn updateMods(m: *Mouse, mods: c_int) void {
        m.shift = mods & glfw.MOD_SHIFT != 0;
        m.ctrl = mods & glfw.MOD_CONTROL != 0;
        m.alt = mods & glfw.MOD_ALT != 0;
        m.super = mods & glfw.MOD_SUPER != 0;
    }

    /// Re-reads the modifier keys from the window system. Called once per frame
    /// by `poll`, because a modifier can change between events (holding shift
    /// and pressing another key sends the mods on THAT event, so the last event
    /// of a frame can be older than the last modifier change).
    fn syncMods(self: *Window) void {
        var mods: c_int = 0;
        if (glfw.glfwGetKey(self.handle, glfw.KEY_LEFT_SHIFT) == glfw.PRESS or
            glfw.glfwGetKey(self.handle, glfw.KEY_RIGHT_SHIFT) == glfw.PRESS) mods |= glfw.MOD_SHIFT;
        if (glfw.glfwGetKey(self.handle, glfw.KEY_LEFT_CONTROL) == glfw.PRESS or
            glfw.glfwGetKey(self.handle, glfw.KEY_RIGHT_CONTROL) == glfw.PRESS) mods |= glfw.MOD_CONTROL;
        if (glfw.glfwGetKey(self.handle, glfw.KEY_LEFT_ALT) == glfw.PRESS or
            glfw.glfwGetKey(self.handle, glfw.KEY_RIGHT_ALT) == glfw.PRESS) mods |= glfw.MOD_ALT;
        if (glfw.glfwGetKey(self.handle, glfw.KEY_LEFT_SUPER) == glfw.PRESS or
            glfw.glfwGetKey(self.handle, glfw.KEY_RIGHT_SUPER) == glfw.PRESS) mods |= glfw.MOD_SUPER;
        updateMods(&self.input.mouse, mods);
    }

    /// The clipboard, as a slice valid until the next call. Null when the
    /// window has no clipboard (X11 with no selection owner), which is a normal
    /// answer and not an error: pasting an empty clipboard should clear the
    /// field, not crash.
    pub fn clipboard(self: *Window) ?[]const u8 {
        const s = glfw.glfwGetClipboardString(self.handle) orelse return null;
        return std.mem.span(s);
    }

    pub fn setClipboard(self: *Window, text: [:0]const u8) void {
        glfw.glfwSetClipboardString(self.handle, text.ptr);
    }

    pub fn isFocused(self: *const Window) bool {
        return self.input.mouse.focused;
    }
};

// window user-pointer bridge (minimal extra externs; kept down here to keep
// the declarations next to their only use).
extern fn glfwSetWindowUserPointer(window: *glfw.GLFWwindow, ptr: ?*anyopaque) void;
extern fn glfwGetWindowUserPointer(window: *glfw.GLFWwindow) ?*anyopaque;

pub fn setUserPointer(window: *glfw.GLFWwindow, ptr: ?*anyopaque) void {
    glfwSetWindowUserPointer(window, ptr);
}

fn userPointer(win: ?*glfw.GLFWwindow) ?*anyopaque {
    return glfwGetWindowUserPointer(win.?);
}

pub fn init() !void {
    if (glfw.glfwInit() == 0) return error.GlfwInitFailed;
}

pub fn deinit() void {
    glfw.glfwTerminate();
}

// ── File watcher (Linux inotify) ──────────────────────────────────────
//
// Minimal single-file watcher for hot-reload. Uses inotify directly
// (no extra deps, no thread). Poll once per frame with `poll()`.

const builtin = @import("builtin");
const inotify = @import("inotify.zig");

/// File watching is inotify-only today. On Windows the watchers are inert
/// stubs (poll never reports a change): hot-reload is a Linux/editor
/// convenience, and a stub that says "nothing changed" is the safe failure
/// — the alternative (porting inotify semantics to ReadDirectoryChangesW)
/// is a separate, deliberate piece of work.
pub const FileWatchError = error{ InotifyInitFailed, WatchFailed, ReadFailed, InvalidPath, OutOfMemory };
pub const FileWatcher = if (builtin.os.tag == .windows) struct {
    pub fn init(_: std.mem.Allocator, _: []const u8) FileWatchError!FileWatcher {
        return .{};
    }
    pub fn poll(self: *FileWatcher) !bool {
        _ = self;
        return false;
    }
    pub fn deinit(self: *FileWatcher) void {
        _ = self;
    }
} else inotify.FileWatcher;
/// A directory watch: the asset hot-reload shape. One watch covers every entry
/// in the directory and reports WHICH one changed, which is what the audio
/// bank's `reload` needs (M8).
pub const DirectoryWatcher = if (builtin.os.tag == .windows) struct {
    pub fn init(_: std.mem.Allocator, _: []const u8) FileWatchError!DirectoryWatcher {
        return .{};
    }
    pub fn deinit(self: *DirectoryWatcher, _: std.mem.Allocator) void {
        _ = self;
    }
    pub fn path(self: *const DirectoryWatcher) []const u8 {
        _ = self;
        return "";
    }
    pub fn pollNames(self: *DirectoryWatcher, _: [][]const u8) usize {
        _ = self;
        return 0;
    }
} else inotify.DirectoryWatcher;

/// Creates a watcher for `path`. Returns the watcher; call `poll()` each frame.
pub fn watchFile(allocator: std.mem.Allocator, path: []const u8) !FileWatcher {
    if (builtin.os.tag == .windows) return FileWatcher.init(allocator, path);
    return inotify.watchFile(allocator, path);
}

/// Creates a watcher for a directory of assets. Each frame, `pollNames` fills a
/// caller-owned array with the entries that changed (borrowed slices, valid
/// until the next call).
pub fn watchDirectory(allocator: std.mem.Allocator, path: []const u8) !DirectoryWatcher {
    if (builtin.os.tag == .windows) return DirectoryWatcher.init(allocator, path);
    return inotify.watchDirectory(allocator, path);
}

/// True when a changed entry is a sound file the audio backend can decode.
/// Shared so the editor, the runtime and the asset importer agree on the list.
pub fn isAudioAsset(name: []const u8) bool {
    return inotify.isAudioAsset(name);
}

/// True when a changed entry is an image the asset importer recognises. Shared
/// for the same reason as `isAudioAsset`: the runtime's image watcher, the
/// editor's asset browser and the importer must not each carry their own list.
pub fn isImageAsset(name: []const u8) bool {
    return inotify.isImageAsset(name);
}

// Regression guard for "everything stays reusable / defaults unchanged":
// the maximize option must be opt-in so the runtime and ui_demo keep their
// original window size when they construct a WindowDesc with defaults.
test "WindowDesc defaults keep the original window size" {
    const desc = WindowDesc{};
    try std.testing.expectEqual(false, desc.maximized);
    try std.testing.expectEqual(@as(u32, 1280), desc.width);
    try std.testing.expectEqual(@as(u32, 720), desc.height);
    try std.testing.expectEqual(true, desc.resizable);
}

test "typed text drops overflow and invalid codepoints without corrupting the buffer" {
    var text = TextInput{};
    text.appendCodepoint('A');
    text.appendCodepoint(0xD800); // lone surrogate
    text.appendCodepoint(0x110000); // beyond Unicode
    try std.testing.expectEqualStrings("A", text.slice());

    var too_long: [4096]u8 = undefined;
    @memset(&too_long, 'x');
    text.push(&too_long); // 1 + 4096 > capacity
    try std.testing.expectEqual(@as(u32, 1), text.dropped);
    try std.testing.expectEqual(@as(usize, 1), text.len);

    text.clear();
    try std.testing.expectEqual(@as(usize, 0), text.len);
    try std.testing.expectEqual(@as(u32, 0), text.dropped);
}
