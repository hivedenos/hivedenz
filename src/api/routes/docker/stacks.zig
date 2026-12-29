const std = @import("std");
const httpz = @import("httpz");
const App = @import("../../../app.zig").App;
const stacks = @import("../../../features/docker/stacks.zig");
const stack_assets = @import("../../../features/docker/stack_assets.zig");
const stack_engine = @import("../../../features/docker/stack_engine.zig");
const Service = @import("../../../features/docker/service.zig").Service;
const jobs = @import("../../../features/docker/jobs.zig");
const job_routes = @import("jobs.zig");
const http = @import("http.zig");
const Variable = @import("dockerz").compose.Variable;
const DefinitionBody = struct { yaml: []const u8, variables: []const Variable = &.{} };

pub fn list(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    const store = app.docker.stacks orelse return error.DockerStackStoreDisabled;
    try http.writeJson(res, 200, StackListJson{ .items = try store.list(req.arena) });
}

pub fn get(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    const store = app.docker.stacks orelse return error.DockerStackStoreDisabled;
    const project = try http.pathParam(req, "project");
    const detail = try store.get(req.arena, project);
    try http.writeJson(res, 200, StackJson{ .summary = detail.summary, .yaml = detail.yaml, .variables = detail.variables, .files = detail.files });
}

pub fn save(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    const store = app.docker.stacks orelse return error.DockerStackStoreDisabled;
    const project = try http.pathParam(req, "project");
    const body = try http.requiredBody(req, struct {
        yaml: []const u8,
        revision: u32,
        variables: []const Variable = &.{},
        files: ?[]const stack_assets.File = null,
    });
    const detail = try store.saveWithFiles(req.arena, project, body.revision, body.yaml, body.variables, body.files);
    try http.writeJson(res, 200, StackJson{ .summary = detail.summary, .yaml = detail.yaml, .variables = detail.variables, .files = detail.files });
}

pub fn inspectDefinition(_: *App, req: *httpz.Request, res: *httpz.Response) !void {
    const body = try http.requiredBody(req, DefinitionBody);
    try stacks.validateYaml(body.yaml);
    try stacks.validateVariables(req.arena, body.variables);
    try http.writeJson(res, 200, try stack_engine.inspectDefinition(req.arena, body.yaml, body.variables));
}

pub fn listSources(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    const store = app.docker.stacks orelse return error.DockerStackStoreDisabled;
    try http.writeJson(res, 200, .{ .items = try store.listSources(req.arena) });
}

pub fn readSource(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    const store = app.docker.stacks orelse return error.DockerStackStoreDisabled;
    const project = try http.pathParam(req, "project");
    const source = store.readSource(req.arena, project) catch |err| switch (err) {
        error.DockerStackNotFound => return error.DockerComposeSourceNotFound,
        else => return err,
    };
    try http.writeJson(res, 200, .{ .yaml = source.yaml, .files = source.files });
}

pub fn preview(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    return previewService(&app.docker, req, res);
}

fn previewService(service: *Service, req: *httpz.Request, res: *httpz.Response) !void {
    const store = service.stacks orelse return error.DockerStackStoreDisabled;
    const project = try http.pathParam(req, "project");
    const body = try http.requiredBody(req, struct { revision: u32 });
    const deployment = try store.preview(req.arena, project, body.revision);
    var diag = http.emptyDiagnostic();
    var lease = service.acquire(&diag) catch |err| {
        http.fail(res, err, &diag);
        return;
    };
    defer lease.release();
    var assets_dir = try store.openAssets(project, body.revision, .deploy);
    defer if (assets_dir) |*dir| dir.close(store.io);
    var diagnostic: @import("dockerz").engine.RequestDiagnostic = .{};
    defer diagnostic.deinit();
    const result = stack_engine.reviewWithAssets(req.arena, lease.client.requestScope(&diagnostic), deployment, store.io, assets_dir) catch |err| {
        http.fail(res, lease.captureScopedError(err, &diagnostic, &diag), &diag);
        return;
    };
    try http.writeJson(res, 200, result);
}

pub fn deploy(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    return submit(&app.docker, req, res, .deploy);
}

pub fn teardown(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    return submit(&app.docker, req, res, .teardown);
}

