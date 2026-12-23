const std = @import("std");
const sacd_extract = @import("tools/sacd_extract/sacd_extract.zig");

const sdl_root = "third_party/SDL3-3.4.20";

const size_limit = 2 * 1024 * 1024;

const helper_size_limit = 12 * 1024 * 1024;

const helper_targets = [_]struct { name: []const u8, query: std.Target.Query }{
    .{ .name = "linux-x86_64", .query = .{ .cpu_arch = .x86_64, .os_tag = .linux, .abi = .musl } },
    .{ .name = "linux-aarch64", .query = .{ .cpu_arch = .aarch64, .os_tag = .linux, .abi = .musl } },
    .{ .name = "windows-x86_64", .query = .{ .cpu_arch = .x86_64, .os_tag = .windows, .abi = .gnu } },
    .{ .name = "windows-aarch64", .query = .{ .cpu_arch = .aarch64, .os_tag = .windows, .abi = .gnu } },
    .{ .name = "macos-x86_64", .query = .{ .cpu_arch = .x86_64, .os_tag = .macos, .os_version_min = .{ .semver = .{ .major = 11, .minor = 0, .patch = 0 } } } },
    .{ .name = "macos-aarch64", .query = .{ .cpu_arch = .aarch64, .os_tag = .macos, .os_version_min = .{ .semver = .{ .major = 11, .minor = 0, .patch = 0 } } } },
};

