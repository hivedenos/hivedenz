//! SnapRAID Daemon 2.2 and 2.3. The origin belongs to a validated local slot, never to a request.
const std = @import("std");
const c = @import("linux_libc");
const linux = std.os.linux;
const t = @import("types.zig");
const Allocator = std.mem.Allocator;
const Value = std.json.Value;

const response_limit = 2 * 1024 * 1024;
const credentials_limit = 1024;
var in_flight = std.atomic.Value(u32).init(0);

const Endpoint = enum {
    state,
    array,
    disks,
    tasks,
    activity,
    config,
    system,
    schedule,
    maintenance,
    refresh,
    undelete,
    heal,

    fn parse(method: std.http.Method, path: []const u8) !Endpoint {
        var parts = std.mem.splitScalar(u8, path, '?');
        const name = parts.first();
        const paths = std.StaticStringMap(Endpoint).initComptime(.{
            .{ "/v1/state", .state },
            .{ "/v1/array", .array },
            .{ "/v2/disks", .disks },
            .{ "/v1/tasks", .tasks },
            .{ "/v1/activity", .activity },
            .{ "/v2/config", .config },
            .{ "/v1/system", .system },
            .{ "/v1/schedule", .schedule },
            .{ "/v1/maintenance", .maintenance },
            .{ "/v1/refresh", .refresh },
            .{ "/v1/undelete", .undelete },
            .{ "/v1/heal", .heal },
        });
        const endpoint = paths.get(name) orelse return error.SnapraidUnsupported;
        const allowed = switch (endpoint) {
            .config => method == .GET or method == .PATCH,
            .schedule, .maintenance, .refresh, .undelete, .heal => method == .POST,
            else => method == .GET,
        };
        if (!allowed) return error.SnapraidUnsupported;
        if (parts.next()) |query| {
            if (parts.next() != null or query.len > 80) return error.InvalidRequest;
            var params = std.mem.splitScalar(u8, query, '&');
            while (params.next()) |param| {
                const key = std.mem.sliceTo(param, '=');
                const valid = switch (endpoint) {
                    .array => same(key, "limit_diffs") or same(key, "limit_fixes"),
                    .tasks => same(key, "limit_history") or same(key, "limit_messages"),
                    .activity => same(key, "limit_messages"),
                    else => false,
                };
                if (!valid or key.len + 1 >= param.len) return error.InvalidRequest;
                for (param[key.len + 1 ..]) |byte| {
                    if (!std.ascii.isDigit(byte)) return error.InvalidRequest;
                }
            }
        }
        return endpoint;
    }
};

fn same(x: []const u8, y: []const u8) bool {
    return std.mem.eql(u8, x, y);
}

/// The opened descriptor, not a prior path lookup, supplies both metadata and bytes.
fn credentials(path: [:0]const u8, buf: *[credentials_limit + 1]u8) ![:0]const u8 {
    const flags: linux.O = .{ .CLOEXEC = true, .NONBLOCK = true, .NOCTTY = true };
    const how: c.struct_open_how = .{
        .flags = @as(u32, @bitCast(flags)),
        .resolve = c.RESOLVE_NO_SYMLINKS,
    };
    const result = linux.syscall4(
        .openat2,
        @as(u32, @bitCast(@as(i32, linux.AT.FDCWD))),
        @intFromPtr(path.ptr),
        @intFromPtr(&how),
        @sizeOf(c.struct_open_how),
    );
    if (linux.errno(result) != .SUCCESS) return error.SnapraidAuth;
    const fd: linux.fd_t = @intCast(result);
    defer _ = linux.close(fd);
    var stat: linux.Statx = undefined;
    const rc = linux.statx(fd, "", linux.AT.EMPTY_PATH, .{
        .TYPE = true,
        .MODE = true,
        .UID = true,
        .NLINK = true,
        .SIZE = true,
    }, &stat);
    if (linux.errno(rc) != .SUCCESS or !stat.mask.TYPE or !stat.mask.MODE or
        !stat.mask.UID or !stat.mask.NLINK or !stat.mask.SIZE or stat.nlink != 1 or
        stat.mode & linux.S.IFMT != linux.S.IFREG or stat.mode & 0o077 != 0 or
        (stat.uid != 0 and stat.uid != linux.geteuid()) or stat.size > credentials_limit)
        return error.SnapraidAuth;
    const n = linux.read(fd, buf, buf.len);
    if (n != stat.size) return error.SnapraidAuth;
    const line = std.mem.trimEnd(u8, buf[0..n], "\r\n");
    const colon = std.mem.indexOfScalar(u8, line, ':') orelse return error.SnapraidAuth;
    if (colon == 0 or colon + 1 == line.len) return error.SnapraidAuth;
    for (line) |byte| if (std.ascii.isControl(byte)) return error.SnapraidAuth;
    buf[line.len] = 0;
    return buf[0..line.len :0];
}

