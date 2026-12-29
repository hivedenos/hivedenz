const std = @import("std");
const dockerz = @import("dockerz");
const compose = dockerz.compose;
const Client = dockerz.engine.Client;
const RequestScope = dockerz.engine.RequestScope;
const Allocator = std.mem.Allocator;
const Deployment = @import("stacks.zig").Deployment;

pub const labels: @FieldType(compose.ExecutionOptions, "labels") = .{ .managed = "io.hivedenz.stack.managed" };
pub const execution_options: compose.ExecutionOptions = .{
    .labels = labels,
    .container_replacement = .on_config_change,
    .preserve_volume_mounts = true,
};

pub fn load(a: Allocator, deployment: Deployment, diagnostic: ?*compose.InterpolationDiagnostic) !compose.LoadedProject {
    return loadWithAssets(a, deployment, diagnostic, null, null);
}

pub fn loadWithAssets(
    a: Allocator,
    deployment: Deployment,
    diagnostic: ?*compose.InterpolationDiagnostic,
    io: ?std.Io,
    assets_dir: ?std.Io.Dir,
) !compose.LoadedProject {
    return loadDeployment(a, deployment, diagnostic, null, io, assets_dir);
}

fn loadDeployment(
    a: Allocator,
    deployment: Deployment,
    diagnostic: ?*compose.InterpolationDiagnostic,
    reporter: ?compose.FieldReporter,
    io: ?std.Io,
    assets_dir: ?std.Io.Dir,
) !compose.LoadedProject {
    return compose.load(a, deployment.yaml, .{
        .name = deployment.engine_project,
        .interpolation = .{ .diagnostic = diagnostic, .variables = deployment.variables },
        .env_files = if (io != null and assets_dir != null) .{
            .io = io.?,
            .dir = assets_dir.?,
            .max_file_bytes = @import("stack_assets.zig").max_env_file_bytes,
        } else null,
        .field_reporter = reporter,
    });
}

pub const Issue = struct { code: []const u8, message: []const u8, path: ?[]const u8 = null };

const VariableFinding = struct {
    name: []const u8,
    required: bool,
    missing: bool,
    default_value: ?[]const u8 = null,
};
const Inspection = struct {
    variables: []const VariableFinding,
    issues: []const Issue,
    removals: []const compose.FieldRemoval,
};

const DefinitionFindings = struct {
    arena: Allocator,
    issues: *std.ArrayList(Issue),
    removals: ?*std.ArrayList(compose.FieldRemoval) = null,

    fn reporter(self: *DefinitionFindings) compose.FieldReporter {
        return .{
            .context = self,
            .unsupported = unsupported,
            .include_removals = self.removals != null,
        };
    }

    fn unsupported(context: *anyopaque, path: []const u8, removal: ?compose.FieldRemoval) !void {
        const self: *DefinitionFindings = @ptrCast(@alignCast(context));
        if (removal) |span| try self.removals.?.append(self.arena, span);
        // A very long service name must not inflate every finding below it.
        const limit = 1024;
        const display = if (path.len <= limit)
            try self.arena.dupe(u8, path)
        else trimmed: {
            var suffix = path.len - limit;
            while (path[suffix] & 0xC0 == 0x80) : (suffix += 1) {}
            break :trimmed try self.arena.print("…{s}", .{path[suffix..]});
        };
        try issue(self.arena, self.issues, "unsupported_compose_field", display, "Not supported by Hivedenz.");
    }

    fn appendError(
        self: *DefinitionFindings,
        err: anyerror,
        diagnostic: *const compose.InterpolationDiagnostic,
    ) !void {
        if (err == error.OutOfMemory) return err;
        if (err == error.UnsupportedComposeField and self.issues.items.len != 0) return;
        try self.issues.append(self.arena, try definitionIssue(self.arena, err, diagnostic));
    }
};

const VariableScan = struct {
    arena: Allocator,
    items: std.StringArrayHashMapUnmanaged(VariableFinding) = .empty,

    fn visit(context: *anyopaque, name: []const u8, required: bool, missing: bool, fallback: ?[]const u8) !void {
        const self: *VariableScan = @ptrCast(@alignCast(context));
        const entry = try self.items.getOrPut(self.arena, name);
        if (!entry.found_existing) {
            const stable_name = try self.arena.dupe(u8, name);
            entry.key_ptr.* = stable_name;
            entry.value_ptr.* = .{
                .name = stable_name,
                .required = required,
                .missing = missing,
                .default_value = if (fallback) |value| try self.arena.dupe(u8, value) else null,
            };
        } else {
            entry.value_ptr.required = entry.value_ptr.required or required;
            entry.value_ptr.missing = entry.value_ptr.missing or missing;
            if (entry.value_ptr.default_value) |previous| {
                if (fallback == null or !std.mem.eql(u8, previous, fallback.?)) {
                    entry.value_ptr.default_value = null;
                }
            }
        }
    }
};

