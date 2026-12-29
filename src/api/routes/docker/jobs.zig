const std = @import("std");
const httpz = @import("httpz");
const compose = @import("dockerz").compose;
const App = @import("../../../app.zig").App;
const Service = @import("../../../features/docker/service.zig").Service;
const jobs = @import("../../../features/docker/jobs.zig");
const docker_logs = @import("../../../features/docker/logs.zig");
const types = @import("../../../features/docker/types.zig");
const http = @import("http.zig");

pub const status_path = "/api/v1/docker/jobs/";
const Action = enum { pull, disk_usage, up, down, container_wait, status };

const ContainerWaitBody = struct {
    condition: ?[]const u8 = null,
    tail: ?u32 = null,
    timeout_seconds: ?u32 = null,
};

fn parseWaitCondition(value: ?[]const u8) !jobs.WaitCondition {
    const raw = value orelse return .not_running;
    if (std.mem.eql(u8, raw, "not-running")) return .not_running;
    if (std.mem.eql(u8, raw, "next-exit")) return .next_exit;
    if (std.mem.eql(u8, raw, "removed")) return .removed;
    return error.InvalidRequest;
}

pub fn handle(comptime action: Action) httpz.Action(*App) {
    return struct {
        fn call(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
            return serve(action, &app.docker, req, res);
        }
    }.call;
}

fn serve(comptime action: Action, service: *Service, req: *httpz.Request, res: *httpz.Response) !void {
    const worker = service.jobs orelse return error.DockerDisabled;
    switch (action) {
        .pull => {
            const body = try http.requiredBody(req, struct { reference: []const u8 });
            try jobs.validateImage(body.reference);
            const text = try service.allocator.dupe(u8, body.reference);
            const status = worker.submit(.{ .image_pull = text }) catch |err| {
                service.allocator.free(text);
                return err;
            };
            try accepted(req, res, status);
        },
        .disk_usage => try accepted(req, res, try worker.submit(.disk_usage)),
        .up => {
            const project = try http.pathParam(req, "project");
            try types.validateProject(project);
            if (std.mem.startsWith(u8, project, @import("../../../features/docker/stacks.zig").engine_prefix))
                return error.DockerStackProjectReserved;
            const body = try http.requiredBody(req, struct { yaml: []const u8 });
            if (body.yaml.len > types.yaml_limit) return error.InvalidRequest;
            var loaded = compose.load(service.allocator, body.yaml, .{ .name = project }) catch |err| switch (err) {
                error.OutOfMemory => return err,
                else => return error.DockerComposeInvalid,
            };
            const status = worker.submit(.{ .compose_up = loaded }) catch |err| {
                loaded.deinit();
                return err;
            };
            try accepted(req, res, status);
        },
        .down => {
            const project = try http.pathParam(req, "project");
            try types.validateProject(project);
            if (std.mem.startsWith(u8, project, @import("../../../features/docker/stacks.zig").engine_prefix))
                return error.DockerStackProjectReserved;
            const name = try service.allocator.dupe(u8, project);
            const status = worker.submit(.{ .compose_down = name }) catch |err| {
                service.allocator.free(name);
                return err;
            };
            try accepted(req, res, status);
        },
        .container_wait => {
            const id = try http.pathParam(req, "id");
            const body = try http.optionalBody(req, ContainerWaitBody);
            const condition = try parseWaitCondition(body.condition);
            const tail = body.tail orelse docker_logs.tail_default;
            if (tail == 0 or tail > docker_logs.tail_max) return error.InvalidRequest;
            const timeout_seconds = body.timeout_seconds orelse jobs.wait_timeout_default_seconds;
            if (timeout_seconds == 0 or timeout_seconds > jobs.wait_timeout_max_seconds) {
                return error.InvalidRequest;
            }
            const container_id = try service.allocator.dupe(u8, id);
            const status = worker.submit(.{ .container_wait = .{
                .container_id = container_id,
                .condition = condition,
                .tail = tail,
                .timeout_seconds = timeout_seconds,
            } }) catch |err| {
                service.allocator.free(container_id);
                return err;
            };
            try accepted(req, res, status);
        },
        .status => {
            const id = req.param("id") orelse return error.DockerJobNotFound;
            if (id.len != @sizeOf(jobs.Id)) return error.DockerJobNotFound;
            for (id) |byte| {
                if (!std.ascii.isDigit(byte) and (byte < 'a' or byte > 'f')) return error.DockerJobNotFound;
            }
            try http.writeJson(res, 200, try worker.get(req.arena, id));
        },
    }
}

pub fn accepted(req: *httpz.Request, res: *httpz.Response, status: jobs.Status) !void {
    res.header("Location", try req.arena.print(status_path ++ "{s}", .{&status.id}));
    try http.writeJson(res, 202, status);
}

const Reply = struct {
    method: std.http.Method = .GET,
    target: []const u8,
    query_prefix: bool = false,
    managed_filter: ?[]const u8 = "io.dockerz.managed",
    status: std.http.Status = .ok,
    body: []const u8 = "",
    body_contains: ?[]const u8 = null,
    body_omits: ?[]const u8 = null,
};

