const std = @import("std");
const httpz = @import("httpz");
const App = @import("../../../app.zig").App;
const Service = @import("../../../features/docker/service.zig").Service;
const transfers = @import("../../../features/docker/transfers.zig");
const errors = @import("../../errors.zig");
const files = @import("files.zig");
const http = @import("http.zig");

const session_seconds = 60;

pub fn exportFilesystem(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    try exportService(&app.docker, req, res);
}

pub fn createUpload(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    try createService(&app.docker, req, res);
}

pub fn appendUpload(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    try appendService(&app.docker, req, res);
}

pub fn completeUpload(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    try completeService(&app.docker, req, res);
}

pub fn cancelUpload(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    try cancelService(&app.docker, req, res);
}

fn exportService(service: *Service, req: *httpz.Request, res: *httpz.Response) !void {
    const id = try http.pathParam(req, "id");
    const pool = if (service.pool) |*pool| pool else return error.DockerDisabled;
    if (!service.download_slot.tryLock()) return error.DockerDownloadBusy;
    defer service.download_slot.unlock(pool.io);

    const timeout = deadline(pool.io);
    var diag = http.emptyDiagnostic();
    const staged = transfers.stageExport(pool, id, timeout, &diag) catch |err| {
        return fail(res, err, &diag);
    };
    defer staged.close(pool.io);
    _ = try files.sendDownload(pool.io, res, .archive, staged, timeout);
}

fn createService(service: *Service, req: *httpz.Request, res: *httpz.Response) !void {
    const pool = if (service.pool) |*pool| pool else return error.DockerDisabled;
    const input = try http.requiredBody(req, transfers.Create);
    const id = service.transfers.create(pool.io, input) catch |err| {
        return fail(res, err, null);
    };
    errdefer service.transfers.cancel(pool.io, &id) catch |err| {
        std.log.debug("Could not clean up Docker upload: {s}", .{@errorName(err)});
    };
    const id_text: []const u8 = &id;
    try http.writeJson(res, 201, .{
        .id = id_text,
        .chunk_bytes_max = transfers.chunk_bytes_max,
        .expires_in_seconds = transfers.expiry_seconds,
    });
}

fn appendService(service: *Service, req: *httpz.Request, res: *httpz.Response) !void {
    const pool = if (service.pool) |*pool| pool else return error.DockerDisabled;
    const id = try uploadId(req);
    const offset = try uploadOffset(req);
    const bytes = try chunkBody(req);
    const received = service.transfers.append(pool.io, id, offset, bytes) catch |err| {
        return fail(res, err, null);
    };
    try http.writeJson(res, 200, .{ .received_bytes = received });
}

fn completeService(service: *Service, req: *httpz.Request, res: *httpz.Response) !void {
    const pool = if (service.pool) |*pool| pool else return error.DockerDisabled;
    const id = try uploadId(req);
    if (req.body()) |body| {
        if (body.len != 0) return error.InvalidRequest;
    }
    var diag = http.emptyDiagnostic();
    service.transfers.complete(pool, id, deadline(pool.io), &diag) catch |err| {
        return fail(res, err, &diag);
    };
    http.writeNoContent(res);
}

fn cancelService(service: *Service, req: *httpz.Request, res: *httpz.Response) !void {
    const pool = if (service.pool) |*pool| pool else return error.DockerDisabled;
    const id = try uploadId(req);
    service.transfers.cancel(pool.io, id) catch |err| return fail(res, err, null);
    http.writeNoContent(res);
}

fn deadline(io: std.Io) std.Io.Timeout {
    const timeout: std.Io.Timeout = .{
        .duration = .{ .raw = .fromSeconds(session_seconds), .clock = .awake },
    };
    return timeout.toDeadline(io);
}

fn uploadId(req: *httpz.Request) ![]const u8 {
    const id = try http.pathParam(req, "id");
    if (id.len != @sizeOf(transfers.Id)) return error.InvalidRequest;
    for (id) |byte| {
        if (!std.ascii.isDigit(byte) and (byte < 'a' or byte > 'f')) return error.InvalidRequest;
    }
    return id;
}

fn uploadOffset(req: *httpz.Request) !u64 {
    const query = req.query() catch return error.InvalidRequest;
    const raw = query.get("offset") orelse return error.InvalidRequest;
    if (raw.len == 0) return error.InvalidRequest;
    for (raw) |byte| {
        if (!std.ascii.isDigit(byte)) return error.InvalidRequest;
    }
    return std.fmt.parseInt(u64, raw, 10) catch return error.InvalidRequest;
}

