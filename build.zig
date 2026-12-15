const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const vaxis = b.dependency("vaxis", .{ .target = target, .optimize = optimize });
    const ghostty = b.dependency("ghostty_vt", .{});
    const slice = "macos-arm64_x86_64";

    const vt_c = b.addTranslateC(.{
        .root_source_file = b.path("src/vt.h"),
        .target = target,
        .optimize = optimize,
    });
    vt_c.addIncludePath(ghostty.path(slice ++ "/Headers"));

    const exe_mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{
            .{ .name = "vaxis", .module = vaxis.module("vaxis") },
            .{ .name = "vt", .module = vt_c.createModule() },
        },
    });
    exe_mod.addObjectFile(ghostty.path(slice ++ "/libghostty-vt.a"));

    const exe = b.addExecutable(.{ .name = "ze", .root_module = exe_mod });
    b.installArtifact(exe);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    run_cmd.addPassthruArgs();
    b.step("run", "Run the editor").dependOn(&run_cmd.step);

    const dump_mod = b.createModule(.{
        .root_source_file = b.path("tools/vtdump.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{.{ .name = "vt", .module = vt_c.createModule() }},
    });
    dump_mod.addObjectFile(ghostty.path(slice ++ "/libghostty-vt.a"));
    const dump = b.addExecutable(.{ .name = "vtdump", .root_module = dump_mod });
    b.step("vtdump", "Build the screen dump tool used by the pty tests").dependOn(&b.addInstallArtifact(dump, .{}).step);

    const tests = b.addTest(.{ .root_module = exe_mod });
    b.step("test", "Run tests").dependOn(&b.addRunArtifact(tests).step);
}
