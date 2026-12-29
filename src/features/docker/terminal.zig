const std = @import("std");
const engine = @import("dockerz").engine;
const ExecSession = engine.containers.ExecSession;
const AttachSession = engine.containers.AttachSession;
const ClientPool = @import("client_pool.zig").ClientPool;

pub const input_max_bytes = 4096;
pub const session_id_bytes = 32;
const control_capacity = 8;
const output_chunk_bytes = 2048;
const request_timeout: std.Io.Timeout = .{
    .duration = .{ .raw = .fromSeconds(4), .clock = .awake },
};
const startup_seconds = 8;
const runtime_seconds = 15 * 60;
const idle_seconds = 2 * 60;

pub const Size = struct { rows: u16, columns: u16 };
pub const Options = union(enum) {
    exec: struct { command: []const []const u8, size: ?Size },
    attach: struct { stdin: bool },
};
const Mode = enum { exec, attach_read, attach_write };
const Session = union(enum) { exec: ExecSession, attach: AttachSession };
pub const Input = struct {
    bytes: [input_max_bytes]u8 = undefined,
    len: usize,
};
pub const Control = union(enum) {
    input: Input,
    resize: Size,
};

// The streaming handler owns the session. Other handlers may only enqueue a copy
// of a control or signal close, and never retain the borrowed pointer.
pub const Registry = struct {
    slot: std.Io.Mutex = .init,
    shutdown: std.Io.Event = .unset,
    mutex: std.Io.Mutex = .init,
    active: ?*Active = null,

    pub fn submit(
        self: *Registry,
        io: std.Io,
        container: []const u8,
        session: []const u8,
        control: *const Control,
    ) !void {
        try self.mutex.lock(io);
        defer self.mutex.unlock(io);
        const active = try self.lookup(container, session);
        switch (control.*) {
            .input => if (active.mode == .attach_read) return error.InvalidRequest,
            .resize => if (active.mode != .exec) return error.InvalidRequest,
        }
        const entry: *const [1]Control = @ptrCast(control);
        const count = active.controls.put(io, entry, 0) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            error.Closed => unreachable, // The owner cancels the waiter before removal.
        };
        if (count == 0) return error.DockerTerminalQueueFull;
    }

    pub fn close(
        self: *Registry,
        io: std.Io,
        container: []const u8,
        session: []const u8,
    ) !void {
        try self.mutex.lock(io);
        defer self.mutex.unlock(io);
        const active = try self.lookup(container, session);
        active.closed.set(io);
    }

    fn lookup(self: *Registry, container: []const u8, session: []const u8) !*Active {
        const active = self.active orelse return error.DockerTerminalNotFound;
        if (active.closed.isSet() or !std.mem.eql(u8, container, active.container) or
            !std.mem.eql(u8, session, &active.session)) return error.DockerTerminalNotFound;
        return active;
    }

    fn publish(self: *Registry, io: std.Io, active: *Active) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        std.debug.assert(self.active == null);
        self.active = active;
    }

    fn remove(self: *Registry, io: std.Io, active: *Active) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        std.debug.assert(self.active == active);
        self.active = null;
    }
};

const Active = struct {
    container: []const u8,
    session: [session_id_bytes]u8,
    closed: std.Io.Event = .unset,
    last_activity_ns: std.atomic.Value(i64),
    mode: Mode = .exec,
    controls: std.Io.Queue(Control),
    control_buffer: [control_capacity]Control = undefined,

    fn init(
        self: *Active,
        io: std.Io,
        container: []const u8,
        session: [session_id_bytes]u8,
    ) void {
        self.* = .{
            .container = container,
            .session = session,
            .last_activity_ns = .init(nowNs(io)),
            .controls = .init(&self.control_buffer),
        };
    }

    fn touch(self: *Active, io: std.Io) void {
        _ = self.last_activity_ns.fetchMax(nowNs(io), .monotonic);
    }
};

pub fn newId(io: std.Io) ![session_id_bytes]u8 {
    var random: [session_id_bytes / 2]u8 = undefined;
    try io.randomSecure(&random);
    return std.fmt.bytesToHex(random, .lower);
}