fn submit(service: *Service, req: *httpz.Request, res: *httpz.Response, action: stacks.Action) !void {
    const store = service.stacks orelse return error.DockerStackStoreDisabled;
    const worker = service.jobs orelse unreachable;
    const project = try http.pathParam(req, "project");
    const body = try http.requiredBody(req, struct { revision: u32 });

    var arena = std.heap.ArenaAllocator.init(service.allocator);
    var submitted = false;
    defer if (!submitted) arena.deinit();
    var assets_dir = try store.openAssets(project, body.revision, action);
    defer if (!submitted) if (assets_dir) |*dir| dir.close(store.io);
    var loaded = if (action == .deploy) blk: {
        const proposed = try store.preview(req.arena, project, body.revision);
        break :blk stack_engine.loadWithAssets(service.allocator, proposed, null, store.io, assets_dir) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => return error.DockerStackDefinitionInvalid,
        };
    } else null;
    defer if (!submitted) if (loaded) |*value| value.deinit();
    const claim = try store.begin(arena.allocator(), project, body.revision, action);
    const work: jobs.StackWork = .{
        .arena = arena,
        .io = store.io,
        .deployment = claim.deployment,
        .project = loaded,
        .assets_dir = assets_dir,
    };
    const accepted = worker.submit(switch (action) {
        .deploy => .{ .stack_deploy = work },
        .teardown => .{ .stack_teardown = work },
    }) catch |err| {
        store.finish(project, body.revision, action, "Could not queue the stack operation.", null) catch |finish_err| {
            std.log.err("Could not release Docker stack claim: {s}", .{@errorName(finish_err)});
            return finish_err;
        };
        return err;
    };
    submitted = true;
    res.header("Location", try req.arena.print(job_routes.status_path ++ "{s}", .{&accepted.id}));
    try http.writeJson(res, 202, StackJson{ .summary = claim.summary });
}

const StackJson = struct {
    summary: stacks.Summary,
    yaml: ?[]const u8 = null,
    variables: []const Variable = &.{},
    files: []const stack_assets.FileMeta = &.{},

    pub fn jsonStringify(self: StackJson, json: *std.json.Stringify) !void {
        try json.beginObject();
        // Unlike standard Docker responses, the stack schema requires explicit nulls.
        inline for (@typeInfo(stacks.Summary).@"struct".field_names) |name| {
            try json.objectField(name);
            try json.write(@field(self.summary, name));
        }
        if (self.yaml) |yaml| {
            try json.objectField("yaml");
            try json.write(yaml);
            try json.objectField("variables");
            try json.write(self.variables);
            if (self.files.len != 0) {
                try json.objectField("files");
                try json.write(self.files);
            }
        }
        try json.endObject();
    }
};

const StackListJson = struct {
    items: []const stacks.Summary,

    pub fn jsonStringify(self: StackListJson, json: *std.json.Stringify) !void {
        try json.beginObject();
        try json.objectField("items");
        try json.beginArray();
        for (self.items) |summary| try json.write(StackJson{ .summary = summary });
        try json.endArray();
        try json.endObject();
    }
};

fn liveStackJob(service: *Service, action: stacks.Action, revision: u32, expected_failure: ?[]const u8) !void {
    var wt = httpz.testing.init(.{});
    defer wt.deinit();
    wt.param("project", "smoke");
    wt.header("content-type", "application/json");
    wt.json(.{ .revision = revision });
    try submit(service, wt.req, wt.res, action);
    try wt.expectStatus(202);
    const response = try wt.parseResponse();
    const location = response.headers.get("Location") orelse return error.MissingLocation;
    try std.testing.expect(std.mem.startsWith(u8, location, job_routes.status_path));
    const id = location[job_routes.status_path.len..];
    const io = std.testing.io;
    for (0..400) |_| {
        const status = try service.jobs.?.get(wt.arena, id);
        switch (status.state) {
            .queued, .running => try std.Io.sleep(io, .fromMilliseconds(25), .awake),
            .succeeded => {
                try std.testing.expectEqual(if (action == .deploy) jobs.Kind.stack_deploy else .stack_teardown, status.kind);
                try std.testing.expect(expected_failure == null);
                return;
            },
            .failed => {
                if (expected_failure) |failure| {
                    try std.testing.expectEqualStrings(failure, status.failure orelse "");
                    return;
                }
                std.debug.print("Managed Compose job failed: {s}\n", .{status.failure orelse "unknown"});
                return error.ManagedComposeJobFailed;
            },
        }
    }
    return error.ManagedComposeJobTimedOut;
}

