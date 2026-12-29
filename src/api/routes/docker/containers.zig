const std = @import("std");
const httpz = @import("httpz");
const dockerz = @import("dockerz");
const App = @import("../../../app.zig").App;
const DockerService = @import("../../../features/docker/service.zig").Service;
const http = @import("http.zig");
const docker_logs = @import("../../../features/docker/logs.zig");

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

pub fn logs(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    return logsService(&app.docker, req, res);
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

    var diagnostic: dockerz.engine.RequestDiagnostic = .{};
    defer diagnostic.deinit();
    const parsed = lease.client.requestScope(&diagnostic).containers().list(options) catch |err| {
        const mapped = lease.captureScopedError(err, &diagnostic, &diag);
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

    var diagnostic: dockerz.engine.RequestDiagnostic = .{};
    defer diagnostic.deinit();
    const parsed = lease.client.requestScope(&diagnostic).containers().create(.{
        .config = body.config,
        .host_config = body.host_config,
        .networking_config = body.networking_config,
    }, .{ .name = name }) catch |err| {
        const mapped = lease.captureScopedError(err, &diagnostic, &diag);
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

    var diagnostic: dockerz.engine.RequestDiagnostic = .{};
    defer diagnostic.deinit();
    const parsed = lease.client.requestScope(&diagnostic).containers().get(id) catch |err| {
        const mapped = lease.captureScopedError(err, &diagnostic, &diag);
        http.fail(res, mapped, &diag);
        return;
    };
    defer parsed.deinit();

    try http.writeJson(res, 200, parsed.value);
}

const log_deadline: std.Io.Timeout = .{
    .duration = .{ .raw = .fromSeconds(4), .clock = .awake },
};

pub fn logsService(service: *DockerService, req: *httpz.Request, res: *httpz.Response) !void {
    const id = try http.pathParam(req, "id");
    const query = req.query() catch return error.InvalidRequest;
    const tail = try http.queryU32(query, "tail") orelse docker_logs.tail_default;
    if (tail == 0 or tail > docker_logs.tail_max) return error.InvalidRequest;
    const pool = if (service.pool) |*pool| pool else return error.DockerDisabled;

    var diag = http.emptyDiagnostic();
    const snapshot = docker_logs.capturePool(
        req.arena,
        pool,
        id,
        tail,
        docker_logs.snapshot_channel_max_bytes,
        log_deadline,
        &diag,
    ) catch |err| switch (err) {
        error.DockerTimeout, error.OutOfMemory, error.Canceled => return err,
        else => {
            http.fail(res, err, &diag);
            return;
        },
    };

    try http.writeJson(res, 200, snapshot);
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

    var diagnostic: dockerz.engine.RequestDiagnostic = .{};
    defer diagnostic.deinit();
    lease.client.requestScope(&diagnostic).containers().start(id, .{
        .detach_keys = body.detach_keys,
    }) catch |err| {
        const mapped = lease.captureScopedError(err, &diagnostic, &diag);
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

    var diagnostic: dockerz.engine.RequestDiagnostic = .{};
    defer diagnostic.deinit();
    lease.client.requestScope(&diagnostic).containers().stop(id, .{
        .signal = body.signal,
        .timeout_signal = bounded.grace_seconds,
        .timeout = bounded.http_timeout,
    }) catch |err| {
        const mapped = lease.captureScopedError(err, &diagnostic, &diag);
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

    var diagnostic: dockerz.engine.RequestDiagnostic = .{};
    defer diagnostic.deinit();
    lease.client.requestScope(&diagnostic).containers().restart(id, .{
        .signal = body.signal,
        .timeout_seconds = bounded.grace_seconds,
        .timeout = bounded.http_timeout,
    }) catch |err| {
        const mapped = lease.captureScopedError(err, &diagnostic, &diag);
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

    var diagnostic: dockerz.engine.RequestDiagnostic = .{};
    defer diagnostic.deinit();
    lease.client.requestScope(&diagnostic).containers().pause(id) catch |err| {
        const mapped = lease.captureScopedError(err, &diagnostic, &diag);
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

    var diagnostic: dockerz.engine.RequestDiagnostic = .{};
    defer diagnostic.deinit();
    lease.client.requestScope(&diagnostic).containers().unpause(id) catch |err| {
        const mapped = lease.captureScopedError(err, &diagnostic, &diag);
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

    var diagnostic: dockerz.engine.RequestDiagnostic = .{};
    defer diagnostic.deinit();
    lease.client.requestScope(&diagnostic).containers().kill(id, .{
        .signal = body.signal,
    }) catch |err| {
        const mapped = lease.captureScopedError(err, &diagnostic, &diag);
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

    var diagnostic: dockerz.engine.RequestDiagnostic = .{};
    defer diagnostic.deinit();
    lease.client.requestScope(&diagnostic).containers().rename(id, body.name) catch |err| {
        const mapped = lease.captureScopedError(err, &diagnostic, &diag);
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

    var diagnostic: dockerz.engine.RequestDiagnostic = .{};
    defer diagnostic.deinit();
    lease.client.requestScope(&diagnostic).containers().remove(id, options) catch |err| {
        const mapped = lease.captureScopedError(err, &diagnostic, &diag);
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

    var diagnostic: dockerz.engine.RequestDiagnostic = .{};
    defer diagnostic.deinit();
    const parsed = lease.client.requestScope(&diagnostic).containers().prune(.{
        .labels = body.labels,
        .exclude_labels = body.exclude_labels,
    }) catch |err| {
        const mapped = lease.captureScopedError(err, &diagnostic, &diag);
        http.fail(res, mapped, &diag);
        return;
    };
    defer parsed.deinit();

    try http.writeJson(res, 200, parsed.value);
}
