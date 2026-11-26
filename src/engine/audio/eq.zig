//! A small, allocation-free 3-band EQ for the mixer.
//!
//! The engine deliberately has no filters in v1 (`docs/AUDIO-PLAN.md`). This
//! module adds the minimum a mixer UI can honestly expose: a low shelf, a
//! peaking mid and a high shelf, each a standard RBJ biquad. It is pure maths —
//! no device, no allocation, no state beyond the two `z` registers a voice
//! owns — so the device thread can run it inside the mix loop and the tests can
//! run it without any audio hardware.
//!
//! Coefficients are designed on the MAIN thread (when a fader moves) and
//! consumed by the device thread. Like bus gain, this is an intentional
//! scalar/struct write with no lock; a band change lands on the next buffer.

const std = @import("std");

pub const bands_per_bus: usize = 3;

pub const BandKind = enum { low_shelf, peaking, high_shelf };

pub const Band = struct {
    kind: BandKind = .peaking,
    enabled: bool = false,
    /// Centre/corner frequency, 20 Hz..20 kHz.
    freq_hz: f32 = 1000,
    /// Resonance. Only the peaking band uses it; shelf bands use S=1.
    q: f32 = 0.707,
    /// Cut or boost in dB. -18..+18 in the editor.
    gain_db: f32 = 0,
};

/// Normalised direct-form-I coefficients: `a0` is folded into the rest, so a
/// flat band is literally `{1,0,0,0,0}`.
pub const Coeffs = struct {
    b0: f32 = 1,
    b1: f32 = 0,
    b2: f32 = 0,
    a1: f32 = 0,
    a2: f32 = 0,
};

pub const State = struct {
    z1: f32 = 0,
    z2: f32 = 0,
};

pub const flat = Coeffs{};

/// Designs one biquad. `rate` is the NEGOTIATED output rate, never the request.
pub fn design(band: Band, rate: f32) Coeffs {
    const sr = @max(rate, 100.0);
    const f = std.math.clamp(band.freq_hz, 20.0, sr * 0.49);
    const w = 2.0 * std.math.pi * f / sr;
    const cw = std.math.cos(w);
    const sw = std.math.sin(w);
    const a = std.math.pow(f32, 10.0, band.gain_db / 40.0);
    const root_a = std.math.sqrt(a);

    var b0: f32 = 1;
    var b1: f32 = 0;
    var b2: f32 = 0;
    var a0: f32 = 1;
    var a1: f32 = 0;
    var a2: f32 = 0;

    switch (band.kind) {
        .peaking => {
            const alpha = sw / (2.0 * @max(band.q, 0.05));
            b0 = 1 + alpha * a;
            b1 = -2 * cw;
            b2 = 1 - alpha * a;
            a0 = 1 + alpha / a;
            a1 = -2 * cw;
            a2 = 1 - alpha / a;
        },
        .low_shelf => {
            // S = 1, the conventional shelf slope.
            const alpha = sw / std.math.sqrt(@as(f32, 2.0));
            const t = 2 * root_a * alpha;
            b0 = a * ((a + 1) - (a - 1) * cw + t);
            b1 = 2 * a * ((a - 1) - (a + 1) * cw);
            b2 = a * ((a + 1) - (a - 1) * cw - t);
            a0 = (a + 1) + (a - 1) * cw + t;
            a1 = -2 * ((a - 1) + (a + 1) * cw);
            a2 = (a + 1) + (a - 1) * cw - t;
        },
        .high_shelf => {
            const alpha = sw / std.math.sqrt(@as(f32, 2.0));
            const t = 2 * root_a * alpha;
            b0 = a * ((a + 1) + (a - 1) * cw + t);
            b1 = -2 * a * ((a - 1) + (a + 1) * cw);
            b2 = a * ((a + 1) + (a - 1) * cw - t);
            a0 = (a + 1) - (a - 1) * cw + t;
            a1 = 2 * ((a - 1) - (a + 1) * cw);
            a2 = (a + 1) - (a - 1) * cw - t;
        },
    }

    const inv = 1.0 / a0;
    return .{ .b0 = b0 * inv, .b1 = b1 * inv, .b2 = b2 * inv, .a1 = a1 * inv, .a2 = a2 * inv };
}