/// macOS needs its SDK, so it is checked on a mac.
const size_targets = [_]struct { name: []const u8, query: std.Target.Query }{
    .{ .name = "linux-x86_64", .query = .{ .cpu_arch = .x86_64, .os_tag = .linux, .abi = .gnu } },
    .{ .name = "linux-aarch64", .query = .{ .cpu_arch = .aarch64, .os_tag = .linux, .abi = .gnu } },
    .{ .name = "windows-x86_64", .query = .{ .cpu_arch = .x86_64, .os_tag = .windows } },
    .{ .name = "windows-aarch64", .query = .{ .cpu_arch = .aarch64, .os_tag = .windows } },
};

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{ .preferred_optimize_mode = .small });

    const win_resource = b.option(std.Build.LazyPath, "win-resource", "Windows resource script (.rc) for the exe");

    const assets = b.createModule(.{ .root_source_file = b.path("assets/assets.zig") });
    const exe = addApp(b, target, optimize, assets, win_resource);
    b.installArtifact(exe);

    // Where the app looks for it (src/tools/locate.zig). Packages for other
    // targets get theirs from the `helpers` step.
    const host_sacd_extract = sacd_extract.add(b, b.graph.host, .ReleaseFast);
    if (target.query.isNative()) {
        const dir = if (target.result.os.tag == .macos) "Helpers" else "bin/bin";
        b.getInstallStep().dependOn(&b.addInstallArtifact(host_sacd_extract, .{ .dest_dir = .{ .override = .{ .custom = dir } } }).step);
    }

    // The installed copy: the one in the cache has no helpers next to it.
    const run = b.addRunFile(.{ .relative = .{ .base = .install_bin, .sub_path = exe.out_filename } });
    run.step.dependOn(b.getInstallStep());
    b.step("run", "Run BlackBeard").dependOn(&run.step);

    const sdl_free = b.createModule(.{
        .root_source_file = b.path("src/tests.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "assets", .module = assets }},
    });
    addStb(b, sdl_free, target, optimize);
    const child = b.addExecutable(.{
        .name = "bb-test-child",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/child.zig"),
            .target = b.graph.host,
            .optimize = .Debug,
        }),
    });
    const test_options = b.addOptions();
    test_options.addOptionPath("child", child.getEmittedBin());
    test_options.addOptionPath("make_test_iso", b.path("tools/sacd_extract/make_test_iso.py"));
    test_options.addOptionPath("make_inputs", b.path("tools/ffmpeg/make_inputs.py"));
    test_options.addOptionPath("sacd_extract", host_sacd_extract.getEmittedBin());
    // Tests that need these skip when `tools/ffmpeg/build.sh` or `smoke.sh` was not run.
    test_options.addOption([]const u8, "tools_dir", b.root.joinString(b.allocator, b.pathJoin(&.{ ".cache", "helpers", b.fmt("ffmpeg-{s}", .{ffmpegVersion(b)}), hostHelperTarget(b), "bin" })) catch @panic("OOM"));
    test_options.addOption([]const u8, "fixtures_dir", b.root.joinString(b.allocator, b.pathJoin(&.{ ".cache", "fixtures" })) catch @panic("OOM"));
    const test_step = b.step("test", "Run SDL-free unit and integration tests");
    const test_options_mod = test_options.createModule();
    const unit_step = b.step("test-unit", "Run only the unit tests (about a second)");
    addTests(b, unit_step, sdl_free);
    test_step.dependOn(unit_step);
    // One program per file, so the slow ones run at the same time.
    for ([_][]const u8{ "proc", "split", "sacd", "probe", "convert", "convert_queue" }) |name| {
        addTests(b, test_step, b.createModule(.{
            .root_source_file = b.path(b.fmt("tests/{s}.zig", .{name})),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "blackbeard", .module = sdl_free },
                .{ .name = "test_options", .module = test_options_mod },
            },
        }));
    }

    const size_check_exe = b.addExecutable(.{
        .name = "size_check",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/size_check.zig"),
            .target = b.graph.host,
        }),
    });

    const size = b.addRunArtifact(size_check_exe);
    size.addArg(b.fmt("{d}", .{size_limit}));
    for (size_targets) |t| {
        size.addArg(t.name);
        size.addFileArg(addApp(b, b.resolveTargetQuery(t.query), .ReleaseSmall, assets, null).getEmittedBin());
    }
    b.step("size", "Fail if a release exe is over 2 MiB").dependOn(&size.step);

    // Built by tools/ffmpeg/build.sh, so the paths are plain strings.
    const size_tools = b.addRunArtifact(size_check_exe);
    size_tools.has_side_effects = true;
    size_tools.setCwd(b.path(".")); // the helper paths below are relative to the build root
    size_tools.addArg(b.fmt("{d}", .{helper_size_limit}));
    const version = ffmpegVersion(b);
    for (helper_targets) |t| {
        const name = t.name;
        const suffix = if (std.mem.startsWith(u8, name, "windows-")) ".exe" else "";
        for ([_][]const u8{ "ffmpeg", "ffprobe" }) |tool| {
            size_tools.addArg(name);
            size_tools.addArg(b.pathJoin(&.{ ".cache", "helpers", b.fmt("ffmpeg-{s}", .{version}), name, "bin", b.fmt("{s}{s}", .{ tool, suffix }) }));
        }
    }
    b.step("size-tools", "Fail if ffmpeg + ffprobe are over 12 MiB for a target (build them with tools/ffmpeg/build.sh)").dependOn(&size_tools.step);

    const helpers = b.step("helpers", "Build sacd_extract for the 6 helper targets into zig-out/helpers/");
    for (helper_targets) |t| {
        const helper = sacd_extract.add(b, b.resolveTargetQuery(t.query), .ReleaseFast);
        const dir = b.fmt("helpers/{s}", .{t.name});
        helpers.dependOn(&b.addInstallArtifact(helper, .{ .dest_dir = .{ .override = .{ .custom = b.fmt("{s}/bin", .{dir}) } } }).step);
        for (sacd_extract.licenses) |l| helpers.dependOn(&b.addInstallFile(b.path(l.src), b.fmt("{s}/licenses/{s}", .{ dir, l.name })).step);
    }
}

fn hostHelperTarget(b: *std.Build) []const u8 {
    const host = b.graph.host.result;
    for (helper_targets) |t| {
        if (t.query.cpu_arch == host.cpu.arch and t.query.os_tag == host.os.tag) return t.name;
    }
    return "none";
}

/// From the `ffmpeg <version> <url> <sha256>` line of sources.txt.
fn ffmpegVersion(b: *std.Build) []const u8 {
    const text = b.root.root_dir.handle.readFileAlloc(b.graph.io, "tools/ffmpeg/sources.txt", b.allocator, .limited(64 * 1024)) catch |err|
        std.debug.panic("cannot read tools/ffmpeg/sources.txt: {t}", .{err});
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (!std.mem.startsWith(u8, line, "ffmpeg ")) continue;
        var fields = std.mem.tokenizeScalar(u8, line, ' ');
        _ = fields.next();
        return fields.next() orelse @panic("tools/ffmpeg/sources.txt: no version on the ffmpeg line");
    }
    @panic("tools/ffmpeg/sources.txt: no ffmpeg line");
}