// Kept outside the startup task so cancellation cannot discard an acquired lease
// or an already-upgraded connection whose result has not been consumed yet.
pub const Opening = struct {
    lease: ?ClientPool.Lease = null,
    session: ?Session = null,
    deadline_ns: i64 = 0,

    pub fn deinit(self: *Opening) void {
        if (self.session) |*session| switch (session.*) {
            inline else => |*connection| connection.deinit(),
        };
        if (self.lease) |*lease| lease.release();
        self.* = .{};
    }

    pub fn start(
        self: *Opening,
        pool: *ClientPool,
        registry: *Registry,
        client: std.Io.net.Stream,
        container: []const u8,
        options: Options,
    ) !bool {
        const io = pool.io;
        self.deadline_ns = nowNs(io) + runtime_seconds * std.time.ns_per_s;
        const Result = union(enum) {
            startup: anyerror!void,
            client: void,
            shutdown: std.Io.Cancelable!void,
            timer: std.Io.Cancelable!void,
        };
        var results: [4]Result = undefined;
        var select: std.Io.Select(Result) = .init(io, &results);
        defer select.cancelDiscard();
        try select.concurrent(.client, waitForClientClose, .{ io, client });
        try select.concurrent(.shutdown, std.Io.Event.wait, .{ &registry.shutdown, io });
        try select.concurrent(.timer, std.Io.sleep, .{ io, .fromSeconds(startup_seconds), .awake });
        try select.concurrent(.startup, open, .{ self, pool, container, options });
        switch (try select.await()) {
            .startup => |result| try result,
            .client, .shutdown => return false,
            .timer => |result| {
                try result;
                select.cancelDiscard();
                if (self.lease) |*lease| lease.invalidate();
                return error.DockerTimeout;
            },
        }
        return true;
    }

    fn open(self: *Opening, pool: *ClientPool, container: []const u8, options: Options) !void {
        self.lease = try pool.acquire(null);
        const lease = &self.lease.?;
        var diagnostic: engine.RequestDiagnostic = .{};
        defer diagnostic.deinit();
        const containers = lease.client.requestScope(&diagnostic).containers();
        switch (options) {
            .exec => |exec| {
                const exec_session = containers.execInteractive(container, .{
                    .command = exec.command,
                    .timeout = request_timeout,
                }) catch |err| return lease.captureScopedError(err, &diagnostic, null);
                self.session = .{ .exec = exec_session };
                if (exec.size) |size| resize(&self.session.?.exec, size, &diagnostic) catch |err| {
                    return lease.captureScopedError(err, &diagnostic, null);
                };
            },
            .attach => |attach| {
                const attach_session = containers.attach(container, .{ .stdin = attach.stdin }) catch |err|
                    return lease.captureScopedError(err, &diagnostic, null);
                self.session = .{ .attach = attach_session };
            },
        }
    }

    pub fn run(
        self: *Opening,
        registry: *Registry,
        client: std.Io.net.Stream,
        container: []const u8,
        session: [session_id_bytes]u8,
    ) void {
        const lease = &self.lease.?;
        const io = lease.pool.io;
        var active: Active = undefined;
        active.init(io, container, session);
        active.mode = switch (self.session.?) {
            .exec => .exec,
            .attach => |*attach| if (attach.stdin) .attach_write else .attach_read,
        };
        registry.publish(io, &active);
        const end = raceSession(io, registry, &active, &self.session.?, client, self.deadline_ns) catch |err|
            if (err == error.Canceled) End.shutdown else End.engine_error;
        registry.remove(io, &active);
        self.deinit();
        finish(io, &registry.shutdown, client, end);
    }
};

const End = enum {
    eof,
    closed,
    idle,
    timeout,
    engine_error,
    disconnected,
    shutdown,

    fn data(self: End) []const u8 {
        return switch (self) {
            .engine_error => "engine-error",
            else => @tagName(self),
        };
    }
};

fn nowNs(io: std.Io) i64 {
    return @intCast(std.Io.Clock.awake.now(io).nanoseconds);
}

