//! What Convert Video can be set to.

pub const Container = enum {
    mkv,
    mp4,
    webm,
    mov,
    avi,

    pub fn label(self: Container) []const u8 {
        return switch (self) {
            .mkv => "MKV",
            .mp4 => "MP4",
            .webm => "WebM",
            .mov => "MOV",
            .avi => "AVI",
        };
    }

    /// The others get MPEG-4, which is bigger.
    pub fn holdsAv1(self: Container) bool {
        return self != .mov and self != .avi;
    }
};

pub const Quality = enum {
    same,
    small,
    keep,

    pub fn label(self: Quality) []const u8 {
        return switch (self) {
            .same => "Smaller, looks the same",
            .small => "Smallest, some loss",
            .keep => "Keep as is (fast)",
        };
    }
};

pub const Audio = enum {
    copy,
    compress,

    pub fn label(self: Audio) []const u8 {
        return switch (self) {
            .copy => "Keep as is",
            .compress => "Compress large tracks",
        };
    }
};

pub const Config = struct {
    container: Container = .mkv,
    quality: Quality = .same,
    audio: Audio = .copy,

    /// Video is converted only when the file type cannot hold it.
    pub fn keepsVideo(self: Config) bool {
        return self.quality == .keep or !self.container.holdsAv1();
    }
};