/// Inspect the editor draft without contacting Docker or persisting values.
pub fn inspectDefinition(
    arena: Allocator,
    yaml: []const u8,
    variables: []const compose.Variable,
) !Inspection {
    var scan: VariableScan = .{ .arena = arena };
    var issues: std.ArrayList(Issue) = .empty;
    var removals: std.ArrayList(compose.FieldRemoval) = .empty;
    var findings: DefinitionFindings = .{ .arena = arena, .issues = &issues, .removals = &removals };
    var observer: compose.InterpolationObserver = .{
        .context = &scan,
        .visit = VariableScan.visit,
    };
    var diagnostic: compose.InterpolationDiagnostic = .{};
    var loaded = compose.load(arena, yaml, .{
        .name = "hivedenz-inspection",
        .field_reporter = findings.reporter(),
        .interpolation = .{
            .variables = variables,
            .diagnostic = &diagnostic,
            .observer = &observer,
        },
    }) catch |err| {
        if (err != error.MissingVariable or !observer.missing) {
            try findings.appendError(err, &diagnostic);
        }
        return .{ .variables = scan.items.values(), .issues = issues.items, .removals = removals.items };
    };
    loaded.deinit();
    return .{ .variables = scan.items.values(), .issues = issues.items, .removals = removals.items };
}

fn definitionIssue(arena: Allocator, err: anyerror, diagnostic: *const compose.InterpolationDiagnostic) !Issue {
    const detail = diagnostic.text();
    const path = diagnostic.fieldPath();
    return .{
        .code = "definition_invalid",
        .path = if (path.len == 0) "yaml" else try arena.dupe(u8, path),
        .message = if (detail.len == 0) @errorName(err) else try arena.dupe(u8, detail),
    };
}

test "Compose variable inspection follows active branches and agrees with deployment" {
    const testing = std.testing;
    var request = std.heap.ArenaAllocator.init(testing.allocator);
    defer request.deinit();
    const arena = request.allocator();
    const yaml =
        \\# ${COMMENT}
        \\services:
        \\  web:
        \\    image: "nginx:${TAG:-${FALLBACK:?set a tag}}"
        \\    container_name: "${CONTAINER_NAME:-my-nginx}"
        \\    x-unused: $EXTENSION
        \\    environment:
        \\      $KEY: "${TZ}"
        \\      AGAIN: "prefix:$TZ"
        \\      SECOND: "${ANOTHER}${THIRD}"
        \\      LITERAL: "$$ESCAPED"
        \\      CONDITIONAL: "${ENABLE:+$NESTED}"
        \\      DEFAULTS: "${MODE-default}:${MODE:-default}:${DIFFERENT:-one}:${DIFFERENT:-two}"
    ;
    const empty = try inspectDefinition(arena, yaml, &.{});
    try testing.expectEqualDeep(@as([]const VariableFinding, &.{
        .{ .name = "TAG", .required = false, .missing = false, .default_value = "${FALLBACK:?set a tag}" },
        .{ .name = "FALLBACK", .required = true, .missing = true },
        .{ .name = "CONTAINER_NAME", .required = false, .missing = false, .default_value = "my-nginx" },
        .{ .name = "TZ", .required = true, .missing = true },
        .{ .name = "ANOTHER", .required = true, .missing = true },
        .{ .name = "THIRD", .required = true, .missing = true },
        .{ .name = "ENABLE", .required = false, .missing = false },
        .{ .name = "MODE", .required = false, .missing = false, .default_value = "default" },
        .{ .name = "DIFFERENT", .required = false, .missing = false },
    }), empty.variables);
    try testing.expectEqual(0, empty.issues.len);

    const bindings: []const compose.Variable = &.{
        .{ .name = "TAG", .value = "stable" },
        .{ .name = "MODE", .value = "private-binding" },
        .{ .name = "TZ", .value = "Etc/UTC" },
        .{ .name = "ANOTHER", .value = "" },
        .{ .name = "THIRD", .value = "$LITERAL" },
        .{ .name = "ENABLE", .value = "1" },
        .{ .name = "NESTED", .value = "a: #b" },
    };
    const filled = try inspectDefinition(arena, yaml, bindings);
    try testing.expectEqual(0, filled.issues.len);
    for (filled.variables) |finding| {
        try testing.expect(!finding.missing);
        try testing.expect(!std.mem.eql(u8, finding.name, "FALLBACK"));
        if (std.mem.eql(u8, finding.name, "MODE")) {
            try testing.expectEqualStrings("default", finding.default_value.?);
        }
    }

    var deployed = try load(testing.allocator, .{
        .project = "test",
        .engine_project = "hivedenz-test",
        .revision = 1,
        .yaml = yaml,
        .migration_complete = false,
        .variables = bindings,
    }, null);
    defer deployed.deinit();
    const web = deployed.value.services[0];
    try testing.expectEqualStrings("nginx:stable", web.image.?);
    try testing.expectEqualStrings("my-nginx", web.container_name.?);
    try testing.expectEqualStrings("$LITERAL", web.environment[2].value.?);
    try testing.expectEqualStrings("$ESCAPED", web.environment[3].value.?);
    try testing.expectEqualStrings("a: #b", web.environment[4].value.?);

    const duplicate = "services:\n  web:\n    image: nginx\n    container_name: shared-name\n" ++
        "  other:\n    image: nginx\n    container_name: shared-name\n";
    const invalid = try inspectDefinition(arena, duplicate, &.{});
    try testing.expectEqualStrings("DuplicateContainerNames", invalid.issues[0].message);
    try testing.expectEqual(0, invalid.removals.len);
}