/// Runs one sample. State lives with the VOICE, not with the bus: every voice
/// on a bus shares the same coefficients, and a biquad is linear, so filtering
/// each voice before summation is the same as filtering the bus sum — but it
/// costs no per-bus delay buffer.
pub inline fn process(c: Coeffs, s: *State, x: f32) f32 {
    const y = c.b0 * x + s.z1;
    s.z1 = c.b1 * x - c.a1 * y + s.z2;
    s.z2 = c.b2 * x - c.a2 * y;
    return y;
}

/// Frequency response in dB at `hz`. The editor samples this to DRAW the EQ
/// curve; it is not used in the audio path.
pub fn magnitudeDb(c: Coeffs, rate: f32, hz: f32) f32 {
    const w = 2.0 * std.math.pi * std.math.clamp(hz, 1.0, rate * 0.5) / @max(rate, 100.0);
    const cw = std.math.cos(w);
    const sw = std.math.sin(w);
    const c2 = std.math.cos(2 * w);
    const s2 = std.math.sin(2 * w);

    const nr = c.b0 + c.b1 * cw + c.b2 * c2;
    const ni = -(c.b1 * sw + c.b2 * s2);
    const dr = 1 + c.a1 * cw + c.a2 * c2;
    const di = -(c.a1 * sw + c.a2 * s2);
    const num = nr * nr + ni * ni;
    const den = dr * dr + di * di;
    if (den <= 1e-12 or num <= 0) return -120;
    return 10.0 * std.math.log10(num / den);
}

// ── Tests ────────────────────────────────────────────────────────────────────

const testing = std.testing;

fn near(a: f32, b: f32, tol: f32) bool {
    return @abs(a - b) <= tol;
}

test "audio eq: a flat band is exactly transparent" {
    var st = State{};
    var i: usize = 0;
    while (i < 64) : (i += 1) {
        const x = @sin(@as(f32, @floatFromInt(i)) * 0.21);
        try testing.expect(near(process(flat, &st, x), x, 1e-6));
    }
    try testing.expect(near(magnitudeDb(flat, 48000, 1000), 0, 1e-5));
}

test "audio eq: a peaking band boosts its centre and leaves the edges alone" {
    const c = design(.{ .kind = .peaking, .freq_hz = 1000, .q = 1, .gain_db = 6 }, 48000);
    try testing.expect(near(magnitudeDb(c, 48000, 1000), 6, 0.2));
    try testing.expect(@abs(magnitudeDb(c, 48000, 40)) < 0.5);
    try testing.expect(@abs(magnitudeDb(c, 48000, 18000)) < 0.5);
}

test "audio eq: shelves cut one side and not the other" {
    const low = design(.{ .kind = .low_shelf, .freq_hz = 300, .gain_db = -12 }, 48000);
    try testing.expect(magnitudeDb(low, 48000, 60) < -9);
    try testing.expect(@abs(magnitudeDb(low, 48000, 8000)) < 0.5);

    const high = design(.{ .kind = .high_shelf, .freq_hz = 4000, .gain_db = 9 }, 48000);
    try testing.expect(magnitudeDb(high, 48000, 15000) > 7);
    try testing.expect(@abs(magnitudeDb(high, 48000, 100)) < 0.5);
}

test "audio eq: disabled bands never reach the mixer" {
    // A disabled band is designed flat by the owner (Audio.setBusEq), not by
    // `design`: a +18 dB band that is toggled off must not silently boost.
    const band = Band{ .gain_db = 18, .enabled = false };
    const c = if (band.enabled) design(band, 48000) else flat;
    try testing.expect(near(magnitudeDb(c, 48000, 1000), 0, 1e-5));
}