fn addApp(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode, assets: *std.Build.Module, win_resource: ?std.Build.LazyPath) *std.Build.Step.Compile {
    const sdl_c = b.addTranslateC(.{
        .root_source_file = b.path("src/platform/sdl.h"),
        .target = target,
        .optimize = optimize,
    });
    sdl_c.addIncludePath(b.path(sdl_root ++ "/include"));

    const exe = b.addExecutable(.{
        .name = "blackbeard",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .unwind_tables = unwindTables(target, optimize),
            .imports = &.{
                .{ .name = "sdl", .module = sdl_c.createModule() },
                .{ .name = "assets", .module = assets },
            },
        }),
    });
    const options = b.addOptions();
    options.addOption([:0]const u8, "version", @import("build.zig.zon").version);
    exe.root_module.addOptions("build_options", options);
    exe.root_module.linkLibrary(buildSdl(b, target, optimize));
    addStb(b, exe.root_module, target, optimize);
    if (target.result.os.tag == .macos) addMacSdk(b, target, exe.root_module);
    if (target.result.os.tag == .windows) exe.subsystem = .windows;
    if (target.result.os.tag == .windows) exe.root_module.addWin32ResourceFile(.{ .file = win_resource orelse windowsResource(b) });
    return exe;
}

fn windowsResource(b: *std.Build) std.Build.LazyPath {
    const version = std.SemanticVersion.parse(@import("build.zig.zon").version) catch @panic("bad version in build.zig.zon");
    const files = b.addWriteFiles();
    _ = files.addCopyFile(b.path("assets/icons/blackbeard.ico"), "blackbeard.ico");
    return files.add("blackbeard.rc", b.fmt(
        \\1 ICON "blackbeard.ico"
        \\1 VERSIONINFO
        \\FILEVERSION {0d},{1d},{2d},0
        \\PRODUCTVERSION {0d},{1d},{2d},0
        \\FILEOS 0x40004
        \\FILETYPE 0x1
        \\BEGIN
        \\  BLOCK "StringFileInfo"
        \\  BEGIN
        \\    BLOCK "040904B0"
        \\    BEGIN
        \\      VALUE "FileDescription", "BlackBeard Media Manager"
        \\      VALUE "FileVersion", "{0d}.{1d}.{2d}"
        \\      VALUE "LegalCopyright", "Copyright (c) 2026 Alex Ledezma. MIT license."
        \\      VALUE "ProductName", "BlackBeard"
        \\      VALUE "ProductVersion", "{0d}.{1d}.{2d}"
        \\      VALUE "OriginalFilename", "blackbeard.exe"
        \\    END
        \\  END
        \\  BLOCK "VarFileInfo"
        \\  BEGIN
        \\    VALUE "Translation", 0x409, 1200
        \\  END
        \\END
        \\
    , .{ version.major, version.minor, version.patch }));
}

fn addStb(b: *std.Build, mod: *std.Build.Module, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode) void {
    const stb_c = b.addTranslateC(.{
        .root_source_file = b.path("third_party/stb/stb.h"),
        .link_libc = true,
        .target = target,
        .optimize = optimize,
    });
    mod.addImport("stb", stb_c.createModule());
    mod.link_libc = true;
    mod.addCSourceFile(.{ .file = b.path("third_party/stb/stb_truetype.c"), .flags = &.{"-fno-sanitize=undefined"} });
}

/// Zig looks for Apple's SDK by itself only when no target is given.
fn addMacSdk(b: *std.Build, target: std.Build.ResolvedTarget, mod: *std.Build.Module) void {
    const sdk = std.zig.system.darwin.getSdk(b.allocator, b.graph.io, &target.result) orelse return;
    mod.addSystemFrameworkPath(.{ .cwd_relative = b.pathJoin(&.{ sdk, "System/Library/Frameworks" }) });
    mod.addSystemIncludePath(.{ .cwd_relative = b.pathJoin(&.{ sdk, "usr/include" }) });
    mod.addLibraryPath(.{ .cwd_relative = b.pathJoin(&.{ sdk, "usr/lib" }) });
}

/// Nothing unwinds the stack in a Linux release; Windows needs the tables for SEH.
fn unwindTables(target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode) ?std.builtin.UnwindTables {
    return if (target.result.os.tag == .windows or optimize == .debug) null else .none;
}

