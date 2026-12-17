const std = @import("std");
const httpz = @import("httpz");
const errors = @import("../../errors.zig");
const docker = @import("../../../features/docker/types.zig");

pub const sync_stop_timeout_max: i32 = 8;
pub const sync_http_deadline_seconds: i64 = 9;
pub const max_param_bytes: usize = 255;
pub const max_query_bytes: usize = 2048;

pub const StopTimeout = struct {
    grace_seconds: ?i32,
    http_timeout: std.Io.Timeout,
};

pub fn emptyDiagnostic() docker.Diagnostic {
    return .{
        .status = 0,
        .code = "",
    };
}

pub fn fail(res: *httpz.Response, err: anyerror, diag: *const docker.Diagnostic) void {
    if (diag.status != 0 and diag.code.len != 0) {
        errors.sendDocker(res, diag);
        return;
    }
    errors.from(res, err);
}

pub fn writeJson(res: *httpz.Response, status: u16, value: anytype) !void {
    res.header("Cache-Control", "no-store");
    res.status = status;
    try res.json(value, .{ .emit_null_optional_fields = false });
}

pub fn writeNoContent(res: *httpz.Response) void {
    res.header("Cache-Control", "no-store");
    res.status = 204;
}

pub fn requiredBody(req: *httpz.Request, comptime T: type) !T {
    try expectJsonContentType(req);
    return (req.json(T) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return error.InvalidRequest,
    }) orelse error.InvalidRequest;
}

pub fn optionalBody(req: *httpz.Request, comptime T: type) !T {
    const raw = req.body() orelse return .{};
    if (std.mem.trim(u8, raw, " \t\r\n").len == 0) return .{};
    try expectJsonContentType(req);
    return (req.json(T) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return error.InvalidRequest,
    }) orelse error.InvalidRequest;
}

fn expectJsonContentType(req: *httpz.Request) !void {
    const content_type = req.header("content-type") orelse return error.UnsupportedMediaType;
    var parts = std.mem.splitScalar(u8, content_type, ';');
    const media_type = std.mem.trim(u8, parts.first(), " \t");
    if (!std.ascii.eqlIgnoreCase(media_type, "application/json")) {
        return error.UnsupportedMediaType;
    }
}

pub fn pathParam(req: *httpz.Request, comptime name: []const u8) ![]const u8 {
    const value = req.param(name) orelse return error.InvalidRequest;
    try validateIdentifier(value);
    return value;
}

pub fn validateIdentifier(value: []const u8) !void {
    if (value.len == 0 or value.len > max_param_bytes) return error.InvalidRequest;
    for (value) |byte| {
        if (byte < 0x20 or byte == 0x7f or byte == '/') return error.InvalidRequest;
    }
}

pub fn queryBool(query: anytype, key: []const u8) !?bool {
    const value = query.get(key) orelse return null;
    if (std.mem.eql(u8, value, "true") or std.mem.eql(u8, value, "1")) return true;
    if (std.mem.eql(u8, value, "false") or std.mem.eql(u8, value, "0")) return false;
    return error.InvalidRequest;
}

pub fn queryU32(query: anytype, key: []const u8) !?u32 {
    const value = query.get(key) orelse return null;
    if (value.len == 0) return error.InvalidRequest;
    for (value) |byte| {
        if (!std.ascii.isDigit(byte)) return error.InvalidRequest;
    }
    return std.fmt.parseInt(u32, value, 10) catch return error.InvalidRequest;
}

pub fn queryString(query: anytype, key: []const u8) !?[]const u8 {
    const value = query.get(key) orelse return null;
    if (value.len == 0 or value.len > max_query_bytes) return error.InvalidRequest;
    for (value) |byte| {
        if (byte < 0x20 or byte == 0x7f) return error.InvalidRequest;
    }
    return value;
}

