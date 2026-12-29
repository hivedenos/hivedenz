const std = @import("std");
const httpz = @import("httpz");
const App = @import("../../../app.zig").App;
const Service = @import("../../../features/docker/service.zig").Service;
const ClientPool = @import("../../../features/docker/client_pool.zig").ClientPool;
const terminal = @import("../../../features/docker/terminal.zig");
const http = @import("http.zig");

const command_max_arguments = 64;
const command_max_bytes = 8192;

const StartBody = struct {
    mode: enum { exec, attach } = .exec,
    command: ?[]const []const u8 = null,
    rows: ?u16 = null,
    columns: ?u16 = null,
    stdin: ?bool = null,

    fn options(self: StartBody) !terminal.Options {
        if (self.mode == .attach) {
            if (self.command != null or self.rows != null or self.columns != null) {
                return error.InvalidRequest;
            }
            return .{ .attach = .{ .stdin = self.stdin orelse false } };
        }
        if (self.stdin != null) return error.InvalidRequest;
        const command: []const []const u8 = self.command orelse &.{"/bin/sh"};
        if (command.len == 0 or command.len > command_max_arguments or command[0].len == 0) {
            return error.InvalidRequest;
        }
        var remaining: usize = command_max_bytes;
        for (command) |argument| {
            if (argument.len > remaining or std.mem.indexOfScalar(u8, argument, 0) != null) {
                return error.InvalidRequest;
            }
            remaining -= argument.len;
        }
        const size = if (self.rows) |rows| size: {
            const columns = self.columns orelse return error.InvalidRequest;
            break :size try dimensions(.{ .rows = rows, .columns = columns });
        } else size: {
            if (self.columns != null) return error.InvalidRequest;
            break :size null;
        };
        return .{ .exec = .{ .command = command, .size = size } };
    }
};

pub fn start(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    return startService(&app.docker, req, res);
}

fn startService(service: *Service, req: *httpz.Request, res: *httpz.Response) !void {
    const id = try http.pathParam(req, "id");
    const options = try (try http.optionalBody(req, StartBody)).options();
    const pool = if (service.terminal_pool) |*pool| pool else return error.DockerDisabled;
    const registry = &service.terminal;
    if (!registry.slot.tryLock()) return error.DockerTerminalBusy;
    defer registry.slot.unlock(pool.io);
    const session = try terminal.newId(pool.io);

    // Keep ownership with httpz and close this connection after the streamed response.
    try res.conn.blockingMode();
    res.conn.handover = .close;
    res.keepalive = false;
    const client = res.conn.stream;
    var opening: terminal.Opening = .{};
    defer opening.deinit();
    if (!try opening.start(pool, registry, client, id, options)) {
        res.written = true;
        return;
    }

    res.content_type = .EVENTS;
    res.header("Cache-Control", "no-store");
    res.header("X-Accel-Buffering", "no");
    res.header("X-Content-Type-Options", "nosniff");
    res.written = true;
    res.writeHeader() catch return;
    opening.run(registry, client, id, session);
}

pub fn input(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    const id = try http.pathParam(req, "id");
    const session = try sessionParam(req);
    const body = try http.requiredBody(req, struct { data: []const u8 });
    var control: terminal.Control = .{ .input = undefined };
    try decodeInput(body.data, &control.input);
    try submit(&app.docker, id, session, &control);
    http.writeNoContent(res);
}

pub fn resize(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    const id = try http.pathParam(req, "id");
    const session = try sessionParam(req);
    const size = try dimensions(try http.requiredBody(req, terminal.Size));
    try submit(&app.docker, id, session, &.{ .resize = size });
    http.writeNoContent(res);
}

pub fn close(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    const id = try http.pathParam(req, "id");
    const session = try sessionParam(req);
    const pool = if (app.docker.terminal_pool) |*pool| pool else return error.DockerDisabled;
    try app.docker.terminal.close(pool.io, id, session);
    http.writeNoContent(res);
}

fn submit(
    service: *Service,
    container: []const u8,
    session: []const u8,
    control: *const terminal.Control,
) !void {
    const pool = if (service.terminal_pool) |*pool| pool else return error.DockerDisabled;
    try service.terminal.submit(pool.io, container, session, control);
}

fn validSession(session: []const u8) bool {
    if (session.len != terminal.session_id_bytes) return false;
    for (session) |byte| switch (byte) {
        '0'...'9', 'a'...'f' => {},
        else => return false,
    };
    return true;
}