fn liveVolumeData(a: std.mem.Allocator, host: []const u8, volume: []const u8, action: enum { seed, read }) ![]const u8 {
    const mount = try a.print("type=volume,source={s},target=/state{s}", .{ volume, if (action == .read) ",readonly" else "" });
    const result = try std.process.run(a, std.testing.io, .{
        .argv = &.{
            "docker",                          "--host",   host,             "run", "--rm", "--network", "none", "--mount", mount,
            "hivedenz-teardown-fixture:local", "/fixture", @tagName(action),
        },
        .stdout_limit = .limited(128),
        .stderr_limit = .limited(32 * 1024),
    });
    if (result.term != .exited or result.term.exited != 0) {
        std.debug.print("Could not access disposable Docker fixture data: {s}\n", .{result.stderr});
        return error.DockerFixtureDataFailed;
    }
    return result.stdout;
}

test "live Dockerz cutover refuses legacy ownership and preserves volume bytes through teardown" {
    // Opt-in only: supply an isolated Docker socket with both fixture images preloaded.
    const socket = std.testing.environ.getPosix("HIVEDENZ_DISPOSABLE_DOCKER_SOCKET") orelse return error.SkipZigTest;
    if (std.mem.eql(u8, socket, "/var/run/docker.sock") or std.mem.eql(u8, socket, "/run/docker.sock")) {
        return error.DisposableDockerRequired;
    }
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    var service = try Service.init(allocator, io, .{
        .socket_path = socket,
        .compose_root = try a.dupeSentinel(u8, root, 0),
    });
    defer service.deinit();
    const store = service.stacks.?;
    const yaml =
        \\services:
        \\  smoke:
        \\    image: hivedenz-teardown-fixture:local
        \\    pull_policy: never
        \\    volumes:
        \\      - state:/state
        \\volumes:
        \\  state:
        \\
    ;
    const saved = try store.save(a, "smoke", 0, yaml, &.{});
    const path = try a.print("{s}/fixture.yaml", .{root});
    try tmp.dir.writeFile(io, .{ .sub_path = "fixture.yaml", .data = yaml });
    const host = try a.print("unix://{s}", .{socket});
    // Seed actual Compose resources without needing permission to start an OCI task.
    const fixture = try std.process.run(a, io, .{
        .argv = &.{
            "docker",                      "--host", host, "compose", "--project-name",
            &saved.summary.engine_project, "--file", path, "create",
        },
        .stdout_limit = .limited(32 * 1024),
        .stderr_limit = .limited(32 * 1024),
    });
    if (fixture.term != .exited or fixture.term.exited != 0) {
        std.debug.print("Could not create disposable Compose fixture: {s}\n", .{fixture.stderr});
        return error.ComposeFixtureFailed;
    }
    const volume_name = try a.print("{s}_state", .{saved.summary.engine_project});
    const converted = try a.print(
        "services:\n  smoke:\n    image: hivedenz-teardown-fixture:local\n" ++
            "    volumes:\n      - state:/state\n  old:\n    image: hivedenz-teardown-fixture:local\n" ++
            "    command: [/fixture, hold]\n" ++
            "    depends_on: [smoke]\nvolumes:\n  state:\n    external: true\n    name: {s}\n",
        .{volume_name},
    );
    _ = try store.save(a, "smoke", 1, converted, &.{});
    var lease = try service.acquire(null);
    defer lease.release();
    const label = try a.print("com.docker.compose.project={s}", .{saved.summary.engine_project});
    const filters = try std.json.Stringify.valueAlloc(a, .{ .label = .{label} }, .{});
    const before = try lease.client.containers().list(.{ .all = true, .filters = filters });
    defer before.deinit();
    try std.testing.expectEqual(1, before.value.len);
    const net_before = try lease.client.networks().list(.{ .filters = filters });
    defer net_before.deinit();
    try std.testing.expectEqual(1, net_before.value.len);

    const sentinel = "retained data";
    _ = try liveVolumeData(a, host, volume_name, .seed);
    {
        var wt = httpz.testing.init(.{});
        defer wt.deinit();
        wt.param("project", "smoke");
        wt.header("content-type", "application/json");
        wt.json(.{ .revision = 2 });
        try previewService(&service, wt.req, wt.res);
        try wt.expectStatus(200);
        const result = (try wt.getJson()).object;
        try std.testing.expect(!result.get("can_deploy").?.bool);
        try std.testing.expect(result.get("impact") == null);
        try std.testing.expectEqual(1, result.get("legacy").?.object.get("containers").?.array.items.len);
        const mount = result.get("legacy").?.object.get("mounts").?.array.items[0].object;
        try std.testing.expectEqualStrings(volume_name, mount.get("source").?.string);
        try std.testing.expectEqualStrings("/state", mount.get("target").?.string);
    }
    try liveStackJob(&service, .deploy, 2, "DockerStackMigrationRequired");
    try liveStackJob(&service, .teardown, 2, "DockerStackMigrationRequired");
    const untouched = try lease.client.containers().get(before.value[0].Id.?);
    defer untouched.deinit();

    // Simulate the documented operator cutover against the disposable Engine only.
    const retired = try std.process.run(a, io, .{
        .argv = &.{
            "docker",                      "--host", host, "compose", "--project-name",
            &saved.summary.engine_project, "--file", path, "down",
        },
        .stdout_limit = .limited(32 * 1024),
        .stderr_limit = .limited(32 * 1024),
    });
    if (retired.term != .exited or retired.term.exited != 0) return error.ComposeFixtureTeardownFailed;
    defer lease.client.volumes().remove(volume_name, .{}) catch |err| {
        std.log.warn("Could not remove disposable volume {s}: {s}", .{ volume_name, @errorName(err) });
    };
    var isolated_host: std.json.Value = .{ .object = .empty };
    try isolated_host.object.put(a, "NetworkMode", .{ .string = "none" });
    const foreign = try lease.client.containers().create(.{
        .config = .{ .Image = "hivedenz-teardown-fixture:local" },
        .host_config = isolated_host,
        .networking_config = null,
    }, .{});
    defer foreign.deinit();
    defer lease.client.containers().remove(foreign.value.Id, .{}) catch |err| {
        std.log.warn("Could not remove disposable container {s}: {s}", .{ foreign.value.Id, @errorName(err) });
    };
    try liveStackJob(&service, .deploy, 2, null);
    const smoke_name = try a.print("{s}-smoke-1", .{saved.summary.engine_project});
    const old_name = try a.print("{s}-old-1", .{saved.summary.engine_project});
    const deployed = try lease.client.containers().get(smoke_name);
    defer deployed.deinit();
    try std.testing.expectEqualStrings("true", stack_engine.label(deployed.value.Config.?.Labels, stack_engine.labels.managed));
    try std.testing.expectEqualStrings(volume_name, deployed.value.Mounts.?[0].Name.?);
    {
        const deployment = try store.preview(a, "smoke", 2);
        const review = try stack_engine.review(a, lease.client.requestScope(null), deployment);
        try std.testing.expect(review.can_deploy);
        for (review.impact.?) |change| try std.testing.expectEqual(.preserve, change.action);
        try std.testing.expectEqual(2, review.impact.?.len);
    }
    try liveStackJob(&service, .deploy, 2, null);
    const reused = try lease.client.containers().get(smoke_name);
    defer reused.deinit();
    try std.testing.expectEqualStrings(deployed.value.Id.?, reused.value.Id.?);
    const modified = try a.print(
        "services:\n  smoke:\n    image: hivedenz-teardown-fixture:local\n" ++
            "    environment:\n      UPDATED: yes\n    volumes:\n      - state:/state\n" ++
            "volumes:\n  state:\n    external: true\n    name: {s}\n",
        .{volume_name},
    );
    _ = try store.save(a, "smoke", 2, modified, &.{});
    const orphan = try lease.client.containers().get(old_name);
    defer orphan.deinit();
    try std.testing.expect(orphan.value.State.?.Running == true);
    {
        const deployment = try store.preview(a, "smoke", 3);
        const review = try stack_engine.review(a, lease.client.requestScope(null), deployment);
        const impact = review.impact orelse return error.MissingDeploymentImpact;
        try std.testing.expectEqual(2, impact.len);
        try std.testing.expectEqual(.replace, impact[0].action);
        try std.testing.expectEqual(.remove, impact[1].action);
        try std.testing.expectEqualStrings(orphan.value.Id.?, impact[1].container_id.?);
    }
    try liveStackJob(&service, .deploy, 3, null);
    const replaced = try lease.client.containers().get(smoke_name);
    defer replaced.deinit();
    try std.testing.expect(!std.mem.eql(u8, deployed.value.Id.?, replaced.value.Id.?));
    try std.testing.expectError(error.NotFound, lease.client.containers().get(old_name));
    try std.testing.expectEqualStrings(volume_name, replaced.value.Mounts.?[0].Name.?);
    try std.testing.expectEqualStrings(sentinel, try liveVolumeData(a, host, volume_name, .read));

    const draft = "services: [invalid draft";
    _ = try store.save(a, "smoke", 3, draft, &.{});
    try std.testing.expectError(error.DockerStackRevisionConflict, liveStackJob(&service, .teardown, 3, null));
    try liveStackJob(&service, .teardown, 4, null);
    try liveStackJob(&service, .teardown, 4, null); // Already absent is a successful retry.
    const after = try store.get(a, "smoke");
    try std.testing.expectEqual(.idle, after.summary.deployment_state);
    try std.testing.expectEqual(@as(?u32, null), after.summary.deployed_revision);
    try std.testing.expectEqualStrings(draft, after.yaml);
    const removed = try lease.client.containers().list(.{ .all = true, .filters = filters });
    defer removed.deinit();
    try std.testing.expectEqual(0, removed.value.len);
    const net_after = try lease.client.networks().list(.{ .filters = filters });
    defer net_after.deinit();
    try std.testing.expectEqual(0, net_after.value.len);
    const still_foreign = try lease.client.containers().get(foreign.value.Id);
    defer still_foreign.deinit();
    const retained = try lease.client.volumes().get(volume_name);
    defer retained.deinit();
    // Mount only after teardown so the reader cannot keep the volume from being removed.
    try std.testing.expectEqualStrings(sentinel, try liveVolumeData(a, host, volume_name, .read));
    const image = try lease.client.images().local().get("hivedenz-teardown-fixture:local", .{});
    defer image.deinit();

    const anonymous_yaml =
        \\services:
        \\  smoke:
        \\    image: hivedenz-anonymous-fixture:local
        \\
    ;
    _ = try store.save(a, "smoke", 4, anonymous_yaml, &.{});
    try liveStackJob(&service, .deploy, 5, null);
    const anonymous = try lease.client.containers().get(smoke_name);
    defer anonymous.deinit();
    const mounts = anonymous.value.Mounts orelse return error.MissingAnonymousMount;
    try std.testing.expectEqual(1, mounts.len);
    try std.testing.expectEqualStrings("/anonymous", mounts[0].Destination orelse "");
    const anonymous_volume = mounts[0].Name orelse return error.MissingAnonymousMount;
    defer lease.client.volumes().remove(anonymous_volume, .{}) catch |err| {
        std.log.warn("Could not remove disposable volume {s}: {s}", .{ anonymous_volume, @errorName(err) });
    };
    _ = try store.save(a, "smoke", 5, anonymous_yaml ++ "    environment:\n      UPDATED: yes\n", &.{});
    {
        const deployment = try store.preview(a, "smoke", 6);
        const review = try stack_engine.review(a, lease.client.requestScope(null), deployment);
        try std.testing.expect(!review.can_deploy);
        try std.testing.expect(review.impact == null);
        try std.testing.expectEqualStrings("DockerStackVolumeMappingRequired", review.issues[0].code);
    }
    try liveStackJob(&service, .deploy, 6, "DockerStackVolumeMappingRequired");
    const still_anonymous = try lease.client.containers().get(smoke_name);
    defer still_anonymous.deinit();
    try std.testing.expectEqualStrings(anonymous.value.Id.?, still_anonymous.value.Id.?);
    try liveStackJob(&service, .teardown, 6, null);
}