fn chunkBody(req: *httpz.Request) ![]const u8 {
    const raw = req.header("content-type") orelse return error.UnsupportedMediaType;
    var parts = std.mem.splitScalar(u8, raw, ';');
    const media_type = std.mem.trim(u8, parts.first(), " \t");
    if (!std.ascii.eqlIgnoreCase(media_type, "application/octet-stream") and
        !std.ascii.eqlIgnoreCase(media_type, "application/x-tar"))
    {
        return error.UnsupportedMediaType;
    }
    const body = req.body() orelse return error.InvalidRequest;
    if (body.len == 0) return error.InvalidRequest;
    return body;
}

fn fail(res: *httpz.Response, err: anyerror, diag: ?*const @import("../../../features/docker/types.zig").Diagnostic) void {
    res.header("Cache-Control", "no-store");
    switch (err) {
        error.TransferBusy, error.ConcurrencyUnavailable => errors.send(res, 429, "docker_transfer_busy",
            "All upload slots are in use. Cancel an upload or try again later."),
        error.TransferNotFound => errors.send(res, 404, "docker_upload_not_found",
            "Upload not found or expired."),
        error.TransferConflict => errors.send(res, 409, "docker_upload_conflict",
            "The upload offset does not match or the upload is already being applied."),
        error.TransferIncomplete => errors.send(res, 409, "docker_upload_incomplete",
            "Upload all declared bytes before completing the transfer."),
        error.TransferCanceled => errors.send(res, 409, "docker_upload_canceled",
            "The upload was canceled. Docker may already have applied part of it."),
        error.TransferTooLarge => errors.send(res, 413, "docker_upload_too_large",
            "The upload or chunk exceeds its size limit."),
        error.TransferInvalidTar => errors.send(res, 422, "docker_upload_invalid_tar",
            "Use a complete, uncompressed tar containing only regular files and directories with safe relative names."),
        error.TransferStagingFailed => errors.send(res, 500, "docker_transfer_staging_failed",
            "The server could not stage the Docker archive."),
        error.ImageLoadFailed => errors.send(res, 502, "docker_image_load_failed",
            "Docker could not load the image archive."),
        error.TransferEngineTruncated => errors.send(res, 502, "docker_transfer_truncated",
            "Docker returned an incomplete transfer response."),
        error.DockerTimeout => errors.from(res, err),
        else => if (diag) |diagnostic| http.fail(res, err, diagnostic) else errors.from(res, err),
    }
}

const MockTransfer = struct {
    method: std.http.Method,
    target: []const u8,
    body: []const u8 = "",
    response: []const u8 = "",
};

fn serveTransfers(
    io: std.Io,
    listener: *std.Io.net.Server,
    requests: []const MockTransfer,
) !void {
    for (requests) |expected| {
        const stream = try listener.accept(io);
        defer stream.close(io);
        var input: [4096]u8 = undefined;
        var output: [2048]u8 = undefined;
        var reader = stream.reader(io, &input);
        var writer = stream.writer(io, &output);
        var server = std.http.Server.init(&reader.interface, &writer.interface);
        var request = try server.receiveHead();
        try std.testing.expectEqual(expected.method, request.head.method);
        try std.testing.expectEqualStrings(expected.target, request.head.target);
        if (expected.body.len != 0) {
            try std.testing.expectEqualStrings("application/x-tar", request.head.content_type.?);
            try std.testing.expectEqual(@as(?u64, expected.body.len), request.head.content_length);
            var buffer: [1024]u8 = undefined;
            const source = try request.readerExpectContinue(&buffer);
            const received = try source.allocRemaining(
                std.testing.allocator,
                .limited(expected.body.len + 1),
            );
            defer std.testing.allocator.free(received);
            try std.testing.expectEqualSlices(u8, expected.body, received);
        }
        try request.respond(expected.response, .{ .keep_alive = false });
    }
}

