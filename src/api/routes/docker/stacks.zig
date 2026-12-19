const std = @import("std");
const httpz = @import("httpz");
const App = @import("../../../app.zig").App;
const stacks = @import("../../../features/docker/stacks.zig");
const Service = @import("../../../features/docker/service.zig").Service;
const jobs = @import("../../../features/docker/jobs.zig");
const job_routes = @import("jobs.zig");
const http = @import("http.zig");

pub fn list(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    const store = app.docker.stacks orelse return error.DockerStackStoreDisabled;
    try http.writeJson(res, 200, StackListJson{ .items = try store.list(req.arena) });
}

pub fn get(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    const store = app.docker.stacks orelse return error.DockerStackStoreDisabled;
    const project = try http.pathParam(req, "project");
    const detail = try store.get(req.arena, project);
    try http.writeJson(res, 200, StackJson{ .summary = detail.summary, .yaml = detail.yaml });
}

pub fn save(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    const store = app.docker.stacks orelse return error.DockerStackStoreDisabled;
    const project = try http.pathParam(req, "project");
    const body = try http.requiredBody(req, struct { yaml: []const u8, revision: u32 });
    const detail = try store.save(req.arena, project, body.revision, body.yaml);
    try http.writeJson(res, 200, StackJson{ .summary = detail.summary, .yaml = detail.yaml });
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
    const claim = try store.begin(arena.allocator(), project, body.revision, action);
    const work: jobs.StackWork = .{ .arena = arena, .deployment = claim.deployment };
    const accepted = worker.submit(switch (action) {
        .deploy => .{ .stack_deploy = work },
        .teardown => .{ .stack_teardown = work },
    }) catch |err| {
        store.finish(project, body.revision, action, "Could not queue the stack operation.") catch |finish_err| {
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

fn liveStackJob(service: *Service, action: stacks.Action, revision: u32) !void {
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
                return;
            },
            .failed => {
                std.debug.print("Managed Compose job failed: {s}\n", .{status.failure orelse "unknown"});
                return error.ManagedComposeJobFailed;
            },
        }
    }
    return error.ManagedComposeJobTimedOut;
}

test "live Docker managed teardown preserves edited YAML, volumes and image" {
    // Opt-in only: supply an isolated Docker socket with the local smoke image preloaded.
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
    const saved = try store.save(a, "smoke", 0, yaml);
    const path = try a.print("{s}/fixture.yaml", .{root});
    try tmp.dir.writeFile(io, .{ .sub_path = "fixture.yaml", .data = yaml });
    const host = try a.print("unix://{s}", .{socket});
    // Seed actual Compose resources without needing permission to start an OCI task.
    const fixture = try std.process.run(a, io, .{
        .argv = &.{
            "/usr/bin/docker",             "--host", host, "compose", "--project-name",
            &saved.summary.engine_project, "--file", path, "create",
        },
        .stdout_limit = .limited(32 * 1024),
        .stderr_limit = .limited(32 * 1024),
    });
    if (fixture.term != .exited or fixture.term.exited != 0) {
        std.debug.print("Could not create disposable Compose fixture: {s}\n", .{fixture.stderr});
        return error.ComposeFixtureFailed;
    }
    _ = try store.begin(a, "smoke", 1, .deploy);
    try store.finish("smoke", 1, .deploy, null);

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

    const draft = "services: [invalid draft";
    _ = try store.save(a, "smoke", 1, draft);
    try std.testing.expectError(error.DockerStackRevisionConflict, liveStackJob(&service, .teardown, 1));
    try liveStackJob(&service, .teardown, 2);
    try liveStackJob(&service, .teardown, 2); // Already absent is a successful retry.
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
    const volume_name = try a.print("{s}_state", .{saved.summary.engine_project});
    const volume = try lease.client.volumes().get(volume_name);
    defer volume.deinit();
    const image = try lease.client.images().local().get("hivedenz-teardown-fixture:local", .{});
    defer image.deinit();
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
    try std.testing.expect(item.get("yaml") == null);
}
