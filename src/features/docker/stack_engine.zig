const std = @import("std");
const dockerz = @import("dockerz");
const compose = dockerz.compose;
const Client = dockerz.engine.Client;
const Allocator = std.mem.Allocator;
const Deployment = @import("stacks.zig").Deployment;

pub const labels: @FieldType(compose.ExecutionOptions, "labels") = .{ .managed = "io.hivedenz.stack.managed" };
pub const execution_options: compose.ExecutionOptions = .{
    .labels = labels,
    .container_replacement = .on_config_change,
    .preserve_volume_mounts = true,
};

pub fn load(a: Allocator, deployment: Deployment, diagnostic: ?*compose.InterpolationDiagnostic) !compose.LoadedProject {
    return compose.load(a, deployment.yaml, .{
        .name = deployment.engine_project,
        .interpolation = .{ .diagnostic = diagnostic },
    });
}

pub const Issue = struct { code: []const u8, message: []const u8, path: ?[]const u8 = null };
pub const Legacy = struct {
    containers: []const []const u8 = &.{},
    networks: []const []const u8 = &.{},
    volumes: []const []const u8 = &.{},
    mounts: []const Mount = &.{},
    attached_networks: []const []const u8 = &.{},

    const Mount = struct { container: []const u8, source: []const u8, target: []const u8 };
};
pub const Preview = struct {
    revision: u32,
    can_deploy: bool = true,
    issues: []const Issue = &.{},
    legacy: Legacy = .{},
    services: []const Service = &.{},
    impact: ?[]const Change = null,

    const Service = struct { name: []const u8, image: []const u8 };
    const Change = struct {
        service: []const u8,
        action: enum { create, replace, remove, preserve, resolve_image },
        container_id: ?[]const u8 = null,
    };
};

pub fn label(value: ?std.json.Value, key: []const u8) []const u8 {
    const fields = value orelse return "";
    if (fields != .object) return "";
    const item = fields.object.get(key) orelse return "";
    return if (item == .string) item.string else "";
}

fn matches(value: ?std.json.Value, key: []const u8, expected: []const u8) bool {
    return std.mem.eql(u8, label(value, key), expected);
}

fn owned(value: ?std.json.Value, project: []const u8, kind: []const u8) bool {
    return matches(value, labels.project, project) and matches(value, labels.managed, "true") and
        label(value, kind).len != 0;
}

fn projectFilter(a: Allocator, project: []const u8) ![]const u8 {
    const filter = try a.print("{s}={s}", .{ labels.project, project });
    defer a.free(filter);
    return std.json.Stringify.valueAlloc(a, .{ .label = .{filter} }, .{});
}

pub const Orphan = struct {
    id: []const u8,
    service: []const u8,
    state: enum { running, stopped, busy },
};
const Inventory = struct {
    legacy: Legacy,
    orphans: []const Orphan,
    unmapped_volumes: bool,
    replacement_backup: bool,
};

fn externalVolume(project: ?compose.Project, name: []const u8) bool {
    const model = project orelse return false;
    for (model.volumes, 0..) |volume, i| {
        if (volume.configuration != .external or !std.mem.eql(u8, volume.engine_name, name)) continue;
        for (model.services) |service| for (service.mounts) |mount| {
            if (mount.source == .volume_index and mount.source.volume_index == i) return true;
        };
    }
    return false;
}

fn hasService(project: compose.Project, name: []const u8) bool {
    for (project.services) |service| if (std.mem.eql(u8, service.name, name)) return true;
    return false;
}

fn addName(a: Allocator, names: *std.StringHashMapUnmanaged(void), name: []const u8) !void {
    if (!names.contains(name)) try names.put(a, try a.dupe(u8, name), {});
}

