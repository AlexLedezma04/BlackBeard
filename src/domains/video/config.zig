//! What Convert Video can be set to.

pub const Container = enum {
    mkv,
    mp4,

    pub fn label(self: Container) []const u8 {
        return switch (self) {
            .mkv => "MKV",
            .mp4 => "MP4",
        };
    }
};

pub const Quality = enum {
    high,
    balanced,
    small,
    /// Only the other tracks change, which is quick.
    keep,

    pub fn label(self: Quality) []const u8 {
        return switch (self) {
            .high => "High",
            .balanced => "Balanced",
            .small => "Small file",
            .keep => "Keep video as is",
        };
    }
};

pub const Audio = enum {
    copy,
    /// Tracks that are small already are copied too.
    compress,

    pub fn label(self: Audio) []const u8 {
        return switch (self) {
            .copy => "Keep as is",
            .compress => "Lossless to AAC",
        };
    }
};

pub const Config = struct {
    container: Container = .mkv,
    quality: Quality = .balanced,
    audio: Audio = .copy,
};
