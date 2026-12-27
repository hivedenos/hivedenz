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
    const compose_root = "compose/root.zig";
    const client = "engine/client.zig";
    const loader = "compose/loading/root.zig";
    const yaml = "compose/loading/yaml.zig";
    const interpolation = "compose/loading/interpolation.zig";
    const networks = "compose/loading/networks.zig";
    const ports = "compose/loading/ports.zig";
    const services = "compose/loading/services.zig";
    const compose_volumes = "compose/loading/volumes.zig";
    const system = "engine/system/root.zig";
    const volumes = "engine/volumes/root.zig";
    const overlay = b.addWriteFiles();
    _ = overlay.addCopyDirectory(dep.path("src"), "src", .{
        .exclude_extensions = &.{
            options,       images,   report, up,       down,            compose_root, client,  loader, yaml,
            interpolation, networks, ports,  services, compose_volumes, system,       volumes,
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
            \\        return self.client.getJson(PruneResponse, .{
            \\            .target = target.writer.buffered(),
            ,
            \\        return self.client.getJson(PruneResponse, .{
            \\            .timeout = options.timeout,
            \\            .target = target.writer.buffered(),
            ,
        },
    });
    patchDockerz(b, dep, overlay, options, &.{
        .{
            "pub const Options = struct {",
            \\pub const Options = struct {
            \\    image_pull_timeout: @import("std").Io.Timeout = .none,
            \\    preserve_volume_mounts: bool = false,
            \\    before_apply: ?struct {
            \\        context: *anyopaque,
            \\        run: *const fn (*anyopaque) anyerror!void,
            \\    } = null,
            ,
        },
    });
    patchDockerz(b, dep, overlay, images, &.{
        .{ "pullImage(client, reference, options.auth)", "pullImage(client, reference, options)" },
        .{ "reference: []const u8, auth: registry.Auth", "reference: []const u8, options: Options" },
        .{ ".auth = auth,", ".auth = options.auth,\n        .timeout = options.image_pull_timeout," },
        .{
            "    options: Options,\n) ![]const u8 {",
            \\    options: Options,
            \\    comptime reviewing: bool,
            \\) ![]const u8 {
            ,
        },
        .{ "    try pullImage(client, reference, options);", "    if (reviewing) return error.ReviewImageNotCached;\n    try pullImage(client, reference, options);" },
    });
    patchDockerz(b, dep, overlay, report, &.{
        .{ "failure: ?anyerror = null,", "failure: ?anyerror = null,\n    services_started: bool = false," },
    });
    patchDockerz(b, dep, overlay, down, &.{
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
            \\    client: *Client,
            \\    report: *Report,
            \\    name: []const u8,
            \\) ![]const u8 {
            \\    const a = report.arena.allocator();
            \\    const backup_name = try a.print("{s}-dockerz-rollback", .{name});
            \\    if (client.containers().get(backup_name)) |backup| {
            \\        defer backup.deinit();
            \\        const id = try a.dupe(u8, backup.value.Id orelse return error.InvalidDaemonResponse);
            \\        recordRecovery(report, name, id);
            \\        return error.ContainerBackupNameCollision;
            \\    } else |err| if (err != error.NotFound) return err;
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
            \\    const service_order
            ,
        },
        .{ "var resolved_images: std.StringHashMapUnmanaged([]const u8)", "var resolved_images: std.StringHashMapUnmanaged(?[]const u8)" },
        .{
            \\            entry.value_ptr.* = try resolveImage(client, a, service.image, options);
            \\        }
            \\        const image = entry.value_ptr.*;
            ,
            \\            entry.value_ptr.* = if (reviewing)
            \\                resolveImage(client, a, service.image, options, true) catch |err| switch (err) {
            \\                    error.ReviewImageNotCached => null,
            \\                    else => return err,
            \\                }
            \\            else
            \\                try resolveImage(client, a, service.image, options, false);
            \\        }
            \\        const image = entry.value_ptr.* orelse {
            \\            if (!reviewing) unreachable;
            \\            const name = try composeModel.effectiveContainerName(a, project.name, service);
            \\            if (options.container_replacement == .on_config_change) {
            \\                _ = try checkBackup(client, report, name);
            \\            }
            \\            const donor_replaced = if (service.network_mode) |mode| switch (mode) {
            \\                .service => |donor_name| services[serviceIndex(project.services, donor_name)].action != .reuse,
            \\                else => false,
            \\            } else false;
            \\            if (client.containers().get(name)) |inspected| {
            \\                defer inspected.deinit();
            \\                if (service.container_name != null) {
            \\                    try checkLookupName(name, inspected.value.Name);
            \\                }
            \\                const config = inspected.value.Config orelse return error.ContainerNameCollision;
            \\                try checkServiceOwner(options, project.name, service.name, config.Labels);
            \\                if (donor_replaced) {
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
            \\            try checkBackup(client, report, plan.name)
            \\        else
            \\            null;
            ,
        },
        .{
            "            if (err == error.NotFound) continue;",
            \\            if (err == error.NotFound) {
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
            \\    const pending = try a.alloc(PendingReplacement, replacement_count);
            ,
        },
        .{
            "        plan.action = .{ .reuse = try a.dupe(u8, value.Id orelse return error.InvalidDaemonResponse) };",
            \\        plan.action = .{ .reuse = try a.dupe(u8, value.Id orelse return error.InvalidDaemonResponse) };
            \\        if (reviewing) {
            \\            const donor_uncertain = donor != null and impacts[donor.?].action == .resolve_image;
            \\            impacts[index] = .{ .action = if (donor_uncertain) .resolve_image else .preserve };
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
        .{
            "    // Leave named volume data intact if bring-up fails after this point.",
            \\    if (options.before_apply) |hook| try hook.run(hook.context);
            \\
            \\    // Leave named volume data intact if bring-up fails after this point.
            ,
        },
        .{
            "    errdefer {\n        var index = report.created_containers.items.len;",
            \\    errdefer {
            \\        // Give rollback time even when the main request budget was exhausted.
            \\        if (client.operation_deadline != null)
            \\            client.operation_deadline = .fromNow(client.io, .{
            \\                .raw = .fromSeconds(30), .clock = .awake,
            \\            });
            \\        var index = report.created_containers.items.len;
            ,
        },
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
            ,
        },
    });
    patchDockerz(b, dep, overlay, client, &.{
        .{
            "    negotiated_version: ?Version,",
            "    negotiated_version: ?Version,\n    operation_deadline: ?std.Io.Clock.Timestamp = null,",
        },
        .{
            "        var response = try self.client.fetch(url, .{",
            \\        const timeout = if (self.operation_deadline) |limit| bounded: {
            \\            if (limit.durationFromNow(self.io).raw.nanoseconds <= 0) return error.Timeout;
            \\            const requested = if (options.method != .get and options.method != .head and
            \\                std.meta.eql(options.timeout, (RequestOptions{ .target = "" }).timeout))
            \\                std.Io.Timeout{ .duration = .{ .raw = .fromSeconds(60), .clock = .awake } }
            \\            else options.timeout;
            \\            const until = requested.toTimestamp(self.io) orelse limit;
            \\            break :bounded std.Io.Timeout{ .deadline = if (until.compare(.lt, limit)) until else limit };
            \\        } else options.timeout;
            \\        var response = try self.client.fetch(url, .{
            ,
        },
        .{ "            .timeout = options.timeout,", "            .timeout = timeout," },
    });
    patchDockerz(b, dep, overlay, loader, &.{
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
        .{
            "checkFields(map, &.{ \"target\", \"published\", \"host_ip\", \"protocol\" })",
            "checkFields(map, .port)",
        },
    });
    patchDockerz(b, dep, overlay, services, &.{
        .{
            \\    try checkFields(
            \\        map,
            \\        &.{
            \\            "image",
            \\            "container_name",
            \\            "command",
            \\            "network",
            \\            "environment",
            \\            "networks",
            \\            "network_mode",
            \\            "restart",
            \\            "ports",
            \\            "volumes",
            \\            "depends_on",
            \\        },
            \\    );
            ,
            "    try checkFields(map, .service);",
        },
        .{
            "checkFields(options, &.{ \"condition\", \"required\", \"restart\" })",
            "checkFields(options, .dependency)",
        },
    });
    patchDockerz(b, dep, overlay, compose_volumes, &.{
        .{ "yaml.checkFields(map, &.{ \"external\", \"name\", \"driver\" })", "yaml.checkFields(map, .volume)" },
        .{ "yaml.checkFields(map, &.{ \"type\", \"source\", \"target\", \"read_only\" })", "yaml.checkFields(map, .mount)" },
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
            \\// Loading is synchronous and does not invoke caller callbacks. Scope diagnostics
            \\// to this load, without passing a reporting parameter through every parser.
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
            \\pub fn checkFields(
            ,
        },
        .{ "    allowed: []const []const u8,", "    scope: @import(\"fields.zig\").Scope," },
        .{
            \\        if (std.mem.startsWith(u8, key, "x-")) continue;
            \\
            \\        for (allowed) |field| {
            \\            if (std.mem.eql(u8, key, field)) break;
            \\        } else {
            ,
            "        if (!scope.allows(key)) {",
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
            "pub fn expand(",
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
            ,
        },
        .{
            "    diagnostic: ?*Diagnostic,\n) ![]const u8 {\n    if (diagnostic)",
            "    diagnostic: ?*Diagnostic,\n    observer: ?*Observer,\n) ![]const u8 {\n    if (diagnostic)",
        },
        .{ "        &output,\n        0,", "        observer,\n        &output,\n        0," },
        .{
            "    output: *std.ArrayList(u8),\n    depth: usize,",
            "    observer: ?*Observer,\n    output: *std.ArrayList(u8),\n    depth: usize,",
        },
        .{
            "            const resolved = value orelse {",
            \\            if (observer) |scan| {
            \\                try scan.record(name, true, value == null, null);
            \\                if (value == null) {
            \\                    if (braced) i += 1;
            \\                    continue;
            \\                }
            \\            }
            \\            const resolved = value orelse {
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
            \\        var line: std.Io.Writer.Allocating = .init(self.client.allocator);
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