// The caller uses an arena: copied identifiers outlive parsed Engine responses.
fn inventory(a: Allocator, client: *Client, deployment: Deployment, model: ?compose.Project, reviewing: bool) !Inventory {
    const project = deployment.engine_project;
    const filter = try projectFilter(a, project);
    defer a.free(filter);
    var containers: std.ArrayList([]const u8) = .empty;
    var networks: std.ArrayList([]const u8) = .empty;
    var volumes: std.StringHashMapUnmanaged(void) = .empty;
    var attached_networks: std.StringHashMapUnmanaged(void) = .empty;
    var mounts: std.ArrayList(Legacy.Mount) = .empty;
    var orphans: std.ArrayList(Orphan) = .empty;
    var replacement_backup = false;
    const listed = try client.containers().list(.{ .all = true, .filters = filter });
    defer listed.deinit();
    for (listed.value) |container| {
        if (!matches(container.Labels, labels.project, project)) continue;
        const id = container.Id orelse return error.InvalidDaemonResponse;
        if (owned(container.Labels, project, labels.service)) {
            const service = label(container.Labels, labels.service);
            const base = try a.print("/{s}-{s}-1-dockerz-rollback", .{ project, service });
            defer a.free(base);
            for (container.Names orelse &.{}) |name| {
                if (std.mem.eql(u8, name, base)) replacement_backup = true;
            }
            if (model) |desired| {
                if (!hasService(desired, service)) {
                    const state = container.State orelse return error.InvalidDaemonResponse;
                    try orphans.append(a, .{
                        .id = try a.dupe(u8, id),
                        .service = try a.dupe(u8, service),
                        .state = if (std.mem.eql(u8, state, "running"))
                            .running
                        else if (std.mem.eql(u8, state, "created") or std.mem.eql(u8, state, "exited") or std.mem.eql(u8, state, "dead"))
                            .stopped
                        else
                            .busy,
                    });
                }
            }
        } else {
            const names = container.Names orelse &.{};
            const name = try a.dupe(u8, if (names.len == 0) id else std.mem.trimStart(u8, names[0], "/"));
            try containers.append(a, name);
            for (container.Mounts orelse &.{}) |mount| {
                if (mount.Name) |volume| try addName(a, &volumes, volume);
                if (reviewing) {
                    const source = mount.Name orelse mount.Source orelse continue;
                    const target = mount.Destination orelse continue;
                    try mounts.append(a, .{
                        .container = name,
                        .source = try a.dupe(u8, source),
                        .target = try a.dupe(u8, target),
                    });
                }
            }
            if (reviewing) if (container.NetworkSettings) |settings| {
                const attached = settings.Networks orelse continue;
                if (attached == .object) for (attached.object.keys()) |network| {
                    try addName(a, &attached_networks, network);
                };
            };
        }
    }
    const network_list = try client.networks().list(.{ .filters = filter });
    defer network_list.deinit();
    for (network_list.value) |network| {
        if (!matches(network.Labels, labels.project, project) or owned(network.Labels, project, labels.network)) continue;
        const name = network.Name orelse return error.InvalidDaemonResponse;
        // Legacy project networks are removed by the operator; Dockerz never adopts them.
        try networks.append(a, try a.dupe(u8, name));
    }
    if (reviewing or (model != null and !deployment.migration_complete)) {
        const volume_list = try client.volumes().list(.{ .filters = filter });
        defer volume_list.deinit();
        for (volume_list.value.Volumes orelse &.{}) |volume| {
            if (matches(volume.Labels, labels.project, project) and !owned(volume.Labels, project, labels.volume))
                try addName(a, &volumes, volume.Name);
        }
    }
    var unmapped = false;
    var names = try std.ArrayList([]const u8).initCapacity(a, volumes.count());
    var keys = volumes.keyIterator();
    while (keys.next()) |name| {
        names.appendAssumeCapacity(name.*);
        if (!deployment.migration_complete and !externalVolume(model, name.*)) unmapped = true;
    }
    const attached = try a.alloc([]const u8, attached_networks.count());
    var network_keys = attached_networks.keyIterator();
    for (attached) |*name| name.* = network_keys.next().?.*;
    for ([_][][]const u8{ containers.items, networks.items, names.items, attached }) |items| {
        std.mem.sort([]const u8, items, {}, struct {
            fn less(_: void, lhs: []const u8, rhs: []const u8) bool {
                return std.mem.order(u8, lhs, rhs) == .lt;
            }
        }.less);
    }
    return .{
        .legacy = .{
            .containers = containers.items,
            .networks = networks.items,
            .volumes = names.items,
            .mounts = mounts.items,
            .attached_networks = attached,
        },
        .orphans = orphans.items,
        .unmapped_volumes = unmapped,
        .replacement_backup = replacement_backup,
    };
}

pub fn authorize(a: Allocator, client: *Client, deployment: Deployment, desired: ?compose.Project) ![]const Orphan {
    const observed = try inventory(a, client, deployment, desired, false);
    if (observed.replacement_backup) return error.ContainerBackupNameCollision;
    if (observed.legacy.containers.len != 0 or observed.legacy.networks.len != 0 or
        (desired != null and observed.unmapped_volumes)) return error.DockerStackMigrationRequired;
    return observed.orphans;
}

fn issue(a: Allocator, list: *std.ArrayList(Issue), code: []const u8, path: ?[]const u8, message: []const u8) !void {
    try list.append(a, .{ .code = code, .path = path, .message = message });
}

