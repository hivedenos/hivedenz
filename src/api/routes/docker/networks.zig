const httpz = @import("httpz");
const dockerz = @import("dockerz");
const App = @import("../../../app.zig").App;
const DockerService = @import("../../../features/docker/service.zig").Service;
const http = @import("http.zig");

const engine_networks = dockerz.engine.networks;
const models = dockerz.engine.models;

const ConnectBody = struct {
    container: []const u8,
    endpoint_config: ?models.EndpointSettings = null,
};

const DisconnectBody = struct {
    container: []const u8,
    force: ?bool = null,
};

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

pub fn connect(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    return connectService(&app.docker, req, res);
}

pub fn disconnect(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    return disconnectService(&app.docker, req, res);
}

pub fn prune(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    return pruneService(&app.docker, req, res);
}

pub fn listService(service: *DockerService, req: *httpz.Request, res: *httpz.Response) !void {
    const query = req.query() catch return error.InvalidRequest;
    const options: engine_networks.ListOptions = .{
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
    const parsed = lease.client.requestScope(&diagnostic).networks().list(options) catch |err| {
        const mapped = lease.captureScopedError(err, &diagnostic, &diag);
        http.fail(res, mapped, &diag);
        return;
    };
    defer parsed.deinit();

    try http.writeJson(res, 200, .{ .items = parsed.value });
}

pub fn createService(service: *DockerService, req: *httpz.Request, res: *httpz.Response) !void {
    const body = try http.requiredBody(req, engine_networks.CreateRequest);
    try http.validateIdentifier(body.Name);

    var diag = http.emptyDiagnostic();
    var lease = service.acquire(&diag) catch |err| {
        http.fail(res, err, &diag);
        return;
    };
    defer lease.release();

    var diagnostic: dockerz.engine.RequestDiagnostic = .{};
    defer diagnostic.deinit();
    const parsed = lease.client.requestScope(&diagnostic).networks().create(body) catch |err| {
        const mapped = lease.captureScopedError(err, &diagnostic, &diag);
        http.fail(res, mapped, &diag);
        return;
    };
    defer parsed.deinit();

    try http.writeJson(res, 201, parsed.value);
}

pub fn getService(service: *DockerService, req: *httpz.Request, res: *httpz.Response) !void {
    const id = try http.pathParam(req, "id");
    const query = req.query() catch return error.InvalidRequest;
    const options: engine_networks.GetOptions = .{
        .verbose = try http.queryBool(query, "verbose"),
        .scope = try http.queryString(query, "scope"),
    };

    var diag = http.emptyDiagnostic();
    var lease = service.acquire(&diag) catch |err| {
        http.fail(res, err, &diag);
        return;
    };
    defer lease.release();

    var diagnostic: dockerz.engine.RequestDiagnostic = .{};
    defer diagnostic.deinit();
    const parsed = lease.client.requestScope(&diagnostic).networks().get(id, options) catch |err| {
        const mapped = lease.captureScopedError(err, &diagnostic, &diag);
        http.fail(res, mapped, &diag);
        return;
    };
    defer parsed.deinit();

    try http.writeJson(res, 200, parsed.value);
}

pub fn removeService(service: *DockerService, req: *httpz.Request, res: *httpz.Response) !void {
    const id = try http.pathParam(req, "id");

    var diag = http.emptyDiagnostic();
    var lease = service.acquire(&diag) catch |err| {
        http.fail(res, err, &diag);
        return;
    };
    defer lease.release();

    var diagnostic: dockerz.engine.RequestDiagnostic = .{};
    defer diagnostic.deinit();
    lease.client.requestScope(&diagnostic).networks().remove(id) catch |err| {
        const mapped = lease.captureScopedError(err, &diagnostic, &diag);
        http.fail(res, mapped, &diag);
        return;
    };

    http.writeNoContent(res);
}

pub fn connectService(service: *DockerService, req: *httpz.Request, res: *httpz.Response) !void {
    const id = try http.pathParam(req, "id");
    const body = try http.requiredBody(req, ConnectBody);
    try http.validateIdentifier(body.container);

    var diag = http.emptyDiagnostic();
    var lease = service.acquire(&diag) catch |err| {
        http.fail(res, err, &diag);
        return;
    };
    defer lease.release();

    var diagnostic: dockerz.engine.RequestDiagnostic = .{};
    defer diagnostic.deinit();
    lease.client.requestScope(&diagnostic).networks().connect(id, body.container, .{
        .endpoint_config = body.endpoint_config,
    }) catch |err| {
        const mapped = lease.captureScopedError(err, &diagnostic, &diag);
        http.fail(res, mapped, &diag);
        return;
    };

    http.writeNoContent(res);
}

pub fn disconnectService(service: *DockerService, req: *httpz.Request, res: *httpz.Response) !void {
    const id = try http.pathParam(req, "id");
    const body = try http.requiredBody(req, DisconnectBody);
    try http.validateIdentifier(body.container);

    var diag = http.emptyDiagnostic();
    var lease = service.acquire(&diag) catch |err| {
        http.fail(res, err, &diag);
        return;
    };
    defer lease.release();

    var diagnostic: dockerz.engine.RequestDiagnostic = .{};
    defer diagnostic.deinit();
    lease.client.requestScope(&diagnostic).networks().disconnect(id, body.container, .{
        .force = body.force,
    }) catch |err| {
        const mapped = lease.captureScopedError(err, &diagnostic, &diag);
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

    var diagnostic: dockerz.engine.RequestDiagnostic = .{};
    defer diagnostic.deinit();
    const parsed = lease.client.requestScope(&diagnostic).networks().prune(.{
        .filters = filters,
    }) catch |err| {
        const mapped = lease.captureScopedError(err, &diagnostic, &diag);
        http.fail(res, mapped, &diag);
        return;
    };
    defer parsed.deinit();

    try http.writeJson(res, 200, parsed.value);
}
