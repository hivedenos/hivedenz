const std = @import("std");
const httpz = @import("httpz");
const dockerz = @import("dockerz");
const App = @import("../../../app.zig").App;
const Service = @import("../../../features/docker/service.zig").Service;
const registry = @import("../../../features/docker/detached_execs.zig");
const errors = @import("../../errors.zig");
const http = @import("http.zig");

const containers_api = dockerz.engine.containers;
const command_arguments_max = 64;
const command_bytes_max = 8192;
const memory_bytes_min = 6 * 1024 * 1024;
const request_timeout: std.Io.Timeout = .{
    .duration = .{ .raw = .fromSeconds(8), .clock = .awake },
};

const RestartName = enum { no, @"on-failure", always, @"unless-stopped" };

const RestartPolicy = struct {
    name: RestartName,
    maximum_retry_count: ?u31 = null,
};

const UpdateBody = struct {
    cpu_shares: ?i64 = null,
    nano_cpus: ?i64 = null,
    memory_bytes: ?i64 = null,
    memory_reservation_bytes: ?i64 = null,
    memory_swap_bytes: ?i64 = null,
    pids_limit: ?i64 = null,
    restart_policy: ?RestartPolicy = null,

    fn updateRequest(self: UpdateBody) !containers_api.ContainerUpdateRequest {
        if (self.cpu_shares) |value| {
            if (value < 2 or value > 262144) return error.InvalidRequest;
        }
        if (self.nano_cpus) |value| {
            if (value <= 0) return error.InvalidRequest;
        }
        if (self.memory_bytes) |value| {
            if (value < memory_bytes_min) return error.InvalidRequest;
        }
        if (self.memory_reservation_bytes) |value| {
            if (value < memory_bytes_min) return error.InvalidRequest;
            if (self.memory_bytes) |limit| {
                if (value > limit) return error.InvalidRequest;
            }
        }
        if (self.memory_swap_bytes) |value| {
            if (value != -1) {
                if (value < memory_bytes_min) return error.InvalidRequest;
                if (self.memory_bytes) |limit| {
                    if (value < limit) return error.InvalidRequest;
                }
            }
        }
        if (self.pids_limit) |value| {
            if (value < -1) return error.InvalidRequest;
        }
        const policy: ?dockerz.engine.models.RestartPolicy = if (self.restart_policy) |policy| blk: {
            if (policy.maximum_retry_count != null and policy.name != .@"on-failure") {
                return error.InvalidRequest;
            }
            break :blk .{
                .Name = @tagName(policy.name),
                .MaximumRetryCount = if (policy.maximum_retry_count) |count| @as(i64, count) else null,
            };
        } else null;
        if (self.cpu_shares == null and self.nano_cpus == null and self.memory_bytes == null and
            self.memory_reservation_bytes == null and self.memory_swap_bytes == null and
            self.pids_limit == null and policy == null) return error.InvalidRequest;
        return .{
            .resources = .{
                .CpuShares = self.cpu_shares,
                .NanoCpus = self.nano_cpus,
                .Memory = self.memory_bytes,
                .MemoryReservation = self.memory_reservation_bytes,
                .MemorySwap = self.memory_swap_bytes,
                .PidsLimit = self.pids_limit,
            },
            .restart_policy = policy,
        };
    }
};

const ExecBody = struct { command: []const []const u8 };

fn validateCommand(command: []const []const u8) !void {
    if (command.len == 0 or command.len > command_arguments_max or command[0].len == 0) {
        return error.InvalidRequest;
    }
    var remaining: usize = command_bytes_max;
    for (command) |argument| {
        if (argument.len > remaining or std.mem.indexOfScalar(u8, argument, 0) != null) {
            return error.InvalidRequest;
        }
        remaining -= argument.len;
    }
}

pub fn update(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    return updateService(&app.docker, req, res);
}

pub fn startExec(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    return startExecService(&app.docker, req, res);
}

pub fn execStatus(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    return execStatusService(&app.docker, req, res);
}

