const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const web = b.option(bool, "web", "Embed the frontend built in web/dist") orelse false;

    const httpz = b.dependency("httpz", .{
        .target = target,
        .optimize = optimize,
    });

    const dockerz = b.dependency("dockerz", .{
        .target = target,
        .optimize = optimize,
    });
    const dockerz_module = dockerzModule(b, dockerz);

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
                    .name = "dockerz",
                    .module = dockerz_module,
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
    exe.linker_allow_shlib_undefined = true;
    const options = b.addOptions();
    options.addOption(bool, "web", web);
    exe.root_module.addOptions("build_options", options);
    exe.root_module.addAnonymousImport("snapraidd_unit_template", .{
        .root_source_file = b.path("packaging/snapraidd@.service"),
    });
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
    for ([_][]const u8{ "samba.c", "mount_guard.c" }) |source| {
        exe.root_module.addCSourceFile(.{
            .file = b.path(b.fmt("src/platform/linux/shares/{s}", .{source})),
            .flags = &.{ "-std=c11", "-Wall", "-Wextra", "-Werror" },
        });
    }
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

    const test_filters = b.option([]const []const u8, "test-filter", "Filter unit tests by name") orelse &.{};
    const exe_tests = b.addTest(.{
        .root_module = exe.root_module,
        .filters = test_filters,
    });
    const run_tests = b.addRunArtifact(exe_tests);

    const test_step = b.step("test", "Run unit tests");
    test_step.dependOn(&run_tests.step);

    const docker_tests = b.addTest(.{
        .filters = test_filters,
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/docker_tests.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{
                    .name = "httpz",
                    .module = httpz.module("httpz"),
                },
                .{
                    .name = "dockerz",
                    .module = dockerz_module,
                },
            },
        }),
    });
    const run_docker_tests = b.addRunArtifact(docker_tests);
    if (b.option([]const u8, "docker-test-socket", "Disposable Docker socket for live Docker tests")) |socket| {
        run_docker_tests.setEnvironmentVariable("HIVEDENZ_DISPOSABLE_DOCKER_SOCKET", socket);
        run_docker_tests.has_side_effects = true;
    }

    const docker_test_step = b.step("test-docker", "Run Docker feature and route unit tests");
    docker_test_step.dependOn(&run_docker_tests.step);
}