fn buildSdl(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode) *std.Build.Step.Compile {
    const os = target.result.os.tag;
    const mod = b.createModule(.{
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .unwind_tables = unwindTables(target, optimize),
    });
    const lib = b.addLibrary(.{ .name = "SDL3", .root_module = mod, .linkage = .static });
    // Lets the linker drop every SDL part we never call.
    lib.link_function_sections = true;
    lib.link_data_sections = true;

    mod.addIncludePath(b.path(sdl_root ++ "/include"));
    mod.addIncludePath(b.path(sdl_root ++ "/include/build_config"));
    mod.addIncludePath(b.path(sdl_root ++ "/src"));
    mod.addIncludePath(b.path(sdl_root ++ "/src/video/khronos"));
    mod.addCMacro("SDL_STATIC_LIB", "1");
    mod.addCMacro("SDL_LEAN_AND_MEAN", "1");
    mod.addCMacro("SDL_DISABLE_STB", "1"); // no PNG/JPEG loading

    const flags: []const []const u8 = &.{ "-fno-sanitize=undefined", "-Wno-deprecated-declarations" };
    const root = b.path(sdl_root ++ "/src");

    mod.addCSourceFiles(.{ .root = root, .files = &common_sources, .flags = flags });

    switch (os) {
        .windows => {
            mod.addCSourceFiles(.{ .root = root, .files = &windows_sources, .flags = flags });
            for ([_][]const u8{
                "user32", "gdi32", "shell32", "ole32",    "oleaut32", "advapi32",
                "winmm",  "imm32", "version", "setupapi", "cfgmgr32", "kernel32",
            }) |name| mod.linkSystemLibrary(name, .{});
        },
        .linux => {
            mod.addIncludePath(b.path("third_party/X11/include"));
            mod.addIncludePath(b.path("third_party/wayland/include"));
            mod.addIncludePath(b.path("third_party/wayland/generated"));
            mod.addCSourceFiles(.{ .root = root, .files = &linux_sources, .flags = flags });
            for (wayland_protocols) |name| mod.addCSourceFile(.{
                .file = b.path(b.fmt("third_party/wayland/generated/{s}-protocol.c", .{name})),
                .flags = flags,
            });
        },
        .macos => {
            addMacSdk(b, target, mod);
            mod.addCSourceFiles(.{ .root = root, .files = &macos_sources, .flags = flags ++ .{"-fobjc-arc"} });
            for ([_][]const u8{
                "Carbon", "Cocoa", "CoreMedia", "CoreVideo", "Foundation", "IOKit", "OpenGL", "QuartzCore", "UniformTypeIdentifiers",
            }) |name| mod.linkFramework(name, .{});
        },
        else => @panic("BlackBeard builds SDL for Windows, Linux and macOS only"),
    }

    return lib;
}

const common_sources = [_][]const u8{
    "SDL.c",
    "SDL_assert.c",
    "SDL_error.c",
    "SDL_guid.c",
    "SDL_hashtable.c",
    "SDL_hints.c",
    "SDL_list.c",
    "SDL_log.c",
    "SDL_properties.c",
    "SDL_utils.c",
    "atomic/SDL_atomic.c",
    "atomic/SDL_spinlock.c",
    "cpuinfo/SDL_cpuinfo.c",
    "dialog/SDL_dialog.c",
    "dialog/SDL_dialog_utils.c",
    "events/imKStoUCS.c",
    "events/SDL_categories.c",
    "events/SDL_clipboardevents.c",
    "events/SDL_displayevents.c",
    "events/SDL_dropevents.c",
    "events/SDL_events.c",
    "events/SDL_eventwatch.c",
    "events/SDL_keyboard.c",
    "events/SDL_keymap.c",
    "events/SDL_keysym_to_keycode.c",
    "events/SDL_keysym_to_scancode.c",
    "events/SDL_mouse.c",
    "events/SDL_pen.c",
    "events/SDL_quit.c",
    "events/SDL_scancode_tables.c",
    "events/SDL_touch.c",
    "events/SDL_windowevents.c",
    "filesystem/SDL_filesystem.c",
    "io/SDL_asyncio.c",
    "io/SDL_iostream.c",
    "io/generic/SDL_asyncio_generic.c",
    "main/SDL_main_callbacks.c",
    "main/generic/SDL_sysmain_callbacks.c",
    "locale/SDL_locale.c",
    "misc/SDL_url.c",
    "process/SDL_process.c",
    "render/SDL_render.c",
    "render/opengl/SDL_render_gl.c",
    "render/opengl/SDL_shaders_gl.c",
    "stdlib/SDL_crc16.c",
    "stdlib/SDL_crc32.c",
    "stdlib/SDL_getenv.c",
    "stdlib/SDL_iconv.c",
    "stdlib/SDL_malloc.c",
    "stdlib/SDL_memcpy.c",
    "stdlib/SDL_memmove.c",
    "stdlib/SDL_memset.c",
    "stdlib/SDL_mslibc.c",
    "stdlib/SDL_murmur3.c",
    "stdlib/SDL_qsort.c",
    "stdlib/SDL_random.c",
    "stdlib/SDL_stdlib.c",
    "stdlib/SDL_string.c",
    "stdlib/SDL_strtokr.c",
    "thread/SDL_thread.c",
    "time/SDL_time.c",
    "timer/SDL_timer.c",
    "video/SDL_blit.c",
    "video/SDL_blit_copy.c",
    "video/SDL_blit_slow.c",
    "video/SDL_bmp.c",
    "video/SDL_clipboard.c",
    "video/SDL_egl.c",
    "video/SDL_fillrect.c",
    "video/SDL_pixels.c",
    "video/SDL_rect.c",
    "video/SDL_rotate.c",
    "video/SDL_stb.c",
    "video/SDL_stretch.c",
    "video/SDL_surface.c",
    "video/SDL_video.c",
    "video/SDL_yuv.c",
};