const Response = struct {
    bytes: std.ArrayList(u8) = .empty,
    oom: bool = false,

    fn receive(ptr: [*]const u8, size: usize, count: usize, self: *Response) callconv(.c) usize {
        const n = size * count;
        if (n > response_limit - self.bytes.items.len) return 0;
        self.bytes.appendSlice(std.heap.c_allocator, ptr[0..n]) catch {
            self.oom = true;
            return 0;
        };
        return n;
    }
};

fn option(handle: *c.CURL, key: c.CURLoption, value: anytype) !void {
    if (c.curl_easy_setopt(handle, key, value) != c.CURLE_OK) return error.SnapraidIncompatible;
}

/// One fresh handle per transfer: no inherited proxy, cookies, redirect, or stale-connection
/// retries. libcurl enforces a wall-clock deadline across connect, TLS and streaming reads.
pub fn request(
    a: Allocator,
    io: std.Io,
    slot: t.Slot,
    method: std.http.Method,
    path: []const u8,
    body: ?[]const u8,
) !Value {
    const endpoint = try Endpoint.parse(method, path);
    const previous = in_flight.fetchAdd(1, .monotonic);
    defer _ = in_flight.fetchSub(1, .monotonic);
    if (previous >= 8) return error.SnapraidBusy;
    const url = try a.printSentinel("{s}/snapraid{s}", .{ slot.origin, path }, 0);
    var secret: [credentials_limit + 1]u8 = undefined;
    defer std.crypto.secureZero(u8, &secret);
    var response: Response = .{};
    defer response.bytes.deinit(std.heap.c_allocator);
    const headers = if (method == .GET) null else c.curl_slist_append(null, "Content-Type: application/json") orelse return error.OutOfMemory;
    defer c.curl_slist_free_all(headers);
    const handle = c.curl_easy_init() orelse return error.SnapraidUnreachable;
    defer c.curl_easy_cleanup(handle);
    try option(handle, c.CURLOPT_URL, url.ptr);
    try option(handle, c.CURLOPT_PROXY, @as([*:0]const u8, ""));
    try option(handle, c.CURLOPT_NOSIGNAL, @as(c_long, 1));
    try option(handle, c.CURLOPT_HTTP_VERSION, @as(c_long, c.CURL_HTTP_VERSION_1_1));
    try option(handle, c.CURLOPT_CONNECTTIMEOUT_MS, @as(c_long, 1000));
    try option(handle, c.CURLOPT_TIMEOUT_MS, @as(c_long, 3000));
    try option(handle, c.CURLOPT_MAXFILESIZE, @as(c_long, response_limit));
    try option(handle, c.CURLOPT_WRITEFUNCTION, &Response.receive);
    try option(handle, c.CURLOPT_WRITEDATA, &response);
    if (slot.credentials_file) |file| {
        const auth = try credentials(file, &secret);
        try option(handle, c.CURLOPT_USERPWD, auth.ptr);
    }
    if (method != .GET) {
        const data = body orelse "{}";
        try option(handle, c.CURLOPT_HTTPHEADER, headers);
        try option(handle, c.CURLOPT_CUSTOMREQUEST, @tagName(method).ptr);
        try option(handle, c.CURLOPT_POSTFIELDSIZE, @as(c_long, @intCast(data.len)));
        try option(handle, c.CURLOPT_POSTFIELDS, data.ptr);
    }
    var result = c.curl_easy_perform(handle);
    // snapraidd 2.2 invalidates its Basic-auth cache on PATCH, including
    // edits by another client. Honor one bounded Retry-After on reads only.
    if (method == .GET and result == c.CURLE_OK) {
        var code: c_long = 0;
        var delay: c.curl_off_t = 0;
        if (c.curl_easy_getinfo(handle, c.CURLINFO_RESPONSE_CODE, &code) == c.CURLE_OK and code == 429 and
            c.curl_easy_getinfo(handle, c.CURLINFO_RETRY_AFTER, &delay) == c.CURLE_OK and delay > 0 and delay <= 5)
        {
            try io.sleep(.fromSeconds(@intCast(delay)), .awake);
            response.bytes.clearRetainingCapacity();
            result = c.curl_easy_perform(handle);
        }
    }
    if (result != c.CURLE_OK) {
        var sent: c_long = 0;
        if (method != .GET and (c.curl_easy_getinfo(handle, c.CURLINFO_REQUEST_SIZE, &sent) !=
            c.CURLE_OK or sent != 0)) return error.SnapraidOutcomeUnknown;
        if (response.oom) return error.OutOfMemory;
        return switch (result) {
            c.CURLE_OPERATION_TIMEDOUT => error.SnapraidTimeout,
            c.CURLE_WRITE_ERROR, c.CURLE_FILESIZE_EXCEEDED => error.SnapraidIncompatible,
            else => error.SnapraidUnreachable,
        };
    }
    var status: c_long = 0;
    if (c.curl_easy_getinfo(handle, c.CURLINFO_RESPONSE_CODE, &status) != c.CURLE_OK)
        return if (method == .GET) error.SnapraidIncompatible else error.SnapraidOutcomeUnknown;
    return decode(a, slot, method, endpoint, status, response.bytes.items);
}

