//! Builds sacd_extract from the vendored sacd-ripper. GPL-2.0: a separate
//! program the app starts, never linked into it.
const std = @import("std");

const root = "third_party/sacd-ripper";

/// Must match the release binaries: it is printed and written into files.
const version = "0.3.9.3-173-gc9af7d40a2a186aee1763ddc4c73f60c32270f8c";
const repo_url = "\"https://github.com/EuFlo/sacd-ripper.git\"";

pub fn add(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode) *std.Build.Step.Compile {
    const os = target.result.os.tag;
    const mod = b.createModule(.{
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .strip = true,
    });
    const exe = b.addExecutable(.{ .name = "sacd_extract", .root_module = mod });

    mod.addCMacro("_FILE_OFFSET_BITS", "64");
    mod.addCMacro("GIT_COMMIT_HASH", version);
    mod.addCMacro("GIT_REPO_URL", repo_url);
    if (os == .windows) {
        mod.addCMacro("UNICODE", "1");
        mod.addCMacro("_UNICODE", "1");
        exe.mingw_unicode_entry_point = true; // main.c has wmain
    }

    for ([_][]const u8{ "libcommon", "libdstdec", "libid3", "libsacd" }) |lib|
        mod.addIncludePath(b.path(b.fmt("{s}/libs/{s}", .{ root, lib })));
    mod.linkLibrary(iconv(b, target, optimize));

    const flags: []const []const u8 = &.{ "-fno-sanitize=undefined", "-w" };
    mod.addCSourceFiles(.{ .root = b.path(root), .files = &sources, .flags = flags });
    mod.addCSourceFile(.{ .file = b.path("tools/sacd_extract/no_xml.c"), .flags = flags });

    mod.linkSystemLibrary("pthread", .{});
    if (os == .windows) mod.linkSystemLibrary("ws2_32", .{}); // libcommon/socket.c
    return exe;
}

/// GNU libiconv 1.9 as a static library.
fn iconv(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode) *std.Build.Step.Compile {
    const dir = root ++ "/libs/libiconv";
    const mod = b.createModule(.{ .target = target, .optimize = optimize, .link_libc = true });
    const lib = b.addLibrary(.{ .name = "iconv", .root_module = mod, .linkage = .static });

    const iconv_h = b.addConfigHeader(.{
        .style = .{ .autoconf_at = b.path(dir ++ "/include/iconv.h.in") },
        .include_path = "iconv.h",
    }, .{
        .EILSEQ = "EILSEQ", // only used when errno.h lacks it; every libc we build for has it
        .ICONV_CONST = "const", // as config.h.in fixes it for iconv.c
    });
    const config_h = b.addConfigHeader(.{
        .style = .{ .autoconf_undef = b.path(dir ++ "/lib/config.h.in") },
        .include_path = "config.h",
    }, .{
        .HAVE_STDDEF_H = 1,
        .HAVE_STDLIB_H = 1,
        .HAVE_STRING_H = 1,
        .WORDS_LITTLEENDIAN = target.result.cpu.arch.endian() == .little,
        .HAVE_MBRTOWC = null,
        .HAVE_WCRTOMB = null,
        .HAVE_SETLOCALE = null,
        .HAVE_LANGINFO_CODESET = null,
        .ENABLE_EXTRA = 1, // SHIFT_JISX0213, one of the SACD text charsets
        .ENABLE_RELOCATABLE = null,
        .mbstate_t = null,
        .HAVE_ICONV = null,
        .HAVE_GETC_UNLOCKED = null,
        .INSTALLPREFIX = null,
    });
    const localcharset_h = b.addConfigHeader(.{
        .style = .{ .autoconf_at = b.path(dir ++ "/libcharset/include/localcharset.h.in") },
        .include_path = "localcharset.h",
    }, .{});
    for ([_]*std.Build.Step.ConfigHeader{ iconv_h, config_h, localcharset_h }) |h| mod.addConfigHeader(h);
    mod.addIncludePath(b.path(dir ++ "/lib"));
    lib.installConfigHeader(iconv_h);

    mod.addCMacro("HAVE_CONFIG_H", "1");
    // Never used: sacd_extract always names its charsets.
    mod.addCMacro("LIBDIR", "\"/nonexistent\"");
    // Makes "WCHAR_T" mean Unicode on every target, never the locale's charset.
    // clang only defines this for glibc.
    mod.addCMacro("__STDC_ISO_10646__", "201706L");
    mod.addCSourceFiles(.{
        .root = b.path(dir),
        .files = &.{ "lib/iconv.c", "libcharset/lib/localcharset.c" },
        // aliases_lookup is `__inline`: external only under GNU89 rules.
        .flags = &.{ "-fno-sanitize=undefined", "-w", "-fgnu89-inline" },
    });
    return lib;
}

const sources = [_][]const u8{
    "tools/sacd_extract/main.c",
    "tools/sacd_extract/getopt.c",
    "tools/sacd_extract/getopt1.c",
    "libs/libcommon/charset.c",
    "libs/libcommon/fileutils.c",
    "libs/libcommon/log.c",
    "libs/libcommon/logging.c",
    "libs/libcommon/pb_decode.c",
    "libs/libcommon/pb_encode.c",
    "libs/libcommon/socket.c",
    "libs/libcommon/timeout.c",
    "libs/libcommon/utils.c",
    "libs/libdstdec/buffer_pool.c",
    "libs/libdstdec/ccp_calc.c",
    "libs/libdstdec/dst_ac.c",
    "libs/libdstdec/dst_data.c",
    "libs/libdstdec/dst_decoder.c",
    "libs/libdstdec/dst_fram.c",
    "libs/libdstdec/dst_init.c",
    "libs/libdstdec/unpack_dst.c",
    "libs/libdstdec/yarn.c",
    "libs/libid3/id3.c",
    "libs/libid3/id3_frame.c",
    "libs/libid3/id3_frame_content.c",
    "libs/libid3/id3_frame_text.c",
    "libs/libid3/id3_frame_url.c",
    "libs/libid3/id3_tag.c",
    "libs/libid3/unicode.c",
    "libs/libsacd/cuesheet.c",
    "libs/libsacd/dsdiff.c",
    "libs/libsacd/dsf.c",
    "libs/libsacd/iso_writer.c",
    "libs/libsacd/sacd_input.c",
    "libs/libsacd/sacd_pb_stream.c",
    "libs/libsacd/sacd_reader.c",
    "libs/libsacd/sacd_ripper.pb.c",
    "libs/libsacd/scarletbook.c",
    "libs/libsacd/scarletbook_helpers.c",
    "libs/libsacd/scarletbook_id3.c",
    "libs/libsacd/scarletbook_output.c",
    "libs/libsacd/scarletbook_print.c",
    "libs/libsacd/scarletbook_read.c",
};

/// Shipped next to the binary, as the GPL and LGPL ask.
pub const licenses = [_]struct { src: []const u8, name: []const u8 }{
    .{ .src = root ++ "/COPYING", .name = "sacd-ripper-COPYING" },
    .{ .src = root ++ "/libs/libiconv/COPYING.LIB", .name = "libiconv-COPYING.LIB" },
    .{ .src = root ++ "/PIN", .name = "sacd-ripper-PIN" },
};