fn waitForClientClose(io: std.Io, client: std.Io.net.Stream) void {
    // SSE is the final response on this connection. It cannot carry pipelined input.
    var byte: [1]u8 = undefined;
    var slices: [1][]u8 = .{&byte};
    _ = client.read(io, &slices) catch return;
}

fn waitLimit(io: std.Io, active: *Active, deadline_ns: i64, idle_ns: i64) !End {
    while (true) {
        const now = nowNs(io);
        const idle_deadline = active.last_activity_ns.load(.monotonic) + idle_ns;
        if (now >= deadline_ns) return .timeout;
        if (now >= idle_deadline) return .idle;
        const remaining = @min(deadline_ns, idle_deadline) - now;
        try io.sleep(.fromNanoseconds(remaining), .awake);
    }
}

fn raceSession(
    io: std.Io,
    registry: *Registry,
    active: *Active,
    session: *Session,
    client: std.Io.net.Stream,
    deadline_ns: i64,
) !End {
    const Result = union(enum) {
        exchange: End,
        client: void,
        shutdown: std.Io.Cancelable!void,
        close: std.Io.Cancelable!void,
        limit: anyerror!End,
    };
    var results: [5]Result = undefined;
    var select: std.Io.Select(Result) = .init(io, &results);
    defer select.cancelDiscard();
    try select.concurrent(.client, waitForClientClose, .{ io, client });
    try select.concurrent(.shutdown, std.Io.Event.wait, .{ &registry.shutdown, io });
    try select.concurrent(.close, std.Io.Event.wait, .{ &active.closed, io });
    try select.concurrent(.limit, waitLimit, .{
        io, active, deadline_ns, idle_seconds * std.time.ns_per_s,
    });
    try select.concurrent(.exchange, exchange, .{ io, active, session, client });
    return switch (try select.await()) {
        .exchange => |end| end,
        .client => .disconnected,
        .shutdown => .shutdown,
        .close => .closed,
        .limit => |limit| try limit,
    };
}

fn exchange(io: std.Io, active: *Active, session: *Session, client: std.Io.net.Stream) End {
    var send_buffer: [3072]u8 = undefined;
    var destination = client.writer(io, &send_buffer);
    const wire = &destination.interface;
    send(wire, "ready", &active.session) catch return .disconnected;

    const result = runPumps(io, active, session, wire) catch return .engine_error;
    if (result != .eof or session.* == .attach) return result;

    // EOF can race the daemon recording the status. Do not invent a status or
    // inspect concurrently with resize; runPumps has already joined that task.
    const code = exitCode(&session.exec, io) catch return .engine_error;
    var digits: [21]u8 = undefined;
    const status = std.fmt.bufPrint(&digits, "{d}", .{code}) catch unreachable;
    send(wire, "exit", status) catch return .disconnected;
    return .eof;
}

fn exitCode(exec: *ExecSession, io: std.Io) !i64 {
    for (0..4) |_| {
        if (exec.exitCode(null)) |code| return code else |err| {
            if (err != error.ExecExitCodeUnavailable) return err;
        }
        try io.sleep(.fromMilliseconds(40), .awake);
    }
    return exec.exitCode(null);
}

fn runPumps(io: std.Io, active: *Active, session: *Session, wire: *std.Io.Writer) !End {
    if (active.mode == .attach_read) return pumpSessionOutput(io, active, session, wire);
    const Result = union(enum) { output: End, controls: anyerror!void };
    var results: [2]Result = undefined;
    var select: std.Io.Select(Result) = .init(io, &results);
    defer select.cancelDiscard();
    try select.concurrent(.controls, pumpControls, .{ io, active, session });
    try select.concurrent(.output, pumpSessionOutput, .{ io, active, session, wire });
    return switch (try select.await()) {
        .output => |end| end,
        .controls => |result| if (result) |_| .closed else |_| .engine_error,
    };
}

