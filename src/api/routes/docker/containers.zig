const std = @import("std");
const httpz = @import("httpz");
const dockerz = @import("dockerz");
const App = @import("../../../app.zig").App;
const DockerService = @import("../../../features/docker/service.zig").Service;
const http = @import("http.zig");

const engine_containers = dockerz.engine.containers;
const models = dockerz.engine.models;

const CreateBody = struct {
    name: ?[]const u8 = null,
    config: models.ContainerConfig,
    host_config: ?models.HostConfig = null,
    networking_config: ?models.NetworkingConfig = null,
};

const StartBody = struct {
    detach_keys: ?[]const u8 = null,
};

const StopBody = struct {
    signal: ?[]const u8 = null,
    timeout_seconds: ?i32 = null,
};

const KillBody = struct {
    signal: ?[]const u8 = null,
};

const RenameBody = struct {
    name: []const u8,
};

const PruneBody = struct {
    labels: ?[]const []const u8 = null,
    exclude_labels: ?[]const []const u8 = null,
};

pub fn list(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    return listService(&app.docker, req, res);
}

pub fn create(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    return createService(&app.docker, req, res);
}

pub fn get(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    return getService(&app.docker, req, res);
}

pub fn start(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    return startService(&app.docker, req, res);
}

pub fn stop(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    return stopService(&app.docker, req, res);
}

pub fn restart(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    return restartService(&app.docker, req, res);
}

pub fn pause(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    return pauseService(&app.docker, req, res);
}

pub fn unpause(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    return unpauseService(&app.docker, req, res);
}

pub fn kill(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    return killService(&app.docker, req, res);
}

pub fn rename(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    return renameService(&app.docker, req, res);
}

pub fn remove(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    return removeService(&app.docker, req, res);
}

pub fn prune(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    return pruneService(&app.docker, req, res);
}

pub fn listService(service: *DockerService, req: *httpz.Request, res: *httpz.Response) !void {
    const query = req.query() catch return error.InvalidRequest;
    const options: engine_containers.ListOptions = .{
        .all = try http.queryBool(query, "all"),
        .limit = try http.queryU32(query, "limit"),
        .filters = try http.queryString(query, "filters"),
    };

    var diag = http.emptyDiagnostic();
    var lease = service.acquire(&diag) catch |err| {
        http.fail(res, err, &diag);
        return;
    };
    defer lease.release();

    const parsed = lease.client.containers().list(options) catch |err| {
        const mapped = lease.captureError(err, &diag);
        http.fail(res, mapped, &diag);
        return;
    };
    defer parsed.deinit();

    try http.writeJson(res, 200, .{ .items = parsed.value });
}

pub fn createService(service: *DockerService, req: *httpz.Request, res: *httpz.Response) !void {
    const query = req.query() catch return error.InvalidRequest;
    const body = try http.requiredBody(req, CreateBody);
    const name = try http.queryString(query, "name") orelse body.name;
    if (name) |n| try http.validateIdentifier(n);

    var diag = http.emptyDiagnostic();
    var lease = service.acquire(&diag) catch |err| {
        http.fail(res, err, &diag);
        return;
    };
    defer lease.release();

    const parsed = lease.client.containers().create(.{
        .config = body.config,
        .host_config = body.host_config,
        .networking_config = body.networking_config,
    }, .{ .name = name }) catch |err| {
        const mapped = lease.captureError(err, &diag);
        http.fail(res, mapped, &diag);
        return;
    };
    defer parsed.deinit();

    try http.writeJson(res, 201, parsed.value);
}

pub fn getService(service: *DockerService, req: *httpz.Request, res: *httpz.Response) !void {
    const id = try http.pathParam(req, "id");

    var diag = http.emptyDiagnostic();
    var lease = service.acquire(&diag) catch |err| {
        http.fail(res, err, &diag);
        return;
    };
    defer lease.release();

    const parsed = lease.client.containers().get(id) catch |err| {
        const mapped = lease.captureError(err, &diag);
        http.fail(res, mapped, &diag);
        return;
    };
    defer parsed.deinit();

    try http.writeJson(res, 200, parsed.value);
}

pub fn startService(service: *DockerService, req: *httpz.Request, res: *httpz.Response) !void {
    const id = try http.pathParam(req, "id");
    const body = try http.optionalBody(req, StartBody);

    var diag = http.emptyDiagnostic();
    var lease = service.acquire(&diag) catch |err| {
        http.fail(res, err, &diag);
        return;
    };
    defer lease.release();

    lease.client.containers().start(id, .{
        .detach_keys = body.detach_keys,
    }) catch |err| {
        const mapped = lease.captureError(err, &diag);
        http.fail(res, mapped, &diag);
        return;
    };

    http.writeNoContent(res);
}

pub fn stopService(service: *DockerService, req: *httpz.Request, res: *httpz.Response) !void {
    const id = try http.pathParam(req, "id");
    const body = try http.optionalBody(req, StopBody);
    const bounded = try http.boundedStopTimeout(body.timeout_seconds);

    var diag = http.emptyDiagnostic();
    var lease = service.acquire(&diag) catch |err| {
        http.fail(res, err, &diag);
        return;
    };
    defer lease.release();

    lease.client.containers().stop(id, .{
        .signal = body.signal,
        .timeout_signal = bounded.grace_seconds,
        .timeout = bounded.http_timeout,
    }) catch |err| {
        const mapped = lease.captureError(err, &diag);
        http.fail(res, mapped, &diag);
        return;
    };

    http.writeNoContent(res);
}

