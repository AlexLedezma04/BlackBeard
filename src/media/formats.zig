const std = @import("std");
const strings = @import("../text/strings.zig");

pub const AudioFormat = enum {
    mp3,
    wav,
    wv,
    flac,
    ape,
    ogg,
    aac,
    /// ALAC in an .m4a file.
    alac,
    dsf,
    dff,
    aob,
    mlp,
    aiff,
    iso,

    pub fn extension(self: AudioFormat) []const u8 {
        return if (self == .alac) "m4a" else @tagName(self);
    }

    pub fn fromExtension(ext: []const u8) ?AudioFormat {
        const e = strings.trim(ext);
        inline for (comptime std.enums.values(AudioFormat)) |f| {
            if (std.ascii.eqlIgnoreCase(e, comptime f.extension())) return f;
        }
        return null;
    }
};