fn mockEngine(io: std.Io, listener: *std.Io.net.Server, replies: []const Reply) !void {
    for (replies) |reply| {
        const stream = try listener.accept(io);
        defer stream.close(io);
        var input: [4096]u8 = undefined;
        var output: [2048]u8 = undefined;
        var reader = stream.reader(io, &input);
        var writer = stream.writer(io, &output);
        var server = std.http.Server.init(&reader.interface, &writer.interface);
        var request = try server.receiveHead();
        try std.testing.expectEqual(reply.method, request.head.method);
        if (reply.query_prefix) {
            try std.testing.expect(std.mem.startsWith(u8, request.head.target, reply.target));
            try std.testing.expect(std.mem.find(u8, request.head.target, "com.docker.compose.project") != null);
            if (reply.managed_filter) |label| {
                try std.testing.expect(std.mem.find(u8, request.head.target, label) != null);
            }
        } else {
            try std.testing.expectEqualStrings(reply.target, request.head.target);
        }
        if (reply.body_contains != null or reply.body_omits != null) {
            var body_buf: [4096]u8 = undefined;
            var body_reader = request.readerExpectNone(&body_buf);
            var req_body: [8192]u8 = undefined;
            const n = try body_reader.readSliceShort(&req_body);
            const slice = req_body[0..n];
            if (reply.body_contains) |needle| {
                try std.testing.expect(std.mem.find(u8, slice, needle) != null);
            }
            if (reply.body_omits) |forbidden| {
                try std.testing.expect(std.mem.find(u8, slice, forbidden) == null);
            }
        }
        try request.respond(reply.body, .{ .status = reply.status, .keep_alive = false });
    }
}

test "Compose deployment review classifies live changes without pulling or mutating Docker" {
    const stack_engine = @import("../../../features/docker/stack_engine.zig");
    const io = std.testing.io;
    const address: std.Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var listener = try address.listen(io, .{});
    defer listener.deinit(io);
    const missing = "{\"message\":\"missing\"}";
    const image = "{\"Id\":\"sha256:abc\"}";
    const orphan =
        \\[{"Id":"old-id","State":"exited","Labels":{"io.hivedenz.stack.managed":"true","com.docker.compose.project":"demo","com.docker.compose.service":"old"}}]
    ;
    const web =
        \\{"Id":"web-id","Name":"/explicit-web","Image":"sha256:old","State":{"Running":true},"Config":{"Labels":{"io.hivedenz.stack.managed":"true","com.docker.compose.project":"demo","com.docker.compose.service":"web"}}}
    ;
    const replies = [_]Reply{
        .{ .target = "/version", .body = "{\"ApiVersion\":\"1.55\",\"MinAPIVersion\":\"1.44\"}" },
        .{ .target = "/v1.55/containers/json?all=true&filters=", .query_prefix = true, .managed_filter = null, .body = orphan },
        .{ .target = "/v1.55/networks?filters=", .query_prefix = true, .managed_filter = null, .body = "[]" },
        .{ .target = "/v1.55/volumes?filters=", .query_prefix = true, .managed_filter = null, .body = "{\"Volumes\":[]}" },
        .{ .target = "/v1.55/networks/demo_default", .status = .not_found, .body = missing },
        .{ .target = "/v1.55/images/alpine/json", .status = .not_found, .body = missing },
        .{ .target = "/v1.55/containers/demo-new-1-dockerz-rollback/json", .status = .not_found, .body = missing },
        .{ .target = "/v1.55/containers/demo-new-1/json", .status = .not_found, .body = missing },
        .{ .target = "/v1.55/containers/explicit-web-dockerz-rollback/json", .status = .not_found, .body = missing },
        .{ .target = "/v1.55/containers/explicit-web/json", .body = web },
        .{ .target = "/v1.55/images/busybox/json", .body = image },
        .{ .target = "/v1.55/containers/demo-worker-1-dockerz-rollback/json", .status = .not_found, .body = missing },
        .{ .target = "/v1.55/containers/demo-worker-1/json", .body = "{\"Id\":\"worker-id\",\"State\":{\"Running\":true},\"Config\":{\"Labels\":{\"io.hivedenz.stack.managed\":\"true\",\"com.docker.compose.project\":\"demo\",\"com.docker.compose.service\":\"worker\"}}}" },
        .{ .target = "/v1.55/containers/json?all=true&filters=", .query_prefix = true, .managed_filter = "io.hivedenz.stack.managed", .body = orphan },
    };
    var mock = try io.concurrent(mockEngine, .{ io, &listener, &replies });
    defer mock.cancel(io) catch {};
    var service = try Service.init(std.testing.allocator, io, .{
        .tcp = .{ .host = "127.0.0.1", .port = listener.socket.address.getPort() },
    });
    defer service.deinit();
    var lease = try service.acquire(null);
    defer lease.release();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try stack_engine.review(arena.allocator(), lease.client.requestScope(null), .{
        .project = "demo",
        .engine_project = "demo",
        .revision = 2,
        .yaml =
        \\services:
        \\  new:
        \\    image: alpine
        \\  web:
        \\    image: alpine
        \\    container_name: explicit-web
        \\  worker:
        \\    image: busybox
        ,
        .migration_complete = true,
    });
    try mock.await(io);
    try std.testing.expect(result.can_deploy);
    const impact = result.impact orelse return error.MissingDeploymentImpact;
    try std.testing.expectEqual(4, impact.len);
    try std.testing.expectEqual(.create, impact[0].action);
    try std.testing.expectEqualStrings("new", impact[0].service);
    try std.testing.expectEqual(.resolve_image, impact[1].action);
    try std.testing.expectEqualStrings("web", impact[1].service);
    try std.testing.expectEqual(.replace, impact[2].action);
    try std.testing.expectEqualStrings("worker", impact[2].service);
    try std.testing.expectEqual(.remove, impact[3].action);
    try std.testing.expectEqualStrings("old-id", impact[3].container_id.?);
    try std.testing.expectEqual(1, result.issues.len);
    try std.testing.expectEqualStrings("image_not_cached", result.issues[0].code);
}