fn sessionParam(req: *httpz.Request) ![]const u8 {
    const session = try http.pathParam(req, "session");
    if (!validSession(session)) return error.InvalidRequest;
    return session;
}

fn dimensions(size: terminal.Size) !terminal.Size {
    if (size.rows == 0 or size.columns == 0) return error.InvalidRequest;
    return size;
}

fn decodeInput(data: []const u8, input_bytes: *terminal.Input) !void {
    const decoder = std.base64.standard.Decoder;
    const len = decoder.calcSizeForSlice(data) catch return error.InvalidRequest;
    if (len > terminal.input_max_bytes) return error.InvalidRequest;
    decoder.decode(input_bytes.bytes[0..len], data) catch return error.InvalidRequest;
    input_bytes.len = len;
}

test "terminal start rejects a second lease before starting a response" {
    const io = std.testing.io;
    var service: Service = .{ .allocator = std.testing.allocator };
    defer service.deinit();
    service.terminal_pool = try ClientPool.init(std.testing.allocator, io, .{ .pool_size = 1 });
    try std.testing.expect(service.terminal.slot.tryLock());
    defer service.terminal.slot.unlock(io);

    var wt = httpz.testing.init(.{});
    defer wt.deinit();
    wt.param("id", "job");
    try std.testing.expectError(error.DockerTerminalBusy, startService(&service, wt.req, wt.res));
    try std.testing.expect(!wt.res.written);
}

test "terminal start preserves argv and rejects invalid commands and partial dimensions" {
    try std.testing.expectEqualStrings("/bin/sh", (try (StartBody{}).options()).exec.command[0]);
    const command: []const []const u8 = &.{ "example", "", "a b; \"quoted\"" };
    const options = (try (StartBody{ .command = command, .rows = 24, .columns = 80 }).options()).exec;
    try std.testing.expectEqualStrings(command[2], options.command[2]);
    try std.testing.expectEqualStrings("", options.command[1]);
    try std.testing.expectEqual(terminal.Size{ .rows = 24, .columns = 80 }, options.size.?);
    try std.testing.expectError(error.InvalidRequest, (StartBody{ .command = &.{} }).options());
    try std.testing.expectError(
        error.InvalidRequest,
        (StartBody{ .command = &.{"bad\x00"} }).options(),
    );
    try std.testing.expectError(error.InvalidRequest, (StartBody{ .rows = 24 }).options());
    try std.testing.expectError(error.InvalidRequest, (StartBody{ .columns = 80 }).options());
    try std.testing.expectError(error.InvalidRequest, dimensions(.{ .rows = 0, .columns = 80 }));
}

test "terminal attach defaults to read-only and rejects shell options" {
    try std.testing.expect(!(try (StartBody{ .mode = .attach }).options()).attach.stdin);
    try std.testing.expect((try (StartBody{ .mode = .attach, .stdin = true }).options()).attach.stdin);
    try std.testing.expectError(error.InvalidRequest, (StartBody{ .mode = .attach, .command = &.{"sh"} }).options());
    try std.testing.expectError(error.InvalidRequest, (StartBody{ .mode = .attach, .rows = 24, .columns = 80 }).options());
    try std.testing.expectError(error.InvalidRequest, (StartBody{ .stdin = false }).options());
}

test "terminal input validates decoded size and padded base64 without changing bytes" {
    var decoded: terminal.Input = undefined;
    try decodeInput("AP8K", &decoded);
    try std.testing.expectEqualStrings("\x00\xff\n", decoded.bytes[0..decoded.len]);
    try std.testing.expectError(error.InvalidRequest, decodeInput("/y==", &decoded));
    try std.testing.expectError(error.InvalidRequest, decodeInput("!!!!", &decoded));
    const encoder = std.base64.standard.Encoder;
    const payload: [terminal.input_max_bytes + 1]u8 = @splat(0xff);
    var encoded: [encoder.calcSize(payload.len)]u8 = undefined;
    try decodeInput(encoder.encode(&encoded, payload[0..terminal.input_max_bytes]), &decoded);
    try std.testing.expectEqual(terminal.input_max_bytes, decoded.len);
    try std.testing.expectError(
        error.InvalidRequest,
        decodeInput(encoder.encode(&encoded, &payload), &decoded),
    );
    try std.testing.expect(validSession("0123456789abcdef0123456789abcdef"));
    try std.testing.expect(!validSession("0123456789abcdef0123456789abcdeF"));
}