/// The DOM parser is iterative but the downstream JSON writer recurses. Bound both nesting
/// and expansion of tiny input tokens into full DOM nodes before allocating the tree.
fn parse(a: Allocator, bytes: []const u8) !Value {
    var scanner = std.json.Scanner.initCompleteInput(a, bytes);
    defer scanner.deinit();
    var depth: usize = 0;
    for (0..100_000) |_| {
        switch (try scanner.next()) {
            .object_begin, .array_begin => {
                depth += 1;
                if (depth > 20) return error.SnapraidIncompatible;
            },
            .object_end, .array_end => depth -= 1,
            .end_of_document => break,
            else => {},
        }
    } else return error.SnapraidIncompatible;
    const root = try std.json.parseFromSliceLeaky(Value, a, bytes, .{});
    if (root != .object) return error.SnapraidIncompatible;
    return root;
}

pub fn field(obj: Value, key: []const u8, kind: std.meta.Tag(Value)) !Value {
    if (obj != .object) return error.SnapraidIncompatible;
    const value = obj.object.get(key) orelse return error.SnapraidIncompatible;
    if (value != kind) return error.SnapraidIncompatible;
    return value;
}

fn checkHealth(obj: Value) !void {
    const health = (try field(obj, "health", .string)).string;
    for ([_][]const u8{ "passed", "corrupt", "degraded", "prefail", "failing", "pending" }) |v| {
        if (same(v, health)) return;
    }
    return error.SnapraidIncompatible;
}

fn checkTask(task: Value) !void {
    _ = try field(task, "number", .integer);
    _ = try field(task, "command", .string);
    _ = try field(task, "status", .string);
    _ = try field(task, "messages", .array);
    try checkHealth(task);
}