fn submitTest(comptime action: Action, service: *Service, body: anytype, project: ?[]const u8) !jobs.Id {
    var wt = httpz.testing.init(.{});
    defer wt.deinit();
    if (@TypeOf(body) != @TypeOf(null)) {
        wt.header("content-type", "application/json");
        wt.json(body);
    }
    if (project) |name| wt.param("project", name);
    try serve(action, service, wt.req, wt.res);
    try wt.expectStatus(202);
    const value = try wt.getJson();
    const id = value.object.get("id").?.string;
    try wt.expectHeader("Location", try wt.arena.print(status_path ++ "{s}", .{id}));
    try std.testing.expectEqualStrings("queued", value.object.get("state").?.string);
    try std.testing.expectEqual(@sizeOf(jobs.Id), id.len);
    return id[0..@sizeOf(jobs.Id)].*;
}

fn expectFinished(service: *Service, id: jobs.Id, expected: anytype) !void {
    for (0..500) |_| {
        var wt = httpz.testing.init(.{});
        defer wt.deinit();
        wt.param("id", &id);
        try serve(.status, service, wt.req, wt.res);
        try wt.expectStatus(200);
        const value = try wt.getJson();
        const state = value.object.get("state").?.string;
        if (std.mem.eql(u8, state, "succeeded") or std.mem.eql(u8, state, "failed")) {
            try wt.expectJson(expected);
            return;
        }
        try std.Io.sleep(std.testing.io, .fromMilliseconds(2), .awake);
    }
    return error.JobDidNotComplete;
}

test "Docker job API queues work, retains an owned result and reports streamed pull failures" {
    const io = std.testing.io;
    const address: std.Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var listener = try address.listen(io, .{ .reuse_address = true });
    defer listener.deinit(io);
    const replies = [_]Reply{
        .{ .target = "/version", .body = "{\"ApiVersion\":\"1.55\",\"MinAPIVersion\":\"1.44\"}" },
        .{ .method = .POST, .target = "/v1.55/images/create?fromImage=alpine&tag=latest", .body = "{\"status\":\"Pulling\"}\n{\"error\":\"registry denied\"}\n" },
        .{ .target = "/v1.55/system/df", .body = "{\"LayersSize\":42}" },
    };
    var mock = try io.concurrent(mockEngine, .{ io, &listener, &replies });
    defer mock.cancel(io) catch {};

    var service = try Service.init(std.testing.allocator, io, .{
        .tcp = .{ .host = "127.0.0.1", .port = listener.socket.address.getPort() },
    });
    defer service.deinit();

    const pull_id = try submitTest(.pull, &service, .{ .reference = "alpine" }, null);
    const usage_id = try submitTest(.disk_usage, &service, null, null);
    try expectFinished(&service, pull_id, .{
        .id = @as([]const u8, &pull_id),
        .kind = "image_pull",
        .state = "failed",
        .progress_events = @as(u64, 2),
        .failure = "RegistryOperationFailed",
    });
    try expectFinished(&service, usage_id, .{
        .id = @as([]const u8, &usage_id),
        .kind = "disk_usage",
        .state = "succeeded",
        .progress_events = @as(u64, 0),
        .result = .{ .LayersSize = 42 },
    });
    try mock.await(io);
}

test "Docker volume prune acknowledges before Engine responds and reports success or failure" {
    const io = std.testing.io;
    const address: std.Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var listener = try address.listen(io, .{});
    defer listener.deinit(io);
    var service = try Service.init(std.testing.allocator, io, .{
        .tcp = .{ .host = "127.0.0.1", .port = listener.socket.address.getPort() },
    });
    defer service.deinit();

    const prune = @import("volumes.zig").pruneService;
    const first_id = blk: {
        var wt = httpz.testing.init(.{});
        defer wt.deinit();
        wt.query("filters", "{\"all\":[\"true\"]}");
        wt.header("content-type", "application/json");
        wt.json(.{ .filters = "{\"label\":[\"ignored\"]}" });
        try prune(&service, wt.req, wt.res);
        try wt.expectStatus(202);
        const value = try wt.getJson();
        const id = value.object.get("id").?.string;
        try wt.expectHeader("Location", try wt.arena.print(status_path ++ "{s}", .{id}));
        try std.testing.expectEqualStrings("queued", value.object.get("state").?.string);
        break :blk id[0..@sizeOf(jobs.Id)].*;
    };

    const replies = [_]Reply{
        .{ .target = "/version", .body = "{\"ApiVersion\":\"1.55\",\"MinAPIVersion\":\"1.44\"}" },
        .{ .method = .POST, .target = "/v1.55/volumes/prune?filters=%7B%22all%22%3A%5B%22true%22%5D%7D", .body = "{\"VolumesDeleted\":[\"unused_named\"],\"SpaceReclaimed\":2048}" },
        .{ .method = .POST, .target = "/v1.55/volumes/prune?filters=%7B%22label%22%3A%5B%22temporary%22%5D%7D", .status = .conflict, .body = "{\"message\":\"a prune is already running\"}" },
    };
    var mock = try io.concurrent(mockEngine, .{ io, &listener, &replies });
    defer mock.cancel(io) catch {};

    try expectFinished(&service, first_id, .{
        .id = @as([]const u8, &first_id),
        .kind = "volume_prune",
        .state = "succeeded",
        .progress_events = @as(u64, 0),
        .result = .{ .VolumesDeleted = &[_][]const u8{"unused_named"}, .SpaceReclaimed = 2048 },
    });

    const second_id = blk: {
        var wt = httpz.testing.init(.{});
        defer wt.deinit();
        wt.header("content-type", "application/json");
        wt.json(.{ .filters = "{\"label\":[\"temporary\"]}" });
        try prune(&service, wt.req, wt.res);
        try wt.expectStatus(202);
        const value = try wt.getJson();
        break :blk value.object.get("id").?.string[0..@sizeOf(jobs.Id)].*;
    };
    try expectFinished(&service, second_id, .{
        .id = @as([]const u8, &second_id),
        .kind = "volume_prune",
        .state = "failed",
        .progress_events = @as(u64, 0),
        .failure = "DockerConflict",
    });
    try mock.await(io);
}