fn pumpControls(io: std.Io, active: *Active, session: *Session) !void {
    while (true) {
        const control = try active.controls.getOne(io);
        try io.checkCancel();
        if (active.closed.isSet()) return;
        switch (control) {
            .input => |*input| {
                const writer = switch (session.*) {
                    .exec => |*exec| exec.writer(),
                    .attach => |*attach| attach.writer().?,
                };
                try writer.writeAll(input.bytes[0..input.len]);
                try writer.flush();
            },
            .resize => |size| try resize(&session.exec, size, null),
        }
        active.touch(io);
    }
}

fn resize(exec: *ExecSession, size: Size, diagnostic: ?*engine.RequestDiagnostic) !void {
    try exec.resize(.{ .rows = size.rows, .columns = size.columns, .diagnostic = diagnostic });
}

fn pumpSessionOutput(io: std.Io, active: *Active, session: *Session, wire: *std.Io.Writer) End {
    switch (session.*) {
        .exec => |*exec| return pumpOutput(io, active, exec.reader(), wire),
        .attach => |*attach| {
            if (attach.format == .raw) return pumpOutput(io, active, attach.reader(), wire);
            var buffer: [output_chunk_bytes]u8 = undefined;
            var output: AttachOutput = .{
                .io = io,
                .active = active,
                .wire = wire,
                .writer = .{ .buffer = &buffer, .vtable = &.{ .drain = AttachOutput.drain, .flush = AttachOutput.flush } },
            };
            // A terminal displays both channels, in arrival order, without Docker's frame headers.
            attach.copyOutput(.{ .stdout = &output.writer, .stderr = &output.writer }) catch |err| return switch (err) {
                error.WriteFailed => .disconnected,
                error.Canceled => .shutdown,
                else => .engine_error,
            };
            return .eof;
        },
    }
}

const AttachOutput = struct {
    io: std.Io,
    active: *Active,
    wire: *std.Io.Writer,
    writer: std.Io.Writer,

    fn writeChunk(self: *AttachOutput, bytes: []const u8) std.Io.Writer.Error!void {
        if (bytes.len == 0) return;
        const encoder = std.base64.standard.Encoder;
        var encoded: [encoder.calcSize(output_chunk_bytes)]u8 = undefined;
        try send(self.wire, "output", encoder.encode(&encoded, bytes));
        self.active.touch(self.io);
    }

    fn flush(writer: *std.Io.Writer) std.Io.Writer.Error!void {
        const self: *AttachOutput = @fieldParentPtr("writer", writer);
        try self.writeChunk(writer.buffered());
        _ = writer.consumeAll();
    }

    fn drain(writer: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
        try flush(writer);
        const self: *AttachOutput = @fieldParentPtr("writer", writer);
        for (data, 0..) |part, index| {
            if (part.len == 0 or (index == data.len - 1 and splat == 0)) continue;
            const bytes = part[0..@min(part.len, output_chunk_bytes)];
            try self.writeChunk(bytes);
            return bytes.len;
        }
        return 0;
    }
};

fn pumpOutput(io: std.Io, active: *Active, reader: *std.Io.Reader, wire: *std.Io.Writer) End {
    const encoder = std.base64.standard.Encoder;
    var encoded: [encoder.calcSize(output_chunk_bytes)]u8 = undefined;
    var chunk: [output_chunk_bytes]u8 = undefined;
    while (true) {
        io.checkCancel() catch return .shutdown;
        // Forward bytes already read with the upgrade immediately, without
        // asking the socket to fill the rest of the output buffer.
        const buffered = reader.buffered();
        const bytes = if (buffered.len > 0) buffered[0..@min(buffered.len, chunk.len)] else bytes: {
            var slices: [1][]u8 = .{&chunk};
            const count = reader.readVec(&slices) catch |err| return switch (err) {
                error.EndOfStream => .eof,
                error.ReadFailed => .engine_error,
            };
            if (count == 0) continue;
            break :bytes chunk[0..count];
        };
        send(wire, "output", encoder.encode(&encoded, bytes)) catch return .disconnected;
        if (buffered.len > 0) reader.toss(bytes.len);
        active.touch(io);
    }
}

