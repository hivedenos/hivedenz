const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const httpz = b.dependency("httpz", .{
        .target = target,
        .optimize = optimize,
    });

    const linux_libc = b.addTranslateC(.{
        .root_source_file = b.path("src/platform/linux/bindings/libc.h"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });

    const ext4_native = b.addTranslateC(.{
        .root_source_file = b.path("src/platform/linux/bindings/ext4_native.h"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    ext4_native.linkSystemLibrary("ext2fs", .{ .use_pkg_config = .force });
    ext4_native.linkSystemLibrary("blkid", .{ .use_pkg_config = .force });

    const partition_native = b.addTranslateC(.{
        .root_source_file = b.path("src/platform/linux/bindings/partition_native.h"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    partition_native.linkSystemLibrary("fdisk", .{ .use_pkg_config = .force });
    partition_native.linkSystemLibrary("blkid", .{ .use_pkg_config = .force });

    const xfs_native = b.addTranslateC(.{
        .root_source_file = b.path("src/platform/linux/bindings/xfs_native.h"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    if (b.option([]const u8, "xfs-include-dir", "Include directory containing xfs/xfs_fs.h")) |path| {
        xfs_native.addSystemIncludePath(.{ .cwd_relative = path });
    }

    const btrfs_native = b.addTranslateC(.{
        .root_source_file = b.path("src/platform/linux/bindings/btrfs_native.h"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    btrfs_native.linkSystemLibrary("btrfsutil", .{ .use_pkg_config = .yes });

    const exe = b.addExecutable(.{
        .name = "hivedenz",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .imports = &.{
                .{
                    .name = "httpz",
                    .module = httpz.module("httpz"),
                },
                .{
                    .name = "linux_libc",
                    .module = linux_libc.createModule(),
                },
                .{
                    .name = "ext4_native",
                    .module = ext4_native.createModule(),
                },
                .{
                    .name = "partition_native",
                    .module = partition_native.createModule(),
                },
                .{
                    .name = "xfs_native",
                    .module = xfs_native.createModule(),
                },
                .{
                    .name = "btrfs_native",
                    .module = btrfs_native.createModule(),
                },
            },
        }),
    });
    exe.root_module.addCSourceFile(.{
        .file = b.path("src/platform/linux/storage/fstab.c"),
        .flags = &.{ "-std=c11", "-Wall", "-Wextra", "-Werror" },
    });
    exe.root_module.addCSourceFile(.{
        .file = b.path("src/platform/linux/storage/snapraid.c"),
        .flags = &.{ "-std=c11", "-Wall", "-Wextra", "-Werror" },
    });
    // systemd.pc describes installation paths; libsystemd.pc supplies sd-bus.
    exe.root_module.linkSystemLibrary("libsystemd", .{ .use_pkg_config = .force });
    for ([_][]const u8{ "mount", "blkid", "curl" }) |library| {
        exe.root_module.linkSystemLibrary(library, .{ .use_pkg_config = .yes });
    }
    b.installArtifact(exe);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.addPassthruArgs();
    run_cmd.step.dependOn(b.getInstallStep());

    const run_step = b.step("run", "Run hivedenz");
    run_step.dependOn(&run_cmd.step);

    const exe_tests = b.addTest(.{
        .root_module = exe.root_module,
        .filters = b.option([]const []const u8, "test-filter", "Filter unit tests by name") orelse
            &.{},
    });
    const run_tests = b.addRunArtifact(exe_tests);

    const test_step = b.step("test", "Run unit tests");
    test_step.dependOn(&run_tests.step);
}