test "Docker disk usage job returns reports larger than 256 KiB without truncating them" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    const address: std.Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var listener = try address.listen(io, .{});
    defer listener.deinit(io);

    const CacheEntry = struct { ID: []const u8, InUse: bool, Size: u64 };
    const cache = try allocator.alloc(CacheEntry, 4096);
    defer allocator.free(cache);
    @memset(cache, .{ .ID = "n6j0vk93qx1a7t4s28mo5yewp", .InUse = false, .Size = 1048576 });
    cache[cache.len - 1] = .{ .ID = "w403zyesmuc6arp9f8i15o7nk", .InUse = true, .Size = 2097152 };
    const Report = struct { LayersSize: u64, BuildCache: []const CacheEntry };
    const report: Report = .{ .LayersSize = 42, .BuildCache = cache };
    const body = try std.json.Stringify.valueAlloc(allocator, report, .{});
    defer allocator.free(body);

    const replies = [_]Reply{
        .{ .target = "/version", .body = "{\"ApiVersion\":\"1.55\",\"MinAPIVersion\":\"1.44\"}" },
        .{ .target = "/v1.55/system/df", .body = body },
    };
    var mock = try io.concurrent(mockEngine, .{ io, &listener, &replies });
    defer mock.cancel(io) catch {};

    var service = try Service.init(allocator, io, .{
        .tcp = .{ .host = "127.0.0.1", .port = listener.socket.address.getPort() },
    });
    defer service.deinit();

    const usage_id = try submitTest(.disk_usage, &service, null, null);
    const UsageStatus = struct {
        state: enum { queued, running, succeeded, failed },
        result: ?Report = null,
    };
    for (0..500) |_| {
        var wt = httpz.testing.init(.{});
        defer wt.deinit();
        wt.param("id", &usage_id);
        try serve(.status, &service, wt.req, wt.res);
        try wt.expectStatus(200);
        // The httpz fixture writes before reading, so a large reply can fill its socket.
        const status = try std.json.parseFromSliceLeaky(
            UsageStatus,
            wt.arena,
            wt.res.buffer.writer.buffered(),
            .{ .ignore_unknown_fields = true },
        );
        switch (status.state) {
            .queued, .running => try std.Io.sleep(io, .fromMilliseconds(2), .awake),
            .succeeded => {
                try std.testing.expectEqualDeep(report, status.result orelse return error.MissingReport);
                return mock.await(io);
            },
            .failed => return error.DiskUsageJobFailed,
        }
    }
    return error.JobDidNotComplete;
}

test "Docker Compose job consumes a validated definition after the request is released" {
    const io = std.testing.io;
    const address: std.Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var listener = try address.listen(io, .{ .reuse_address = true });
    defer listener.deinit(io);
    const replies = [_]Reply{
        .{ .target = "/version", .body = "{\"ApiVersion\":\"1.55\",\"MinAPIVersion\":\"1.44\"}" },
        .{ .target = "/v1.55/networks/demo_default", .status = .not_found, .body = "{\"message\":\"missing\"}" },
        .{ .target = "/v1.55/images/alpine/json", .body = "{\"Id\":\"sha256:abc\"}" },
        .{ .target = "/v1.55/containers/explicit-web/json", .status = .not_found, .body = "{\"message\":\"missing\"}" },
        .{ .target = "/v1.55/containers/json?all=true&filters=", .query_prefix = true, .body = "[]" },
        .{ .method = .POST, .target = "/v1.55/networks/create", .status = .created, .body = "{\"Id\":\"network\",\"Warning\":\"\"}" },
        .{ .method = .POST, .target = "/v1.55/containers/create?name=explicit-web", .status = .created, .body = "{\"Id\":\"container\",\"Warnings\":[]}" },
        .{ .method = .POST, .target = "/v1.55/containers/container/start", .status = .no_content },
        .{
            .target = "/v1.55/containers/json?all=true&filters=",
            .query_prefix = true,
            .body = "[{\"Id\":\"container\",\"Labels\":{\"io.dockerz.managed\":\"true\",\"com.docker.compose.project\":\"demo\",\"com.docker.compose.service\":\"web\"}},{\"Id\":\"foreign\",\"Labels\":{}}]",
        },
        .{ .target = "/v1.55/networks?filters=", .query_prefix = true, .body = "[]" },
        .{
            .method = .POST,
            .target = "/v1.55/containers/container/stop?t=10",
            .status = .internal_server_error,
            .body = "{\"message\":\"stop failed\"}",
        },
    };
    var mock = try io.concurrent(mockEngine, .{ io, &listener, &replies });
    defer mock.cancel(io) catch {};

    var service = try Service.init(std.testing.allocator, io, .{
        .tcp = .{ .host = "127.0.0.1", .port = listener.socket.address.getPort() },
    });
    defer service.deinit();

    {
        var wt = httpz.testing.init(.{});
        defer wt.deinit();
        wt.param("project", "demo");
        wt.header("content-type", "application/json");
        wt.json(.{ .yaml = "services:\n  web:\n    image: alpine\n    deploy:\n      mode: global\n" });
        try std.testing.expectError(error.DockerComposeInvalid, serve(.up, &service, wt.req, wt.res));
    }
    const id = try submitTest(.up, &service, .{
        .yaml = "services:\n  web:\n    image: alpine\n    container_name: explicit-web\n",
    }, "demo");
    try expectFinished(&service, id, .{
        .id = @as([]const u8, &id),
        .kind = "compose_up",
        .state = "succeeded",
        .progress_events = @as(u64, 0),
        .result = .{ .created_containers = 1, .created_networks = 1, .cleanup_errors = [0][]const u8{} },
    });
    const down_id = try submitTest(.down, &service, null, "demo");
    try expectFinished(&service, down_id, .{
        .id = @as([]const u8, &down_id),
        .kind = "compose_down",
        .state = "failed",
        .progress_events = @as(u64, 0),
        .failure = "UnexpectedHttpStatus",
        .result = .{
            .created_containers = 0,
            .created_networks = 0,
            .cleanup_errors = .{.{
                .kind = "container",
                .id = "container",
                .operation = "stop",
                .error_code = "UnexpectedHttpStatus",
            }},
        },
    });
    try mock.await(io);
}