fn send(wire: *std.Io.Writer, event: []const u8, data: []const u8) !void {
    try wire.print("event: {s}\ndata: {s}\n\n", .{ event, data });
    try wire.flush();
}

fn finish(io: std.Io, shutdown: *std.Io.Event, client: std.Io.net.Stream, end: End) void {
    if (end == .disconnected or end == .shutdown or shutdown.isSet()) return;
    const Result = union(enum) {
        sent: void,
        shutdown: std.Io.Cancelable!void,
        timer: std.Io.Cancelable!void,
    };
    var results: [3]Result = undefined;
    var select: std.Io.Select(Result) = .init(io, &results);
    defer select.cancelDiscard();
    select.concurrent(.shutdown, std.Io.Event.wait, .{ shutdown, io }) catch return;
    select.concurrent(.timer, std.Io.sleep, .{ io, .fromSeconds(1), .awake }) catch return;
    select.concurrent(.sent, sendEnd, .{ io, client, end }) catch return;
    _ = select.await() catch return;
}

fn sendEnd(io: std.Io, client: std.Io.net.Stream, end: End) void {
    var buffer: [128]u8 = undefined;
    var writer = client.writer(io, &buffer);
    send(&writer.interface, "end", end.data()) catch return;
}

test "terminal registry bounds queued controls and scopes them to an active session" {
    const io = std.testing.io;
    var registry: Registry = .{};
    var active: Active = undefined;
    const token = "0123456789abcdef0123456789abcdef";
    active.init(io, "job", token.*);
    registry.publish(io, &active);
    defer registry.remove(io, &active);

    const change: Control = .{ .resize = .{ .rows = 12, .columns = 20 } };
    try std.testing.expectError(
        error.DockerTerminalNotFound,
        registry.submit(io, "other", token, &change),
    );
    try std.testing.expectError(
        error.DockerTerminalNotFound,
        registry.close(io, "job", "0123456789abcdef0123456789abcdee"),
    );
    for (0..control_capacity) |index| {
        var control = change;
        control.resize.rows += @intCast(index);
        try registry.submit(io, "job", token, &control);
    }
    try std.testing.expectError(
        error.DockerTerminalQueueFull,
        registry.submit(io, "job", token, &change),
    );
    const first = try active.controls.getOne(io);
    try std.testing.expectEqual(@as(u16, 12), first.resize.rows);
    try registry.submit(io, "job", token, &change);
    try registry.close(io, "job", token);
    try std.testing.expectError(
        error.DockerTerminalNotFound,
        registry.submit(io, "job", token, &change),
    );
}

const TestCase = enum { exit, close, shutdown, missing, disconnect };

