//! Zig 0.17 removed `std.fmt.bufPrintZ`. Most of its users needed exactly one
//! thing: a stack buffer formatted as text AND NUL-terminated for a C API
//! (ImGui IDs, Lua source chunks, `/proc` paths). This is that, with the same
//! signature, so the call sites do not have to grow a manual terminator dance.

const std = @import("std");

pub fn bufPrintZ(buf: []u8, comptime format: []const u8, args: anytype) ![:0]u8 {
    const text = try std.fmt.bufPrint(buf, format, args);
    if (text.len >= buf.len) return error.NoSpaceLeft;
    buf[text.len] = 0;
    return buf[0..text.len :0];
}