const windows_sources = [_][]const u8{
    "core/windows/SDL_hid.c",
    "core/windows/SDL_windows.c",
    "dialog/windows/SDL_windowsdialog.c",
    "filesystem/windows/SDL_sysfilesystem.c",
    "filesystem/windows/SDL_sysfsops.c",
    "loadso/windows/SDL_sysloadso.c",
    "process/dummy/SDL_dummyprocess.c",
    "locale/windows/SDL_syslocale.c",
    "misc/windows/SDL_sysurl.c",
    "thread/windows/SDL_syscond_cv.c",
    "thread/windows/SDL_sysmutex.c",
    "thread/windows/SDL_sysrwlock_srw.c",
    "thread/windows/SDL_syssem.c",
    "thread/windows/SDL_systhread.c",
    "thread/windows/SDL_systls.c",
    "thread/generic/SDL_syscond.c",
    "thread/generic/SDL_sysrwlock.c",
    "time/windows/SDL_systime.c",
    "timer/windows/SDL_systimer.c",
    "video/windows/SDL_windowsclipboard.c",
    "video/windows/SDL_windowsevents.c",
    "video/windows/SDL_windowsframebuffer.c",
    "video/windows/SDL_windowsgameinput.cpp",
    "video/windows/SDL_windowskeyboard.c",
    "video/windows/SDL_windowsmessagebox.c",
    "video/windows/SDL_windowsmodes.c",
    "video/windows/SDL_windowsmouse.c",
    "video/windows/SDL_windowsopengl.c",
    "video/windows/SDL_windowsopengles.c",
    "video/windows/SDL_windowsrawinput.c",
    "video/windows/SDL_windowsshape.c",
    "video/windows/SDL_windowsvideo.c",
    "video/windows/SDL_windowswindow.c",
};

const linux_sources = [_][]const u8{
    "core/unix/SDL_appid.c",
    "core/unix/SDL_gtk.c",
    "core/unix/SDL_poll.c",
    "core/linux/SDL_threadprio.c",
    "dialog/unix/SDL_portaldialog.c",
    "dialog/unix/SDL_unixdialog.c",
    "dialog/unix/SDL_zenitydialog.c",
    "filesystem/posix/SDL_sysfsops.c",
    "filesystem/unix/SDL_sysfilesystem.c",
    "loadso/dlopen/SDL_sysloadso.c",
    "process/posix/SDL_posixprocess.c",
    "locale/unix/SDL_syslocale.c",
    "misc/unix/SDL_sysurl.c",
    "thread/generic/SDL_sysrwlock.c",
    "thread/pthread/SDL_syscond.c",
    "thread/pthread/SDL_sysmutex.c",
    "thread/pthread/SDL_syssem.c",
    "thread/pthread/SDL_systhread.c",
    "thread/pthread/SDL_systls.c",
    "time/unix/SDL_systime.c",
    "timer/unix/SDL_systimer.c",
    "video/x11/edid-parse.c",
    "video/x11/SDL_x11clipboard.c",
    "video/x11/SDL_x11dyn.c",
    "video/x11/SDL_x11events.c",
    "video/x11/SDL_x11framebuffer.c",
    "video/x11/SDL_x11keyboard.c",
    "video/x11/SDL_x11messagebox.c",
    "video/x11/SDL_x11modes.c",
    "video/x11/SDL_x11mouse.c",
    "video/x11/SDL_x11opengl.c",
    "video/x11/SDL_x11opengles.c",
    "video/x11/SDL_x11pen.c",
    "video/x11/SDL_x11settings.c",
    "video/x11/SDL_x11shape.c",
    "video/x11/SDL_x11toolkit.c",
    "video/x11/SDL_x11touch.c",
    "video/x11/SDL_x11video.c",
    "video/x11/SDL_x11window.c",
    "video/x11/SDL_x11xfixes.c",
    "video/x11/SDL_x11xtest.c",
    "video/x11/SDL_x11xinput2.c",
    "video/x11/xsettings-client.c",
    "dialog/unix/SDL_zenitymessagebox.c",
    "video/wayland/SDL_waylandclipboard.c",
    "video/wayland/SDL_waylandcolor.c",
    "video/wayland/SDL_waylanddatamanager.c",
    "video/wayland/SDL_waylanddyn.c",
    "video/wayland/SDL_waylandevents.c",
    "video/wayland/SDL_waylandkeyboard.c",
    "video/wayland/SDL_waylandmessagebox.c",
    "video/wayland/SDL_waylandmouse.c",
    "video/wayland/SDL_waylandopengles.c",
    "video/wayland/SDL_waylandshmbuffer.c",
    "video/wayland/SDL_waylandutil.c",
    "video/wayland/SDL_waylandvideo.c",
    "video/wayland/SDL_waylandwindow.c",
};