fn updateService(service: *Service, req: *httpz.Request, res: *httpz.Response) !void {
    const id = try http.pathParam(req, "id");
    const patch = try (try http.requiredBody(req, UpdateBody)).updateRequest();
    var diag = http.emptyDiagnostic();
    var lease = service.acquire(&diag) catch |err| {
        http.fail(res, err, &diag);
        return;
    };
    defer lease.release();

    var request_diag: dockerz.engine.RequestDiagnostic = .{};
    defer request_diag.deinit();
    const containers = lease.client.requestScope(&request_diag).containers();
    const updated = containers.update(id, patch, .{ .timeout = request_timeout }) catch |err| {
        http.fail(res, lease.captureScopedError(err, &request_diag, &diag), &diag);
        return;
    };
    defer updated.deinit();
    const warnings: []const []const u8 = updated.value.Warnings orelse &.{};
    try http.writeJson(res, 200, .{ .warnings = warnings });
}

fn startExecService(service: *Service, req: *httpz.Request, res: *httpz.Response) !void {
    const id = try http.pathParam(req, "id");
    const body = try http.requiredBody(req, ExecBody);
    try validateCommand(body.command);
    var diag = http.emptyDiagnostic();
    var lease = service.acquire(&diag) catch |err| {
        http.fail(res, err, &diag);
        return;
    };
    defer lease.release();

    var request_diag: dockerz.engine.RequestDiagnostic = .{};
    defer request_diag.deinit();
    const containers = lease.client.requestScope(&request_diag).containers();
    const inspected = containers.getWithTimeout(id, request_timeout) catch |err| {
        http.fail(res, lease.captureScopedError(err, &request_diag, &diag), &diag);
        return;
    };
    // Use the immutable ID for exec creation; a name can be rebound after inspection.
    const canonical = registry.parseId(inspected.value.Id orelse "");
    inspected.deinit();
    const container = canonical orelse return error.DockerIncompatible;

    const started = containers.execDetached(&container, .{
        .command = body.command,
        .timeout = request_timeout,
    }) catch |err| {
        http.fail(res, lease.captureScopedError(err, &request_diag, &diag), &diag);
        return;
    };
    defer started.deinit();

    const exec = registry.parseId(started.value.Id) orelse return error.DockerIncompatible;
    service.detached_execs.remember(lease.pool.io, .{ .exec = exec, .container = container });
    try http.writeJson(res, 201, .{ .id = started.value.Id });
}

fn execStatusService(service: *Service, req: *httpz.Request, res: *httpz.Response) !void {
    const id = try http.pathParam(req, "id");
    const exec_param = try http.pathParam(req, "exec_id");
    const exec = registry.parseId(exec_param) orelse return error.InvalidRequest;
    const pool = if (service.pool) |*pool| pool else return error.DockerDisabled;
    const container = service.detached_execs.lookup(pool.io, &exec) orelse return execNotFound(res);
    const requested_id = registry.parseId(id);
    if (requested_id) |requested| {
        if (!std.mem.eql(u8, &requested, &container)) return execNotFound(res);
    }

    var diag = http.emptyDiagnostic();
    var lease = service.acquire(&diag) catch |err| {
        http.fail(res, err, &diag);
        return;
    };
    defer lease.release();

    var request_diag: dockerz.engine.RequestDiagnostic = .{};
    defer request_diag.deinit();
    const containers = lease.client.requestScope(&request_diag).containers();
    if (requested_id == null) {
        const inspected = containers.getWithTimeout(id, request_timeout) catch |err| {
            const mapped = lease.captureScopedError(err, &request_diag, &diag);
            if (mapped == error.DockerNotFound) return execNotFound(res);
            http.fail(res, mapped, &diag);
            return;
        };
        defer inspected.deinit();
        const actual = inspected.value.Id orelse return error.DockerIncompatible;
        if (!std.mem.eql(u8, actual, &container)) return execNotFound(res);
    }

    const status = containers.execStatus(exec_param, request_timeout) catch |err| {
        const mapped = lease.captureScopedError(err, &request_diag, &diag);
        if (mapped == error.DockerNotFound) return execNotFound(res);
        http.fail(res, mapped, &diag);
        return;
    };
    try http.writeJson(res, 200, status);
}