fn decode(
    a: Allocator,
    slot: t.Slot,
    method: std.http.Method,
    endpoint: Endpoint,
    status: c_long,
    bytes: []const u8,
) !Value {
    switch (status) {
        401, 403 => return error.SnapraidAuth,
        409, 423 => return error.SnapraidConflict,
        429 => return error.SnapraidBusy,
        204 => if (endpoint == .activity) return .null,
        500...599 => return if (method == .GET) error.SnapraidUnreachable else error.SnapraidOutcomeUnknown,
        else => {},
    }
    const expected: c_long = if (method == .POST) 202 else 200;
    if (status != expected) {
        if (method != .GET and status >= 200 and status < 300) return error.SnapraidOutcomeUnknown;
        return error.SnapraidIncompatible;
    }
    const obj = parse(a, bytes) catch |err| {
        if (method != .GET) return error.SnapraidOutcomeUnknown;
        return if (err == error.OutOfMemory) error.OutOfMemory else error.SnapraidIncompatible;
    };
    if (method != .GET) {
        const ok = field(obj, "success", .bool) catch return error.SnapraidOutcomeUnknown;
        if (!ok.bool) return error.SnapraidConflict;
        return obj;
    }
    switch (endpoint) {
        .state => {
            try checkHealth(obj);
            const pulse = try field(obj, "pulse", .object);
            for ([_][]const u8{ "array", "tasks", "disks", "config" }) |key| {
                _ = try field(pulse, key, .integer);
            }
        },
        .array => {
            const version = (try field(obj, "daemon_version", .string)).string;
            const path = (try field(obj, "engine_conf", .string)).string;
            // Both releases publish the same REST contract. Keep unknown versions fail-closed.
            if (!same(version, "2.2") and !same(version, "2.3")) return error.SnapraidIncompatible;
            if (!same(path, slot.config_path)) return error.SnapraidIncompatible;
            try checkHealth(obj);
        },
        .disks => {
            for ([_][]const u8{ "data_disks", "parity_disks" }) |key| {
                for ((try field(obj, key, .array)).array.items) |disk| {
                    _ = try field(disk, "name", .string);
                    try checkHealth(disk);
                    _ = try field(disk, "devices", .array);
                    for ((try field(disk, "splits", .array)).array.items) |split| {
                        _ = try field(split, "path", .string);
                    }
                }
            }
        },
        .tasks => {
            for ([_][]const u8{ "pending", "active", "history" }) |key| {
                for ((try field(obj, key, .array)).array.items) |task| try checkTask(task);
            }
        },
        .activity => try checkTask(obj),
        .config => {
            _ = try field(obj, "maintenance_schedule", .string);
            _ = try field(obj, "sync_threshold_deletes", .integer);
            _ = try field(obj, "sync_threshold_updates", .integer);
            _ = try field(obj, "scrub_older_than", .integer);
            const percent = obj.object.get("scrub_percentage") orelse return error.SnapraidIncompatible;
            if (percent != .integer and percent != .float) return error.SnapraidIncompatible;
        },
        .system => {},
        else => unreachable,
    }
    return obj;
}

const binding_path = "/v1/array?limit_diffs=0&limit_fixes=0";

pub fn binding(a: Allocator, io: std.Io, slot: t.Slot) !Value {
    return request(a, io, slot, .GET, binding_path, null);
}

