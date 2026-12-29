const std = @import("std");
const httpz = @import("httpz");
const App = @import("../../../app.zig").App;
const Service = @import("../../../features/docker/service.zig").Service;
const files = @import("../../../features/docker/files.zig");
const http = @import("http.zig");

const session_seconds = 30;

pub fn list(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    const id = try http.pathParam(req, "id");
    const path = try pathQuery(req, "/");
    const pool = if (app.docker.pool) |*pool| pool else return error.DockerDisabled;
    var diag = http.emptyDiagnostic();
    var listing = files.list(pool, id, path, deadline(pool.io), &diag) catch |err| {
        if (err == error.DockerTimeout or diag.status == 0) return err;
        return http.fail(res, err, &diag);
    };
    defer listing.deinit();
    try http.writeJson(res, 200, .{ .items = listing.entries });
}

pub fn content(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    return download(&app.docker, req, res, .file);
}

pub fn archive(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    return download(&app.docker, req, res, .archive);
}

fn pathQuery(req: *httpz.Request, fallback: ?[]const u8) ![]const u8 {
    const query = req.query() catch return error.InvalidRequest;
    const path = query.get("path") orelse fallback orelse return error.InvalidRequest;
    if (path.len == 0 or path.len > http.max_query_bytes or path[0] != '/') {
        return error.InvalidRequest;
    }
    if (std.mem.findScalar(u8, path, 0) != null or !std.unicode.utf8ValidateSlice(path)) {
        return error.InvalidRequest;
    }
    return path;
}

fn deadline(io: std.Io) std.Io.Timeout {
    const timeout: std.Io.Timeout = .{
        .duration = .{ .raw = .fromSeconds(session_seconds), .clock = .awake },
    };
    return timeout.toDeadline(io);
}

fn download(
    service: *Service,
    req: *httpz.Request,
    res: *httpz.Response,
    kind: files.DownloadKind,
) !void {
    const id = try http.pathParam(req, "id");
    const path = try pathQuery(req, null);
    const pool = if (service.pool) |*pool| pool else return error.DockerDisabled;
    const io = pool.io;
    if (!service.download_slot.tryLock()) return error.DockerDownloadBusy;
    defer service.download_slot.unlock(io);

    const timeout = deadline(io);
    var diag = http.emptyDiagnostic();
    const staged = files.stage(pool, id, path, kind, timeout, &diag) catch |err| {
        if (err == error.DockerTimeout or diag.status == 0) return err;
        return http.fail(res, err, &diag);
    };
    defer staged.close(io);

    _ = try sendDownload(io, res, kind, staged, timeout);
}

pub const Delivery = enum { sent, interrupted, timed_out };

pub fn sendDownload(
    io: std.Io,
    res: *httpz.Response,
    kind: files.DownloadKind,
    staged: files.Download,
    timeout: std.Io.Timeout,
) !Delivery {
    const length = try res.arena.print("{d}", .{staged.size_bytes});
    try res.conn.blockingMode();
    res.conn.handover = .close;
    res.keepalive = false;
    res.status = 200;
    res.content_type = if (kind == .archive) .TAR else .BINARY;
    res.header("Cache-Control", "no-store");
    res.header("X-Content-Type-Options", "nosniff");
    res.header("Content-Length", length);
    res.header("Content-Disposition", switch (kind) {
        .file => "attachment; filename=\"container-file.bin\"",
        .archive => "attachment; filename=\"container-archive.tar\"",
    });

    const stream = res.conn.stream;
    const Result = union(enum) { sent: anyerror!void, deadline: std.Io.Cancelable!void };
    var results: [2]Result = undefined;
    var select: std.Io.Select(Result) = .init(io, &results);
    defer select.cancelDiscard();
    try select.concurrent(.deadline, std.Io.Timeout.sleep, .{ timeout, io });
    try select.concurrent(.sent, writeDownload, .{ io, res, stream, staged });
    return switch (select.await() catch {
        stopWrite(io, stream);
        return .interrupted;
    }) {
        .deadline => timed_out: {
            stopWrite(io, stream);
            break :timed_out .timed_out;
        },
        // After headers start, the close and Content-Length signal an interrupted transfer.
        .sent => |sent| finished: {
            sent catch |err| {
                std.log.debug("Docker filesystem download ended: {s}", .{@errorName(err)});
                break :finished .interrupted;
            };
            break :finished .sent;
        },
    };
}

fn stopWrite(io: std.Io, stream: std.Io.net.Stream) void {
    const previous = io.swapCancelProtection(.blocked);
    defer _ = io.swapCancelProtection(previous);
    // httpz's raw header write uses a synchronous socket call. Interrupt that too,
    // but let httpz retain ownership of closing the connection.
    stream.shutdown(io, .both) catch {};
}