const Fixture = struct {
    behavior: TestCase,
    resizing: std.Io.Event = .unset,

    fn serve(self: *Fixture, io: std.Io, listener: *std.Io.net.Server) !void {
        try fakeReply(io, listener, .{
            .target = "/version",
            .body = "{\"ApiVersion\":\"1.55\",\"MinAPIVersion\":\"1.44\"}",
        });
        if (self.behavior == .missing) {
            try fakeReply(io, listener, .{
                .method = .POST,
                .target = "/v1.55/containers/job/exec",
                .status = .not_found,
                .body = "{\"message\":\"missing\"}",
            });
            return;
        }
        try fakeReply(io, listener, .{
            .method = .POST,
            .target = "/v1.55/containers/job/exec",
            .status = .created,
            .body = "{\"Id\":\"exec-id\"}",
            .request = "{\"Cmd\":[\"cmd\",\"a b;\"],\"AttachStdin\":true," ++
                "\"AttachStdout\":true,\"AttachStderr\":true,\"Tty\":true}",
        });

        {
            const stream = try listener.accept(io);
            defer stream.close(io);
            var input: [4096]u8 = undefined;
            var output: [1024]u8 = undefined;
            var reader = stream.reader(io, &input);
            var writer = stream.writer(io, &output);
            var server = std.http.Server.init(&reader.interface, &writer.interface);
            var request = try server.receiveHead();
            try std.testing.expectEqual(std.http.Method.POST, request.head.method);
            try std.testing.expectEqualStrings("/v1.55/exec/exec-id/start", request.head.target);
            try expectBody(&request, "{\"Detach\":false,\"Tty\":true}");
            try writer.interface.writeAll(
                "HTTP/1.1 101 Switching Protocols\r\nConnection: Upgrade\r\n" ++
                    "Upgrade: tcp\r\n\r\n$ ",
            );
            try writer.interface.flush();

            switch (self.behavior) {
                .exit => {
                    try fakeReply(io, listener, .{
                        .method = .POST,
                        .target = "/v1.55/exec/exec-id/resize?h=24&w=80",
                    });
                    try fakeReply(io, listener, .{
                        .method = .POST,
                        .target = "/v1.55/exec/exec-id/resize?h=31&w=91",
                    });
                    try std.testing.expectEqualStrings("\x00\xff", try reader.interface.take(2));
                    try writer.interface.writeAll("\xff\n");
                    try writer.interface.flush();
                },
                .close, .shutdown => {
                    try self.stallResize(io, listener);
                    try std.testing.expectError(error.EndOfStream, reader.interface.takeByte());
                },
                .disconnect => {
                    try std.testing.expectError(error.EndOfStream, reader.interface.takeByte());
                },
                .missing => unreachable,
            }
        }

        if (self.behavior == .exit) try fakeReply(io, listener, .{
            .target = "/v1.55/exec/exec-id/json",
            .body = "{\"Running\":false,\"ExitCode\":-7}",
        });
    }

    fn stallResize(self: *Fixture, io: std.Io, listener: *std.Io.net.Server) !void {
        const stream = try listener.accept(io);
        defer stream.close(io);
        var input: [4096]u8 = undefined;
        var output: [1024]u8 = undefined;
        var reader = stream.reader(io, &input);
        var writer = stream.writer(io, &output);
        var server = std.http.Server.init(&reader.interface, &writer.interface);
        const request = try server.receiveHead();
        try std.testing.expectEqual(std.http.Method.POST, request.head.method);
        try std.testing.expectEqualStrings(
            "/v1.55/exec/exec-id/resize?h=31&w=91",
            request.head.target,
        );
        self.resizing.set(io);
        try std.testing.expectError(error.EndOfStream, reader.interface.takeByte());
    }
};

const Reply = struct {
    method: std.http.Method = .GET,
    target: []const u8,
    status: std.http.Status = .ok,
    body: []const u8 = "",
    request: ?[]const u8 = null,
};

fn fakeReply(io: std.Io, listener: *std.Io.net.Server, reply: Reply) !void {
    const stream = try listener.accept(io);
    defer stream.close(io);
    var input: [4096]u8 = undefined;
    var output: [1024]u8 = undefined;
    var reader = stream.reader(io, &input);
    var writer = stream.writer(io, &output);
    var server = std.http.Server.init(&reader.interface, &writer.interface);
    var request = try server.receiveHead();
    try std.testing.expectEqual(reply.method, request.head.method);
    try std.testing.expectEqualStrings(reply.target, request.head.target);
    if (reply.request) |body| try expectBody(&request, body);
    try request.respond(reply.body, .{ .status = reply.status, .keep_alive = false });
}

fn expectBody(request: *std.http.Server.Request, expected: []const u8) !void {
    var buffer: [512]u8 = undefined;
    const body = try request.readerExpectContinue(&buffer);
    try std.testing.expectEqualStrings(expected, try body.take(expected.len));
    try std.testing.expectError(error.EndOfStream, body.takeByte());
}