test "managed deploy rejects unsupported YAML without claiming or contacting Docker" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var wt = httpz.testing.init(.{});
    defer wt.deinit();
    const root = try tmp.dir.realPathFileAlloc(io, ".", wt.req.arena);
    var service = try Service.init(std.testing.allocator, io, .{
        .socket_path = try wt.req.arena.printSentinel("{s}/absent.sock", .{root}, 0),
        .compose_root = try wt.req.arena.dupeSentinel(u8, root, 0),
    });
    defer service.deinit();
    const store = service.stacks.?;
    _ = try store.save(wt.req.arena, "smoke", 0, "services:\n  server:\n    deploy:\n      mode: global\n", &.{});
    wt.param("project", "smoke");
    wt.header("content-type", "application/json");
    wt.json(.{ .revision = 1 });
    try std.testing.expectError(error.DockerStackDefinitionInvalid, submit(&service, wt.req, wt.res, .deploy));
    const saved = try store.get(wt.req.arena, "smoke");
    try std.testing.expectEqual(.idle, saved.summary.deployment_state);
}

test "Compose stack summaries have explicit nulls and do not expose YAML" {
    var wt = httpz.testing.init(.{});
    defer wt.deinit();
    const summary: stacks.Summary = .{
        .project = "web",
        .engine_project = "hivedenz-0123456789abcdef0123456789abcdef".*,
        .revision = 1,
        .deployed_revision = null,
        .deployment_state = .idle,
        .deployment_error = null,
    };
    try http.writeJson(wt.res, 200, StackListJson{ .items = &.{summary} });
    const response = try wt.getJson();
    const item = response.object.get("items").?.array.items[0].object;
    try std.testing.expect(item.get("deployed_revision").? == .null);
    try std.testing.expect(item.get("deployment_error").? == .null);
    try std.testing.expect(item.get("deployment_warning").? == .null);
    try std.testing.expect(item.get("yaml") == null);
}