test "Docker container wait job captures exit code, daemon error, and final logs" {
    const io = std.testing.io;
    const address: std.Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var listener = try address.listen(io, .{ .reuse_address = true });
    defer listener.deinit(io);

    const replies = [_]Reply{
        .{ .target = "/version", .body = "{\"ApiVersion\":\"1.55\",\"MinAPIVersion\":\"1.44\"}" },
        .{ .method = .POST, .target = "/v1.55/containers/migrate/wait?condition=not-running", .body = "{\"StatusCode\":23,\"Error\":{\"Message\":\"oom killed\"}}" },
        .{ .target = "/v1.55/containers/migrate/json", .body = "{\"Config\":{\"Tty\":false}}" },
        .{
            .target = "/v1.55/containers/migrate/logs?stdout=true&stderr=true&follow=false&timestamps=true&tail=50",
            .body = "\x01\x00\x00\x00\x00\x00\x00\x05done\n\x02\x00\x00\x00\x00\x00\x00\x02\xff\n",
        },
        .{ .method = .POST, .target = "/v1.55/containers/ephemeral/wait?condition=removed", .body = "{\"StatusCode\":0}" },
        .{ .target = "/v1.55/containers/ephemeral/json", .status = .not_found, .body = "{\"message\":\"No such container\"}" },
    };
    var mock = try io.concurrent(mockEngine, .{ io, &listener, &replies });
    defer mock.cancel(io) catch {};

    var service = try Service.init(std.testing.allocator, io, .{
        .tcp = .{ .host = "127.0.0.1", .port = listener.socket.address.getPort() },
    });
    defer service.deinit();

    // Validation edge cases: bad condition, tail out of bounds, timeout out of bounds.
    for ([_][]const u8{
        "{\"condition\":\"running\"}",
        "{\"tail\":0}",
        "{\"tail\":501}",
        "{\"timeout_seconds\":0}",
        "{\"timeout_seconds\":121}",
    }) |bad| {
        var wt = httpz.testing.init(.{});
        defer wt.deinit();
        wt.param("id", "migrate");
        wt.header("content-type", "application/json");
        wt.body(bad);
        try std.testing.expectError(error.InvalidRequest, serve(.container_wait, &service, wt.req, wt.res));
    }

    const wait_id = blk: {
        var wt = httpz.testing.init(.{});
        defer wt.deinit();
        wt.param("id", "migrate");
        wt.header("content-type", "application/json");
        wt.json(.{ .condition = "not-running", .tail = 50, .timeout_seconds = 10 });
        try serve(.container_wait, &service, wt.req, wt.res);
        try wt.expectStatus(202);
        const id = (try wt.getJson()).object.get("id").?.string;
        break :blk id[0..@sizeOf(jobs.Id)].*;
    };
    try expectFinished(&service, wait_id, .{
        .id = @as([]const u8, &wait_id),
        .kind = "container_wait",
        .state = "succeeded",
        .progress_events = @as(u64, 0),
        .result = .{
            .container_id = "migrate",
            .condition = "not-running",
            .exit_code = @as(i64, 23),
            .error_message = "oom killed",
            .stdout = "done\n",
            .stderr = "\u{fffd}\n",
            .logs_truncated = false,
        },
    });

    const removed_id = blk: {
        var wt = httpz.testing.init(.{});
        defer wt.deinit();
        wt.param("id", "ephemeral");
        wt.header("content-type", "application/json");
        wt.json(.{ .condition = "removed" });
        try serve(.container_wait, &service, wt.req, wt.res);
        try wt.expectStatus(202);
        const id = (try wt.getJson()).object.get("id").?.string;
        break :blk id[0..@sizeOf(jobs.Id)].*;
    };
    try expectFinished(&service, removed_id, .{
        .id = @as([]const u8, &removed_id),
        .kind = "container_wait",
        .state = "succeeded",
        .progress_events = @as(u64, 0),
        .result = .{
            .container_id = "ephemeral",
            .condition = "removed",
            .exit_code = @as(i64, 0),
            .stdout = "",
            .stderr = "",
            .logs_truncated = false,
            .logs_error = "DockerNotFound",
        },
    });
    try mock.await(io);
}