fn execNotFound(res: *httpz.Response) void {
    res.header("Cache-Control", "no-store");
    errors.send(res, 404, "docker_exec_not_found", "Detached command not found for this container.");
}

test "Docker operations reject invalid resource patches and detached argv before contacting Docker" {
    var service: Service = .{ .allocator = std.testing.allocator };
    defer service.deinit();
    const updates = [_][]const u8{
        "{}",
        "{\"cpu_shares\":-1}",
        "{\"nano_cpus\":0}",
        "{\"memory_bytes\":1}",
        "{\"memory_bytes\":8388608,\"memory_swap_bytes\":6291456}",
        "{\"memory_bytes\":6291456,\"memory_reservation_bytes\":8388608}",
        "{\"pids_limit\":-2}",
        "{\"restart_policy\":{\"name\":\"always\",\"maximum_retry_count\":1}}",
        "{\"restart_policy\":{\"name\":\"unexpected\"}}",
    };
    for (updates) |body| {
        var wt = httpz.testing.init(.{});
        defer wt.deinit();
        wt.param("id", "job");
        wt.header("content-type", "application/json");
        wt.body(body);
        try std.testing.expectError(error.InvalidRequest, updateService(&service, wt.req, wt.res));
    }
    for ([_][]const u8{ "{}", "{\"command\":[]}", "{\"command\":[\"\"]}", "{\"command\":[\"bad\\u0000\"]}" }) |body| {
        var wt = httpz.testing.init(.{});
        defer wt.deinit();
        wt.param("id", "job");
        wt.header("content-type", "application/json");
        wt.body(body);
        try std.testing.expectError(error.InvalidRequest, startExecService(&service, wt.req, wt.res));
    }
    const argument: [command_bytes_max]u8 = @splat('x');
    try std.testing.expectError(error.InvalidRequest, validateCommand(&.{ "tool", &argument }));
    const arguments: [command_arguments_max + 1][]const u8 = @splat("tool");
    try std.testing.expectError(error.InvalidRequest, validateCommand(&arguments));
}

const test_container = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
const test_other_container = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb";
const test_exec = "cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc";
const test_unknown_exec = "dddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddd";

const MockReply = struct {
    method: std.http.Method = .GET,
    target: []const u8,
    status: std.http.Status = .ok,
    body: []const u8,
    request_fragment: ?[]const u8 = null,
};

fn serveMock(io: std.Io, listener: *std.Io.net.Server, replies: []const MockReply) !void {
    for (replies) |reply| {
        const stream = try listener.accept(io);
        defer stream.close(io);
        var in_buf: [4096]u8 = undefined;
        var out_buf: [2048]u8 = undefined;
        var reader = stream.reader(io, &in_buf);
        var writer = stream.writer(io, &out_buf);
        var server = std.http.Server.init(&reader.interface, &writer.interface);
        var request = try server.receiveHead();
        try std.testing.expectEqual(reply.method, request.head.method);
        try std.testing.expectEqualStrings(reply.target, request.head.target);
        if (reply.request_fragment) |fragment| {
            var body_buf: [512]u8 = undefined;
            const body_reader = request.readerExpectNone(&body_buf);
            var payload_buf: [512]u8 = undefined;
            const size = try body_reader.readSliceShort(&payload_buf);
            try std.testing.expect(std.mem.find(u8, payload_buf[0..size], fragment) != null);
        }
        try request.respond(reply.body, .{ .status = reply.status, .keep_alive = false });
    }
}