test "Compose inspection reports unsupported fields across scopes even with missing variables" {
    const testing = std.testing;
    var request = std.heap.ArenaAllocator.init(testing.allocator);
    defer request.deinit();
    const arena = request.allocator();
    const yaml =
        \\secrets:
        \\  ignored:
        \\    file: /ignored
        \\services:
        \\  a:
        \\    pull_policy: always
        \\    profiles: [extras]
        \\    environment:
        \\      networks: "${TZ}"
        \\      build: literal
        \\    x-extra:
        \\      ignored: "${NOT_A_VARIABLE}"
        \\    networks:
        \\      default:
        \\        priority: 10
        \\        aliases: [test]
        \\    depends_on:
        \\      b:
        \\        condition: service_started
        \\        custom: yes
        \\    ports:
        \\      - "80"
        \\      - target: 80
        \\        mode: host
        \\    volumes:
        \\      - type: bind
        \\        source: /a
        \\        target: /b
        \\        bind:
        \\          propagation: shared
        \\  b:
        \\    deploy:
        \\      mode: global
        \\networks:
        \\  default:
        \\    internal: true
        \\    ipam:
        \\      driver: default
        \\volumes:
        \\  x-data:
        \\    driver: local
        \\    driver_opts:
        \\      type: none
    ;
    const expected_paths: []const []const u8 = &.{
        "secrets",
        "services.a.pull_policy",
        "services.a.profiles",
        "services.a.networks.default.priority",
        "services.a.depends_on.b.custom",
        "services.a.ports[1].mode",
        "services.a.volumes[0].bind",
        "services.b.deploy.mode",
        "networks.default.ipam",
        "volumes.x-data.driver_opts",
    };
    const inspected = try inspectDefinition(arena, yaml, &.{});
    try testing.expectEqualDeep(@as([]const VariableFinding, &.{
        .{ .name = "TZ", .required = true, .missing = true },
    }), inspected.variables);
    try testing.expectEqual(expected_paths.len, inspected.issues.len);
    for (inspected.issues, expected_paths) |finding, path| {
        try testing.expectEqualStrings("unsupported_compose_field", finding.code);
        try testing.expectEqualStrings(path, finding.path.?);
    }

    var issues: std.ArrayList(Issue) = .empty;
    var findings: DefinitionFindings = .{ .arena = arena, .issues = &issues };
    var diagnostic: compose.InterpolationDiagnostic = .{};
    try testing.expectError(error.MissingVariable, loadDeployment(testing.allocator, .{
        .project = "test",
        .engine_project = "hivedenz-test",
        .revision = 1,
        .yaml = yaml,
        .migration_complete = false,
    }, &diagnostic, findings.reporter(), null, null));
    try findings.appendError(error.MissingVariable, &diagnostic);
    try testing.expectEqual(expected_paths.len + 1, issues.items.len);
    try testing.expectEqualStrings("services.a.environment.networks", issues.items[expected_paths.len].path.?);
}