test "Compose network_mode preview propagates provider replacement and checks external targets" {
    const stack_engine = @import("../../../features/docker/stack_engine.zig");
    const io = std.testing.io;
    const address: std.Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var listener = try address.listen(io, .{});
    defer listener.deinit(io);
    const missing = "{\"message\":\"missing\"}";
    const image = "{\"Id\":\"sha256:new\"}";
    const vpn_old =
        \\{"Id":"vpn-old","Image":"sha256:old","State":{"Running":true},"Config":{"Labels":{"io.hivedenz.stack.managed":"true","com.docker.compose.project":"demo","com.docker.compose.service":"vpn"}}}
    ;
    const app_old =
        \\{"Id":"app-old","Image":"sha256:new","State":{"Running":true},"HostConfig":{"NetworkMode":"container:vpn-old"},"Config":{"Labels":{"io.hivedenz.stack.managed":"true","com.docker.compose.project":"demo","com.docker.compose.service":"app"}}}
    ;
    const ext_running =
        \\{"Id":"ext-123","State":{"Running":true}}
    ;
    const replies = [_]Reply{
        .{ .target = "/version", .body = "{\"ApiVersion\":\"1.55\",\"MinAPIVersion\":\"1.44\"}" },
        // Review 1: upstream resolves external donors before image/network checks; shared external container inspected once.
        .{ .target = "/v1.55/containers/json?all=true&filters=", .query_prefix = true, .managed_filter = null, .body = "[]" },
        .{ .target = "/v1.55/networks?filters=", .query_prefix = true, .managed_filter = null, .body = "[]" },
        .{ .target = "/v1.55/volumes?filters=", .query_prefix = true, .managed_filter = null, .body = "{\"Volumes\":[]}" },
        .{ .target = "/v1.55/containers/ext-vpn/json", .body = ext_running },
        .{ .target = "/v1.55/networks/demo_default", .status = .not_found, .body = missing },
        .{ .target = "/v1.55/images/alpine/json", .body = image },
        .{ .target = "/v1.55/containers/demo-vpn-1-dockerz-rollback/json", .status = .not_found, .body = missing },
        .{ .target = "/v1.55/containers/demo-vpn-1/json", .body = vpn_old },
        .{ .target = "/v1.55/containers/demo-c1-1-dockerz-rollback/json", .status = .not_found, .body = missing },
        .{ .target = "/v1.55/containers/demo-c1-1/json", .status = .not_found, .body = missing },
        .{ .target = "/v1.55/containers/demo-c2-1-dockerz-rollback/json", .status = .not_found, .body = missing },
        .{ .target = "/v1.55/containers/demo-c2-1/json", .status = .not_found, .body = missing },
        .{ .target = "/v1.55/containers/demo-app-1-dockerz-rollback/json", .status = .not_found, .body = missing },
        .{ .target = "/v1.55/containers/demo-app-1/json", .body = app_old },
        .{ .target = "/v1.55/containers/json?all=true&filters=", .query_prefix = true, .managed_filter = "io.hivedenz.stack.managed", .body = "[]" },
        // Review 2: stopped external container fails before image inspect and reports external_network_container_not_running at services.app.network_mode.
        .{ .target = "/v1.55/containers/json?all=true&filters=", .query_prefix = true, .managed_filter = null, .body = "[]" },
        .{ .target = "/v1.55/networks?filters=", .query_prefix = true, .managed_filter = null, .body = "[]" },
        .{ .target = "/v1.55/volumes?filters=", .query_prefix = true, .managed_filter = null, .body = "{\"Volumes\":[]}" },
        .{ .target = "/v1.55/containers/ext-stopped/json", .body = "{\"Id\":\"ext-s\",\"State\":{\"Running\":false}}" },
        .{ .target = "/v1.55/containers/demo-app-1/json", .status = .not_found, .body = missing },
        .{ .target = "/v1.55/containers/ext-stopped/json", .body = "{\"Id\":\"ext-s\",\"State\":{\"Running\":false}}" },
    };
    var mock = try io.concurrent(mockEngine, .{ io, &listener, &replies });
    defer mock.cancel(io) catch {};
    var service = try Service.init(std.testing.allocator, io, .{
        .tcp = .{ .host = "127.0.0.1", .port = listener.socket.address.getPort() },
    });
    defer service.deinit();
    var lease = try service.acquire(null);
    defer lease.release();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const first = try stack_engine.review(arena.allocator(), lease.client.requestScope(null), .{
        .project = "demo",
        .engine_project = "demo",
        .revision = 1,
        .yaml =
        \\services:
        \\  app:
        \\    image: alpine
        \\    network_mode: service:vpn
        \\  vpn:
        \\    image: alpine
        \\  c1:
        \\    image: alpine
        \\    network_mode: container:ext-vpn
        \\  c2:
        \\    image: alpine
        \\    network_mode: container:ext-vpn
        ,
        .migration_complete = true,
    });
    try std.testing.expect(first.can_deploy);
    const impact = first.impact orelse return error.MissingDeploymentImpact;
    try std.testing.expectEqual(@as(usize, 4), impact.len);
    try std.testing.expectEqual(.replace, impact[0].action);
    try std.testing.expectEqualStrings("app", impact[0].service);
    try std.testing.expectEqual(.replace, impact[1].action);
    try std.testing.expectEqualStrings("vpn", impact[1].service);

    const second = try stack_engine.review(arena.allocator(), lease.client.requestScope(null), .{
        .project = "demo",
        .engine_project = "demo",
        .revision = 2,
        .yaml =
        \\services:
        \\  app:
        \\    image: alpine
        \\    network_mode: container:ext-stopped
        ,
        .migration_complete = true,
    });
    try mock.await(io);
    try std.testing.expect(!second.can_deploy);
    try std.testing.expectEqual(@as(usize, 1), second.issues.len);
    try std.testing.expectEqualStrings("external_network_container_not_running", second.issues[0].code);
    try std.testing.expectEqualStrings("services.app.network_mode", second.issues[0].path.?);
}