test "saved stack files support env_file and read-only build preview without mutating Docker" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var listener = try (std.Io.net.IpAddress{ .ip4 = .loopback(0) }).listen(io, .{ .reuse_address = true });
    defer listener.deinit(io);
    const server_task = try std.Thread.spawn(.{}, struct {
        fn serve(s_io: std.Io, l: *std.Io.net.Server) !void {
            const replies = [_]struct { target: []const u8, status: std.http.Status = .ok, body: []const u8 }{
                .{ .target = "/version", .body = "{\"ApiVersion\":\"1.55\",\"MinAPIVersion\":\"1.44\"}" },
                .{ .target = "/v1.55/containers/json?all=true", .body = "[]" },
                .{ .target = "/v1.55/networks?filters=", .body = "[]" },
                .{ .target = "/v1.55/volumes?filters=", .body = "{\"Volumes\":[]}" },
                .{ .target = "/v1.55/networks/hivedenz-", .status = .not_found, .body = "{\"message\":\"missing\"}" },
                .{ .target = "/v1.55/containers/hivedenz-", .status = .not_found, .body = "{\"message\":\"missing\"}" },
                .{ .target = "/v1.55/containers/hivedenz-", .status = .not_found, .body = "{\"message\":\"missing\"}" },
                .{ .target = "/v1.55/containers/json?all=true&filters=", .body = "[]" },
            };
            for (replies) |reply| {
                const stream = try l.accept(s_io);
                defer stream.close(s_io);
                var in_buf: [4096]u8 = undefined;
                var out_buf: [2048]u8 = undefined;
                var reader = stream.reader(s_io, &in_buf);
                var writer = stream.writer(s_io, &out_buf);
                var server = std.http.Server.init(&reader.interface, &writer.interface);
                var req = try server.receiveHead();
                try std.testing.expectEqual(std.http.Method.GET, req.head.method);
                try std.testing.expect(std.mem.startsWith(u8, req.head.target, reply.target));
                try req.respond(reply.body, .{ .status = reply.status, .keep_alive = false });
            }
        }
    }.serve, .{ io, &listener });
    defer server_task.join();

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    var service = try Service.init(std.testing.allocator, io, .{
        .tcp = .{ .host = "127.0.0.1", .port = listener.socket.address.getPort() },
        .compose_root = try a.dupeSentinel(u8, root, 0),
    });
    defer service.deinit();
    const store = service.stacks.?;
    const detail = try store.saveWithFiles(a, "builder", 0,
        \\services:
        \\  app:
        \\    build: .
        \\    env_file: ./app.env
        , &.{}, &.{
            .{ .path = "app.env", .content = "SECRET=1\n" },
            .{ .path = "Dockerfile", .content = "FROM alpine\n" },
        });
    try std.testing.expectEqual(@as(usize, 2), detail.files.len);
    var assets_dir = (try store.openAssets("builder", 1, .deploy)).?;
    defer assets_dir.close(io);
    const deployment = try store.preview(a, "builder", 1);
    var lease = try service.acquire(null);
    defer lease.release();
    const preview_result = try stack_engine.reviewWithAssets(a, lease.client.requestScope(null), deployment, io, assets_dir);
    try std.testing.expect(preview_result.can_deploy);
    try std.testing.expectEqual(@as(usize, 1), preview_result.services.len);
    try std.testing.expectEqual(@as(?bool, true), preview_result.services[0].build_configured);
    try std.testing.expectEqualStrings("build_on_deploy", preview_result.issues[0].code);
}