test "Compose removal ranges preserve supported YAML and shared list prefixes" {
    const testing = std.testing;
    var request = std.heap.ArenaAllocator.init(testing.allocator);
    defer request.deinit();
    const arena = request.allocator();
    const source =
        "---\r\n" ++
        "# Café — supported content\r\n" ++
        "services:\r\n" ++
        "  web:\r\n" ++
        "    pull_policy: always # removed with the field\r\n" ++
        "    credential_spec:\r\n" ++
        "      file: .\r\n" ++
        "      # Nested comment\r\n" ++
        "      registry: example\r\n" ++
        "    # Keep this image comment\r\n" ++
        "    image: 'nginx:stable'\r\n" ++
        "    container_name: custom-web\r\n" ++
        "    ports:\r\n" ++
        "      - mode: ingress\r\n" ++
        "        target: 80\r\n" ++
        "        published: 8080\r\n" ++
        "    environment:\r\n" ++
        "      build: '${VALUE}'\r\n" ++
        "    x-note: keep\r\n" ++
        "    profiles:";
    const expected =
        "---\r\n" ++
        "# Café — supported content\r\n" ++
        "services:\r\n" ++
        "  web:\r\n" ++
        "    # Keep this image comment\r\n" ++
        "    image: 'nginx:stable'\r\n" ++
        "    container_name: custom-web\r\n" ++
        "    ports:\r\n" ++
        "      - \r\n" ++
        "        target: 80\r\n" ++
        "        published: 8080\r\n" ++
        "    environment:\r\n" ++
        "      build: '${VALUE}'\r\n" ++
        "    x-note: keep\r\n";

    const inspected = try inspectDefinition(arena, source, &.{});
    try testing.expectEqual(4, inspected.removals.len);
    var cleaned: std.ArrayList(u8) = .empty;
    var cursor: usize = 0;
    for (inspected.removals) |span| {
        try testing.expect(cursor <= span.start and span.start < span.end and span.end <= source.len);
        try cleaned.appendSlice(arena, source[cursor..span.start]);
        cursor = span.end;
    }
    try cleaned.appendSlice(arena, source[cursor..]);
    try testing.expectEqualStrings(expected, cleaned.items);

    const reparsed = try inspectDefinition(arena, cleaned.items, &.{.{ .name = "VALUE", .value = "test" }});
    try testing.expectEqual(0, reparsed.issues.len);
    try testing.expectEqual(0, reparsed.removals.len);
    try testing.expectEqualStrings("VALUE", reparsed.variables[0].name);
}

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

    const Service = struct {
        name: []const u8,
        image: []const u8,
        build_configured: ?bool = null,
        healthcheck_configured: ?bool = null,
        dependencies: ?[]const compose.Dependency = null,
    };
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

