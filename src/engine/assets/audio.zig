// Audio asset support using miniaudio.
// Loads .wav, .ogg, .mp3 files into the sound bank format.

const std = @import("std");

// The eight decoder symbols this importer uses, declared by hand.
//
// Zig 0.17 removed `@cImport`. Translating the full 4 MB miniaudio.h crashed
// the compiler, so the ABI is spelled out here instead: the C implementation is
// still the real `miniaudio_impl.c` compiled once in build.zig. `ma_decoder` is
// opaque to callers — an over-sized, 16-byte-aligned block is a safe slot for
// the real struct — and the output format is read through the public accessor
// rather than by reaching into that struct's fields.
const ma = struct {
    pub const ma_uint64 = u64;
    pub const MA_SUCCESS: c_int = 0;
    pub const MA_AT_END: c_int = 1;
    pub const ma_decoder = extern struct {
        storage: [8192]u8 align(16),
    };
    pub extern fn ma_decoder_init_file(path: [*:0]const u8, config: ?*const anyopaque, decoder: *ma_decoder) c_int;
    pub extern fn ma_decoder_uninit(decoder: *ma_decoder) c_int;
    pub extern fn ma_decoder_read_pcm_frames(decoder: *ma_decoder, out: *anyopaque, frames: ma_uint64, read: *ma_uint64) c_int;
    pub extern fn ma_decoder_get_length_in_pcm_frames(decoder: *ma_decoder, length: *ma_uint64) c_int;
    pub extern fn ma_decoder_get_data_format(decoder: *ma_decoder, format: *c_int, channels: *u32, sample_rate: *u32, channel_map: ?*c_int, channel_map_cap: usize) c_int;
};

/// Decoded sound owned by the asset manager.
pub const DecodedSound = struct {
    frames: u32,
    channels: u16,
    sampleRate: u32,
    samples: []f32,

    pub fn isEmpty(self: *const DecodedSound) bool {
        return self.frames == 0 or self.samples.len == 0;
    }
};

/// Audio payload owned by the asset manager.
pub const AudioPayload = struct {
    sound: DecodedSound,
    path: [256]u8,
};

/// Load an audio file using miniaudio.
pub fn load(allocator: std.mem.Allocator, path: []const u8) !AudioPayload {
    var decoder: ma.ma_decoder = undefined;

    // Initialize decoder from file. 0.17 removed `dupeZ`, so the caller hands
    // us a NUL-terminated pointer (see image.zig for the same pattern).
    const path_z = try allocator.alloc(u8, path.len + 1);
    defer allocator.free(path_z);
    @memcpy(path_z[0..path.len], path);
    path_z[path.len] = 0;
    const result = ma.ma_decoder_init_file(@ptrCast(path_z.ptr), null, &decoder);
    if (result != ma.MA_SUCCESS) {
        return error.FileNotFound;
    }
    defer ma.ma_decoder_uninit(&decoder);

    // Output format through the public accessor, not the opaque struct.
    var format: c_int = 0;
    var channels: u32 = 0;
    var sampleRate: u32 = 0;
    _ = ma.ma_decoder_get_data_format(&decoder, &format, &channels, &sampleRate, null, 0);
    _ = format;

    // Get total length in frames
    var lengthFrames: ma.ma_uint64 = 0;
    const lengthResult = ma.ma_decoder_get_length_in_pcm_frames(&decoder, &lengthFrames);
    if (lengthResult != ma.MA_SUCCESS) {
        // Length unknown - we'll need to read all frames
        lengthFrames = 0;
    }

    // Calculate total samples needed
    const framesPerChannel: u64 = if (lengthFrames > 0) lengthFrames else 65536; // fallback buffer
    const totalSamples: usize = @intCast(framesPerChannel * channels);

    // Allocate samples buffer
    var samples: []f32 = try allocator.alloc(f32, totalSamples);
    defer if (lengthResult != ma.MA_SUCCESS) allocator.free(samples); // free on error

    // Read all frames
    var framesRead: ma.ma_uint64 = 0;
    const readResult = ma.ma_decoder_read_pcm_frames(&decoder, samples.ptr, framesPerChannel, &framesRead);

    if (readResult != ma.MA_SUCCESS and readResult != ma.MA_AT_END) {
        allocator.free(samples);
        return error.UnsupportedFormat;
    }

    const actualFrames: u32 = @intCast(framesRead);
    const actualSamples: usize = @intCast(framesRead * channels);

    // Resize to actual size if we over-allocated
    if (actualSamples < totalSamples) {
        samples = samples[0..actualSamples];
    }

    // Copy path
    const p: [256]u8 = std.mem.zeroes([256]u8);
    std.mem.copy(path, &p);

    return .{
        .sound = .{
            .frames = actualFrames,
            .channels = @intCast(channels),
            .sampleRate = @intCast(sampleRate),
            .samples = samples,
        },
        .path = p,
    };
}

pub fn fileExtension(path: []const u8) ?[]const u8 {
    var i: isize = path.len - 1;
    while (i >= 0 and path[i] != '/' and path[i] != '\\') |c| {
        if (c == '.') return path[i + 1 ..];
        i -= 1;
    }
    return null;
}