test "Compose network_mode replacement orders stop, create, rollback, and inline teardown" {
    const stack_engine = @import("../../../features/docker/stack_engine.zig");
    const io = std.testing.io;
    const address: std.Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var listener = try address.listen(io, .{});
    defer listener.deinit(io);
    const missing = "{\"message\":\"missing\"}";
    const image = "{\"Id\":\"sha256:new\"}";
    const vpn_old =
        \\{"Id":"vpn-old","Image":"sha256:old","State":{"Running":true},"Config":{"Labels":{"io.hivedenz.stack.managed":"true","com.docker.compose.project":"demo","com.docker.compose.service":"vpn"}}}
    ;
    const app_old =
        \\{"Id":"app-old","Image":"sha256:new","State":{"Running":true},"HostConfig":{"NetworkMode":"container:vpn-old"},"Config":{"Labels":{"io.hivedenz.stack.managed":"true","com.docker.compose.project":"demo","com.docker.compose.service":"app"}}}
    ;
    const inline_list =
        \\[{"Id":"vpn-id","Names":["/demo-vpn-1"],"HostConfig":{"NetworkMode":"demo_default"},"Labels":{"io.dockerz.managed":"true","com.docker.compose.project":"demo","com.docker.compose.service":"vpn"}},{"Id":"app-id","Names":["/demo-app-1"],"HostConfig":{"NetworkMode":"container:vpn-id"},"Labels":{"io.dockerz.managed":"true","com.docker.compose.project":"demo","com.docker.compose.service":"app"}}]
    ;
    const actual_replies = [_]Reply{
        .{ .target = "/version", .body = "{\"ApiVersion\":\"1.55\",\"MinAPIVersion\":\"1.44\"}" },
        // Preflight: vpn (provider, network_mode: none), app (consumer, network_mode: service:vpn).
        .{ .target = "/v1.55/images/alpine/json", .body = image },
        .{ .target = "/v1.55/containers/demo-vpn-1-dockerz-rollback/json", .status = .not_found, .body = missing },
        .{ .target = "/v1.55/containers/demo-vpn-1/json", .body = vpn_old },
        .{ .target = "/v1.55/containers/demo-app-1-dockerz-rollback/json", .status = .not_found, .body = missing },
        .{ .target = "/v1.55/containers/demo-app-1/json", .body = app_old },
        // Upstream replaces in dependency order: provider (vpn) stop/rename/create, then consumer (app) referencing vpn-new without NetworkingConfig.
        .{ .method = .POST, .target = "/v1.55/containers/vpn-old/stop", .status = .no_content },
        .{ .method = .POST, .target = "/v1.55/containers/vpn-old/rename?name=demo-vpn-1-dockerz-rollback", .status = .no_content },
        .{
            .method = .POST,
            .target = "/v1.55/containers/create?name=demo-vpn-1",
            .status = .created,
            .body = "{\"Id\":\"vpn-new\",\"Warnings\":[]}",
            .body_contains = "\"NetworkMode\":\"none\"",
            .body_omits = "NetworkingConfig",
        },
        .{ .method = .POST, .target = "/v1.55/containers/app-old/stop", .status = .no_content },
        .{ .method = .POST, .target = "/v1.55/containers/app-old/rename?name=demo-app-1-dockerz-rollback", .status = .no_content },
        .{
            .method = .POST,
            .target = "/v1.55/containers/create?name=demo-app-1",
            .status = .created,
            .body = "{\"Id\":\"app-new\",\"Warnings\":[]}",
            .body_contains = "\"NetworkMode\":\"container:vpn-new\"",
            .body_omits = "NetworkingConfig",
        },
        // Start in forward order: vpn-new succeeds, app-new fails -> triggers rollback!
        .{ .method = .POST, .target = "/v1.55/containers/vpn-new/start", .status = .no_content },
        .{ .method = .POST, .target = "/v1.55/containers/app-new/start", .status = .internal_server_error, .body = "{\"message\":\"boom\"}" },
        // Rollback removes created containers in reverse order (app-new, then vpn-new)...
        .{ .method = .POST, .target = "/v1.55/containers/app-new/stop", .status = .no_content },
        .{ .method = .DELETE, .target = "/v1.55/containers/app-new", .status = .no_content },
        .{ .method = .POST, .target = "/v1.55/containers/vpn-new/stop", .status = .no_content },
        .{ .method = .DELETE, .target = "/v1.55/containers/vpn-new", .status = .no_content },
        // ...and restores backups in forward order (vpn-old BEFORE app-old)!
        .{ .method = .POST, .target = "/v1.55/containers/vpn-old/rename?name=demo-vpn-1", .status = .no_content },
        .{ .method = .POST, .target = "/v1.55/containers/vpn-old/start", .status = .no_content },
        .{ .method = .POST, .target = "/v1.55/containers/app-old/rename?name=demo-app-1", .status = .no_content },
        .{ .method = .POST, .target = "/v1.55/containers/app-old/start", .status = .no_content },
        // Inline teardown (project_name only) removes consumer (app-id) BEFORE provider (vpn-id).
        .{ .target = "/v1.55/containers/json?all=true&filters=", .query_prefix = true, .body = inline_list },
        .{ .target = "/v1.55/networks?filters=", .query_prefix = true, .body = "[]" },
        .{ .method = .POST, .target = "/v1.55/containers/app-id/stop", .status = .no_content },
        .{ .method = .DELETE, .target = "/v1.55/containers/app-id", .status = .no_content },
        .{ .method = .POST, .target = "/v1.55/containers/vpn-id/stop", .status = .no_content },
        .{ .method = .DELETE, .target = "/v1.55/containers/vpn-id", .status = .no_content },
    };
    var mock = try io.concurrent(mockEngine, .{ io, &listener, &actual_replies });
    defer mock.cancel(io) catch {};
    var service = try Service.init(std.testing.allocator, io, .{
        .tcp = .{ .host = "127.0.0.1", .port = listener.socket.address.getPort() },
    });
    defer service.deinit();
    var lease = try service.acquire(null);
    defer lease.release();

    var loaded = try stack_engine.load(std.testing.allocator, .{
        .project = "demo",
        .engine_project = "demo",
        .revision = 1,
        .yaml =
        \\services:
        \\  app:
        \\    image: alpine
        \\    network_mode: service:vpn
        \\  vpn:
        \\    image: alpine
        \\    network_mode: none
        ,
        .migration_complete = true,
    }, null);
    defer loaded.deinit();

    const executor: compose.Executor = .{ .client = lease.client };
    var up_report = executor.up(loaded.value, stack_engine.execution_options);
    defer up_report.deinit();
    try std.testing.expect(up_report.failure != null);
    try std.testing.expectEqual(@as(usize, 0), up_report.cleanup_errors.items.len);

    var down_report = executor.down("demo", .{});
    defer down_report.deinit();
    try std.testing.expectEqual(@as(?anyerror, null), down_report.failure);
    try std.testing.expectEqual(@as(usize, 0), down_report.cleanup_errors.items.len);

    try mock.await(io);
}