/// Review does not pull images or write Docker state. The executor rechecks live state.
pub fn review(a: Allocator, client: *Client, deployment: Deployment) !Preview {
    var result: Preview = .{ .revision = deployment.revision };
    var issues: std.ArrayList(Issue) = .empty;
    var diagnostic: compose.InterpolationDiagnostic = .{};
    var loaded: ?compose.LoadedProject = load(a, deployment, &diagnostic) catch |err| blk: {
        if (err == error.OutOfMemory) return err;
        const detail = diagnostic.text();
        const path = diagnostic.fieldPath();
        const message = if (detail.len == 0) @errorName(err) else try a.dupe(u8, detail);
        try issue(a, &issues, "definition_invalid", if (path.len == 0) "yaml" else try a.dupe(u8, path), message);
        result.can_deploy = false;
        break :blk null;
    };
    defer if (loaded) |*value| value.deinit();
    const desired = if (loaded) |value| value.value else null;
    const observed = try inventory(a, client, deployment, desired, true);
    result.legacy = observed.legacy;
    if (observed.replacement_backup) {
        result.can_deploy = false;
        try issue(a, &issues, "replacement_backup_present", null, "A Dockerz replacement backup remains. Inspect the containers before retrying.");
    }
    if (result.legacy.containers.len != 0 or result.legacy.networks.len != 0) {
        result.can_deploy = false;
        try issue(a, &issues, "migration_required", null, "Retire the legacy project containers and networks outside Hivedenz without deleting their data.");
    }
    if (observed.unmapped_volumes and desired != null) {
        result.can_deploy = false;
        try issue(a, &issues, "migration_volume_unmapped", "volumes", "Map each retained legacy volume by its exact Docker name as an external volume and mount it in a service.");
    }
    if (desired) |project| {
        const services = try a.alloc(Preview.Service, project.services.len);
        for (project.services, services) |service, *out| {
            out.* = .{ .name = try a.dupe(u8, service.name), .image = try a.dupe(u8, service.image) };
        }
        result.services = services;
        if (result.can_deploy) {
            result.impact = planImpact(a, client, project, services, observed.orphans, &issues) catch |err| blk: {
                const message = switch (err) {
                    error.ContainerNameCollision,
                    error.NetworkNameCollision,
                    error.VolumeNameCollision,
                    error.ExternalNetworkNotFound,
                    error.ExternalVolumeNotFound,
                    => null,
                    error.DockerStackVolumeMappingRequired => "A replacement would detach a volume. Inspect the container and mount the exact Docker volume at the same destination.",
                    error.ContainerNotReadyForReplacement => "A container is busy. Inspect the current state before replacing or removing it.",
                    error.ContainerBackupNameCollision => "A replacement backup remains. Inspect the containers before retrying.",
                    error.ConfigurationChanged => "A Docker resource differs from the configuration that deployment requires. Inspect its current configuration.",
                    error.UnsupportedVolumeDriver => "The external volume uses an unsupported driver or cluster configuration.",
                    else => return err,
                };
                if (message) |text| {
                    try issue(a, &issues, @errorName(err), null, text);
                } else {
                    const before = issues.items.len;
                    try resourceFindings(a, client, project, &issues);
                    if (issues.items.len == before) try issue(a, &issues, @errorName(err), null, "Docker resources changed or conflict with this deployment. Review again before deploying.");
                }
                result.can_deploy = false;
                break :blk null;
            };
        }
    }
    result.issues = issues.items;
    return result;
}

fn planImpact(
    a: Allocator,
    client: *Client,
    project: compose.Project,
    services: []const Preview.Service,
    orphans: []const Orphan,
    issues: *std.ArrayList(Issue),
) ![]const Preview.Change {
    try checkRetirement(orphans);
    const actions = try a.alloc(compose.ServiceImpact, services.len);
    defer a.free(actions);
    try compose.inspectUp(client, project, execution_options, actions);
    const changes = try a.alloc(Preview.Change, services.len + orphans.len);
    var uncached: std.StringHashMapUnmanaged(void) = .empty;
    defer uncached.deinit(a);
    for (services, actions, changes[0..services.len]) |service, action, *change| {
        change.* = .{ .service = service.name, .action = switch (action.action) {
            .create => .create,
            .replace => .replace,
            .preserve => .preserve,
            .resolve_image => .resolve_image,
        } };
        if (!action.image_cached and !(try uncached.getOrPut(a, service.image)).found_existing) {
            const path = try a.print("services.{s}", .{service.name});
            try issue(a, issues, "image_not_cached", path, "Docker will try to pull this image during deployment. Registry access was not checked.");
        }
    }
    for (orphans, changes[services.len..]) |orphan, *change| {
        change.* = .{ .service = orphan.service, .action = .remove, .container_id = orphan.id };
    }
    return changes;
}

