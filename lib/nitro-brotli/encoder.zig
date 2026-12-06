//! Nitro v3.11.2 CompressLevel with an empty dictionary and the default 22-bit window.
const std = @import("std");

const Encoder = opaque {};
const Allocate = *const fn (?*anyopaque, usize) callconv(.c) ?*anyopaque;
const Free = *const fn (?*anyopaque, ?*anyopaque) callconv(.c) void;
extern fn BrotliEncoderCreateInstance(?Allocate, ?Free, ?*anyopaque) ?*Encoder;
extern fn BrotliEncoderDestroyInstance(*Encoder) void;
extern fn BrotliEncoderMaxCompressedSize(usize) usize;
extern fn BrotliEncoderSetParameter(*Encoder, c_int, u32) c_int;
extern fn BrotliEncoderIsFinished(*Encoder) c_int;
extern fn BrotliEncoderCompressStream(*Encoder, c_int, *usize, *[*]const u8, *usize, *[*]u8, *usize) c_int;

pub fn compressedSize(allocator: std.mem.Allocator, input: []const u8, level: u32) !usize {
    if (level > 11) return error.InvalidBrotliLevel;
    const padding = (input.len >> 10) * 8 + 64;
    const bound = std.math.add(usize, input.len, padding) catch return error.EnvelopeTooLarge;
    const capacity = @max(bound, BrotliEncoderMaxCompressedSize(input.len));
    const output = try allocator.alloc(u8, capacity);
    defer allocator.free(output);
    const state = BrotliEncoderCreateInstance(null, null, null) orelse return error.OutOfMemory;
    defer BrotliEncoderDestroyInstance(state);
    const quality = 1;
    const window = 2;
    if (BrotliEncoderSetParameter(state, quality, level) == 0 or
        BrotliEncoderSetParameter(state, window, 22) == 0) return error.BrotliConfiguration;

    var remaining = input.len;
    var source = input.ptr;
    var space = output.len;
    var dest = output.ptr;
    var written: usize = 0;
    const finish = 2;
    if (BrotliEncoderCompressStream(state, finish, &remaining, &source, &space, &dest, &written) == 0 or
        BrotliEncoderIsFinished(state) == 0 or remaining != 0) return error.BrotliCompression;
    return written;
}
