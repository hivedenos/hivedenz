const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const web = b.option(bool, "web", "Embed the frontend built in web/dist") orelse false;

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
    const options = b.addOptions();
    options.addOption(bool, "web", web);
    exe.root_module.addOptions("build_options", options);
    if (web) addWebAssets(b, exe.root_module) catch |err| {
        const message = switch (err) {
            error.FileNotFound,
            error.InvalidWebIndex,
            => "Cannot embed web/dist; run `npm --prefix web run build` first.",
            else => b.fmt("Cannot embed web/dist: {s}", .{@errorName(err)}),
        };
        options.step.dependOn(&b.addFail(message).step);
    };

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

fn addWebAssets(b: *std.Build, root_module: *std.Build.Module) !void {
    const dist_path = "web/dist";
    const assets_path = dist_path ++ "/assets";
    const index_path = dist_path ++ "/index.html";
    const io = b.graph.io;

    b.dependOnDirectoryContents(b.path(dist_path));
    const dist = try b.root.openDir(io, dist_path, .{ .follow_symlinks = false });
    defer dist.close(io);
    const index = try dist.statFile(io, "index.html", .{ .follow_symlinks = false });
    if (index.kind != .file) return error.InvalidWebIndex;

    b.dependOnDirectoryContents(b.path(assets_path));
    const assets = try dist.openDir(io, "assets", .{ .iterate = true, .follow_symlinks = false });
    defer assets.close(io);
    var walker = try assets.walk(b.allocator);
    defer walker.deinit();

    var paths: std.ArrayList([]const u8) = .empty;
    while (try walker.next(io)) |entry| {
        switch (entry.kind) {
            .directory => b.dependOnDirectoryContents(
                b.path(b.fmt("{s}/{s}", .{ assets_path, entry.path })),
            ),
            .file => {
                const path = try b.allocator.dupe(u8, entry.path);
                if (std.Io.Dir.path.sep != '/') {
                    std.mem.replaceScalar(u8, path, std.Io.Dir.path.sep, '/');
                }
                for (path) |char| {
                    if (std.ascii.isAlphanumeric(char)) continue;
                    switch (char) {
                        '/', '-', '_', '.', '~' => {},
                        else => return error.InvalidWebAssetName,
                    }
                }
                try paths.append(b.allocator, path);
            },
            else => return error.InvalidWebAssetType,
        }
    }
    std.mem.sort([]const u8, paths.items, {}, struct {
        fn lessThan(_: void, lhs: []const u8, rhs: []const u8) bool {
            return std.mem.lessThan(u8, lhs, rhs);
        }
    }.lessThan);

    var source: std.Io.Writer.Allocating = .init(b.allocator);
    const writer = &source.writer;
    try writer.writeAll(
        \\const Asset = struct { path: []const u8, body: []const u8 };
        \\pub const assets = [_]Asset{
        \\    .{ .path = "/", .body = @embedFile("index") },
        \\
    );
    for (paths.items, 0..) |path, i| {
        try writer.print("    .{{ .path = \"/assets/{s}\", .body = @embedFile(\"a{d}\") }},\n", .{
            path, i,
        });
    }
    try writer.writeAll("};\n");

    const output = b.addWriteFiles().add("web_assets.zig", source.written());
    const manifest = b.createModule(.{ .root_source_file = output });
    manifest.addAnonymousImport("index", .{ .root_source_file = b.path(index_path) });
    for (paths.items, 0..) |path, i| {
        manifest.addAnonymousImport(b.fmt("a{d}", .{i}), .{
            .root_source_file = b.path(b.fmt("{s}/{s}", .{ assets_path, path })),
        });
    }
    root_module.addImport("web_assets", manifest);
}
