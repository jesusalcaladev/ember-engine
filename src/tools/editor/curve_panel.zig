//! The curve editor — a real workspace for cubic Bézier easings.
//!
//! The maths and the draggable canvas live in `ui.widgets.curve`. This panel
//! adds the parts a designer actually works with: named presets, numeric
//! handles, and a playable preview dot so a spring-shaped curve can be judged
//! by what it DOES, not by the shape of its line.
//!
//! Curves here are editor state, not scene data: changing one never touches
//! the world, the undo journal or a `.zson` file.

const std = @import("std");
const ui = @import("ui");
const cimgui = ui.cimgui;

const easing_presets = [_]ui.curve.Preset{
    .linear,
    .ease,
    .ease_in,
    .ease_out,
    .ease_in_out,
    .back,
    .anticipate,
};

pub const Panel = struct {
    easing: ui.Easing = ui.curve.Preset.ease_in_out.easing(),
    /// Index into `easing_presets`, or null once the user edits a handle.
    preset: ?usize = 4,
    /// Current preview progress; -1 hides the dot.
    preview: f32 = -1.0,
    playing: bool = false,
    loop: bool = true,
    duration: f32 = 1.0,
    speed: f32 = 1.0,

    /// Called from the frame loop, outside the allocation guard. `dt` is the
    /// real frame time, so the preview runs at wall-clock speed.
    pub fn update(self: *Panel, dt: f32) void {
        if (!self.playing) return;
        if (self.preview < 0.0) self.preview = 0.0;
        self.preview += dt * self.speed / @max(self.duration, 0.01);
        if (self.preview >= 1.0) {
            if (self.loop) {
                self.preview = @mod(self.preview, 1.0);
            } else {
                self.preview = 1.0;
                self.playing = false;
            }
        }
    }

    pub fn draw(self: *Panel, ctx: *ui.Context) void {
        const t = &ctx.theme;
        const gap = t.metrics.gap();

        ui.text.title(ctx, "Curve Editor");
        ui.text.caption(ctx, "cubic bezier · x is time, y is value");
        ui.layout.space(ctx, 1);

        // Presets: a real grid of named easings. Selecting one replaces all
        // four handles; editing a handle clears the selection so the UI never
        // claims the curve is still a preset it is not.
        ui.text.caption(ctx, "Presets");
        ui.layout.space(ctx, 0.5);
        const avail = ui.draw.contentAvail().x;
        const button_w = @max((avail - gap * 3.0) * 0.25, 72.0);
        for (easing_presets, 0..) |preset, i| {
            if (i != 0 and i % 4 == 0) {
                cimgui.ember_ui_spacing();
            } else if (i != 0) {
                cimgui.ember_ui_same_line(0, gap);
            }
            if (ui.Button(.{
                .ctx = ctx,
                .id = std.fmt.bufPrint(&id_buf, "curve.preset.{d}", .{i}) catch "curve.preset",
                .text = preset.name(),
                .variant = if (self.preset == i) .primary else .ghost,
                .width = button_w,
                .tooltip = "Replace the curve with this easing",
            })) {
                self.easing = preset.easing();
                self.preset = i;
            }
        }
        ui.layout.space(ctx, 1);

        const size = @min(@max(ui.draw.contentAvail().y - 150.0, 160.0), 320.0);
        if (ui.CurveField(.{
            .ctx = ctx,
            .id = "curve.main",
            .easing = &self.easing,
            .size = size,
            .label_slot = 0,
            .preview = self.preview,
            .on_change = onCurveChanged,
            .ctx_arg = self,
        })) {
            self.preset = null;
        }
        ui.layout.space(ctx, 1);

        // Numeric handles: the canvas is for shape, these are for precision.
        var four_buf: [4]f32 = .{ self.easing.x1, self.easing.y1, self.easing.x2, self.easing.y2 };
        const labels = [_][]const u8{ "x1", "y1", "x2", "y2" };
        const ids = [_][]const u8{ "curve.x1", "curve.y1", "curve.x2", "curve.y2" };
        for (labels, ids, 0..) |label, id, i| {
            if (i != 0) cimgui.ember_ui_same_line(0, gap);
            _ = ui.input.numberField(.{
                .ctx = ctx,
                .id = id,
                .label = label,
                .value = &four_buf[i],
                .speed = 0.005,
                .min = if (i % 2 == 0) 0.0 else -0.6,
                .max = if (i % 2 == 0) 1.0 else 1.6,
                .format = "%.3f",
                .label_slot = 18,
                .width = @max((ui.draw.contentAvail().x - gap * 3.0) * 0.25, 60.0),
                .on_commit = onCurveChanged,
                .ctx_arg = self,
            });
        }
        self.easing = .{ .x1 = four_buf[0], .y1 = four_buf[1], .x2 = four_buf[2], .y2 = four_buf[3] };

        ui.layout.space(ctx, 1);
        ui.cimgui.ember_ui_separator();
        ui.layout.space(ctx, 0.5);

        // Transport for the preview: play, reset, scrub, loop and speed.
        if (ui.Button(.{
            .ctx = ctx,
            .id = "curve.play",
            .text = if (self.playing) "Pause" else "Play",
            .icon = if (self.playing) .pause else .play,
            .variant = .primary,
            .tooltip = "Play the easing preview (Space)",
        })) {
            self.playing = !self.playing;
            if (self.playing and self.preview >= 1.0) self.preview = 0.0;
        }
        cimgui.ember_ui_same_line(0, gap);
        if (ui.button.icon(.{
            .ctx = ctx,
            .id = "curve.reset",
            .icon = .refresh,
            .variant = .icon,
            .tooltip = "Reset preview to 0",
        })) {
            self.preview = 0.0;
            self.playing = false;
        }
        cimgui.ember_ui_same_line(0, gap * 2);
        _ = ui.toggle.checkbox(.{ .ctx = ctx, .id = "curve.loop", .label = "Loop", .value = &self.loop });
        cimgui.ember_ui_same_line(0, gap * 2);
        var speed = self.speed;
        if (ui.input.numberField(.{
            .ctx = ctx,
            .id = "curve.speed",
            .label = "Speed",
            .value = &speed,
            .speed = 0.05,
            .min = 0.1,
            .max = 4.0,
            .format = "%.2f",
            .label_slot = 44,
            .width = 80,
        })) self.speed = speed;

        ui.layout.space(ctx, 1);
        var progress: f32 = if (self.preview < 0.0) 0.0 else self.preview;
        if (ui.input.slider(.{
            .ctx = ctx,
            .id = "curve.progress",
            .label = "Time",
            .value = &progress,
            .min = 0.0,
            .max = 1.0,
            .format = "%.2f",
            .label_slot = 44,
        })) {
            self.preview = progress;
            self.playing = false;
        }

        ui.layout.space(ctx, 1);
        var readout_buf: [96]u8 = undefined;
        const x = if (self.preview < 0.0) @as(f32, 0.0) else self.preview;
        const readout = std.fmt.bufPrint(&readout_buf, "value {d:.3}   ·   velocity {d:.3}   ·   {s}", .{
            self.easing.at(x),
            self.easing.velocity(x),
            ui.curve.format(self.easing, &format_buf),
        }) catch "";
        ui.text.caption(ctx, readout);
    }
};

var id_buf: [48]u8 = undefined;
var format_buf: [64]u8 = undefined;

fn onCurveChanged(arg: ?*anyopaque) void {
    const self: *Panel = @ptrCast(@alignCast(arg orelse return));
    self.preset = null;
}

test "curve panel: a one-shot preview stops at the end and a loop wraps" {
    var p = Panel{ .loop = false, .duration = 1.0, .speed = 1.0, .preview = 0.98, .playing = true };
    p.update(0.1);
    try std.testing.expectEqual(@as(f32, 1.0), p.preview);
    try std.testing.expect(!p.playing);

    p = Panel{ .loop = true, .duration = 1.0, .speed = 1.0, .preview = 0.9, .playing = true };
    p.update(0.2);
    try std.testing.expect(p.preview >= 0.0 and p.preview < 0.2);
    try std.testing.expect(p.playing);
}

test "curve panel: negative preview starts from zero when played" {
    var p = Panel{ .preview = -1.0, .playing = true };
    p.update(0.0);
    try std.testing.expectEqual(@as(f32, 0.0), p.preview);
}
