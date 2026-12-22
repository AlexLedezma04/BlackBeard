const std = @import("std");

/// Stereo, 44.1 kHz, 16-bit.
pub fn silence(gpa: std.mem.Allocator, frames: u32) ![]u8 {
    const data_len = frames * 4;
    const bytes = try gpa.alloc(u8, 44 + data_len);
    @memset(bytes, 0);
    @memcpy(bytes[0..4], "RIFF");
    put(u32, bytes, 4, 36 + data_len);
    @memcpy(bytes[8..16], "WAVEfmt ");
    put(u32, bytes, 16, 16); // fmt chunk size
    put(u16, bytes, 20, 1); // PCM
    put(u16, bytes, 22, 2); // channels
    put(u32, bytes, 24, 44100); // sample rate
    put(u32, bytes, 28, 44100 * 4); // byte rate
    put(u16, bytes, 32, 4); // block align
    put(u16, bytes, 34, 16); // bits per sample
    @memcpy(bytes[36..40], "data");
    put(u32, bytes, 40, data_len);
    return bytes;
}

fn put(comptime T: type, bytes: []u8, offset: usize, value: T) void {
    std.mem.writeInt(T, bytes[offset..][0..@sizeOf(T)], value, .little);
}
