const httpz = @import("httpz");
const dockerz = @import("dockerz");
const App = @import("../../../app.zig").App;
const DockerService = @import("../../../features/docker/service.zig").Service;
const http = @import("http.zig");

const engine_volumes = dockerz.engine.volumes;

const PruneBody = struct {
    filters: ?[]const u8 = null,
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

pub fn remove(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    return removeService(&app.docker, req, res);
}

pub fn prune(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    return pruneService(&app.docker, req, res);
}

pub fn listService(service: *DockerService, req: *httpz.Request, res: *httpz.Response) !void {
    const query = req.query() catch return error.InvalidRequest;
    const options: engine_volumes.ListOptions = .{
        .filters = try http.queryString(query, "filters"),
    };

    var diag = http.emptyDiagnostic();
    var lease = service.acquire(&diag) catch |err| {
        http.fail(res, err, &diag);
        return;
    };
    defer lease.release();

    const parsed = lease.client.volumes().list(options) catch |err| {
        const mapped = lease.captureError(err, &diag);
        http.fail(res, mapped, &diag);
        return;
    };
    defer parsed.deinit();

    try http.writeJson(res, 200, parsed.value);
}

pub fn createService(service: *DockerService, req: *httpz.Request, res: *httpz.Response) !void {
    const body = try http.requiredBody(req, engine_volumes.CreateRequest);
    if (body.Name) |name| try http.validateIdentifier(name);

    var diag = http.emptyDiagnostic();
    var lease = service.acquire(&diag) catch |err| {
        http.fail(res, err, &diag);
        return;
    };
    defer lease.release();

    const parsed = lease.client.volumes().create(body) catch |err| {
        const mapped = lease.captureError(err, &diag);
        http.fail(res, mapped, &diag);
        return;
    };
    defer parsed.deinit();

    try http.writeJson(res, 201, parsed.value);
}

pub fn getService(service: *DockerService, req: *httpz.Request, res: *httpz.Response) !void {
    const name = try http.pathParam(req, "name");

    var diag = http.emptyDiagnostic();
    var lease = service.acquire(&diag) catch |err| {
        http.fail(res, err, &diag);
        return;
    };
    defer lease.release();

    const parsed = lease.client.volumes().get(name) catch |err| {
        const mapped = lease.captureError(err, &diag);
        http.fail(res, mapped, &diag);
        return;
    };
    defer parsed.deinit();

    try http.writeJson(res, 200, parsed.value);
}

pub fn removeService(service: *DockerService, req: *httpz.Request, res: *httpz.Response) !void {
    const name = try http.pathParam(req, "name");
    const query = req.query() catch return error.InvalidRequest;
    const options: engine_volumes.RemoveOptions = .{
        .force = try http.queryBool(query, "force"),
    };

    var diag = http.emptyDiagnostic();
    var lease = service.acquire(&diag) catch |err| {
        http.fail(res, err, &diag);
        return;
    };
    defer lease.release();

    lease.client.volumes().remove(name, options) catch |err| {
        const mapped = lease.captureError(err, &diag);
        http.fail(res, mapped, &diag);
        return;
    };

    http.writeNoContent(res);
}

pub fn pruneService(service: *DockerService, req: *httpz.Request, res: *httpz.Response) !void {
    const query = req.query() catch return error.InvalidRequest;
    const body = try http.optionalBody(req, PruneBody);
    const filters = try http.queryString(query, "filters") orelse body.filters;

    var diag = http.emptyDiagnostic();
    var lease = service.acquire(&diag) catch |err| {
        http.fail(res, err, &diag);
        return;
    };
    defer lease.release();

    const parsed = lease.client.volumes().prune(.{
        .filters = filters,
    }) catch |err| {
        const mapped = lease.captureError(err, &diag);
        http.fail(res, mapped, &diag);
        return;
    };
    defer parsed.deinit();

    try http.writeJson(res, 200, parsed.value);
}