const macos_sources = [_][]const u8{
    "dialog/cocoa/SDL_cocoadialog.m",
    "filesystem/cocoa/SDL_sysfilesystem.m",
    "filesystem/posix/SDL_sysfsops.c",
    "loadso/dlopen/SDL_sysloadso.c",
    "locale/macos/SDL_syslocale.m",
    "misc/macos/SDL_sysurl.m",
    "process/posix/SDL_posixprocess.c",
    "thread/generic/SDL_sysrwlock.c",
    "thread/pthread/SDL_syscond.c",
    "thread/pthread/SDL_sysmutex.c",
    "thread/pthread/SDL_syssem.c",
    "thread/pthread/SDL_systhread.c",
    "thread/pthread/SDL_systls.c",
    "time/unix/SDL_systime.c",
    "timer/unix/SDL_systimer.c",
    "tray/dummy/SDL_tray.c",
    "video/cocoa/SDL_cocoaclipboard.m",
    "video/cocoa/SDL_cocoaevents.m",
    "video/cocoa/SDL_cocoakeyboard.m",
    "video/cocoa/SDL_cocoamessagebox.m",
    "video/cocoa/SDL_cocoametalview.m",
    "video/cocoa/SDL_cocoamodes.m",
    "video/cocoa/SDL_cocoamouse.m",
    "video/cocoa/SDL_cocoaopengl.m",
    "video/cocoa/SDL_cocoaopengles.m",
    "video/cocoa/SDL_cocoapen.m",
    "video/cocoa/SDL_cocoashape.m",
    "video/cocoa/SDL_cocoavideo.m",
    "video/cocoa/SDL_cocoavulkan.m",
    "video/cocoa/SDL_cocoawindow.m",
};

/// Generated with wayland-scanner into third_party/wayland/generated.
const wayland_protocols = [_][]const u8{
    "alpha-modifier-v1",
    "color-management-v1",
    "cursor-shape-v1",
    "fractional-scale-v1",
    "frog-color-management-v1",
    "idle-inhibit-unstable-v1",
    "input-timestamps-unstable-v1",
    "keyboard-shortcuts-inhibit-unstable-v1",
    "pointer-constraints-unstable-v1",
    "pointer-gestures-unstable-v1",
    "pointer-warp-v1",
    "primary-selection-unstable-v1",
    "relative-pointer-unstable-v1",
    "tablet-v2",
    "text-input-unstable-v3",
    "viewporter",
    "wayland",
    "xdg-activation-v1",
    "xdg-decoration-unstable-v1",
    "xdg-dialog-v1",
    "xdg-foreign-unstable-v2",
    "xdg-output-unstable-v1",
    "xdg-shell",
    "xdg-toplevel-icon-v1",
};

fn addTests(b: *std.Build, step: *std.Build.Step, mod: *std.Build.Module) void {
    const run = b.addRunArtifact(b.addTest(.{ .root_module = mod }));
    // Tests start programs and touch files, so they always run.
    run.has_side_effects = true;
    step.dependOn(&run.step);
}
