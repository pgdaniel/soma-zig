const std = @import("std");
const builtin = @import("builtin");

pub fn build(b: *std.Build) void {
    // On Linux hosts, default to zig's bundled glibc: fully native builds
    // fail to link because the self-hosted linker can't handle the .sframe
    // relocations in newer system glibc's crt1.o (and use_lld segfaults the
    // 0.16.0 build runner). CPU features stay native. -Dtarget still wins.
    const default_target: std.Target.Query = if (builtin.os.tag == .linux)
        .{ .abi = .gnu, .cpu_model = .native }
    else
        .{};
    const target = b.standardTargetOptions(.{ .default_target = default_target });
    const optimize = b.standardOptimizeOption(.{});

    const mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });

    // miniaudio's API as a Zig module (`@import("miniaudio")`).
    const ma_c = b.addTranslateC(.{
        .root_source_file = b.path("vendor/miniaudio.h"),
        .target = target,
        .optimize = optimize,
    });
    mod.addImport("miniaudio", ma_c.createModule());

    mod.addIncludePath(b.path("vendor"));
    mod.addCSourceFile(.{
        .file = b.path("vendor/miniaudio_impl.c"),
        .flags = &.{ "-O2", "-w" },
    });
    // miniaudio loads ALSA/Pulse/etc. at runtime via dlopen.
    mod.linkSystemLibrary("dl", .{});
    mod.linkSystemLibrary("pthread", .{});
    mod.linkSystemLibrary("m", .{});

    // The React web UI (../web, built by `npm run build` into a single
    // self-contained index.html) is embedded in the binary so a deploy is
    // one file. Without a build, a placeholder page is embedded instead.
    const web_index = b.option([]const u8, "web-index", "Path to the built web UI (default ../web/dist/index.html)") orelse "../web/dist/index.html";
    const web_files = b.addWriteFiles();
    const web_abs = std.fs.path.isAbsolute(web_index);
    const web_src: std.Build.LazyPath = if (web_abs) b.graph.cwdRelativePath(web_index) else b.path(web_index);
    const web_root: std.Build.Cache.Path = if (web_abs) .cwd() else b.root;
    const have_web = if (web_root.access(b.graph.io, web_index, .{})) |_| true else |_| false;
    if (have_web) {
        _ = web_files.addCopyFile(web_src, "index.html");
    } else {
        std.log.warn("web UI not built ({s} missing): embedding a placeholder. Run `npm ci && npm run build` in ../web.", .{web_index});
        _ = web_files.add("index.html",
            \\<!doctype html><meta charset="utf-8"><title>soma</title>
            \\<p>The web UI wasn't built into this binary. Run <code>npm ci &amp;&amp; npm run build</code> in <code>web/</code>, then rebuild.
            \\<p>API: <a href="/api/status">/api/status</a>, <a href="/api/channels">/api/channels</a>, <a href="/api/library">/api/library</a>, POST /api/cmd
        );
    }
    const web_zig = web_files.add("web_assets.zig", "pub const index_html = @embedFile(\"index.html\");\n");
    mod.addImport("web_assets", b.createModule(.{ .root_source_file = web_zig }));

    const exe = b.addExecutable(.{
        .name = "soma",
        .root_module = mod,
    });

    b.installArtifact(exe);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    run_cmd.addPassthruArgs();
    const run_step = b.step("run", "Run the SomaFM TUI");
    run_step.dependOn(&run_cmd.step);

    const tests = b.addTest(.{ .root_module = mod });
    const test_step = b.step("test", "Run unit tests");
    test_step.dependOn(&b.addRunArtifact(tests).step);
}