pub fn boundedStopTimeout(seconds: ?i32) !StopTimeout {
    if (seconds) |value| {
        if (value < 0 or value > sync_stop_timeout_max) return error.InvalidRequest;
    }
    return .{
        .grace_seconds = seconds,
        .http_timeout = .{
            .duration = .{
                .raw = .fromSeconds(sync_http_deadline_seconds),
                .clock = .awake,
            },
        },
    };
}

test "validateIdentifier rejects empty, slash, and control characters" {
    try validateIdentifier("nginx-1");
    try validateIdentifier("sha256:abcdef0123456789");
    try std.testing.expectError(error.InvalidRequest, validateIdentifier(""));
    try std.testing.expectError(error.InvalidRequest, validateIdentifier("bad/id"));
    try std.testing.expectError(error.InvalidRequest, validateIdentifier("bad\nid"));
}

test "boundedStopTimeout enforces sync grace limit" {
    const ok = try boundedStopTimeout(5);
    try std.testing.expectEqual(@as(?i32, 5), ok.grace_seconds);
    try std.testing.expectError(error.InvalidRequest, boundedStopTimeout(-1));
    try std.testing.expectError(error.InvalidRequest, boundedStopTimeout(sync_stop_timeout_max + 1));
}

const MockRouteResponse = struct {
    expected_method: std.http.Method,
    expected_target: []const u8,
    status: std.http.Status = .ok,
    body: []const u8,
};

fn runMockRouteServer(
    io: std.Io,
    listener: *std.Io.net.Server,
    responses: []const MockRouteResponse,
) !void {
    for (responses) |expected| {
        const stream = try listener.accept(io);
        defer stream.close(io);

        var in_buf: [4096]u8 = undefined;
        var out_buf: [2048]u8 = undefined;
        var reader = stream.reader(io, &in_buf);
        var writer = stream.writer(io, &out_buf);
        var server = std.http.Server.init(&reader.interface, &writer.interface);

        var req = try server.receiveHead();
        try std.testing.expectEqual(expected.expected_method, req.head.method);
        try std.testing.expectEqualStrings(expected.expected_target, req.head.target);
        try req.respond(expected.body, .{ .status = expected.status, .keep_alive = false });
    }
}

test "Docker route handlers return 503 when Docker is disabled" {
    const DockerService = @import("../../../features/docker/service.zig").Service;
    const system = @import("system.zig");

    var service = try DockerService.init(std.testing.allocator, std.testing.io, null);
    defer service.deinit();

    var wt = httpz.testing.init(.{});
    defer wt.deinit();

    try system.pingService(&service, wt.req, wt.res);
    try wt.expectStatus(503);
    try wt.expectJson(.{
        .@"error" = .{
            .code = "docker_disabled",
            .message = "Docker integration is disabled; configure docker in config.json to enable it.",
        },
    });
}