fn writeDownload(
    io: std.Io,
    res: *httpz.Response,
    stream: std.Io.net.Stream,
    staged: files.Download,
) !void {
    res.written = true;
    try res.writeHeader();
    if (staged.size_bytes == 0) return;
    var output: [16 * 1024]u8 = undefined;
    var source = staged.file.reader(io, &.{});
    var destination = stream.writer(io, &output);
    try source.interface.streamExact64(&destination.interface, staged.size_bytes);
    try destination.interface.flush();
}

test "only directory listing defaults the path and undecodable paths are rejected" {
    var wt = httpz.testing.init(.{});
    defer wt.deinit();
    try std.testing.expectEqualStrings("/", try pathQuery(wt.req, "/"));
    try std.testing.expectError(error.InvalidRequest, pathQuery(wt.req, null));
    for ([_][]const u8{ "", "relative", "/bad\x00name", "/bad\xffname" }) |path| {
        var invalid = httpz.testing.init(.{});
        defer invalid.deinit();
        invalid.query("path", path);
        try std.testing.expectError(error.InvalidRequest, pathQuery(invalid.req, "/"));
    }
    var encoded = httpz.testing.init(.{});
    defer encoded.deinit();
    encoded.url("/files?path=%2Fa%20b%2B%26%25%0A");
    try std.testing.expectEqualStrings("/a b+&%\n", try pathQuery(encoded.req, null));
}

test "raw download returns an exact binary body and attachment headers" {
    const io = std.testing.io;
    var directory = std.testing.tmpDir(.{});
    defer directory.cleanup();
    const file = try directory.dir.createFile(io, "download", .{ .read = true });
    defer file.close(io);
    const payload = "\x00\xff\r\n";
    try file.writePositionalAll(io, payload, 0);

    var wt = httpz.testing.init(.{});
    defer wt.deinit();
    const staged: files.Download = .{ .file = file, .size_bytes = payload.len };
    try std.testing.expectEqual(.sent, try sendDownload(io, wt.res, .file, staged, deadline(io)));
    try wt.expectStatus(200);
    try wt.expectHeader("Content-Length", "4");
    try wt.expectHeader("Content-Type", "application/octet-stream");
    try wt.expectHeader("Content-Disposition", "attachment; filename=\"container-file.bin\"");
    try wt.expectHeader("Cache-Control", "no-store");
    try wt.expectHeader("Connection", "Close");
    try wt.expectBody(payload);
}

test "a second download is rejected without waiting for the Docker engine" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    const ClientPool = @import("../../../features/docker/client_pool.zig").ClientPool;
    var service: Service = .{ .allocator = gpa, .pool = try ClientPool.init(gpa, io, .{}) };
    defer service.deinit();
    try std.testing.expect(service.download_slot.tryLock());
    defer service.download_slot.unlock(io);

    var wt = httpz.testing.init(.{});
    defer wt.deinit();
    wt.param("id", "job");
    wt.query("path", "/file");
    try std.testing.expectError(error.DockerDownloadBusy, download(&service, wt.req, wt.res, .file));
}

test "a stalled browser connection is closed at the download deadline" {
    const io = std.testing.io;
    var directory = std.testing.tmpDir(.{});
    defer directory.cleanup();
    const file = try directory.dir.createFile(io, "large", .{ .read = true });
    defer file.close(io);
    const size_bytes = 8 * 1024 * 1024;
    try file.setLength(io, size_bytes);

    const address: std.Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var listener = try address.listen(io, .{});
    defer listener.deinit(io);
    const browser = try listener.socket.address.connect(io, .{ .mode = .stream });
    defer browser.close(io);
    const server = try listener.accept(io);
    defer server.close(io);
    var wt = httpz.testing.init(.{});
    defer wt.deinit();
    wt.res.conn.stream = server;
    const timeout: std.Io.Timeout = .{
        .duration = .{ .raw = .fromMilliseconds(100), .clock = .awake },
    };
    const staged: files.Download = .{ .file = file, .size_bytes = size_bytes };
    try std.testing.expectEqual(.timed_out, try sendDownload(io, wt.res, .archive, staged, timeout));
    // Keep the server descriptor open: only the deadline's shutdown can produce EOF.
    var buffer: [4096]u8 = undefined;
    var reader = browser.reader(io, &buffer);
    const bytes_received = try reader.interface.discardRemaining();
    try std.testing.expect(bytes_received < size_bytes);
}