test "Docker transfer routes stage chunks, apply an image, and export only complete tar" {
    const io = std.testing.io;
    var bytes: [2048]u8 = undefined;
    var buffer: std.Io.Writer = .fixed(&bytes);
    var tar: std.tar.Writer = .{ .underlying_writer = &buffer };
    try tar.writeFileBytes("manifest.json", "[]\n", .{ .mode = 0o644 });
    try tar.finishPedantically();
    const archive = buffer.buffered();

    var listener = try (std.Io.net.IpAddress{ .ip4 = .loopback(0) }).listen(io, .{});
    defer listener.deinit(io);
    const requests = [_]MockTransfer{
        .{
            .method = .GET,
            .target = "/version",
            .response = "{\"ApiVersion\":\"1.55\",\"MinAPIVersion\":\"1.44\"}",
        },
        .{
            .method = .POST,
            .target = "/v1.55/images/load?quiet=true",
            .body = archive,
            .response = "{\"stream\":\"Loaded image: demo\"}\n",
        },
        .{ .method = .GET, .target = "/v1.55/containers/job/export", .response = archive },
        .{
            .method = .GET,
            .target = "/v1.55/containers/job/export",
            .response = archive[0 .. archive.len - 512],
        },
    };
    var engine = try io.concurrent(serveTransfers, .{ io, &listener, &requests });
    defer engine.cancel(io) catch {};

    const ClientPool = @import("../../../features/docker/client_pool.zig").ClientPool;
    const gpa = std.testing.allocator;
    var service: Service = .{ .allocator = gpa, .pool = try ClientPool.init(gpa, io, .{
        .tcp = .{ .host = "127.0.0.1", .port = listener.socket.address.getPort() },
        .pool_size = 1,
    }) };
    defer service.deinit();

    var create = httpz.testing.init(.{});
    defer create.deinit();
    create.header("content-type", "application/json");
    create.json(.{ .kind = "image_archive", .size_bytes = archive.len });
    try createService(&service, create.req, create.res);
    try create.expectStatus(201);
    const response = try std.json.parseFromSlice(struct {
        id: []const u8,
        chunk_bytes_max: usize,
        expires_in_seconds: u32,
    }, gpa, try create.getBody(), .{ .allocate = .alloc_always });
    defer response.deinit();
    const id = response.value.id;
    try std.testing.expectEqual(transfers.chunk_bytes_max, response.value.chunk_bytes_max);
    try std.testing.expectEqual(transfers.expiry_seconds, response.value.expires_in_seconds);

    {
        var complete = httpz.testing.init(.{});
        defer complete.deinit();
        complete.param("id", id);
        try completeService(&service, complete.req, complete.res);
        try complete.expectStatus(409);
    }
    {
        var append = httpz.testing.init(.{});
        defer append.deinit();
        append.param("id", id);
        append.query("offset", "1");
        append.header("content-type", "application/octet-stream");
        append.body(archive);
        try appendService(&service, append.req, append.res);
        try append.expectStatus(409);
    }
    {
        var append = httpz.testing.init(.{});
        defer append.deinit();
        append.param("id", id);
        append.query("offset", "0");
        append.header("content-type", "application/x-tar");
        append.body(archive);
        try appendService(&service, append.req, append.res);
        try append.expectStatus(200);
        try append.expectJson(.{ .received_bytes = archive.len });
    }
    {
        var complete = httpz.testing.init(.{});
        defer complete.deinit();
        complete.param("id", id);
        try completeService(&service, complete.req, complete.res);
        try complete.expectStatus(204);
    }
    {
        var cancel = httpz.testing.init(.{});
        defer cancel.deinit();
        cancel.param("id", id);
        try cancelService(&service, cancel.req, cancel.res);
        try cancel.expectStatus(404);
    }
    {
        var exported = httpz.testing.init(.{});
        defer exported.deinit();
        exported.param("id", "job");
        try exportService(&service, exported.req, exported.res);
        try exported.expectStatus(200);
        try exported.expectHeader("Content-Disposition", "attachment; filename=\"container-archive.tar\"");
        try exported.expectHeader("Cache-Control", "no-store");
        try exported.expectBody(archive);
    }
    {
        var truncated = httpz.testing.init(.{});
        defer truncated.deinit();
        truncated.param("id", "job");
        try exportService(&service, truncated.req, truncated.res);
        try truncated.expectStatus(502);
        try truncated.expectJson(.{
            .@"error" = .{
                .code = "docker_filesystem_invalid_archive",
                .message = "Docker returned an invalid or incomplete archive.",
            },
        });
    }
    try engine.await(io);
}