pub fn restartService(service: *DockerService, req: *httpz.Request, res: *httpz.Response) !void {
    const id = try http.pathParam(req, "id");
    const body = try http.optionalBody(req, StopBody);
    const bounded = try http.boundedStopTimeout(body.timeout_seconds);

    var diag = http.emptyDiagnostic();
    var lease = service.acquire(&diag) catch |err| {
        http.fail(res, err, &diag);
        return;
    };
    defer lease.release();

    lease.client.containers().restart(id, .{
        .signal = body.signal,
        .timeout_seconds = bounded.grace_seconds,
        .timeout = bounded.http_timeout,
    }) catch |err| {
        const mapped = lease.captureError(err, &diag);
        http.fail(res, mapped, &diag);
        return;
    };

    http.writeNoContent(res);
}

pub fn pauseService(service: *DockerService, req: *httpz.Request, res: *httpz.Response) !void {
    const id = try http.pathParam(req, "id");

    var diag = http.emptyDiagnostic();
    var lease = service.acquire(&diag) catch |err| {
        http.fail(res, err, &diag);
        return;
    };
    defer lease.release();

    lease.client.containers().pause(id) catch |err| {
        const mapped = lease.captureError(err, &diag);
        http.fail(res, mapped, &diag);
        return;
    };

    http.writeNoContent(res);
}

pub fn unpauseService(service: *DockerService, req: *httpz.Request, res: *httpz.Response) !void {
    const id = try http.pathParam(req, "id");

    var diag = http.emptyDiagnostic();
    var lease = service.acquire(&diag) catch |err| {
        http.fail(res, err, &diag);
        return;
    };
    defer lease.release();

    lease.client.containers().unpause(id) catch |err| {
        const mapped = lease.captureError(err, &diag);
        http.fail(res, mapped, &diag);
        return;
    };

    http.writeNoContent(res);
}

pub fn killService(service: *DockerService, req: *httpz.Request, res: *httpz.Response) !void {
    const id = try http.pathParam(req, "id");
    const body = try http.optionalBody(req, KillBody);

    var diag = http.emptyDiagnostic();
    var lease = service.acquire(&diag) catch |err| {
        http.fail(res, err, &diag);
        return;
    };
    defer lease.release();

    lease.client.containers().kill(id, .{
        .signal = body.signal,
    }) catch |err| {
        const mapped = lease.captureError(err, &diag);
        http.fail(res, mapped, &diag);
        return;
    };

    http.writeNoContent(res);
}

pub fn renameService(service: *DockerService, req: *httpz.Request, res: *httpz.Response) !void {
    const id = try http.pathParam(req, "id");
    const body = try http.requiredBody(req, RenameBody);
    try http.validateIdentifier(body.name);

    var diag = http.emptyDiagnostic();
    var lease = service.acquire(&diag) catch |err| {
        http.fail(res, err, &diag);
        return;
    };
    defer lease.release();

    lease.client.containers().rename(id, body.name) catch |err| {
        const mapped = lease.captureError(err, &diag);
        http.fail(res, mapped, &diag);
        return;
    };

    http.writeNoContent(res);
}

pub fn removeService(service: *DockerService, req: *httpz.Request, res: *httpz.Response) !void {
    const id = try http.pathParam(req, "id");
    const query = req.query() catch return error.InvalidRequest;
    const options: engine_containers.RemoveOptions = .{
        .force = try http.queryBool(query, "force"),
        .volumes = try http.queryBool(query, "volumes"),
        .link = try http.queryBool(query, "link"),
    };

    var diag = http.emptyDiagnostic();
    var lease = service.acquire(&diag) catch |err| {
        http.fail(res, err, &diag);
        return;
    };
    defer lease.release();

    lease.client.containers().remove(id, options) catch |err| {
        const mapped = lease.captureError(err, &diag);
        http.fail(res, mapped, &diag);
        return;
    };

    http.writeNoContent(res);
}

pub fn pruneService(service: *DockerService, req: *httpz.Request, res: *httpz.Response) !void {
    const body = try http.optionalBody(req, PruneBody);

    var diag = http.emptyDiagnostic();
    var lease = service.acquire(&diag) catch |err| {
        http.fail(res, err, &diag);
        return;
    };
    defer lease.release();

    // Call getJson directly because dockerz Containers.prune currently declares `!void`.
    var target: std.Io.Writer.Allocating = .init(req.arena);
    defer target.deinit();
    try target.writer.writeAll("/containers/prune");

    if (body.labels != null or body.exclude_labels != null) {
        const filters = try std.json.Stringify.valueAlloc(req.arena, .{
            .label = body.labels,
            .@"label!" = body.exclude_labels,
        }, .{ .emit_null_optional_fields = false });
        try target.writer.writeAll("?filters=");
        const component: std.Uri.Component = .{ .raw = filters };
        try component.formatEscaped(&target.writer);
    }

    const parsed = lease.client.getJson(engine_containers.PruneResponse, .{
        .target = target.writer.buffered(),
        .versioned = true,
        .method = .post,
        .expected_status = .ok,
    }) catch |err| {
        const mapped = lease.captureError(err, &diag);
        http.fail(res, mapped, &diag);
        return;
    };
    defer parsed.deinit();

    try http.writeJson(res, 200, parsed.value);
}