/// Failure of one daemon does not make the entire inventory unavailable.
pub fn capability(a: Allocator, io: std.Io, slot: t.Slot) !Value {
    const configured = blk: {
        std.Io.Dir.cwd().access(io, slot.config_path, .{}) catch |err| switch (err) {
            error.FileNotFound => break :blk false,
            else => {},
        };
        break :blk true;
    };
    if (!configured) {
        var result: Value = .{ .object = .empty };
        try result.object.put(a, "id", .{ .string = slot.id });
        try result.object.put(a, "configured", .{ .bool = false });
        try result.object.put(a, "reachable", .{ .bool = false });
        try result.object.put(a, "compatible", .{ .bool = false });
        try result.object.put(a, "health", .null);
        try result.object.put(a, "observed_at", .{ .integer = std.Io.Clock.real.now(io).toSeconds() });
        try result.object.put(a, "stale", .{ .bool = false });
        try result.object.put(a, "error", .null);
        try result.object.put(a, "permitted_operations", .{ .array = std.json.Array.init(a) });
        try result.object.put(a, "recovery_enabled", .{ .bool = false });
        return result;
    }
    var failure: ?anyerror = null;
    const state = request(a, io, slot, .GET, "/v1/state", null) catch |err| blk: {
        if (err == error.OutOfMemory) return err;
        failure = err;
        break :blk Value.null;
    };
    if (state != .null) {
        _ = binding(a, io, slot) catch |err| {
            if (err == error.OutOfMemory) return err;
            failure = err;
        };
    }
    const reachable = state != .null or switch (failure.?) {
        error.SnapraidAuth, error.SnapraidIncompatible, error.SnapraidConflict => true,
        else => false,
    };
    const compatible = failure == null;
    var ops = std.json.Array.init(a);
    if (compatible and slot.allow_jobs) {
        for ([_][]const u8{ "diff", "check", "refresh", "maintenance", "sync", "scrub" }) |op| {
            try ops.append(.{ .string = op });
        }
        if (slot.allow_recovery) {
            try ops.append(.{ .string = "undelete" });
            try ops.append(.{ .string = "heal" });
        }
    }
    if (compatible and slot.allow_settings) try ops.append(.{ .string = "settings" });
    var result: Value = .{ .object = .empty };
    try result.object.put(a, "id", .{ .string = slot.id });
    try result.object.put(a, "configured", .{ .bool = true });
    try result.object.put(a, "reachable", .{ .bool = reachable });
    try result.object.put(a, "compatible", .{ .bool = compatible });
    try result.object.put(a, "health", if (compatible) state.object.get("health").? else .null);
    try result.object.put(a, "observed_at", .{ .integer = std.Io.Clock.real.now(io).toSeconds() });
    try result.object.put(a, "stale", .{ .bool = !compatible });
    try result.object.put(a, "error", if (failure) |err| .{ .string = @errorName(err) } else .null);
    try result.object.put(a, "permitted_operations", .{ .array = ops });
    try result.object.put(a, "recovery_enabled", .{ .bool = compatible and slot.allow_jobs and slot.allow_recovery });
    return result;
}

test "snapraid daemon accepts 2.2 and 2.3 only with the approved array binding" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const slot: t.Slot = .{ .id = "a", .config_path = "/a", .origin = "http://127.0.0.1" };
    const endpoint = try Endpoint.parse(.GET, binding_path);
    for ([_][]const u8{ "2.2", "2.3", "2.4" }) |version| {
        const payload = try std.json.Stringify.valueAlloc(a, .{
            .daemon_version = version,
            .engine_conf = "/a",
            .health = "passed",
        }, .{});
        const result = decode(a, slot, .GET, endpoint, 200, payload);
        if (same(version, "2.4")) {
            try std.testing.expectError(error.SnapraidIncompatible, result);
        } else {
            const array = try result;
            try std.testing.expectEqualStrings(version, array.object.get("daemon_version").?.string);
        }
    }

    const wrong = "{\"daemon_version\":\"2.3\",\"engine_conf\":\"/other\",\"health\":\"passed\"}";
    try std.testing.expectError(error.SnapraidIncompatible, decode(a, slot, .GET, endpoint, 200, wrong));
}