test "Docker operations forward warnings and never inspect another container's detached exec" {
    const io = std.testing.io;
    const addr: std.Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var listener = try addr.listen(io, .{});
    defer listener.deinit(io);
    const replies = [_]MockReply{
        .{ .target = "/version", .body = "{\"ApiVersion\":\"1.55\",\"MinAPIVersion\":\"1.44\"}" },
        .{
            .method = .POST,
            .target = "/v1.55/containers/job/update",
            .body = "{\"Warnings\":[\"Limit was not applied\"]}",
            .request_fragment = "\"Memory\":8388608",
        },
        .{ .target = "/v1.55/containers/job/json", .body = "{\"Id\":\"" ++ test_container ++ "\"}" },
        .{
            .method = .POST,
            .target = "/v1.55/containers/" ++ test_container ++ "/exec",
            .status = .created,
            .body = "{\"Id\":\"" ++ test_exec ++ "\"}",
            .request_fragment = "\"Cmd\":[\"tool\",\"a b;\",\"\"]",
        },
        .{
            .method = .POST,
            .target = "/v1.55/exec/" ++ test_exec ++ "/start",
            .body = "",
            .request_fragment = "\"Detach\":true",
        },
        .{
            .target = "/v1.55/containers/job/json",
            .body = "{\"Id\":\"" ++ test_other_container ++ "\"}",
        },
        .{
            .target = "/v1.55/exec/" ++ test_exec ++ "/json",
            .body = "{\"Running\":true,\"ExitCode\":0}",
        },
        .{
            .target = "/v1.55/exec/" ++ test_exec ++ "/json",
            .body = "{\"Running\":false,\"ExitCode\":7}",
        },
    };
    var engine = try io.concurrent(serveMock, .{ io, &listener, &replies });
    defer _ = engine.cancel(io) catch {};
    var service: Service = .{ .allocator = std.testing.allocator };
    defer service.deinit();
    service.pool = try @import("../../../features/docker/client_pool.zig").ClientPool.init(
        std.testing.allocator,
        io,
        .{ .tcp = .{ .host = "127.0.0.1", .port = listener.socket.address.getPort() }, .pool_size = 1 },
    );
    {
        var wt = httpz.testing.init(.{});
        defer wt.deinit();
        wt.param("id", "job");
        wt.header("content-type", "application/json");
        wt.json(.{ .memory_bytes = 8388608 });
        try updateService(&service, wt.req, wt.res);
        try wt.expectStatus(200);
        try wt.expectJson(.{ .warnings = &[_][]const u8{"Limit was not applied"} });
    }
    {
        var wt = httpz.testing.init(.{});
        defer wt.deinit();
        wt.param("id", "job");
        wt.header("content-type", "application/json");
        wt.json(.{ .command = &[_][]const u8{ "tool", "a b;", "" } });
        try startExecService(&service, wt.req, wt.res);
        try wt.expectStatus(201);
        try wt.expectHeader("Cache-Control", "no-store");
        try wt.expectJson(.{ .id = test_exec });
    }
    for ([_]struct { container: []const u8, exec: []const u8 }{
        .{ .container = test_container, .exec = test_unknown_exec },
        .{ .container = test_other_container, .exec = test_exec },
        .{ .container = "job", .exec = test_exec },
    }) |lookup| {
        var wt = httpz.testing.init(.{});
        defer wt.deinit();
        wt.param("id", lookup.container);
        wt.param("exec_id", lookup.exec);
        try execStatusService(&service, wt.req, wt.res);
        try wt.expectStatus(404);
        try wt.expectJson(.{ .@"error" = .{
            .code = "docker_exec_not_found",
            .message = "Detached command not found for this container.",
        } });
    }
    for ([_]bool{ true, false }) |running| {
        var wt = httpz.testing.init(.{});
        defer wt.deinit();
        wt.param("id", test_container);
        wt.param("exec_id", test_exec);
        try execStatusService(&service, wt.req, wt.res);
        try wt.expectStatus(200);
        if (running) {
            try wt.expectJson(.{ .running = true });
        } else {
            try wt.expectJson(.{ .running = false, .exit_code = 7 });
        }
    }
    try engine.await(io);
}