test "Docker route handlers execute system, container, image, network, and volume calls" {
    const DockerService = @import("../../../features/docker/service.zig").Service;
    const system = @import("system.zig");
    const containers = @import("containers.zig");
    const images = @import("images.zig");
    const networks = @import("networks.zig");
    const volumes = @import("volumes.zig");

    const io = std.testing.io;
    const addr: std.Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var listener = try addr.listen(io, .{ .reuse_address = true });
    defer listener.deinit(io);

    const responses = [_]MockRouteResponse{
        .{
            .expected_method = .GET,
            .expected_target = "/version",
            .body = "{\"ApiVersion\":\"1.55\",\"MinAPIVersion\":\"1.44\"}",
        },
        .{
            .expected_method = .GET,
            .expected_target = "/_ping",
            .body = "OK",
        },
        .{
            .expected_method = .GET,
            .expected_target = "/v1.55/containers/json?all=true",
            .body = "[]",
        },
        .{
            .expected_method = .POST,
            .expected_target = "/v1.55/containers/prune",
            .body = "{\"ContainersDeleted\":[],\"SpaceReclaimed\":0}",
        },
        .{
            .expected_method = .GET,
            .expected_target = "/v1.55/containers/ghost/json",
            .status = .not_found,
            .body = "{\"message\":\"No such container: ghost\"}",
        },
        .{
            .expected_method = .GET,
            .expected_target = "/v1.55/images/json",
            .body = "[]",
        },
        .{
            .expected_method = .GET,
            .expected_target = "/v1.55/networks",
            .body = "[]",
        },
        .{
            .expected_method = .GET,
            .expected_target = "/v1.55/volumes",
            .body = "{\"Volumes\":[]}",
        },
    };

    const thread = try std.Thread.spawn(.{}, runMockRouteServer, .{ io, &listener, &responses });
    defer thread.join();

    var service = try DockerService.init(std.testing.allocator, io, .{
        .tcp = .{
            .host = "127.0.0.1",
            .port = listener.socket.address.getPort(),
        },
        .pool_size = 1,
    });
    defer service.deinit();

    {
        var wt = httpz.testing.init(.{});
        defer wt.deinit();
        try system.pingService(&service, wt.req, wt.res);
        try wt.expectStatus(200);
        try wt.expectHeader("Cache-Control", "no-store");
        try wt.expectJson(.{ .ok = true });
    }
    {
        var wt = httpz.testing.init(.{});
        defer wt.deinit();
        wt.query("all", "true");
        try containers.listService(&service, wt.req, wt.res);
        try wt.expectStatus(200);
    }
    {
        var wt = httpz.testing.init(.{});
        defer wt.deinit();
        try containers.pruneService(&service, wt.req, wt.res);
        try wt.expectStatus(200);
    }
    {
        var wt = httpz.testing.init(.{});
        defer wt.deinit();
        wt.param("id", "ghost");
        try containers.getService(&service, wt.req, wt.res);
        try wt.expectStatus(404);
        try wt.expectJson(.{
            .@"error" = .{
                .code = "docker_not_found",
                .message = "No such container: ghost",
            },
        });
    }
    {
        var wt = httpz.testing.init(.{});
        defer wt.deinit();
        wt.param("id", "c1");
        wt.header("content-type", "application/json");
        wt.json(.{ .timeout_seconds = 30 });
        try std.testing.expectError(error.InvalidRequest, containers.stopService(&service, wt.req, wt.res));
    }
    {
        var wt = httpz.testing.init(.{});
        defer wt.deinit();
        try images.listService(&service, wt.req, wt.res);
        try wt.expectStatus(200);
    }
    {
        var wt = httpz.testing.init(.{});
        defer wt.deinit();
        try networks.listService(&service, wt.req, wt.res);
        try wt.expectStatus(200);
    }
    {
        var wt = httpz.testing.init(.{});
        defer wt.deinit();
        try volumes.listService(&service, wt.req, wt.res);
        try wt.expectStatus(200);
    }
}

test "all Docker *Service route handlers compile" {
    const system = @import("system.zig");
    const containers = @import("containers.zig");
    const images = @import("images.zig");
    const networks = @import("networks.zig");
    const volumes = @import("volumes.zig");

    _ = &system.pingService;
    _ = &system.versionService;
    _ = &system.infoService;

    _ = &containers.listService;
    _ = &containers.createService;
    _ = &containers.getService;
    _ = &containers.startService;
    _ = &containers.stopService;
    _ = &containers.restartService;
    _ = &containers.pauseService;
    _ = &containers.unpauseService;
    _ = &containers.killService;
    _ = &containers.renameService;
    _ = &containers.removeService;
    _ = &containers.pruneService;

    _ = &images.listService;
    _ = &images.searchService;
    _ = &images.getService;
    _ = &images.historyService;
    _ = &images.tagService;
    _ = &images.removeService;
    _ = &images.pruneService;

    _ = &networks.listService;
    _ = &networks.createService;
    _ = &networks.getService;
    _ = &networks.removeService;
    _ = &networks.connectService;
    _ = &networks.disconnectService;
    _ = &networks.pruneService;

    _ = &volumes.listService;
    _ = &volumes.createService;
    _ = &volumes.getService;
    _ = &volumes.removeService;
    _ = &volumes.pruneService;
}
