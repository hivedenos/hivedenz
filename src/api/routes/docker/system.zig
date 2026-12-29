const std = @import("std");
const dockerz = @import("dockerz");
const httpz = @import("httpz");
const App = @import("../../../app.zig").App;
const DockerService = @import("../../../features/docker/service.zig").Service;
const http = @import("http.zig");

pub fn ping(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    return pingService(&app.docker, req, res);
}

pub fn version(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    return versionService(&app.docker, req, res);
}

pub fn info(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    return infoService(&app.docker, req, res);
}

pub fn events(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    return eventsService(&app.docker, req, res);
}

fn eventsService(service: *DockerService, req: *httpz.Request, res: *httpz.Response) !void {
    if (!service.isEnabled()) return error.DockerDisabled;
    const subscriber = service.events orelse return error.DockerEventsDisabled;
    const query = req.query() catch return error.InvalidRequest;
    const after = try http.queryString(query, "after");
    try http.writeJson(res, 200, try subscriber.snapshot(req.arena, after));
}

fn streamTestEvents(io: std.Io, listener: *std.Io.net.Server) !void {
    const targets = [_][]const u8{ "/version", "/v1.55/events" };
    for (targets, 0..) |target, index| {
        const stream = try listener.accept(io);
        defer stream.close(io);
        var input: [4096]u8 = undefined;
        var output: [2048]u8 = undefined;
        var reader = stream.reader(io, &input);
        var writer = stream.writer(io, &output);
        var server = std.http.Server.init(&reader.interface, &writer.interface);
        var req = try server.receiveHead();
        try std.testing.expectEqualStrings(target, req.head.target);
        if (index == 0) {
            try req.respond("{\"ApiVersion\":\"1.55\",\"MinAPIVersion\":\"1.44\"}", .{ .keep_alive = false });
            continue;
        }
        const event =
            \\{"Type":"container","Action":"start","Actor":{"ID":"c1","Attributes":{"secret":"not-public"}},"timeNano":42}
        ++ "\n";
        try writer.interface.writeAll("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n");
        try writer.interface.print("{x}\r\n{s}\r\n", .{ event.len, event });
        try writer.interface.flush();
        // Keep the response open. Service shutdown must interrupt its blocked read.
        reader.interface.fill(1) catch |err| switch (err) {
            error.EndOfStream => return,
            else => return err,
        };
        return error.ExpectedConnectionClose;
    }
}

test "Docker events route polls a single Engine stream, withholds attributes and stops an idle read" {
    const io = std.testing.io;
    const addr: std.Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var listener = try addr.listen(io, .{ .reuse_address = true });
    defer listener.deinit(io);
    var engine = try io.concurrent(streamTestEvents, .{ io, &listener });
    defer engine.cancel(io) catch {};

    {
        var service = try DockerService.init(std.testing.allocator, io, .{
            .tcp = .{ .host = "127.0.0.1", .port = listener.socket.address.getPort() },
            .enable_events = true,
        });
        defer service.deinit();

        for (0..500) |_| {
            var wt = httpz.testing.init(.{});
            defer wt.deinit();
            try eventsService(&service, wt.req, wt.res);
            const value = try wt.getJson();
            if (value.object.get("items").?.array.items.len == 0) {
                try std.Io.sleep(io, .fromMilliseconds(2), .awake);
                continue;
            }

            const cursor = value.object.get("cursor").?.string;
            try wt.expectStatus(200);
            try wt.expectJson(.{
                .cursor = cursor,
                .reset_required = false,
                .items = .{.{ .type = "container", .action = "start", .resource_id = "c1", .time_ns = 42 }},
            });
            var later = httpz.testing.init(.{});
            defer later.deinit();
            later.query("after", cursor);
            try eventsService(&service, later.req, later.res);
            try later.expectJson(.{ .cursor = cursor, .reset_required = false, .items = [0][]const u8{} });
            break;
        } else return error.EventNotReceived;
    }
    try engine.await(io);
}

test "Docker events route is opt-in" {
    var service = try DockerService.init(std.testing.allocator, std.testing.io, .{});
    defer service.deinit();
    var wt = httpz.testing.init(.{});
    defer wt.deinit();
    try std.testing.expectError(error.DockerEventsDisabled, eventsService(&service, wt.req, wt.res));
}

pub fn pingService(service: *DockerService, _: *httpz.Request, res: *httpz.Response) !void {
    var diag = http.emptyDiagnostic();
    service.ping(&diag) catch |err| {
        http.fail(res, err, &diag);
        return;
    };
    const pool = &service.pool.?;
    const version_policy = switch (pool.api_version) {
        .negotiate => "negotiate",
        .exact => "exact",
    };
    try http.writeJson(res, 200, .{
        .ok = true,
        .connection_source = pool.connectionSource(),
        .context = pool.contextName(),
        .api_version_policy = version_policy,
    });
}

pub fn versionService(service: *DockerService, _: *httpz.Request, res: *httpz.Response) !void {
    var diag = http.emptyDiagnostic();
    var lease = service.acquire(&diag) catch |err| {
        http.fail(res, err, &diag);
        return;
    };
    defer lease.release();

    var diagnostic: dockerz.engine.RequestDiagnostic = .{};
    defer diagnostic.deinit();
    const parsed = lease.client.requestScope(&diagnostic).system().version() catch |err| {
        const mapped = lease.captureScopedError(err, &diagnostic, &diag);
        http.fail(res, mapped, &diag);
        return;
    };
    defer parsed.deinit();

    try http.writeJson(res, 200, parsed.value);
}

pub fn infoService(service: *DockerService, _: *httpz.Request, res: *httpz.Response) !void {
    var diag = http.emptyDiagnostic();
    var lease = service.acquire(&diag) catch |err| {
        http.fail(res, err, &diag);
        return;
    };
    defer lease.release();

    var diagnostic: dockerz.engine.RequestDiagnostic = .{};
    defer diagnostic.deinit();
    const parsed = lease.client.requestScope(&diagnostic).system().info() catch |err| {
        const mapped = lease.captureScopedError(err, &diagnostic, &diag);
        http.fail(res, mapped, &diag);
        return;
    };
    defer parsed.deinit();

    try http.writeJson(res, 200, parsed.value);
}