test "Docker compose job surfaces daemon error message on HTTP 400 failure" {
    const io = std.testing.io;
    const address: std.Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var listener = try address.listen(io, .{ .reuse_address = true });
    defer listener.deinit(io);

    const daemon_error = "invalid mount config for type \"bind\": bind source path does not exist: /tmp/docker/jellyfin";
    const replies = [_]Reply{
        .{ .target = "/version", .body = "{\"ApiVersion\":\"1.55\",\"MinAPIVersion\":\"1.44\"}" },
        .{ .target = "/v1.55/images/alpine/json", .body = "{\"Id\":\"sha256:abc\"}" },
        .{ .target = "/v1.55/containers/jellyfin/json", .status = .not_found, .body = "{\"message\":\"missing\"}" },
        .{ .target = "/v1.55/containers/json?all=true&filters=", .query_prefix = true, .body = "[]" },
        .{
            .method = .POST,
            .target = "/v1.55/containers/create?name=jellyfin",
            .status = .bad_request,
            .body = "{\"message\":\"invalid mount config for type \\\"bind\\\": bind source path does not exist: /tmp/docker/jellyfin\\n\"}",
        },
    };
    var mock = try io.concurrent(mockEngine, .{ io, &listener, &replies });
    defer mock.cancel(io) catch {};

    var service = try Service.init(std.testing.allocator, io, .{
        .tcp = .{ .host = "127.0.0.1", .port = listener.socket.address.getPort() },
    });
    defer service.deinit();

    const id = try submitTest(.up, &service, .{
        .yaml =
        \\services:
        \\  jellyfin:
        \\    image: alpine
        \\    container_name: jellyfin
        \\    network_mode: host
        \\    volumes:
        \\      - /tmp/docker/jellyfin:/config
        ,
    }, "demo");
    try expectFinished(&service, id, .{
        .id = @as([]const u8, &id),
        .kind = "compose_up",
        .state = "failed",
        .progress_events = @as(u64, 0),
        .failure = "UnexpectedHttpStatus",
        .failure_message = daemon_error,
        .result = .{ .created_containers = 0, .created_networks = 0, .cleanup_errors = [0][]const u8{} },
    });
    try mock.await(io);
}

test "Docker job status rejects unknown IDs; disabled routes never submit work" {
    var wt = httpz.testing.init(.{});
    defer wt.deinit();
    wt.param("id", "00000000000000000000000000000000");
    var disabled = try Service.init(std.testing.allocator, std.testing.io, null);
    defer disabled.deinit();
    try std.testing.expectError(error.DockerDisabled, serve(.disk_usage, &disabled, wt.req, wt.res));
    var enabled = try Service.init(std.testing.allocator, std.testing.io, .{});
    defer enabled.deinit();
    try std.testing.expectError(error.DockerJobNotFound, serve(.status, &enabled, wt.req, wt.res));
}