test "snapraid daemon rejects wrong bindings, redirects, malformed payloads and lost acks" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const slot: t.Slot = .{ .id = "a", .config_path = "/a", .origin = "http://127.0.0.1" };
    const endpoint = try Endpoint.parse(.GET, binding_path);
    const wrong = "{\"daemon_version\":\"2.2\",\"engine_conf\":\"/other\",\"health\":\"passed\"}";
    try std.testing.expectError(error.SnapraidIncompatible, decode(a, slot, .GET, endpoint, 200, wrong));
    try std.testing.expectError(error.SnapraidIncompatible, decode(a, slot, .GET, .state, 302, ""));
    try std.testing.expectError(error.SnapraidAuth, decode(a, slot, .GET, .tasks, 401, ""));
    try std.testing.expectError(error.SnapraidIncompatible, decode(a, slot, .GET, .tasks, 200, "{}"));
    try std.testing.expectError(error.SnapraidOutcomeUnknown, decode(a, slot, .POST, .schedule, 202, "{"));
    try std.testing.expectError(error.SnapraidConflict, decode(a, slot, .PATCH, .config, 200, "{\"success\":false}"));
    try std.testing.expect((try decode(a, slot, .GET, .activity, 204, "")) == .null);
    try std.testing.expectError(error.SnapraidUnsupported, Endpoint.parse(.POST, "/v1/stop"));
    try std.testing.expectError(error.InvalidRequest, Endpoint.parse(.GET, "/v1/tasks?limit_history=1#"));
}

test "snapraid daemon sends local Basic credentials once and treats a lost POST as unknown" {
    const io = std.testing.io;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{
        .sub_path = "auth",
        .data = "user:pass\n",
        .flags = .{ .permissions = .fromMode(0o600) },
    });
    const addr: std.Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var server = try addr.listen(io, .{});
    defer server.deinit(io);
    const slot: t.Slot = .{
        .id = "test",
        .origin = try a.print("http://127.0.0.1:{d}", .{server.socket.address.getPort()}),
        .config_path = "/test.conf",
        .credentials_file = try tmp.dir.realPathFileAlloc(io, "auth", a),
    };
    const peer = struct {
        fn accept(listener: *std.Io.net.Server) !void {
            const stream = try listener.accept(std.testing.io);
            defer stream.close(std.testing.io);
            var buffer: [1024]u8 = undefined;
            var reader = stream.reader(std.testing.io, &buffer);
            const r = &reader.interface;
            try std.testing.expectEqualStrings(
                "POST /snapraid/v1/refresh HTTP/1.1\r\n",
                try r.takeDelimiterInclusive('\n'),
            );
            var authorized = false;
            for (0..32) |_| {
                const line = try r.takeDelimiterInclusive('\n');
                if (same(line, "\r\n")) break;
                if (same(line, "Authorization: Basic dXNlcjpwYXNz\r\n")) authorized = true;
            } else return error.TooManyHeaders;
            try std.testing.expect(authorized);
            try std.testing.expectEqualStrings("{}", try r.take(2));
            // Close after receiving the body without sending an acknowledgement.
        }
    };
    var future = try io.concurrent(peer.accept, .{&server});
    errdefer future.cancel(io) catch {};
    try std.testing.expectError(error.SnapraidOutcomeUnknown, request(a, io, slot, .POST, "/v1/refresh", "{}"));
    try future.await(io);
}

test "snapraid oversized and deeply nested daemon responses are rejected" {
    var response: Response = .{};
    try std.testing.expectEqual(0, Response.receive("", 1, response_limit + 1, &response));
    try std.testing.expectError(error.SnapraidIncompatible, parse(std.testing.allocator, "[[[[[[[[[[[[[[[[[[[[["));
}

test "snapraid capability reports unconfigured when config_path is missing" {
    const io = std.testing.io;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const slot: t.Slot = .{
        .id = "default",
        .config_path = "/nonexistent/snapraid/default.conf",
        .origin = "http://127.0.0.1:1",
    };
    const cap = try capability(a, io, slot);
    try std.testing.expectEqualStrings("default", cap.object.get("id").?.string);
    try std.testing.expect(!cap.object.get("configured").?.bool);
    try std.testing.expect(!cap.object.get("reachable").?.bool);
    try std.testing.expect(!cap.object.get("compatible").?.bool);
    try std.testing.expect(!cap.object.get("stale").?.bool);
    try std.testing.expect(cap.object.get("health").? == .null);
    try std.testing.expect(cap.object.get("error").? == .null);
    try std.testing.expectEqual(@as(usize, 0), cap.object.get("permitted_operations").?.array.items.len);
    try std.testing.expect(!cap.object.get("recovery_enabled").?.bool);
}