fn resourceFindings(
    a: Allocator,
    client: *Client,
    project: compose.Project,
    issues: *std.ArrayList(Issue),
) !void {
    for (project.services) |service| {
        const path = try a.print("services.{s}", .{service.name});
        const name = try a.print("{s}-{s}-1", .{ project.name, service.name });
        if (client.containers().get(name)) |container| {
            defer container.deinit();
            const config = if (container.value.Config) |config| config.Labels else null;
            if (!owned(config, project.name, labels.service) or !matches(config, labels.service, service.name)) {
                try issue(a, issues, "container_name_collision", path, name);
            }
        } else |err| if (err != error.NotFound) return err;
    }
    for (project.networks) |network| {
        const path = try a.print("networks.{s}", .{network.key});
        if (client.networks().get(network.engine_name, .{})) |found| {
            defer found.deinit();
            if (!std.mem.eql(u8, found.value.Name orelse "", network.engine_name) or
                (network.configuration == .managed and (!owned(found.value.Labels, project.name, labels.network) or
                    !matches(found.value.Labels, labels.network, network.key))))
            {
                try issue(a, issues, "network_name_collision", path, try a.dupe(u8, network.engine_name));
            }
        } else |err| {
            if (err != error.NotFound) return err;
            if (network.configuration == .external) {
                try issue(a, issues, "external_network_missing", path, try a.dupe(u8, network.engine_name));
            }
        }
    }
    for (project.volumes) |volume| {
        const path = try a.print("volumes.{s}", .{volume.key});
        if (client.volumes().get(volume.engine_name)) |found| {
            defer found.deinit();
            if (!std.mem.eql(u8, found.value.Name, volume.engine_name) or
                (volume.configuration == .managed and (!owned(found.value.Labels, project.name, labels.volume) or
                    !matches(found.value.Labels, labels.volume, volume.key))))
            {
                try issue(a, issues, "volume_name_collision", path, try a.dupe(u8, volume.engine_name));
            }
        } else |err| {
            if (err != error.NotFound) return err;
            if (volume.configuration == .external) {
                try issue(a, issues, "external_volume_missing", path, try a.dupe(u8, volume.engine_name));
            }
        }
    }
}

test "unsupported Compose fields identify their location without echoing the value" {
    var diagnostic: compose.InterpolationDiagnostic = .{};
    try std.testing.expectError(error.UnsupportedComposeField, load(std.testing.allocator, .{
        .project = "test",
        .engine_project = "hivedenz-test",
        .revision = 1,
        .yaml = "services:\n  web:\n    image: nginx\n    build: private-value\n",
        .migration_complete = false,
    }, &diagnostic));
    try std.testing.expectEqualStrings("services.web.build", diagnostic.fieldPath());
    try std.testing.expectEqualStrings("", diagnostic.text());
}

fn checkRetirement(orphans: []const Orphan) !void {
    for (orphans) |orphan| {
        if (orphan.state == .busy) return error.ContainerNotReadyForReplacement;
    }
}

pub const RetiringServices = struct {
    client: *Client,
    orphans: []const Orphan,
    stop: @FieldType(compose.ExecutionOptions, "stop"),
    attempted: usize = 0,

    /// Called by Dockerz after preflight but before creating or starting services.
    pub fn stopBeforeApply(context: *anyopaque) anyerror!void {
        const self: *RetiringServices = @ptrCast(@alignCast(context));
        try checkRetirement(self.orphans);
        for (self.orphans, 0..) |orphan, i| {
            if (orphan.state != .running) continue;
            // A timed-out stop can still take effect; include it in rollback.
            self.attempted = i + 1;
            self.client.containers().stop(orphan.id, self.stop) catch |err| {
                if (err != error.NotFound) return err;
            };
        }
    }

    pub fn finish(self: RetiringServices, report: *compose.Report) void {
        const targets = if (report.services_started) self.orphans else self.orphans[0..self.attempted];
        const record_errors = if (report.cleanup_errors.ensureUnusedCapacity(report.arena.allocator(), targets.len)) |_| true else |_| false;
        for (targets) |orphan| {
            if (report.services_started) {
                self.client.containers().remove(orphan.id, .{}) catch |err| {
                    if (err != error.NotFound) record(report, record_errors, orphan.id, .remove, err);
                };
            } else if (orphan.state == .running) {
                self.client.containers().start(orphan.id, .{}) catch |err| {
                    record(report, record_errors, orphan.id, .start, err);
                };
            }
        }
    }

    fn record(report: *compose.Report, record_errors: bool, id: []const u8, operation: compose.CleanupError.Operation, err: anyerror) void {
        if (record_errors) {
            report.record(.{ .kind = .container, .id = id, .operation = operation, .err = err });
        } else if (report.failure == null) {
            report.failure = err;
        }
    }
};