fn exercise(io: std.Io, behavior: TestCase) !void {
    const address: std.Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var engine_listener = try address.listen(io, .{});
    defer engine_listener.deinit(io);
    var listener = try address.listen(io, .{});
    defer listener.deinit(io);

    const browser = try listener.socket.address.connect(io, .{ .mode = .stream });
    var browser_open = true;
    defer if (browser_open) browser.close(io);
    const client = try listener.accept(io);
    defer client.close(io);

    var pool = try ClientPool.init(std.testing.allocator, io, .{
        .tcp = .{ .host = "127.0.0.1", .port = engine_listener.socket.address.getPort() },
        .pool_size = 1,
    });
    defer pool.deinit();

    var fixture: Fixture = .{ .behavior = behavior };
    var server_task = try io.concurrent(Fixture.serve, .{ &fixture, io, &engine_listener });
    defer _ = server_task.cancel(io) catch {};

    var registry: Registry = .{};
    var opening: Opening = .{};
    defer opening.deinit();
    const options: Options = .{ .exec = .{
        .command = &.{ "cmd", "a b;" },
        .size = if (behavior == .exit) .{ .rows = 24, .columns = 80 } else null,
    } };
    if (behavior == .missing) {
        try std.testing.expectError(
            error.DockerNotFound,
            opening.start(&pool, &registry, client, "job", options),
        );
        try server_task.await(io);
        return;
    }
    try std.testing.expect(try opening.start(&pool, &registry, client, "job", options));
    const token = "0123456789abcdef0123456789abcdef";
    var task = try io.concurrent(Opening.run, .{ &opening, &registry, client, "job", token.* });
    defer task.cancel(io);

    var buffer: [128]u8 = undefined;
    var reader = browser.reader(io, &buffer);
    try expectBytes(&reader.interface, "event: ready\ndata: " ++ token ++ "\n\n");
    try expectBytes(&reader.interface, "event: output\ndata: JCA=\n\n");

    switch (behavior) {
        .exit, .close, .shutdown => {
            try registry.submit(io, "job", token, &.{ .resize = .{ .rows = 31, .columns = 91 } });
            if (behavior == .exit) {
                var control: Control = .{ .input = .{ .len = 2 } };
                @memcpy(control.input.bytes[0..2], "\x00\xff");
                try registry.submit(io, "job", token, &control);
                try expectBytes(&reader.interface, "event: output\ndata: /wo=\n\n");
                try expectBytes(&reader.interface, "event: exit\ndata: -7\n\n");
                try expectBytes(&reader.interface, "event: end\ndata: eof\n\n");
            } else {
                try fixture.resizing.wait(io);
                if (behavior == .close) {
                    try registry.close(io, "job", token);
                    try expectBytes(&reader.interface, "event: end\ndata: closed\n\n");
                } else {
                    registry.shutdown.set(io);
                }
            }
        },
        .disconnect => {
            browser.close(io);
            browser_open = false;
        },
        .missing => unreachable,
    }
    task.await(io);
    try server_task.await(io);
    try std.testing.expectError(error.DockerTerminalNotFound, registry.close(io, "job", token));
    var next = try pool.acquire(null);
    next.release();
}

fn expectBytes(reader: *std.Io.Reader, expected: []const u8) !void {
    try std.testing.expectEqualStrings(expected, try reader.take(expected.len));
}

test "terminal exchanges prompt and binary input, preserves signed status, and joins on stop" {
    const io = std.testing.io;
    for ([_]TestCase{ .exit, .close, .shutdown, .missing, .disconnect }) |behavior| {
        const Result = union(enum) { scenario: anyerror!void, timer: std.Io.Cancelable!void };
        var results: [2]Result = undefined;
        var select: std.Io.Select(Result) = .init(io, &results);
        defer select.cancelDiscard();
        try select.concurrent(.timer, std.Io.sleep, .{ io, .fromSeconds(3), .awake });
        try select.concurrent(.scenario, exercise, .{ io, behavior });
        switch (try select.await()) {
            .scenario => |result| try result,
            .timer => return error.TerminalTestTimedOut,
        }
    }
}

test "terminal idle can expire independently of the absolute deadline" {
    const io = std.testing.io;
    const start = nowNs(io);
    var active: Active = undefined;
    active.init(io, "job", @splat('1'));
    try std.testing.expectEqual(End.idle, try waitLimit(io, &active, start + std.time.ns_per_s, 0));
    try std.testing.expectEqual(End.timeout, try waitLimit(io, &active, start, std.time.ns_per_s));
}