// Keep local Docker deadlines, Compose outcome details and the event frame memory limit.
fn dockerzModule(b: *std.Build, dep: *std.Build.Dependency) *std.Build.Module {
    const options = "compose/execution/options.zig";
    const images = "compose/execution/images.zig";
    const report = "compose/execution/report.zig";
    const up = "compose/execution/up.zig";
    const down = "compose/execution/down.zig";
    const cleanup = "compose/execution/cleanup.zig";
    const readiness = "compose/execution/readiness.zig";
    const execution_volumes = "compose/execution/volumes.zig";
    const compose_root = "compose/root.zig";
    const client = "engine/client.zig";
    const loader = "compose/loading/root.zig";
    const yaml = "compose/loading/yaml.zig";
    const interpolation = "compose/loading/interpolation.zig";
    const networks = "compose/loading/networks.zig";
    const ports = "compose/loading/ports.zig";
    const services = "compose/loading/services.zig";
    const env_file = "compose/loading/env_file.zig";
    const healthcheck = "compose/loading/healthcheck.zig";
    const runtime = "compose/loading/runtime.zig";
    const compose_volumes = "compose/loading/volumes.zig";
    const system = "engine/system/root.zig";
    const volumes = "engine/volumes/root.zig";
    const overlay = b.addWriteFiles();
    _ = overlay.addCopyDirectory(dep.path("src"), "src", .{
        .exclude_extensions = &.{
            options, images, report, up, down, cleanup, readiness, execution_volumes,
            compose_root, client, loader, yaml, interpolation, networks, ports, services,
            env_file, healthcheck, runtime, compose_volumes, system, volumes,
        },
    });
    _ = overlay.addCopyFile(b.path("src/features/docker/compose_fields.zig"), "src/compose/loading/fields.zig");
    patchDockerz(b, dep, overlay, volumes, &.{
        .{
            \\pub const PruneOptions = struct {
            \\    filters: ?[]const u8 = null,
            ,
            \\pub const PruneOptions = struct {
            \\    filters: ?[]const u8 = null,
            \\    timeout: std.Io.Timeout,
            ,
        },
        .{
            \\        return self.scope.getJson(PruneResponse, .{
            \\            .target = target.writer.buffered(),
            ,
            \\        return self.scope.getJson(PruneResponse, .{
            \\            .timeout = options.timeout,
            \\            .target = target.writer.buffered(),
            ,
        },
    });
    patchDockerz(b, dep, overlay, options, &.{
        .{
            "pub const Options = struct {",
            \\pub const Options = struct {
            \\    image_pull_timeout: std.Io.Timeout = .none,
            \\    /// Optional caller-owned daemon details for the primary failure.
            \\    diagnostic: ?*@import("../../engine/client.zig").RequestDiagnostic = null,
            \\    preserve_volume_mounts: bool = false,
            \\    before_apply: ?struct {
            \\        context: *anyopaque,
            \\        run: *const fn (*anyopaque) anyerror!void,
            \\    } = null,
            ,
        },
    });
    patchDockerz(b, dep, overlay, images, &.{
        .{
            \\    options: Options,
            \\) ![]const u8 {
            \\    const local = client.images().local();
            \\    if (options.image_pull == .missing) {
            ,
            \\    options: Options,
            \\    comptime reviewing: bool,
            \\) ![]const u8 {
            \\    const local = client.requestScope(options.diagnostic).images().local();
            \\    if (options.image_pull == .missing) {
            ,
        },
        .{
            \\            if (err != error.NotFound) return err;
            \\        }
            \\    }
            \\
            \\    try pullImage(client, reference, options.auth);
            ,
            \\            if (err != error.NotFound) return err;
            \\            if (options.diagnostic) |out| out.deinit();
            \\        }
            \\    }
            \\
            \\    if (reviewing) return error.ReviewImageNotCached;
            \\    try pullImage(client, reference, options);
            ,
        },
        .{ "reference: []const u8, auth: registry.Auth", "reference: []const u8, options: Options" },
        .{ "try client.images().registry().pull", "try client.requestScope(options.diagnostic).images().registry().pull" },
        .{ ".auth = auth,", ".auth = options.auth,\n        .timeout = options.image_pull_timeout," },
        .{
            \\    options: @import("options.zig").BuildOptions,
            \\) ![]const u8 {
            \\    const arena = report.arena.allocator();
            \\    var diagnostic: engine_client.RequestDiagnostic = .{};
            \\    defer diagnostic.deinit();
            \\    const images = client.requestScope(&diagnostic).images();
            ,
            \\    options: Options,
            \\) ![]const u8 {
            \\    const arena = report.arena.allocator();
            \\    var local_diagnostic: engine_client.RequestDiagnostic = .{};
            \\    defer local_diagnostic.deinit();
            \\    const diagnostic = options.diagnostic orelse &local_diagnostic;
            \\    const images = client.requestScope(diagnostic).images();
            ,
        },
        .{ "reference, options, &progress", "reference, options.build, &progress" },
    });
    patchDockerz(b, dep, overlay, report, &.{
        .{ "failure: ?anyerror = null,", "failure: ?anyerror = null,\n    services_started: bool = false," },
    });
    patchDockerz(b, dep, overlay, down, &.{
        .{
            "    var shutdown_ranks: std.StringHashMapUnmanaged(usize) = .empty;",
            \\    const scope = client.requestScope(options.diagnostic);
            \\    var shutdown_ranks: std.StringHashMapUnmanaged(usize) = .empty;
            ,
        },
        .{ "try destroy(client,", "try destroy(scope," },
        .{ "try volumes.removeDeclared(client,", "try volumes.removeDeclared(scope," },
        .{
            "fn destroy(\n    client: *Client,",
            "fn destroy(\n    scope: @import(\"../../engine/client.zig\").RequestScope,",
        },
        .{ "try client.containers().list", "try scope.containers().list" },
        .{ "try client.networks().list", "try scope.networks().list" },
        .{
            "        removeContainer(client, container.id, options, report);",
            "        removeContainer(if (report.failure == null) scope else scope.client.requestScope(null), container.id, options, report);",
        },
        .{
            "        removeNetwork(client, id, report);",
            "        removeNetwork(if (report.failure == null) scope else scope.client.requestScope(null), id, report);",
        },
        .{
            \\const ContainerRemoval = struct {
            \\    id: []const u8,
            \\    rank: usize,
            \\    discovery_index: usize,
            ,
            \\const ContainerRemoval = struct {
            \\    id: []const u8,
            \\    names: []const []const u8,
            \\    network_mode: ?[]const u8,
            \\    rank: usize,
            \\    discovery_index: usize,
            ,
        },
        .{
            \\        containers[nc] = .{
            \\            .id = try a.dupe(u8, item.Id orelse return error.InvalidDaemonResponse),
            \\            .rank = shutdown_ranks.get(service) orelse 0,
            \\            .discovery_index = nc,
            \\        };
            ,
            \\        const raw_names = item.Names orelse &.{};
            \\        const copied_names = try a.alloc([]const u8, raw_names.len);
            \\        for (raw_names, copied_names) |raw, *dest| {
            \\            dest.* = try a.dupe(u8, std.mem.trimStart(u8, raw, "/"));
            \\        }
            \\        const net_mode = if (item.HostConfig) |hc|
            \\            if (hc.NetworkMode) |mode| try a.dupe(u8, mode) else null
            \\        else
            \\            null;
            \\        containers[nc] = .{
            \\            .id = try a.dupe(u8, item.Id orelse return error.InvalidDaemonResponse),
            \\            .names = copied_names,
            \\            .network_mode = net_mode,
            \\            .rank = shutdown_ranks.get(service) orelse 0,
            \\            .discovery_index = nc,
            \\        };
            ,
        },
        .{
            \\    // Owned services absent from the model have no known dependencies.
            \\    if (shutdown_ranks.count() != 0)
            \\        std.mem.sort(ContainerRemoval, containers[0..nc], {}, ContainerRemoval.lessThan);
            ,
            \\    // Owned services absent from the model have no known dependencies.
            \\    if (shutdown_ranks.count() != 0)
            \\        std.mem.sort(ContainerRemoval, containers[0..nc], {}, ContainerRemoval.lessThan);
            \\    try orderNetworkConsumersFirst(a, containers[0..nc]);
            ,
        },
        .{
            "fn destroy(",
            \\fn matchesContainerRef(container: ContainerRemoval, target: []const u8) bool {
            \\    if (target.len == 0) return false;
            \\    if (std.mem.startsWith(u8, container.id, target)) return true;
            \\    for (container.names) |name| {
            \\        if (std.mem.eql(u8, name, target)) return true;
            \\    }
            \\    return false;
            \\}
            \\
            \\fn orderNetworkConsumersFirst(a: std.mem.Allocator, items: []ContainerRemoval) !void {
            \\    if (items.len < 2) return;
            \\    const provider_of = try a.alloc(?usize, items.len);
            \\    const in_degree = try a.alloc(usize, items.len);
            \\    const emitted = try a.alloc(bool, items.len);
            \\    @memset(provider_of, null);
            \\    @memset(in_degree, 0);
            \\    @memset(emitted, false);
            \\
            \\    for (items, 0..) |item, consumer_idx| {
            \\        const mode = item.network_mode orelse continue;
            \\        if (!std.mem.startsWith(u8, mode, "container:")) continue;
            \\        const target = mode["container:".len..];
            \\        for (items, 0..) |candidate, provider_idx| {
            \\            if (provider_idx == consumer_idx) continue;
            \\            if (matchesContainerRef(candidate, target)) {
            \\                provider_of[consumer_idx] = provider_idx;
            \\                in_degree[provider_idx] += 1;
            \\                break;
            \\            }
            \\        }
            \\    }
            \\
            \\    const ordered = try a.alloc(ContainerRemoval, items.len);
            \\    var count: usize = 0;
            \\    for (0..items.len) |_| {
            \\        var picked: ?usize = null;
            \\        for (0..items.len) |idx| {
            \\            if (!emitted[idx] and in_degree[idx] == 0) {
            \\                picked = idx;
            \\                break;
            \\            }
            \\        }
            \\        const idx = picked orelse break;
            \\        emitted[idx] = true;
            \\        ordered[count] = items[idx];
            \\        count += 1;
            \\        if (provider_of[idx]) |provider_idx| {
            \\            in_degree[provider_idx] -= 1;
            \\        }
            \\    }
            \\    for (0..items.len) |idx| {
            \\        if (!emitted[idx]) {
            \\            ordered[count] = items[idx];
            \\            count += 1;
            \\        }
            \\    }
            \\    @memcpy(items, ordered);
            \\}
            \\
            \\fn destroy(
            ,
        },
    });
    patchDockerz(b, dep, overlay, cleanup, &.{
        .{ "const Client = @import(\"../../engine/client.zig\").Client;", "const RequestScope = @import(\"../../engine/client.zig\").RequestScope;" },
        .{ "    client: *Client,\n    id: []const u8,\n    options:", "    scope: RequestScope,\n    id: []const u8,\n    options:" },
        .{ "    client: *Client,\n    id: []const u8,\n    report: *Report,", "    scope: RequestScope,\n    id: []const u8,\n    report: *Report," },
        .{ "    client.containers().stop", "    scope.containers().stop" },
        .{ "    client.containers().remove", "    scope.containers().remove" },
        .{ "    client.networks().remove", "    scope.networks().remove" },
        .{
            "        if (err == error.NotFound) return;",
            \\        if (err == error.NotFound) {
            \\            if (scope.diagnostic) |out| out.deinit();
            \\            return;
            \\        }
            ,
        },
        .{
            "        if (err != error.NotFound) {\n            report.record(.{\n                .kind = .container,",
            \\        if (err == error.NotFound) {
            \\            if (scope.diagnostic) |out| out.deinit();
            \\        } else {
            \\            report.record(.{
            \\                .kind = .container,
            ,
        },
        .{
            "        if (err != error.NotFound) {\n            report.record(.{\n                .kind = .network,",
            \\        if (err == error.NotFound) {
            \\            if (scope.diagnostic) |out| out.deinit();
            \\        } else {
            \\            report.record(.{
            \\                .kind = .network,
            ,
        },
    });
    patchDockerz(b, dep, overlay, execution_volumes, &.{
        .{ "const Client = @import(\"../../engine/client.zig\").Client;", "const RequestScope = @import(\"../../engine/client.zig\").RequestScope;" },
        .{ "pub fn prepare(\n    client: *Client,", "pub fn prepare(\n    scope: RequestScope," },
        .{ "pub fn create(\n    client: *Client,", "pub fn create(\n    scope: RequestScope," },
        .{ "pub fn removeDeclared(\n    client: *Client,", "pub fn removeDeclared(\n    scope: RequestScope," },
        .{ "    const api = client.volumes();\n    var missing", "    const api = scope.volumes();\n    var missing" },
        .{ "    const api = client.volumes();\n    for (missing)", "    const api = scope.volumes();\n    for (missing)" },
        .{
            "                if (volume.configuration == .external) return error.ExternalVolumeNotFound;",
            \\                if (volume.configuration == .external) return error.ExternalVolumeNotFound;
            \\                if (scope.diagnostic) |out| out.deinit();
            ,
        },
        .{
            \\    const api = client.volumes();
            \\    for (project.volumes) |volume| {
            \\        if (volume.configuration == .external) continue;
            ,
            \\    for (project.volumes) |volume| {
            \\        if (volume.configuration == .external) continue;
            \\        const operation_scope = if (report.failure == null) scope else scope.client.requestScope(null);
            \\        const api = operation_scope.volumes();
            ,
        },
        .{
            "                try recordIssue(report, volume.engine_name, .inspect, err);",
            \\                try recordIssue(report, volume.engine_name, .inspect, err)
            \\            else if (operation_scope.diagnostic) |out|
            \\                out.deinit();
            ,
        },
        .{
            "                try recordIssue(report, volume.engine_name, .remove, err);",
            \\                try recordIssue(report, volume.engine_name, .remove, err)
            \\            else if (operation_scope.diagnostic) |out|
            \\                out.deinit();
            ,
        },
    });
    patchDockerz(b, dep, overlay, readiness, &.{
        .{ "    const deadline = std.Io.Clock.Timestamp.fromNow(io, .{", "    const dependency_deadline = std.Io.Clock.Timestamp.fromNow(io, .{" },
        .{
            "    while (std.Io.Clock.Timestamp.now(io, .awake).compare(.lt, deadline)) {",
            \\    const deadline = if (containers.scope.client.operation_deadline) |limit|
            \\        if (limit.compare(.lt, dependency_deadline)) limit else dependency_deadline
            \\    else dependency_deadline;
            \\    while (std.Io.Clock.Timestamp.now(io, .awake).compare(.lt, deadline)) {
            ,
        },
    });
    patchDockerz(b, dep, overlay, up, &.{
        .{ "apply(client, project, options, &report)", "apply(client, project, options, &report, false, {})" },
        .{
            "fn apply(",
            \\pub const ServiceImpact = struct {
            \\    action: enum { create, replace, preserve, resolve_image },
            \\    image_cached: bool = true,
            \\};
            \\
            \\pub fn inspectUp(
            \\    client: *Client,
            \\    project: composeModel.Project,
            \\    options: Options,
            \\    impacts: []ServiceImpact,
            \\) !void {
            \\    std.debug.assert(impacts.len == project.services.len);
            \\    var report: Report = .{ .arena = .init(client.allocator) };
            \\    defer report.deinit();
            \\    try apply(client, project, options, &report, true, impacts);
            \\}
            \\
            \\fn checkBackup(
            \\    scope: @import("../../engine/client.zig").RequestScope,
            \\    report: *Report,
            \\    name: []const u8,
            \\) ![]const u8 {
            \\    const a = report.arena.allocator();
            \\    const backup_name = try a.print("{s}-dockerz-rollback", .{name});
            \\    if (scope.containers().get(backup_name)) |backup| {
            \\        defer backup.deinit();
            \\        const id = try a.dupe(u8, backup.value.Id orelse return error.InvalidDaemonResponse);
            \\        recordRecovery(report, name, id);
            \\        return error.ContainerBackupNameCollision;
            \\    } else |err| {
            \\        if (err != error.NotFound) return err;
            \\        if (scope.diagnostic) |out| out.deinit();
            \\    }
            \\    return backup_name;
            \\}
            \\
            \\fn checkLookupName(expected: []const u8, actual: ?[]const u8) !void {
            \\    const name = actual orelse return error.InvalidDaemonResponse;
            \\    if (!eq(std.mem.trimStart(u8, name, "/"), expected))
            \\        return error.ContainerNameCollision;
            \\}
            \\
            \\fn checkServiceOwner(
            \\    options: Options,
            \\    project: []const u8,
            \\    service: []const u8,
            \\    labels: ?Value,
            \\) !void {
            \\    const key = options.labels.service;
            \\    if (!isOwned(options.labels, labels, project, key) or !labelIs(labels, key, service))
            \\        return error.ContainerNameCollision;
            \\}
            \\
            \\fn apply(
            ,
        },
        .{
            "    report: *Report,\n) !void {\n    const service_order",
            \\    report: *Report,
            \\    comptime reviewing: bool,
            \\    impacts: if (reviewing) []ServiceImpact else void,
            \\) !void {
            \\    const scope = client.requestScope(options.diagnostic);
            \\    const service_order
            ,
        },
        .{ "var resolved_images: std.StringHashMapUnmanaged([]const u8)", "var resolved_images: std.StringHashMapUnmanaged(?[]const u8)" },
        .{
            \\        const image = if (service.build != null)
            \\            try images.buildImage(client, report, service, image_ref, options.build)
            \\        else image: {
            \\            const entry = try resolved_images.getOrPut(client.allocator, image_ref);
            \\            if (!entry.found_existing) {
            \\                entry.value_ptr.* = try images.resolveImage(client, a, image_ref, options);
            \\            }
            \\            break :image entry.value_ptr.*;
            \\        };
            ,
            \\        const resolved: ?[]const u8 = if (service.build != null)
            \\            if (reviewing) null else try images.buildImage(client, report, service, image_ref, options)
            \\        else image: {
            \\            const entry = try resolved_images.getOrPut(client.allocator, image_ref);
            \\            if (!entry.found_existing) {
            \\                entry.value_ptr.* = images.resolveImage(client, a, image_ref, options, reviewing) catch |err| switch (err) {
            \\                    error.ReviewImageNotCached => if (reviewing) null else unreachable,
            \\                    else => return err,
            \\                };
            \\            }
            \\            break :image entry.value_ptr.*;
            \\        };
            \\        const image = resolved orelse {
            \\            if (!reviewing) unreachable;
            \\            const name = try composeModel.effectiveContainerName(a, project.name, service);
            \\            plan.name = name;
            \\            if (options.container_replacement == .on_config_change) {
            \\                _ = try checkBackup(scope, report, name);
            \\            }
            \\            const donor_replaced = if (service.network_mode) |mode| switch (mode) {
            \\                .service => |donor_name| services[by_name.get(donor_name).?].action != .reuse,
            \\                else => false,
            \\            } else false;
            \\            var links_changed = false;
            \\            for (service.runtime.links) |link| {
            \\                if (services[by_name.get(link.service).?].action != .reuse) links_changed = true;
            \\            }
            \\            if (scope.containers().get(name)) |inspected| {
            \\                defer inspected.deinit();
            \\                if (service.container_name != null) {
            \\                    try checkLookupName(name, inspected.value.Name);
            \\                }
            \\                const config = inspected.value.Config orelse return error.ContainerNameCollision;
            \\                try checkServiceOwner(options, project.name, service.name, config.Labels);
            \\                if (donor_replaced or links_changed) {
            \\                    if (options.container_replacement == .reject) return error.ConfigurationChanged;
            \\                    if (options.preserve_volume_mounts) {
            \\                        for (inspected.value.Mounts orelse &.{}) |current| {
            \\                            const volume_name = current.Name orelse continue;
            \\                            const target = current.Destination orelse return error.InvalidDaemonResponse;
            \\                            for (service.mounts) |mount| {
            \\                                if (mount.source == .volume_index and eq(target, mount.target) and
            \\                                    eq(volume_name, project.volumes[mount.source.volume_index].engine_name)) break;
            \\                            } else return error.DockerStackVolumeMappingRequired;
            \\                        }
            \\                    }
            \\                    const state = inspected.value.State orelse return error.InvalidDaemonResponse;
            \\                    if (state.Paused == true or state.Restarting == true) return error.ContainerNotReadyForReplacement;
            \\                    plan.action = .{ .replace = .{
            \\                        .id = try a.dupe(u8, inspected.value.Id orelse return error.InvalidDaemonResponse),
            \\                        .backup_name = "",
            \\                        .was_running = state.Running orelse return error.InvalidDaemonResponse,
            \\                    } };
            \\                    impacts[index] = .{ .action = .replace, .image_cached = false };
            \\                } else {
            \\                    plan.action = .{ .reuse = try a.dupe(u8, inspected.value.Id orelse return error.InvalidDaemonResponse) };
            \\                    impacts[index] = .{ .action = .resolve_image, .image_cached = false };
            \\                }
            \\            } else |err| {
            \\                if (err != error.NotFound) return err;
            \\                if (scope.diagnostic) |out| out.deinit();
            \\                plan.action = .create;
            \\                impacts[index] = .{ .action = .create, .image_cached = false };
            \\            }
            \\            continue;
            \\        };
            ,
        },
        .{
            \\        const backup_name = if (options.container_replacement == .on_config_change) blk: {
            \\            const name = try a.print("{s}-dockerz-rollback", .{plan.name});
            \\            if (client.containers().get(name)) |backup| {
            \\                defer backup.deinit();
            \\                const id = try a.dupe(u8, backup.value.Id orelse return error.InvalidDaemonResponse);
            \\                recordRecovery(report, plan.name, id);
            \\                return error.ContainerBackupNameCollision;
            \\            } else |err| {
            \\                if (err != error.NotFound) return err;
            \\            }
            \\            break :blk name;
            \\        } else null;
            ,
            \\        const backup_name = if (options.container_replacement == .on_config_change)
            \\            try checkBackup(scope, report, plan.name)
            \\        else
            \\            null;
            ,
        },
        .{
            "            if (err == error.NotFound) continue;",
            \\            if (err == error.NotFound) {
            \\                if (scope.diagnostic) |out| out.deinit();
            \\                if (reviewing) impacts[index] = .{ .action = .create };
            \\                continue;
            \\            }
            ,
        },
        .{
            \\        if (!isOwned(labels, config.Labels, project.name, service_label) or
            \\            !labelIs(config.Labels, service_label, service.name))
            \\        {
            \\            return error.ContainerNameCollision;
            \\        }
            ,
            "        try checkServiceOwner(options, project.name, service.name, config.Labels);",
        },
        .{
            \\        if (service.container_name != null) {
            \\            const actual_name = value.Name orelse return error.InvalidDaemonResponse;
            \\            const normalized = if (std.mem.startsWith(u8, actual_name, "/")) actual_name[1..] else actual_name;
            \\            if (!eq(normalized, plan.name)) return error.ContainerNameCollision;
            \\        }
            ,
            \\        if (service.container_name != null) try checkLookupName(plan.name, value.Name);
            ,
        },
        .{ "    for (services) |plan| {\n        if (plan.action == .create)", "    for (services) |*plan| {\n        if (plan.action == .create)" },
        .{ "for (project.services, services) |service, candidate|", "for (project.services, services) |service, *candidate|" },
        .{ "            replacement_count += 1;", "            replacement_count += 1;\n            if (reviewing) impacts[index] = .{ .action = .replace };" },
        .{
            "    const pending = try a.alloc(PendingReplacement, replacement_count);",
            \\    // Review shares preflight but cannot reach Engine mutations.
            \\    if (reviewing) return;
            \\    if (options.before_apply) |hook| try hook.run(hook.context);
            \\    const pending = try a.alloc(PendingReplacement, replacement_count);
            ,
        },
        .{
            "        plan.action = .{ .reuse = try a.dupe(u8, value.Id orelse return error.InvalidDaemonResponse) };",
            \\        plan.action = .{ .reuse = try a.dupe(u8, value.Id orelse return error.InvalidDaemonResponse) };
            \\        if (reviewing) {
            \\            var uncertain = donor != null and impacts[donor.?].action == .resolve_image;
            \\            for (runtime.links) |link| {
            \\                if (impacts[by_name.get(link.service).?].action == .resolve_image) uncertain = true;
            \\            }
            \\            impacts[index] = .{ .action = if (uncertain) .resolve_image else .preserve };
            \\        }
            ,
        },
        .{
            "    // Delete dependent backups first so Docker can release their donors.",
            "    report.services_started = true;\n    // Delete dependent backups first so Docker can release their donors.",
        },
        .{
            "            const state = value.State orelse return error.InvalidDaemonResponse;",
            \\            if (options.preserve_volume_mounts) {
            \\                for (value.Mounts orelse &.{}) |current| {
            \\                    const volume_name = current.Name orelse continue;
            \\                    const target = current.Destination orelse return error.InvalidDaemonResponse;
            \\                    for (service.mounts) |mount| {
            \\                        if (mount.source == .volume_index and eq(target, mount.target) and
            \\                            eq(volume_name, project.volumes[mount.source.volume_index].engine_name)) break;
            \\                    } else return error.DockerStackVolumeMappingRequired;
            \\                }
            \\            }
            \\            const state = value.State orelse return error.InvalidDaemonResponse;
            ,
        },
        .{ "try resolveExternalNetworkModes(client,", "try resolveExternalNetworkModes(scope," },
        .{ "try volumes.prepare(client,", "try volumes.prepare(scope," },
        .{ "try volumes.create(client,", "try volumes.create(scope," },
        .{ "const existing_network = client.networks()", "const existing_network = scope.networks()" },
        .{
            \\            if (network.configuration == .external) return error.ExternalNetworkNotFound;
            \\
            \\            continue;
            ,
            \\            if (network.configuration == .external) return error.ExternalNetworkNotFound;
            \\            if (scope.diagnostic) |out| out.deinit();
            \\            continue;
            ,
        },
        .{ "const inspected = client.containers().get(", "const inspected = scope.containers().get(" },
        .{ "const existing = try client.containers().list", "const existing = try scope.containers().list" },
        .{ "const created = try client.networks().create", "const created = try scope.networks().create" },
        .{ "const created = try client.containers().create", "const created = try scope.containers().create" },
        .{ "try client.containers().stop(entry.backup.id,", "try scope.containers().stop(entry.backup.id," },
        .{ "try client.containers().rename(entry.backup.id, entry.backup.backup_name)", "try scope.containers().rename(entry.backup.id, entry.backup.backup_name)" },
        .{ "const engine = client.containers();", "const engine = scope.containers();" },
        .{
            "                if (fatal) return err;",
            \\                if (fatal) return err;
            \\                if (scope.diagnostic) |out| out.deinit();
            ,
        },
        .{ "        const target = plans[index];", "        const target = &plans[index];" },
        .{
            "fn resolveExternalNetworkModes(\n    client: *Client,",
            "fn resolveExternalNetworkModes(\n    scope: @import(\"../../engine/client.zig\").RequestScope,",
        },
        .{ "const donor = client.containers().get(reference)", "const donor = scope.containers().get(reference)" },
        .{
            "        client.containers().remove(entry.backup.id, .{}) catch |err| {",
            \\        const backup_scope = if (report.failure == null) scope else client.requestScope(null);
            \\        backup_scope.containers().remove(entry.backup.id, .{}) catch |err| {
            \\            if (err == error.NotFound) {
            \\                if (backup_scope.diagnostic) |out| out.deinit();
            \\            }
            ,
        },
        .{
            "    errdefer {\n        var index = report.created_containers.items.len;",
            \\    errdefer {
            \\        // Rollback has its own budget and must not overwrite the primary diagnostic.
            \\        const deadline = client.operation_deadline;
            \\        defer client.operation_deadline = deadline;
            \\        const rollback_scope = client.requestScope(null);
            \\        if (deadline != null)
            \\            client.operation_deadline = .fromNow(client.io, .{
            \\                .raw = .fromSeconds(30), .clock = .awake,
            \\            });
            \\        var index = report.created_containers.items.len;
            ,
        },
        .{ "cleanup.removeContainer(client,", "cleanup.removeContainer(rollback_scope," },
        .{ "cleanup.removeNetwork(client,", "cleanup.removeNetwork(rollback_scope," },
    });
    patchDockerz(b, dep, overlay, compose_root, &.{
        .{
            "pub const Executor = execution.Executor;",
            \\pub const Executor = execution.Executor;
            \\pub const inspectUp = @import("execution/up.zig").inspectUp;
            \\pub const ServiceImpact = @import("execution/up.zig").ServiceImpact;
            \\pub const InterpolationObserver = @import("loading/interpolation.zig").Observer;
            \\pub const FieldReporter = @import("loading/fields.zig").Reporter;
            \\pub const FieldRemoval = @import("loading/fields.zig").Removal;
            \\pub const effectiveContainerName = model.effectiveContainerName;
            \\pub const imageReference = @import("execution/images.zig").imageReference;
            ,
        },
    });
    patchDockerz(b, dep, overlay, client, &.{
        .{
            "    negotiated_version: ?Version,",
            "    negotiated_version: ?Version,\n    operation_deadline: ?std.Io.Clock.Timestamp = null,",
        },
        .{
            "        return self.client.fetch(url, .{",
            \\        const timeout = if (self.operation_deadline) |limit| bounded: {
            \\            if (limit.durationFromNow(self.io).raw.nanoseconds <= 0) return error.Timeout;
            \\            const requested = if (options.method != .get and options.method != .head and
            \\                std.meta.eql(options.timeout, RequestOptions.default_timeout))
            \\                std.Io.Timeout{ .duration = .{ .raw = .fromSeconds(60), .clock = .awake } }
            \\            else options.timeout;
            \\            const until = requested.toTimestamp(self.io) orelse limit;
            \\            break :bounded std.Io.Timeout{ .deadline = if (until.compare(.lt, limit)) until else limit };
            \\        } else options.timeout;
            \\        return self.client.fetch(url, .{
            ,
        },
        .{ "            .timeout = options.timeout,", "            .timeout = timeout," },
    });
    patchDockerz(b, dep, overlay, loader, &.{
        .{ "const checkFields = @import(\"yaml.zig\").checkFields;", "const checkFields = @import(\"yaml.zig\").checkScopedFields;" },
        .{
            "pub const Options = struct {",
            \\pub const Options = struct {
            \\    field_reporter: ?@import("fields.zig").Reporter = null,
            ,
        },
        .{
            \\    const allowed_fields: []const []const u8 = &.{
            \\        "name",
            \\        "services",
            \\        "networks",
            \\        "volumes",
            \\        "version",
            \\    };
            \\
            ,
            "",
        },
        .{
            "pub const InterpolationOptions = struct {",
            \\pub const InterpolationOptions = struct {
            \\    observer: ?*@import("interpolation.zig").Observer = null,
            ,
        },
        .{
            "        try @import(\"yaml.zig\").interpolate(yaml_allocator, &yaml.docs.items[0], interpolation);",
            \\        try @import("yaml.zig").interpolate(yaml_allocator, &yaml.docs.items[0], interpolation);
            \\        if (interpolation.observer) |observer| {
            \\            if (observer.missing) return error.MissingVariable;
            \\        }
            ,
        },
        .{
            "    try checkFields(root, allowed_fields);",
            \\    const yaml_fields = @import("yaml.zig");
            \\    const previous_context = yaml_fields.field_context;
            \\    defer yaml_fields.field_context = previous_context;
            \\    yaml_fields.field_context = if (options.interpolation) |interpolation|
            \\        if (interpolation.diagnostic) |diagnostic| .{
            \\            .root = &yaml.docs.items[0],
            \\            .diagnostic = diagnostic,
            \\        } else null
            \\    else null;
            \\    const unsupported_fields = if (options.field_reporter) |reporter|
            \\        try @import("fields.zig").inspect(yaml_allocator, yaml.tree.?, reporter)
            \\    else strict: {
            \\        try checkFields(root, .project);
            \\        break :strict false;
            \\    };
            ,
        },
        .{
            "    // the version field is discardable",
            \\    if (unsupported_fields) return error.UnsupportedComposeField;
            \\
            \\    // the version field is discardable
            ,
        },
    });
    patchDockerz(b, dep, overlay, networks, &.{
        .{ "const checkFields = @import(\"yaml.zig\").checkFields;", "const checkFields = @import(\"yaml.zig\").checkScopedFields;" },
        .{
            \\    try checkFields(
            \\        map,
            \\        &.{
            \\            "name",
            \\            "driver",
            \\            "internal",
            \\            "external",
            \\        },
            \\    );
            ,
            "    try checkFields(map, .network);",
        },
        .{ "checkFields(attachment, &.{\"aliases\"})", "checkFields(attachment, .attachment)" },
    });
    patchDockerz(b, dep, overlay, ports, &.{
        .{ "const checkFields = @import(\"yaml.zig\").checkFields;", "const checkFields = @import(\"yaml.zig\").checkScopedFields;" },
        .{
            "checkFields(map, &.{ \"target\", \"published\", \"host_ip\", \"protocol\" })",
            "checkFields(map, .port)",
        },
    });
    patchDockerz(b, dep, overlay, env_file, &.{
        .{
            \\    if (file.path.len == 0 or std.mem.findScalar(u8, file.path, 0) != null) {
            \\        return error.InvalidEnvFilePath;
            \\    }
            \\    const settings = options orelse return error.MissingEnvFileOptions;
            \\    const bytes = settings.dir.readFileAlloc(
            \\        settings.io,
            \\        file.path,
            \\        scratch,
            \\        .limited(settings.max_file_bytes +| 1),
            \\    ) catch |err| switch (err) {
            \\        error.FileNotFound => if (file.required) return err else return,
            \\        error.StreamTooLong => return error.EnvFileTooLarge,
            \\        else => return err,
            \\    };
            ,
            \\    if (!isConfinedRelativePath(file.path)) {
            \\        return error.InvalidEnvFilePath;
            \\    }
            \\    const settings = options orelse return error.MissingEnvFileOptions;
            \\    const opened = settings.dir.openFile(settings.io, file.path, .{
            \\        .mode = .read_only,
            \\        .allow_directory = false,
            \\        .follow_symlinks = false,
            \\    }) catch |err| switch (err) {
            \\        error.FileNotFound => if (file.required) return err else return,
            \\        else => return err,
            \\    };
            \\    defer opened.close(settings.io);
            \\    var read_buf: [4096]u8 = undefined;
            \\    var reader = opened.reader(settings.io, &read_buf);
            \\    const bytes = reader.interface.allocRemaining(
            \\        scratch,
            \\        .limited(settings.max_file_bytes +| 1),
            \\    ) catch |err| switch (err) {
            \\        error.StreamTooLong => return error.EnvFileTooLarge,
            \\        error.ReadFailed => return reader.err orelse err,
            \\        else => return err,
            \\    };
            ,
        },
        .{
            "fn withoutCarriageReturn(",
            \\fn isConfinedRelativePath(path: []const u8) bool {
            \\    if (path.len == 0 or path[0] == '/' or path[path.len - 1] == '/') return false;
            \\    if (path.len >= 2 and path[1] == ':' and std.ascii.isAlphabetic(path[0])) return false;
            \\    for (path) |byte| {
            \\        if (byte == 0 or byte == '\\') return false;
            \\    }
            \\    var parts = std.mem.splitScalar(u8, path, '/');
            \\    while (parts.next()) |part| {
            \\        if (part.len == 0 or std.mem.eql(u8, part, "..")) return false;
            \\    }
            \\    return true;
            \\}
            \\
            \\fn withoutCarriageReturn(
            ,
        },
    });
    patchDockerz(b, dep, overlay, services, &.{
        .{
            "const checkFields = @import(\"yaml.zig\").checkFields;",
            \\const checkFields = @import("yaml.zig").checkFields;
            \\const checkScopedFields = @import("yaml.zig").checkScopedFields;
            ,
        },
        .{
            \\    try checkFields(
            \\        map,
            \\        &([_][]const u8{
            \\            "image",
            \\            "build",
            \\            "container_name",
            \\            "command",
            \\            "network",
            \\            "environment",
            \\            "env_file",
            \\            "networks",
            \\            "network_mode",
            \\            "restart",
            \\            "ports",
            \\            "volumes",
            \\            "healthcheck",
            \\            "depends_on",
            \\        } ++ runtime.fields),
            \\    );
            ,
            "    try checkScopedFields(map, .service);",
        },
        .{
            "checkFields(options, &.{ \"condition\", \"required\", \"restart\" })",
            "checkScopedFields(options, .dependency)",
        },
    });
    patchDockerz(b, dep, overlay, healthcheck, &.{
        .{
            \\    try yaml.checkFields(map, &.{
            \\        "test", "disable", "interval", "timeout", "retries", "start_period", "start_interval",
            \\    });
            ,
            "    try yaml.checkScopedFields(map, .healthcheck);",
        },
    });
    patchDockerz(b, dep, overlay, runtime, &.{
        .{ "yaml.checkFields(deploy, &.{\"resources\"})", "yaml.checkScopedFields(deploy, .deploy)" },
        .{ "yaml.checkFields(config, &.{ \"limits\", \"reservations\" })", "yaml.checkScopedFields(config, .resources)" },
        .{ "yaml.checkFields(limits, &.{ \"cpus\", \"memory\", \"pids\" })", "yaml.checkScopedFields(limits, .limits)" },
        .{ "yaml.checkFields(reservations, &.{ \"cpus\", \"memory\" })", "yaml.checkScopedFields(reservations, .reservations)" },
        .{ "yaml.checkFields(fields_map, &.{ \"soft\", \"hard\" })", "yaml.checkScopedFields(fields_map, .ulimit)" },
    });
    patchDockerz(b, dep, overlay, compose_volumes, &.{
        .{ "yaml.checkFields(map, &.{ \"external\", \"name\", \"driver\" })", "yaml.checkScopedFields(map, .volume)" },
        .{ "yaml.checkFields(map, &.{ \"type\", \"source\", \"target\", \"read_only\" })", "yaml.checkScopedFields(map, .mount)" },
    });
    patchDockerz(b, dep, overlay, yaml, &.{
        .{
            "        .variables = options.variables,",
            "        .variables = options.variables,\n        .observer = options.observer,",
        },
        .{
            "    variables: []const interpolation.Variable,",
            "    variables: []const interpolation.Variable,\n    observer: ?*interpolation.Observer,",
        },
        .{
            "interpolation.expand(self.allocator, text, self.variables, self.diagnostic)",
            "interpolation.expandObserved(self.allocator, text, self.variables, self.diagnostic, self.observer)",
        },
        .{
            "pub fn checkFields(",
            \\// Restore the previous diagnostic context when a load (including any
            \\// synchronous call from a reporter) returns.
            \\pub threadlocal var field_context: ?struct {
            \\    root: *const Yaml.Value,
            \\    diagnostic: *interpolation.Diagnostic,
            \\} = null;
            \\
            \\fn locateField(value: Yaml.Value, target: Yaml.Map, out: []u8, depth: usize) ?usize {
            \\    if (depth > 64) return null;
            \\    switch (value) {
            \\        .map => |map| {
            \\            if (map.keys().ptr == target.keys().ptr) return 0;
            \\            for (map.keys(), map.values()) |key, child| {
            \\                const part = std.fmt.bufPrint(out, "{s}", .{key}) catch continue;
            \\                if (part.len == out.len) continue;
            \\                if (locateField(child, target, out[part.len + 1 ..], depth + 1)) |rest| {
            \\                    out[part.len] = '.';
            \\                    return part.len + @as(usize, 1) + rest;
            \\                }
            \\            }
            \\        },
            \\        .list => |list| for (list, 0..) |child, index| {
            \\            const part = std.fmt.bufPrint(out, "[{d}]", .{index}) catch continue;
            \\            if (part.len == out.len) continue;
            \\            if (locateField(child, target, out[part.len + 1 ..], depth + 1)) |rest| {
            \\                out[part.len] = '.';
            \\                return part.len + @as(usize, 1) + rest;
            \\            }
            \\        },
            \\        else => {},
            \\    }
            \\    return null;
            \\}
            \\
            \\pub fn checkScopedFields(map: Yaml.Map, scope: @import("fields.zig").Scope) !void {
            \\    return checkFields(map, scope.names());
            \\}
            \\
            \\pub fn checkFields(
            ,
        },
        .{
            "            return error.UnsupportedComposeField;",
            \\            if (field_context) |context| {
            \\                const out = &context.diagnostic.field_buffer;
            \\                const prefix = locateField(context.root.*, map, out, 0) orelse 0;
            \\                const suffix = std.fmt.bufPrint(out[prefix..], "{s}", .{key}) catch "";
            \\                context.diagnostic.field_len = prefix + suffix.len;
            \\            }
            \\            return error.UnsupportedComposeField;
            ,
        },
    });
    // Let editor inspection record unresolved names without changing deployment semantics.
    patchDockerz(b, dep, overlay, interpolation, &.{
        .{
            \\pub fn expand(
            \\    allocator: std.mem.Allocator,
            \\    input: []const u8,
            \\    environment: []const Variable,
            \\    diagnostic: ?*Diagnostic,
            \\) ![]const u8 {
            \\    return expandWithLookup(allocator, input, VariableLookup{ .variables = environment }, diagnostic);
            \\}
            ,
            \\pub const Observer = struct {
            \\    context: *anyopaque,
            \\    visit: *const fn (*anyopaque, []const u8, bool, bool, ?[]const u8) anyerror!void,
            \\    missing: bool = false,
            \\
            \\    fn record(self: *Observer, name: []const u8, required: bool, missing: bool, fallback: ?[]const u8) !void {
            \\        self.missing = self.missing or missing;
            \\        try self.visit(self.context, name, required, missing, fallback);
            \\    }
            \\};
            \\
            \\pub fn expand(
            \\    allocator: std.mem.Allocator,
            \\    input: []const u8,
            \\    environment: []const Variable,
            \\    diagnostic: ?*Diagnostic,
            \\) ![]const u8 {
            \\    return expandObserved(allocator, input, environment, diagnostic, null);
            \\}
            \\
            \\pub fn expandObserved(
            \\    allocator: std.mem.Allocator,
            \\    input: []const u8,
            \\    environment: []const Variable,
            \\    diagnostic: ?*Diagnostic,
            \\    observer: ?*Observer,
            \\) ![]const u8 {
            \\    return expandWithObserver(allocator, input, VariableLookup{ .variables = environment }, diagnostic, observer);
            \\}
            ,
        },
        .{
            \\    environment: anytype,
            \\    diagnostic: ?*Diagnostic,
            \\) ![]const u8 {
            \\    if (diagnostic) |d| d.len = 0;
            ,
            \\    environment: anytype,
            \\    diagnostic: ?*Diagnostic,
            \\) ![]const u8 {
            \\    return expandWithObserver(allocator, input, environment, diagnostic, null);
            \\}
            \\
            \\fn expandWithObserver(
            \\    allocator: std.mem.Allocator,
            \\    input: []const u8,
            \\    environment: anytype,
            \\    diagnostic: ?*Diagnostic,
            \\    observer: ?*Observer,
            \\) ![]const u8 {
            \\    if (diagnostic) |d| d.len = 0;
            ,
        },
        .{ "        &output,\n        0,", "        observer,\n        &output,\n        0," },
        .{
            "    output: *std.ArrayList(u8),\n    depth: usize,",
            "    observer: ?*Observer,\n    output: *std.ArrayList(u8),\n    depth: usize,",
        },
        .{
            "            const resolved = value orelse if (@TypeOf(environment).missing_as_empty) \"\" else {",
            \\            if (observer) |scan| {
            \\                try scan.record(name, true, value == null, null);
            \\                if (value == null) {
            \\                    if (braced) i += 1;
            \\                    continue;
            \\                }
            \\            }
            \\            const resolved = value orelse if (@TypeOf(environment).missing_as_empty) "" else {
            ,
        },
        .{
            "        switch (operator) {",
            \\        if (observer) |scan| {
            \\            try scan.record(name, operator == '?', operator == '?' and !present, if (operator == '-') word else null);
            \\            if (operator == '?' and !present) continue;
            \\        }
            \\        switch (operator) {
            ,
        },
        .{
            \\            } else {
            \\                try expandInto(
            \\                    allocator,
            \\                    word,
            \\                    environment,
            \\                    diagnostic,
            \\                    output,
            ,
            \\            } else {
            \\                try expandInto(
            \\                    allocator,
            \\                    word,
            \\                    environment,
            \\                    diagnostic,
            \\                    observer,
            \\                    output,
            ,
        },
        .{
            \\            '+' => if (present) {
            \\                try expandInto(
            \\                    allocator,
            \\                    word,
            \\                    environment,
            \\                    diagnostic,
            \\                    output,
            ,
            \\            '+' => if (present) {
            \\                try expandInto(
            \\                    allocator,
            \\                    word,
            \\                    environment,
            \\                    diagnostic,
            \\                    observer,
            \\                    output,
            ,
        },
    });
    // Dirty or oversized event frames must not grow the subscriber's memory.
    patchDockerz(b, dep, overlay, system, &.{
        .{
            \\        var line: std.Io.Writer.Allocating = .init(self.scope.client.allocator);
            \\        defer line.deinit();
            ,
            "        var line_buffer: [16 * 1024]u8 = undefined;",
        },
        .{ "            line.clearRetainingCapacity();", "            var line: std.Io.Writer = .fixed(&line_buffer);" },
        .{ "&line.writer,", "&line," },
        .{ "line.writer.buffered(),", "line.buffered()," },
    });
    const module = dep.module("dockerz");
    module.root_source_file = overlay.getDirectory().path(b, "src/root.zig");
    return module;
}

fn patchDockerz(
    b: *std.Build,
    dep: *std.Build.Dependency,
    overlay: *std.Build.Step.WriteFile,
    relative_path: []const u8,
    replacements: []const struct { []const u8, []const u8 },
) void {
    const path = b.fmt("src/{s}", .{relative_path});
    b.dependOnFileContents(dep.path(path));
    const actual = dep.builder.root.joinString(b.allocator, path) catch @panic("OOM");
    var source = std.Io.Dir.cwd().readFileAlloc(
        b.graph.io,
        actual,
        b.allocator,
        .limited(256 * 1024),
    ) catch |err| std.debug.panic("Cannot read dockerz {s}: {s}", .{ path, @errorName(err) });
    for (replacements) |replacement| {
        const from, const to = replacement;
        if (std.mem.count(u8, source, from) != 1)
            std.debug.panic("Revisit the dockerz compatibility patch for {s}", .{path});
        const patched = std.mem.replaceOwned(u8, b.allocator, source, from, to) catch @panic("OOM");
        b.allocator.free(source);
        source = patched;
    }
    _ = overlay.add(path, source);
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
