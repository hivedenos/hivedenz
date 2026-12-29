const httpz = @import("httpz");
const dockerz = @import("dockerz");
const App = @import("../../../app.zig").App;
const DockerService = @import("../../../features/docker/service.zig").Service;
const http = @import("http.zig");

const local_api = dockerz.engine.images.local_api;
const registry_api = dockerz.engine.images.registry_api;

const TagBody = struct {
    repo: []const u8,
    tag: ?[]const u8 = null,
};

const PruneBody = struct {
    filters: ?[]const u8 = null,
};

pub fn list(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    return listService(&app.docker, req, res);
}

pub fn search(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    return searchService(&app.docker, req, res);
}

pub fn get(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    return getService(&app.docker, req, res);
}

pub fn history(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    return historyService(&app.docker, req, res);
}

pub fn tag(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    return tagService(&app.docker, req, res);
}

pub fn remove(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    return removeService(&app.docker, req, res);
}

pub fn prune(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    return pruneService(&app.docker, req, res);
}

pub fn listService(service: *DockerService, req: *httpz.Request, res: *httpz.Response) !void {
    const query = req.query() catch return error.InvalidRequest;
    const options: local_api.ListOptions = .{
        .all = try http.queryBool(query, "all"),
        .filters = try http.queryString(query, "filters"),
        .shared_size = try http.queryBool(query, "shared_size"),
        .digests = try http.queryBool(query, "digests"),
        .manifests = try http.queryBool(query, "manifests"),
        .identity = try http.queryBool(query, "identity"),
    };
    if ((options.identity orelse false) and !(options.manifests orelse false)) {
        return error.InvalidRequest;
    }

    var diag = http.emptyDiagnostic();
    var lease = service.acquire(&diag) catch |err| {
        http.fail(res, err, &diag);
        return;
    };
    defer lease.release();

    var diagnostic: dockerz.engine.RequestDiagnostic = .{};
    defer diagnostic.deinit();
    const parsed = lease.client.requestScope(&diagnostic).images().local().list(options) catch |err| {
        const mapped = lease.captureScopedError(err, &diagnostic, &diag);
        http.fail(res, mapped, &diag);
        return;
    };
    defer parsed.deinit();

    try http.writeJson(res, 200, .{ .items = parsed.value });
}

pub fn searchService(service: *DockerService, req: *httpz.Request, res: *httpz.Response) !void {
    const query = req.query() catch return error.InvalidRequest;
    const term = try http.queryString(query, "term") orelse return error.InvalidRequest;
    const options: registry_api.SearchOptions = .{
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
    const parsed = lease.client.requestScope(&diagnostic).images().registry().search(term, options) catch |err| {
        const mapped = lease.captureScopedError(err, &diagnostic, &diag);
        http.fail(res, mapped, &diag);
        return;
    };
    defer parsed.deinit();

    try http.writeJson(res, 200, .{ .items = parsed.value });
}

pub fn getService(service: *DockerService, req: *httpz.Request, res: *httpz.Response) !void {
    const id = try imageParam(req);
    const query = req.query() catch return error.InvalidRequest;
    const options: local_api.GetOptions = .{
        .manifests = try http.queryBool(query, "manifests"),
        .platform = try http.queryString(query, "platform"),
    };
    if ((options.manifests orelse false) and options.platform != null) {
        return error.InvalidRequest;
    }

    var diag = http.emptyDiagnostic();
    var lease = service.acquire(&diag) catch |err| {
        http.fail(res, err, &diag);
        return;
    };
    defer lease.release();

    var diagnostic: dockerz.engine.RequestDiagnostic = .{};
    defer diagnostic.deinit();
    const parsed = lease.client.requestScope(&diagnostic).images().local().get(id, options) catch |err| {
        const mapped = lease.captureScopedError(err, &diagnostic, &diag);
        http.fail(res, mapped, &diag);
        return;
    };
    defer parsed.deinit();

    try http.writeJson(res, 200, parsed.value);
}

pub fn historyService(service: *DockerService, req: *httpz.Request, res: *httpz.Response) !void {
    const id = try imageParam(req);

    var diag = http.emptyDiagnostic();
    var lease = service.acquire(&diag) catch |err| {
        http.fail(res, err, &diag);
        return;
    };
    defer lease.release();

    var diagnostic: dockerz.engine.RequestDiagnostic = .{};
    defer diagnostic.deinit();
    const parsed = lease.client.requestScope(&diagnostic).images().local().history(id) catch |err| {
        const mapped = lease.captureScopedError(err, &diagnostic, &diag);
        http.fail(res, mapped, &diag);
        return;
    };
    defer parsed.deinit();

    try http.writeJson(res, 200, .{ .items = parsed.value });
}

pub fn tagService(service: *DockerService, req: *httpz.Request, res: *httpz.Response) !void {
    const id = try imageParam(req);
    const body = try http.requiredBody(req, TagBody);
    try validateImageRef(body.repo);
    if (body.tag) |t| try http.validateIdentifier(t);

    var diag = http.emptyDiagnostic();
    var lease = service.acquire(&diag) catch |err| {
        http.fail(res, err, &diag);
        return;
    };
    defer lease.release();

    var diagnostic: dockerz.engine.RequestDiagnostic = .{};
    defer diagnostic.deinit();
    lease.client.requestScope(&diagnostic).images().local().tag(id, .{
        .repo = body.repo,
        .tag = body.tag,
    }) catch |err| {
        const mapped = lease.captureScopedError(err, &diagnostic, &diag);
        http.fail(res, mapped, &diag);
        return;
    };

    res.header("Cache-Control", "no-store");
    res.status = 201;
}

pub fn removeService(service: *DockerService, req: *httpz.Request, res: *httpz.Response) !void {
    const id = try imageParam(req);
    const query = req.query() catch return error.InvalidRequest;
    const options: local_api.RemoveOptions = .{
        .force = try http.queryBool(query, "force"),
        .no_prune = try http.queryBool(query, "no_prune"),
    };

    var diag = http.emptyDiagnostic();
    var lease = service.acquire(&diag) catch |err| {
        http.fail(res, err, &diag);
        return;
    };
    defer lease.release();

    var diagnostic: dockerz.engine.RequestDiagnostic = .{};
    defer diagnostic.deinit();
    const parsed = lease.client.requestScope(&diagnostic).images().local().remove(id, options) catch |err| {
        const mapped = lease.captureScopedError(err, &diagnostic, &diag);
        http.fail(res, mapped, &diag);
        return;
    };
    defer parsed.deinit();

    try http.writeJson(res, 200, .{ .items = parsed.value });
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
    const parsed = lease.client.requestScope(&diagnostic).images().local().prune(.{
        .filters = filters,
    }) catch |err| {
        const mapped = lease.captureScopedError(err, &diagnostic, &diag);
        http.fail(res, mapped, &diag);
        return;
    };
    defer parsed.deinit();

    try http.writeJson(res, 200, parsed.value);
}

fn imageParam(req: *httpz.Request) ![]const u8 {
    const value = req.param("id") orelse return error.InvalidRequest;
    try validateImageRef(value);
    return value;
}

fn validateImageRef(value: []const u8) !void {
    if (value.len == 0 or value.len > http.max_param_bytes) return error.InvalidRequest;
    for (value) |byte| {
        if (byte < 0x20 or byte == 0x7f) return error.InvalidRequest;
    }
}
