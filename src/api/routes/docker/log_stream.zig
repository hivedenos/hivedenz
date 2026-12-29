const std = @import("std");
const dockerz = @import("dockerz");
const httpz = @import("httpz");
const App = @import("../../../app.zig").App;
const ClientPool = @import("../../../features/docker/client_pool.zig").ClientPool;
const http = @import("http.zig");

const session_seconds = 60;
const session_bytes = 2 * 1024 * 1024;
const chunk_bytes = 2048;

pub fn handle(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    const id = try http.pathParam(req, "id");
    const service = &app.docker;
    const pool = if (service.log_pool) |*pool| pool else return error.DockerDisabled;
    if (!service.log_slot.tryLock()) return error.DockerLogStreamBusy;
    defer service.log_slot.unlock(pool.io);

    // Keep ownership with httpz so shutdown can interrupt the client socket.
    // SSE without Content-Length ends when httpz closes the connection.
    try res.conn.blockingMode();
    res.conn.handover = .close;
    res.keepalive = false;
    res.content_type = .EVENTS;
    res.header("X-Accel-Buffering", "no");
    res.header("X-Content-Type-Options", "nosniff");
    res.written = true;
    res.writeHeader() catch return;

    run(pool, res.conn.stream, id) catch |err| {
        std.log.warn("Docker live log session ended: {s}", .{@errorName(err)});
    };
}

fn run(pool: *ClientPool, stream: std.Io.net.Stream, id: []const u8) !void {
    const Result = union(enum) { logs: void, client: void, deadline: std.Io.Cancelable!void };
    const io = pool.io;
    var results: [3]Result = undefined;
    var select: std.Io.Select(Result) = .init(io, &results);
    defer select.cancelDiscard();
    try select.concurrent(.client, waitForClientClose, .{ io, stream });
    try select.concurrent(.deadline, std.Io.sleep, .{ io, .fromSeconds(session_seconds), .awake });
    try select.concurrent(.logs, pumpLogs, .{ pool, stream, id });
    _ = try select.await();
}

fn waitForClientClose(io: std.Io, stream: std.Io.net.Stream) void {
    // This connection cannot carry another HTTP request after SSE starts.
    var byte: [1]u8 = undefined;
    var slices: [1][]u8 = .{&byte};
    _ = stream.read(io, &slices) catch return;
}

fn pumpLogs(pool: *ClientPool, stream: std.Io.net.Stream, id: []const u8) void {
    var send_buffer: [3072]u8 = undefined;
    var writer = stream.writer(pool.io, &send_buffer);
    var wire: Wire = .{ .writer = &writer.interface };
    var stdout_bytes: [chunk_bytes]u8 = undefined;
    var stderr_bytes: [chunk_bytes]u8 = undefined;
    var stdout: Channel = .init(&wire, .stdout, &stdout_bytes);
    var stderr: Channel = .init(&wire, .stderr, &stderr_bytes);

    var lease = pool.acquire(null) catch {
        wire.end("engine-error") catch {};
        return;
    };
    defer lease.release();
    var diagnostic: dockerz.engine.RequestDiagnostic = .{};
    defer diagnostic.deinit();
    lease.client.requestScope(&diagnostic).containers().logs(id, .{
        .follow = true,
        .timestamps = true,
        .tail = 100,
        .timeout = .{ .duration = .{ .raw = .fromSeconds(4), .clock = .awake } },
    }, .{ .stdout = &stdout.writer, .stderr = &stderr.writer }) catch |err| {
        if (err == error.WriteFailed) {
            if (wire.remaining == 0) wire.end("limit") catch {};
        } else if (lease.captureScopedError(err, &diagnostic, null) == error.DockerNotFound) {
            wire.end("not-found") catch {};
        } else {
            wire.end("engine-error") catch {};
        }
        return;
    };
    wire.end("eof") catch {};
}

const Output = enum { stdout, stderr };

const Wire = struct {
    writer: *std.Io.Writer,
    remaining: usize = session_bytes,

    fn send(self: *Wire, output: Output, bytes: []const u8) std.Io.Writer.Error!void {
        const payload = bytes[0..@min(bytes.len, self.remaining)];
        if (payload.len == 0) return;
        const encoder = std.base64.standard.Encoder;
        var encoded: [encoder.calcSize(chunk_bytes)]u8 = undefined;
        try self.writer.print("event: {s}\ndata: {s}\n\n", .{
            @tagName(output), encoder.encode(&encoded, payload),
        });
        try self.writer.flush();
        self.remaining -= payload.len;
        if (self.remaining == 0) return error.WriteFailed;
    }

    fn end(self: *Wire, reason: []const u8) std.Io.Writer.Error!void {
        try self.writer.print("event: end\ndata: {s}\n\n", .{reason});
        try self.writer.flush();
    }
};

const Channel = struct {
    wire: *Wire,
    output: Output,
    writer: std.Io.Writer,

    fn init(wire: *Wire, output: Output, buffer: *[chunk_bytes]u8) Channel {
        return .{
            .wire = wire,
            .output = output,
            .writer = .{ .buffer = buffer, .vtable = &.{ .drain = drain, .flush = flush } },
        };
    }

    fn flush(w: *std.Io.Writer) std.Io.Writer.Error!void {
        const self: *Channel = @fieldParentPtr("writer", w);
        const bytes = w.buffered();
        _ = w.consumeAll();
        try self.wire.send(self.output, bytes);
    }

    fn drain(w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
        try flush(w);
        const self: *Channel = @fieldParentPtr("writer", w);
        for (data, 0..) |part, index| {
            if (part.len == 0 or (index == data.len - 1 and splat == 0)) continue;
            const bytes = part[0..@min(part.len, chunk_bytes)];
            try self.wire.send(self.output, bytes);
            return bytes.len;
        }
        return 0;
    }
};

test "live log events preserve binary channels and stop at the byte limit" {
    var output: [256]u8 = undefined;
    var destination: std.Io.Writer = .fixed(&output);
    var wire: Wire = .{ .writer = &destination, .remaining = 5 };
    var stdout_bytes: [chunk_bytes]u8 = undefined;
    var stderr_bytes: [chunk_bytes]u8 = undefined;
    var stdout: Channel = .init(&wire, .stdout, &stdout_bytes);
    var stderr: Channel = .init(&wire, .stderr, &stderr_bytes);
    try stdout.writer.writeAll("\xff\n");
    try stdout.writer.flush();
    try stderr.writer.writeAll("four");
    try std.testing.expectError(error.WriteFailed, stderr.writer.flush());
    try wire.end("limit");
    try std.testing.expectEqualStrings(
        "event: stdout\ndata: /wo=\n\nevent: stderr\ndata: Zm91\n\nevent: end\ndata: limit\n\n",
        destination.buffered(),
    );
}