fn projectLabelFilters(project: []const u8) [1]dockerz.engine.filters.LabelFilter {
    return .{.{ .key = labels.project, .value = project }};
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

fn findService(project: ?compose.Project, name: []const u8) ?compose.Service {
    const model = project orelse return null;
    for (model.services) |service| if (std.mem.eql(u8, service.name, name)) return service;
    return null;
}

fn isReplacementBackup(name: []const u8, service: ?compose.Service) bool {
    const normalized = std.mem.trimStart(u8, name, "/");
    if (!std.mem.endsWith(u8, normalized, "-dockerz-rollback")) return false;
    // A configured live container can use the suffix itself; its backup appends it again.
    const expected = if (service) |item| item.container_name else null;
    return !std.mem.eql(u8, expected orelse "", normalized);
}

test "Compose replacement backups distinguish custom names using the recovery suffix" {
    const service: compose.Service = .{
        .name = "web",
        .image = "nginx",
        .container_name = "web-dockerz-rollback",
        .networks = &.{},
    };
    try std.testing.expect(!isReplacementBackup("/web-dockerz-rollback", service));
    try std.testing.expect(isReplacementBackup("/web-dockerz-rollback-dockerz-rollback", service));
    try std.testing.expect(isReplacementBackup("/project-web-1-dockerz-rollback", null));
}

fn addName(a: Allocator, names: *std.StringHashMapUnmanaged(void), name: []const u8) !void {
    if (!names.contains(name)) try names.put(a, try a.dupe(u8, name), {});
}

// The caller uses an arena: copied identifiers outlive parsed Engine responses.
fn inventory(
    a: Allocator,
    scope: RequestScope,
    deployment: Deployment,
    model: ?compose.Project,
    applied: ?compose.Project,
    reviewing: bool,
) !Inventory {
    const project = deployment.engine_project;
    const project_labels = projectLabelFilters(project);
    var containers: std.ArrayList([]const u8) = .empty;
    var networks: std.ArrayList([]const u8) = .empty;
    var volumes: std.StringHashMapUnmanaged(void) = .empty;
    var attached_networks: std.StringHashMapUnmanaged(void) = .empty;
    var mounts: std.ArrayList(Legacy.Mount) = .empty;
    var orphans: std.ArrayList(Orphan) = .empty;
    const OrphanMeta = struct {
        names: []const []const u8,
        network_mode: ?[]const u8,
    };
    var orphan_meta: std.ArrayList(OrphanMeta) = .empty;
    var replacement_backup = false;
    const listed = try scope.containers().list(.{ .all = true, .filter = .{ .labels = &project_labels } });
    defer listed.deinit();
    for (listed.value) |container| {
        if (!matches(container.Labels, labels.project, project)) continue;
        const id = container.Id orelse return error.InvalidDaemonResponse;
        if (owned(container.Labels, project, labels.service)) {
            const service = label(container.Labels, labels.service);
            const desired_service = findService(model, service);
            const named_service = desired_service orelse findService(applied, service);
            for (container.Names orelse &.{}) |name| {
                if (isReplacementBackup(name, named_service)) replacement_backup = true;
            }
            if (model != null) {
                if (desired_service == null) {
                    const state = container.State orelse return error.InvalidDaemonResponse;
                    const raw_names = container.Names orelse &.{};
                    const copied_names = try a.alloc([]const u8, raw_names.len);
                    for (raw_names, copied_names) |raw, *dest| {
                        dest.* = try a.dupe(u8, std.mem.trimStart(u8, raw, "/"));
                    }
                    const net_mode = if (container.HostConfig) |hc|
                        if (hc.NetworkMode) |mode| try a.dupe(u8, mode) else null
                    else
                        null;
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
                    try orphan_meta.append(a, .{
                        .names = copied_names,
                        .network_mode = net_mode,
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
    const network_list = try scope.networks().list(.{ .filter = .{ .labels = &project_labels } });
    defer network_list.deinit();
    for (network_list.value) |network| {
        if (!matches(network.Labels, labels.project, project) or owned(network.Labels, project, labels.network)) continue;
        const name = network.Name orelse return error.InvalidDaemonResponse;
        // Legacy project networks are removed by the operator; Dockerz never adopts them.
        try networks.append(a, try a.dupe(u8, name));
    }
    if (reviewing or (model != null and !deployment.migration_complete)) {
        const volume_list = try scope.volumes().list(.{ .filter = .{ .labels = &project_labels } });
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
    if (orphans.items.len >= 2) {
        const len = orphans.items.len;
        const provider_of = try a.alloc(?usize, len);
        const in_degree = try a.alloc(usize, len);
        const emitted = try a.alloc(bool, len);
        @memset(provider_of, null);
        @memset(in_degree, 0);
        @memset(emitted, false);

        for (orphan_meta.items, 0..) |meta, consumer_idx| {
            const mode = meta.network_mode orelse continue;
            if (!std.mem.startsWith(u8, mode, "container:")) continue;
            const target = mode["container:".len..];
            if (target.len == 0) continue;
            for (orphans.items, orphan_meta.items, 0..) |cand, cand_meta, provider_idx| {
                if (provider_idx == consumer_idx) continue;
                var matched = std.mem.startsWith(u8, cand.id, target);
                if (!matched) {
                    for (cand_meta.names) |cand_name| {
                        if (std.mem.eql(u8, cand_name, target)) {
                            matched = true;
                            break;
                        }
                    }
                }
                if (matched) {
                    provider_of[consumer_idx] = provider_idx;
                    in_degree[provider_idx] += 1;
                    break;
                }
            }
        }

        const ordered = try a.alloc(Orphan, len);
        var count: usize = 0;
        for (0..len) |_| {
            var picked: ?usize = null;
            for (0..len) |idx| {
                if (!emitted[idx] and in_degree[idx] == 0) {
                    picked = idx;
                    break;
                }
            }
            const idx = picked orelse break;
            emitted[idx] = true;
            ordered[count] = orphans.items[idx];
            count += 1;
            if (provider_of[idx]) |provider_idx| in_degree[provider_idx] -= 1;
        }
        for (0..len) |idx| {
            if (!emitted[idx]) {
                ordered[count] = orphans.items[idx];
                count += 1;
            }
        }
        @memcpy(orphans.items, ordered);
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

pub fn authorize(
    a: Allocator,
    scope: RequestScope,
    deployment: Deployment,
    desired: ?compose.Project,
    applied: ?compose.Project,
) ![]const Orphan {
    const observed = try inventory(a, scope, deployment, desired, applied, false);
    if (observed.replacement_backup) return error.ContainerBackupNameCollision;
    if (observed.legacy.containers.len != 0 or observed.legacy.networks.len != 0 or
        (desired != null and observed.unmapped_volumes)) return error.DockerStackMigrationRequired;
    return observed.orphans;
}

fn issue(a: Allocator, list: *std.ArrayList(Issue), code: []const u8, path: ?[]const u8, message: []const u8) !void {
    try list.append(a, .{ .code = code, .path = path, .message = message });
}

/// Review does not pull images or write Docker state. The executor rechecks live state.
pub fn review(a: Allocator, scope: RequestScope, deployment: Deployment) !Preview {
    return reviewWithAssets(a, scope, deployment, null, null);
}

pub fn reviewWithAssets(
    a: Allocator,
    scope: RequestScope,
    deployment: Deployment,
    io: ?std.Io,
    assets_dir: ?std.Io.Dir,
) !Preview {
    var result: Preview = .{ .revision = deployment.revision };
    var issues: std.ArrayList(Issue) = .empty;
    var diagnostic: compose.InterpolationDiagnostic = .{};
    var findings: DefinitionFindings = .{ .arena = a, .issues = &issues };
    var loaded: ?compose.LoadedProject = loadDeployment(a, deployment, &diagnostic, findings.reporter(), io, assets_dir) catch |err| blk: {
        try findings.appendError(err, &diagnostic);
        result.can_deploy = false;
        break :blk null;
    };
    defer if (loaded) |*value| value.deinit();
    const desired = if (loaded) |value| value.value else null;
    const observed = try inventory(a, scope, deployment, desired, null, true);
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
            const image_ref = try compose.imageReference(a, project.name, service);
            out.* = .{
                .name = try a.dupe(u8, service.name),
                .image = if (service.image != null) try a.dupe(u8, image_ref) else image_ref,
                .build_configured = if (service.build != null) true else null,
                .healthcheck_configured = if (service.healthcheck != null) true else null,
            };
            if (service.build != null) {
                const path = try a.print("services.{s}.build", .{service.name});
                try issue(a, &issues, "build_on_deploy", path, "Docker will build this image from the saved stack files during deployment.");
            }
            if (service.depends_on.len != 0) {
                const dependencies = try a.dupe(compose.Dependency, service.depends_on);
                for (dependencies) |*dependency| dependency.service = try a.dupe(u8, dependency.service);
                out.dependencies = dependencies;
            }
            if (service.runtime.privileged == true) {
                const path = try a.print("services.{s}.privileged", .{service.name});
                try issue(a, &issues, "privileged_container", path, "This service will run with elevated access to the Docker host.");
            }
            if (service.runtime.cap_add.len != 0) {
                const path = try a.print("services.{s}.cap_add", .{service.name});
                try issue(a, &issues, "additional_capabilities", path, "This service adds Linux capabilities beyond Docker's defaults.");
            }
        }
        result.services = services;
        if (result.can_deploy) {
            result.impact = planImpact(a, scope, project, services, observed.orphans, &issues) catch |err| blk: {
                const message = switch (err) {
                    error.ContainerNameCollision,
                    error.NetworkNameCollision,
                    error.VolumeNameCollision,
                    error.ExternalNetworkNotFound,
                    error.ExternalVolumeNotFound,
                    error.ExternalContainerNotFound,
                    error.ExternalContainerNotRunning,
                    => null,
                    error.DockerStackVolumeMappingRequired => "A replacement would detach a volume. Inspect the container and mount the exact Docker volume at the same destination.",
                    error.ContainerNotReadyForReplacement => "A container is busy. Inspect the current state before replacing or removing it.",
                    error.ContainerBackupNameCollision => "A replacement backup remains. Inspect the containers before retrying.",
                    error.ContainerNameChanged => "A service’s container name changed. Restore the previous name or tear down the stack before deploying with the new name.",
                    error.ConfigurationChanged => "A Docker resource differs from the configuration that deployment requires. Inspect its current configuration.",
                    error.UnsupportedVolumeDriver => "The external volume uses an unsupported driver or cluster configuration.",
                    else => return err,
                };
                if (message) |text| {
                    try issue(a, &issues, @errorName(err), null, text);
                } else {
                    const before = issues.items.len;
                    try resourceFindings(a, scope, project, &issues);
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
    scope: RequestScope,
    project: compose.Project,
    services: []const Preview.Service,
    orphans: []const Orphan,
    issues: *std.ArrayList(Issue),
) ![]const Preview.Change {
    try checkRetirement(orphans);
    const actions = try a.alloc(compose.ServiceImpact, services.len);
    defer a.free(actions);
    var options = execution_options;
    options.diagnostic = scope.diagnostic;
    try compose.inspectUp(scope.client, project, options, actions);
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
        if (service.build_configured != true and !action.image_cached and !(try uncached.getOrPut(a, service.image)).found_existing) {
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
    scope: RequestScope,
    project: compose.Project,
    issues: *std.ArrayList(Issue),
) !void {
    for (project.services) |service| {
        const path = try a.print("services.{s}{s}", .{
            service.name,
            if (service.container_name != null) ".container_name" else "",
        });
        const name = try compose.effectiveContainerName(a, project.name, service);
        if (scope.containers().get(name)) |container| {
            defer container.deinit();
            const config = if (container.value.Config) |config| config.Labels else null;
            const actual_name = std.mem.trimStart(u8, container.value.Name orelse "", "/");
            if ((service.container_name != null and !std.mem.eql(u8, actual_name, name)) or
                !owned(config, project.name, labels.service) or
                !matches(config, labels.service, service.name))
            {
                try issue(a, issues, "container_name_collision", path, name);
            }
        } else |err| if (err != error.NotFound) return err;
        if (service.network_mode) |mode| switch (mode) {
            .container => |target| {
                const mode_path = try a.print("services.{s}.network_mode", .{service.name});
                if (scope.containers().get(target)) |found| {
                    defer found.deinit();
                    const running = if (found.value.State) |state| state.Running orelse false else false;
                    if (!running) {
                        try issue(a, issues, "external_network_container_not_running", mode_path, try a.dupe(u8, target));
                    }
                } else |err| {
                    if (err != error.NotFound) return err;
                    try issue(a, issues, "external_network_container_missing", mode_path, try a.dupe(u8, target));
                }
            },
            else => {},
        };
    }
    for (project.networks) |network| {
        const path = try a.print("networks.{s}", .{network.key});
        if (scope.networks().get(network.engine_name, .{})) |found| {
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
        if (scope.volumes().get(volume.engine_name)) |found| {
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

test "Compose network_mode parses supported modes, interpolates, and manages default networks" {
    const testing = std.testing;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Explicit-mode-only stack must not synthesize a default network.
    const explicit_only =
        \\services:
        \\  host_svc:
        \\    image: alpine
        \\    network_mode: "${HOST_MODE:-host}"
        \\  none_svc:
        \\    image: alpine
        \\    network_mode: none
        \\  bridge_svc:
        \\    image: alpine
        \\    network_mode: bridge
        \\    ports:
        \\      - "8080:80"
        \\  shared_svc:
        \\    image: alpine
        \\    network_mode: "service:${PROVIDER}"
        \\    depends_on:
        \\      - bridge_svc
        \\  ext_svc:
        \\    image: alpine
        \\    network_mode: "container:${EXT_TARGET}"
    ;
    var loaded = try load(testing.allocator, .{
        .project = "demo",
        .engine_project = "hivedenz-demo",
        .revision = 1,
        .yaml = explicit_only,
        .variables = &.{
            .{ .name = "PROVIDER", .value = "bridge_svc" },
            .{ .name = "EXT_TARGET", .value = "vpn-sidecar" },
        },
        .migration_complete = true,
    }, null);
    defer loaded.deinit();
    try testing.expectEqual(@as(usize, 0), loaded.value.networks.len);
    try testing.expectEqual(compose.NetworkMode.host, loaded.value.services[0].network_mode.?);
    try testing.expectEqual(compose.NetworkMode.none, loaded.value.services[1].network_mode.?);
    try testing.expectEqual(compose.NetworkMode.bridge, loaded.value.services[2].network_mode.?);
    try testing.expectEqualStrings("bridge_svc", loaded.value.services[3].network_mode.?.service);
    try testing.expectEqualStrings("vpn-sidecar", loaded.value.services[4].network_mode.?.container);
    for (loaded.value.services) |svc| try testing.expectEqual(@as(usize, 0), svc.networks.len);

    // Editor inspection accepts network_mode and observes interpolated variables.
    const inspected = try inspectDefinition(arena, explicit_only, &.{});
    for (inspected.issues) |item| {
        try testing.expect(!std.mem.eql(u8, item.code, "unsupported_compose_field"));
    }
    try testing.expectEqual(@as(usize, 3), inspected.variables.len);

    // Mixed stack synthesizes default network only for services without network_mode.
    const mixed =
        \\services:
        \\  host_svc:
        \\    image: alpine
        \\    network_mode: host
        \\  ordinary:
        \\    image: alpine
    ;
    var mixed_loaded = try load(testing.allocator, .{
        .project = "demo",
        .engine_project = "hivedenz-demo",
        .revision = 1,
        .yaml = mixed,
        .migration_complete = true,
    }, null);
    defer mixed_loaded.deinit();
    try testing.expectEqual(@as(usize, 1), mixed_loaded.value.networks.len);
    try testing.expectEqualStrings("default", mixed_loaded.value.networks[0].key);
    try testing.expectEqual(@as(usize, 0), mixed_loaded.value.services[0].networks.len);
    try testing.expectEqual(@as(usize, 1), mixed_loaded.value.services[1].networks.len);
}

test "Compose network_mode rejects invalid modes, conflicts, ports, missing targets, and cycles" {
    const testing = std.testing;
    const Case = struct { yaml: []const u8, err: anyerror };
    const cases = [_]Case{
        .{
            .yaml = "services:\n  app:\n    image: alpine\n    network_mode: ''\n",
            .err = error.InvalidNetworkMode,
        },
        .{
            .yaml = "services:\n  app:\n    image: alpine\n    network_mode: null\n",
            .err = error.InvalidNetworkMode,
        },
        .{
            .yaml = "services:\n  app:\n    image: alpine\n    network_mode: custom\n",
            .err = error.InvalidNetworkMode,
        },
        .{
            .yaml = "services:\n  app:\n    image: alpine\n    network_mode: 'service:'\n",
            .err = error.InvalidNetworkMode,
        },
        .{
            .yaml = "services:\n  app:\n    image: alpine\n    network_mode: 'container:bad/name'\n",
            .err = error.InvalidNetworkMode,
        },
        .{
            .yaml = "services:\n  app:\n    image: alpine\n    network_mode: host\n    networks:\n      - default\n",
            .err = error.ConflictingServiceNetworks,
        },
        .{
            .yaml = "services:\n  app:\n    image: alpine\n    network_mode: host\n    ports:\n      - '8080:80'\n",
            .err = error.ConflictingNetworkModePorts,
        },
        .{
            .yaml = "services:\n  vpn:\n    image: alpine\n  app:\n    image: alpine\n    network_mode: service:vpn\n    ports:\n      - '8080:80'\n",
            .err = error.ConflictingNetworkModePorts,
        },
        .{
            .yaml = "services:\n  app:\n    image: alpine\n    network_mode: container:ext\n    ports:\n      - '8080:80'\n",
            .err = error.ConflictingNetworkModePorts,
        },
        .{
            .yaml = "services:\n  app:\n    image: alpine\n    network_mode: service:missing\n",
            .err = error.UnknownServiceDependency,
        },
        .{
            .yaml = "services:\n  app:\n    image: alpine\n    network_mode: service:app\n",
            .err = error.SelfServiceDependency,
        },
        .{
            .yaml = "services:\n  a:\n    image: alpine\n    network_mode: service:b\n  b:\n    image: alpine\n    network_mode: service:a\n",
            .err = error.ServiceDependencyCycle,
        },
        .{
            .yaml = "services:\n  a:\n    image: alpine\n    network_mode: service:b\n  b:\n    image: alpine\n    depends_on:\n      - a\n",
            .err = error.ServiceDependencyCycle,
        },
    };
    for (cases) |tc| {
        var diagnostic: compose.InterpolationDiagnostic = .{};
        try testing.expectError(tc.err, load(testing.allocator, .{
            .project = "demo",
            .engine_project = "hivedenz-demo",
            .revision = 1,
            .yaml = tc.yaml,
            .migration_complete = true,
        }, &diagnostic));
    }
}

test "unsupported Compose fields identify their location without echoing the value" {
    var diagnostic: compose.InterpolationDiagnostic = .{};
    try std.testing.expectError(error.UnsupportedComposeField, load(std.testing.allocator, .{
        .project = "test",
        .engine_project = "hivedenz-test",
        .revision = 1,
        .yaml = "services:\n  web:\n    image: nginx\n    profiles: [private-value]\n",
        .migration_complete = false,
    }, &diagnostic));
    try std.testing.expectEqualStrings("services.web.profiles", diagnostic.fieldPath());
    try std.testing.expectEqualStrings("", diagnostic.text());
}

test "Compose env_file rejects escaping paths and merges file values beneath inline environment" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "app.env", .data = "PORT=8080\nSECRET=from-file\n" });

    var loaded = try loadWithAssets(std.testing.allocator, .{
        .project = "demo",
        .engine_project = "hivedenz-demo",
        .revision = 1,
        .yaml =
            \\services:
            \\  web:
            \\    image: nginx
            \\    env_file: ./app.env
            \\    environment:
            \\      SECRET: from-inline
        ,
        .migration_complete = true,
    }, null, io, tmp.dir);
    defer loaded.deinit();

    const env = loaded.value.services[0].environment;
    try std.testing.expectEqual(@as(usize, 2), env.len);
    try std.testing.expectEqualStrings("8080", env[0].value.?);
    try std.testing.expectEqualStrings("from-inline", env[1].value.?);

    try std.testing.expectError(error.InvalidEnvFilePath, loadWithAssets(std.testing.allocator, .{
        .project = "demo",
        .engine_project = "hivedenz-demo",
        .revision = 1,
        .yaml = "services:\n  web:\n    image: nginx\n    env_file: ../outside.env\n",
        .migration_complete = true,
    }, null, io, tmp.dir));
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
        if (report.services_started) {
            for (targets) |orphan| {
                self.client.containers().remove(orphan.id, .{}) catch |err| {
                    if (err != error.NotFound) record(report, record_errors, orphan.id, .remove, err);
                };
            }
        } else {
            // Restart providers before namespace consumers.
            var idx = targets.len;
            while (idx > 0) {
                idx -= 1;
                const orphan = targets[idx];
                if (orphan.state == .running) {
                    self.client.containers().start(orphan.id, .{}) catch |err| {
                        record(report, record_errors, orphan.id, .start, err);
                    };
                }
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
