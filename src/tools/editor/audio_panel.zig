//! The audio mixer workspace: buses, sends and a real 3-band EQ.
//!
//! Every control here writes the LIVE `Audio` fields through the system's
//! setters, never the shadow state in `bus.Registry`. Reads use `busGainRaw`,
//! because `busGain` folds mute to zero and would make a fader jump on mute.
//! No allocation, no Lua table and no device call happens inside `draw`.

const std = @import("std");
const ui = @import("ui");
const cimgui = ui.cimgui;
const engine = @import("engine");

const Audio = engine.audio.Audio;
const eq = engine.audio.eq;
const bus_count = engine.audio.bus.bus_count;

pub const Panel = struct {
    selected_bus: u8 = 0,
    selected_band: usize = 1,
    /// Set by the shell to the editor's queued save flag: writing project.config
    /// allocates, so the button only raises a flag for `preFrame`.
    save_flag: ?*bool = null,

    pub fn draw(self: *Panel, ctx: *ui.Context, audio: ?*Audio) void {
        ui.text.title(ctx, "Audio Mixer");
        const sys = audio orelse {
            ui.text.caption(ctx, "audio is disabled — no device and no null backend");
            return;
        };

        const stats = sys.stats();
        var head_buf: [192]u8 = undefined;
        ui.text.caption(ctx, std.fmt.bufPrint(&head_buf,
            "{s} · {d} Hz · {d} ch · {d} voices · {d} xruns · {d:.2} ms/buffer", .{
                sys.device.name,
                sys.output_rate,
                sys.channels,
                stats.voices_active,
                stats.xruns,
                @as(f64, @floatFromInt(sys.mixNsPerBuffer())) / 1e6,
            }) catch "mixer");

        cimgui.ember_ui_same_line(0, ctx.theme.metrics.gap() * 2);
        if (ui.Button(.{
            .ctx = ctx,
            .id = "audio.save",
            .text = "Save Mixer",
            .icon = .save,
            .variant = .secondary,
            .tooltip = "Write bus gains, mute and EQ to project.config",
        })) {
            if (self.save_flag) |flag| flag.* = true;
        }

        ui.layout.space(ctx, 1);
        const avail = ui.draw.contentAvail();
        const list_w = @min(@as(f32, 196), @max(avail.x * 0.26, 120));
        const pane_h = @max(avail.y - 4, 80);
        const child_flags: c_int = @intCast(ui.cimgui.ChildFlags.Borders);

        ui.cimgui.ember_ui_push_id_str(ui.cimgui.text("audio.mixer"));
        const list_visible = ui.cimgui.ember_ui_begin_child("buses", list_w, pane_h, child_flags, 0) != 0;
        if (list_visible) self.drawBusList(ctx, sys);
        ui.cimgui.ember_ui_end_child();
        ui.cimgui.ember_ui_same_line(0, ctx.theme.metrics.gap());
        const detail_visible = ui.cimgui.ember_ui_begin_child("detail", 0, pane_h, child_flags, 0) != 0;
        if (detail_visible) self.drawDetail(ctx, sys);
        ui.cimgui.ember_ui_end_child();
        ui.cimgui.ember_ui_pop_id();
    }

    fn drawBusList(self: *Panel, ctx: *ui.Context, sys: *Audio) void {
        ui.text.caption(ctx, "Buses");
        ui.layout.space(ctx, 0.5);
        var id_buf: [24]u8 = undefined;
        var value_buf: [32]u8 = undefined;
        var i: usize = 0;
        while (i < bus_count) : (i += 1) {
            const id: u8 = @intCast(i);
            const name = sys.busName(id);
            const label = if (name.len == 0) std.fmt.bufPrint(&value_buf, "bus {d}", .{i}) catch name else name;
            const trailing = if (sys.busMuted(id)) "mute" else std.fmt.bufPrint(&value_buf, "{d:.2}", .{sys.busGainRaw(id)}) catch "";
            const r = ui.list.row(.{
                .id = std.fmt.bufPrint(&id_buf, "ab.bus.{d}", .{i}) catch "ab.bus",
                .label = label,
                .icon = if (i == 0) .camera else .layers,
                .icon_box = true,
                .icon_tint = if (i == 0) ctx.theme.colors.accent_text else ctx.theme.colors.text_dim,
                .trailing = trailing,
                .selected = self.selected_bus == id,
            }, .{ .ctx = ctx });
            if (r.clicked) self.selected_bus = id;
        }
    }

    fn drawDetail(self: *Panel, ctx: *ui.Context, sys: *Audio) void {
        const id = self.selected_bus;
        const gap = ctx.theme.metrics.gap();
        ui.text.caption(ctx, std.fmt.bufPrint(&detail_buf, "bus {d} · {s}", .{
            id,
            sys.busName(id),
        }) catch "bus");

        // Master is a separate scalar from bus 0: it is applied after the sum,
        // with a different clamp. Showing both avoids conflating them.
        var master = sys.master_gain;
        if (ui.input.slider(.{
            .ctx = ctx, .id = "audio.master", .label = "Master",
            .value = &master, .min = 0, .max = 4, .label_slot = 64,
        })) sys.setMasterGain(master);

        var gain = sys.busGainRaw(id);
        if (ui.input.slider(.{
            .ctx = ctx, .id = "audio.bus.gain", .label = "Gain",
            .value = &gain, .min = 0, .max = 10, .label_slot = 64,
        })) sys.setBusGain(id, gain);

        var muted = sys.busMuted(id);
        if (ui.toggle.checkbox(.{ .ctx = ctx, .id = "audio.bus.mute", .label = "Mute", .value = &muted })) {
            sys.setBusMuted(id, muted);
        }
        cimgui.ember_ui_same_line(0, gap);
        var solo = sys.busSolo(id);
        if (ui.toggle.checkbox(.{
            .ctx = ctx, .id = "audio.bus.solo", .label = "Solo",
            .value = &solo, .disabled = id == 0,
        })) sys.setBusSolo(id, solo);

        self.drawSend(ctx, sys, id);
        ui.layout.space(ctx, 0.5);
        ui.cimgui.ember_ui_separator();
        ui.text.caption(ctx, "3-band EQ");
        self.drawEq(ctx, sys, id);
        ui.layout.space(ctx, 0.5);
        ui.text.caption(ctx, "Response");
        self.drawEqCurve(ctx, sys, id);
    }

    fn drawSend(self: *Panel, ctx: *ui.Context, sys: *Audio, id: u8) void {
        var options: [bus_count + 1]ui.select.Option = undefined;
        options[0] = .{ .value = engine.audio.no_send, .label = "— none —" };
        var i: usize = 0;
        while (i < bus_count) : (i += 1) {
            options[i + 1] = .{ .value = i, .label = sys.busName(@intCast(i)) };
        }
        var target: usize = sys.busSendTo(id);
        if (ui.Select(.{
            .ctx = ctx,
            .id = "audio.bus.send",
            .label = "Send",
            .options = &options,
            .selected = &target,
            .label_slot = 64,
            .disabled = id == 0,
        })) {
            sys.setBusSend(id, @intCast(target), sys.busSendAmount(id));
        }
        cimgui.ember_ui_same_line(0, ctx.theme.metrics.gap());
        var amount = sys.busSendAmount(id);
        if (ui.input.slider(.{
            .ctx = ctx, .id = "audio.bus.send.amount", .label = "Amount",
            .value = &amount, .min = 0, .max = 4, .label_slot = 60, .width = 120,
            .disabled = id == 0,
        })) sys.setBusSend(id, sys.busSendTo(id), amount);
        _ = self;
    }

    fn drawEq(self: *Panel, ctx: *ui.Context, sys: *Audio, id: u8) void {
        _ = self;
        const names = [_][]const u8{ "Low shelf", "Mid peak", "High shelf" };
        const kinds = [_]eq.BandKind{ .low_shelf, .peaking, .high_shelf };
        const gap = ctx.theme.metrics.gap();

        for (names, kinds, 0..) |name, kind, band| {
            var cfg = sys.busEq(id, band);
            cfg.kind = kind;
            var id_buf: [32]u8 = undefined;
            if (ui.toggle.checkbox(.{
                .ctx = ctx,
                .id = std.fmt.bufPrint(&id_buf, "audio.eq.on.{d}", .{band}) catch "audio.eq.on",
                .label = name,
                .value = &cfg.enabled,
            })) {
                sys.setBusEq(id, band, cfg);
            }
            cimgui.ember_ui_same_line(0, gap);
            var freq = cfg.freq_hz;
            if (ui.input.numberField(.{
                .ctx = ctx,
                .id = std.fmt.bufPrint(&id_buf, "audio.eq.freq.{d}", .{band}) catch "audio.eq.freq",
                .label = "Hz",
                .value = &freq,
                .speed = 10,
                .min = 20,
                .max = 20000,
                .format = "%.0f",
                .label_slot = 22,
                .width = 96,
            })) {
                cfg.freq_hz = freq;
                sys.setBusEq(id, band, cfg);
            }
            cimgui.ember_ui_same_line(0, gap);
            var db = cfg.gain_db;
            if (ui.input.slider(.{
                .ctx = ctx,
                .id = std.fmt.bufPrint(&id_buf, "audio.eq.db.{d}", .{band}) catch "audio.eq.db",
                .value = &db,
                .min = -18,
                .max = 18,
                .format = "%+.1f dB",
                .label_slot = 0,
                .width = 150,
            })) {
                cfg.gain_db = db;
                sys.setBusEq(id, band, cfg);
            }
            if (kind == .peaking) {
                cimgui.ember_ui_same_line(0, gap);
                var q = cfg.q;
                if (ui.input.numberField(.{
                    .ctx = ctx,
                    .id = "audio.eq.q",
                    .label = "Q",
                    .value = &q,
                    .speed = 0.02,
                    .min = 0.5,
                    .max = 4,
                    .format = "%.2f",
                    .label_slot = 16,
                    .width = 72,
                })) {
                    cfg.q = q;
                    sys.setBusEq(id, band, cfg);
                }
            }
        }
    }

    /// A response curve, drawn from the coefficients the device actually uses.
    /// `ui.CurveField` is a time easing, not a frequency response — reusing it
    /// would show a plausible-looking lie.
    fn drawEqCurve(self: *Panel, ctx: *ui.Context, sys: *Audio, id: u8) void {
        const t = &ctx.theme;
        const avail = ui.draw.contentAvail();
        const h = @min(@max(avail.y - 16, 60), 150);
        const hit = ui.widget.submit(ui.cimgui.text("audio.eq.canvas"), @max(avail.x, 1), h, false);
        const r = hit.rect;
        const list = ui.draw.itemList();
        list.rect(r, t.colors.bg, t.metrics.radius_sm());
        list.rectOutline(r, t.colors.border, t.metrics.radius_sm(), 1);

        // 0 dB line and the ±18 dB rails.
        const y0 = r.min.y + h * 0.5;
        list.line(.{ .x = r.min.x, .y = y0 }, .{ .x = r.max.x, .y = y0 }, t.colors.border_strong, 1);
        list.line(.{ .x = r.min.x, .y = r.min.y + 2 }, .{ .x = r.max.x, .y = r.min.y + 2 }, t.colors.border, 1);
        list.line(.{ .x = r.min.x, .y = r.max.y - 2 }, .{ .x = r.max.x, .y = r.max.y - 2 }, t.colors.border, 1);

        // A frequency grid, because an unlabelled response curve is decoration:
        // the user cannot tell a 100 Hz cut from a 1 kHz one. Lines land on the
        // same log scale the curve is sampled with.
        const marks = [_]struct { hz: f32, label: []const u8 }{
            .{ .hz = 100, .label = "100" },
            .{ .hz = 1000, .label = "1k" },
            .{ .hz = 10000, .label = "10k" },
        };
        for (marks) |mark| {
            const u = std.math.log(f32, 1000.0, mark.hz / 20.0);
            const gx = r.min.x + u * ui.draw.width(r);
            list.line(.{ .x = gx, .y = r.min.y + 2 }, .{ .x = gx, .y = r.max.y - 14 }, t.colors.border.withAlpha(0.6), 1);
            const tx = gx - ui.draw.textSize(mark.label).x * 0.5;
            list.text(.{ .x = tx, .y = r.max.y - 13 }, t.colors.text_faint, mark.label);
        }
        list.text(.{ .x = r.min.x + 4, .y = r.min.y + 3 }, t.colors.text_faint, "+18");
        list.text(.{ .x = r.min.x + 4, .y = r.max.y - 26 }, t.colors.text_faint, "-18");

        const samples: usize = 128;
        var prev: ui.cimgui.Vec2 = .{ .x = r.min.x, .y = y0 };
        var i: usize = 0;
        while (i <= samples) : (i += 1) {
            const u: f32 = @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(samples));
            const hz = 20.0 * std.math.pow(f32, 1000.0, u); // 20 Hz..20 kHz, log
            var db: f32 = 0;
            // A runtime loop: `continue` on a disabled band is a per-frame
            // decision, not a comptime one.
            for (0..eq.bands_per_bus) |b| {
                const band = sys.busEq(id, b);
                if (!band.enabled) continue;
                const coeffs = if (b < eq.bands_per_bus) eq.design(band, @floatFromInt(sys.output_rate)) else eq.flat;
                db += eq.magnitudeDb(coeffs, @floatFromInt(sys.output_rate), hz);
            }
            const p = ui.cimgui.Vec2{
                .x = r.min.x + u * ui.draw.width(r),
                .y = std.math.clamp(y0 - db / 18.0 * (h * 0.5), r.min.y + 2, r.max.y - 2),
            };
            if (i != 0) list.line(prev, p, t.colors.accent, 2.0);
            prev = p;
        }
        _ = self;
    }
};

var detail_buf: [96]u8 = undefined;
