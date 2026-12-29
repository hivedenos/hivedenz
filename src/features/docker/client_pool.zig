const std = @import("std");
const dockerz = @import("dockerz");
const types = @import("types.zig");

const Client = dockerz.engine.Client;
const TransportConfig = dockerz.engine.TransportConfig;
const DockerzTcp = @FieldType(TransportConfig, "tcp");
const DockerzTls = @typeInfo(@FieldType(DockerzTcp, "tls")).optional.child;

const OwnedTls = struct {
    ca_cert_path: ?[]u8 = null,
    client_cert_path: ?[]u8 = null,
    client_key_path: ?[]u8 = null,
    insecure_skip_verify: bool = false,

    fn init(allocator: std.mem.Allocator, config: types.TlsConfig) !OwnedTls {
        const ca = if (config.ca_cert_path) |p| try allocator.dupe(u8, p) else null;
        errdefer if (ca) |p| allocator.free(p);

        const cert = if (config.client_cert_path) |p| try allocator.dupe(u8, p) else null;
        errdefer if (cert) |p| allocator.free(p);

        const key = if (config.client_key_path) |p| try allocator.dupe(u8, p) else null;
        errdefer if (key) |p| allocator.free(p);

        return .{
            .ca_cert_path = ca,
            .client_cert_path = cert,
            .client_key_path = key,
            .insecure_skip_verify = config.insecure_skip_verify,
        };
    }

    fn deinit(self: *OwnedTls, allocator: std.mem.Allocator) void {
        if (self.ca_cert_path) |p| allocator.free(p);
        if (self.client_cert_path) |p| allocator.free(p);
        if (self.client_key_path) |p| allocator.free(p);
        self.* = undefined;
    }

    fn toDockerz(self: *const OwnedTls) DockerzTls {
        return .{
            .ca = if (self.ca_cert_path) |p| .{ .file = .{ .path = p } } else .system,
            .client_certificate = if (self.client_cert_path) |cert| .{
                .file = .{
                    .cert_path = cert,
                    .key_path = self.client_key_path.?,
                },
            } else null,
            .insecure_skip_verify = self.insecure_skip_verify,
        };
    }
};

const OwnedTransport = union(enum) {
    unix: []u8,
    tcp: struct {
        host: []u8,
        port: u16,
        tls: ?OwnedTls,
    },
    discovered: dockerz.engine.DiscoveredClientConfig,

    fn init(allocator: std.mem.Allocator, io: std.Io, config: types.Config) !OwnedTransport {
        if (config.discover) {
            return .{
                .discovered = try dockerz.engine.discoverClientConfig(allocator, io, .{
                    .host = config.host,
                    .context = config.context,
                    .docker_config_dir = config.docker_config_dir,
                    .default_unix_socket = types.default_socket_path,
                }),
            };
        }
        if (config.tcp) |tcp| {
            const host = try allocator.dupe(u8, tcp.host);
            errdefer allocator.free(host);

            const tls = if (tcp.tls) |t| try OwnedTls.init(allocator, t) else null;
            return .{
                .tcp = .{
                    .host = host,
                    .port = tcp.port,
                    .tls = tls,
                },
            };
        }

        return .{
            .unix = try allocator.dupe(u8, config.effectiveSocketPath()),
        };
    }

    fn deinit(self: *OwnedTransport, allocator: std.mem.Allocator) void {
        switch (self.*) {
            .unix => |path| allocator.free(path),
            .tcp => |*tcp| {
                allocator.free(tcp.host);
                if (tcp.tls) |*tls| tls.deinit(allocator);
            },
            .discovered => |*discovered| discovered.deinit(),
        }
        self.* = undefined;
    }

    fn toDockerz(self: *const OwnedTransport) TransportConfig {
        return switch (self.*) {
            .unix => |path| .{ .unix = path },
            .tcp => |*tcp| .{
                .tcp = .{
                    .host = tcp.host,
                    .port = tcp.port,
                    .tls = if (tcp.tls) |*tls| tls.toDockerz() else null,
                },
            },
            .discovered => |*discovered| discovered.config.transport,
        };
    }

    fn sourceName(self: *const OwnedTransport) []const u8 {
        return switch (self.*) {
            .unix => "explicit_unix",
            .tcp => "explicit_tcp",
            .discovered => |*discovered| @tagName(discovered.source),
        };
    }

    fn contextName(self: *const OwnedTransport) ?[]const u8 {
        return switch (self.*) {
            .discovered => |*discovered| discovered.context_name,
            else => null,
        };
    }
};

const Slot = struct {
    client: ?Client = null,
    in_use: bool = false,
};

pub const ClientPool = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    transport: OwnedTransport,
    api_version: dockerz.engine.ApiVersionPolicy,
    response_body_limit: usize,
    error_body_limit: usize,
    mutex: std.Io.Mutex = .init,
    condition: std.Io.Condition = .init,
    slots: []Slot,

    pub const Lease = struct {
        pool: *ClientPool,
        index: usize,
        client: *Client,
        released: bool = false,

        pub fn release(self: *Lease) void {
            if (self.released) return;
            self.released = true;
            self.pool.releaseSlot(self.index);
        }

        /// Forces re-negotiation on the next acquire unless the version is pinned.
        pub fn invalidate(self: *Lease) void {
            if (self.pool.api_version == .negotiate) self.client.negotiated_version = null;
        }

        /// Maps a failed operation and optionally copies a sanitized diagnostic.
        pub fn captureScopedError(
            self: *Lease,
            err: anyerror,
            diagnostic: ?*const dockerz.engine.RequestDiagnostic,
            out_diag: ?*types.Diagnostic,
        ) types.Error {
            if (if (diagnostic) |request| request.docker_error else null) |last| {
                const status_code: u16 = std.math.cast(u16, @backingInt(last.status)) orelse 502;
                const mapped = mapHttpStatus(status_code);
                if (out_diag) |diag| {
                    const msg = last.message orelse mapped.default_message;
                    diag.* = types.Diagnostic.init(mapped.http_status, mapped.code, msg);
                }
                return mapped.err;
            }

            const mapped = mapClientError(err);
            if (mapped.invalidate_connection) {
                self.invalidate();
            }
            if (out_diag) |diag| {
                diag.* = types.Diagnostic.init(mapped.http_status, mapped.code, mapped.default_message);
            }
            return mapped.err;
        }
    };

    pub fn init(
        allocator: std.mem.Allocator,
        io: std.Io,
        config: types.Config,
    ) !ClientPool {
        try types.validate(config);

        var transport = try OwnedTransport.init(allocator, io, config);
        errdefer transport.deinit(allocator);

        const slots = try allocator.alloc(Slot, config.pool_size);
        @memset(slots, .{});

        return .{
            .allocator = allocator,
            .io = io,
            .transport = transport,
            .api_version = config.apiVersionPolicy() catch unreachable,
            .response_body_limit = config.response_body_limit,
            .error_body_limit = config.error_body_limit,
            .slots = slots,
        };
    }

    pub fn connectionSource(self: *const ClientPool) []const u8 {
        return self.transport.sourceName();
    }

    pub fn contextName(self: *const ClientPool) ?[]const u8 {
        return self.transport.contextName();
    }

    pub fn deinit(self: *ClientPool) void {
        for (self.slots) |*slot| {
            if (slot.client) |*client| {
                client.deinit();
                slot.client = null;
            }
        }
        self.allocator.free(self.slots);
        self.transport.deinit(self.allocator);
        self.* = undefined;
    }

    pub fn acquire(self: *ClientPool, out_diag: ?*types.Diagnostic) !Lease {
        const index = try self.reserveSlot();
        const slot = &self.slots[index];

        if (slot.client == null) {
            slot.client = Client.init(self.allocator, self.io, .{
                .transport = self.transport.toDockerz(),
                .api_version = self.api_version,
                .response_body_limit = self.response_body_limit,
                .error_body_limit = self.error_body_limit,
            }) catch |err| {
                self.releaseSlot(index);
                const mapped = mapClientError(err);
                if (out_diag) |diag| {
                    diag.* = types.Diagnostic.init(mapped.http_status, mapped.code, mapped.default_message);
                }
                return mapped.err;
            };
        }

        var lease: Lease = .{
            .pool = self,
            .index = index,
            .client = &slot.client.?,
        };

        var diagnostic: dockerz.engine.RequestDiagnostic = .{};
        defer diagnostic.deinit();
        lease.client.requestScope(&diagnostic).connect() catch |err| {
            const docker_err = lease.captureScopedError(err, &diagnostic, out_diag);
            lease.invalidate();
            lease.release();
            return docker_err;
        };

        return lease;
    }

    fn reserveSlot(self: *ClientPool) std.Io.Cancelable!usize {
        try self.mutex.lock(self.io);
        defer self.mutex.unlock(self.io);

        while (true) {
            for (self.slots, 0..) |*slot, index| {
                if (!slot.in_use) {
                    slot.in_use = true;
                    return index;
                }
            }
            try self.condition.wait(self.io, &self.mutex);
        }
    }

    fn releaseSlot(self: *ClientPool, index: usize) void {
        self.mutex.lockUncancelable(self.io);
        self.slots[index].in_use = false;
        self.condition.signal(self.io);
        self.mutex.unlock(self.io);
    }
};

const MappedError = struct {
    err: types.Error,
    http_status: u16,
    code: []const u8,
    default_message: []const u8,
    invalidate_connection: bool = false,
};

fn mapHttpStatus(status: u16) MappedError {
    return switch (status) {
        400 => .{
            .err = error.DockerBadRequest,
            .http_status = 400,
            .code = "docker_bad_request",
            .default_message = "Docker rejected the request parameters.",
        },
        401 => .{
            .err = error.DockerUnauthorized,
            .http_status = 502,
            .code = "docker_unauthorized",
            .default_message = "Docker rejected the registry or daemon credentials.",
        },
        403 => .{
            .err = error.DockerForbidden,
            .http_status = 403,
            .code = "docker_forbidden",
            .default_message = "Docker denied the requested operation.",
        },
        404 => .{
            .err = error.DockerNotFound,
            .http_status = 404,
            .code = "docker_not_found",
            .default_message = "Docker resource not found.",
        },
        409 => .{
            .err = error.DockerConflict,
            .http_status = 409,
            .code = "docker_conflict",
            .default_message = "Docker resource state conflict.",
        },
        503 => .{
            .err = error.DockerUnavailable,
            .http_status = 503,
            .code = "docker_unavailable",
            .default_message = "Docker daemon is temporarily unavailable.",
        },
        else => .{
            .err = error.DockerApiError,
            .http_status = 502,
            .code = "docker_api_error",
            .default_message = "Docker daemon returned an unexpected error.",
        },
    };
}

fn mapClientError(err: anyerror) MappedError {
    return switch (err) {
        error.NotFound => mapHttpStatus(404),
        error.Conflict => mapHttpStatus(409),
        error.Timeout => .{
            .err = error.DockerTimeout,
            .http_status = 504,
            .code = "docker_timeout",
            .default_message = "Docker daemon did not respond in time.",
            .invalidate_connection = true,
        },
        error.MissingApiVersion,
        error.UnsupportedApiVersion,
        error.InvalidVersionFormat,
        error.MissingDotDelimiter,
        error.WrongFormat,
        error.WrongMajor,
        error.WrongMinor,
        error.InvalidVersionRange,
        error.NoCompatibleApiVersion,
        error.UnsupportedContentEncoding,
        error.InvalidPingResponse,
        error.ApiVersionNotNegotiated,
        => .{
            .err = error.DockerIncompatible,
            .http_status = 502,
            .code = "docker_incompatible",
            .default_message = "Docker daemon API version or response is incompatible.",
            .invalidate_connection = true,
        },
        error.UnexpectedHttpStatus,
        error.EmptyResponseBody,
        error.ResponseTooLarge,
        => .{
            .err = error.DockerApiError,
            .http_status = 502,
            .code = "docker_api_error",
            .default_message = "Docker daemon returned an unexpected error.",
        },
        else => .{
            .err = error.DockerUnavailable,
            .http_status = 503,
            .code = "docker_unavailable",
            .default_message = "Docker daemon is unreachable.",
            .invalidate_connection = true,
        },
    };
}

const MockResponse = struct {
    expected_target: []const u8,
    status: std.http.Status = .ok,
    body: []const u8,
};

fn runMockDocker(io: std.Io, listener: *std.Io.net.Server, responses: []const MockResponse) !void {
    for (responses) |expected| {
        const stream = try listener.accept(io);
        defer stream.close(io);

        var in_buf: [4096]u8 = undefined;
        var out_buf: [2048]u8 = undefined;
        var reader = stream.reader(io, &in_buf);
        var writer = stream.writer(io, &out_buf);
        var server = std.http.Server.init(&reader.interface, &writer.interface);

        var req = try server.receiveHead();
        try std.testing.expectEqualStrings(expected.expected_target, req.head.target);
        try req.respond(expected.body, .{ .status = expected.status, .keep_alive = false });
    }
}

test "ClientPool keeps an exact API version after invalidation without negotiating" {
    const io = std.testing.io;
    const addr: std.Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var listener = try addr.listen(io, .{ .reuse_address = true });
    defer listener.deinit(io);
    const responses = [_]MockResponse{.{
        .expected_target = "/v1.44/containers/json",
        .body = "[]",
    }};
    const thread = try std.Thread.spawn(.{}, runMockDocker, .{ io, &listener, &responses });
    defer thread.join();

    var pool = try ClientPool.init(std.testing.allocator, io, .{
        .tcp = .{ .host = "127.0.0.1", .port = listener.socket.address.getPort() },
        .pool_size = 1,
        .api_version = "1.44",
    });
    defer pool.deinit();

    {
        var lease = try pool.acquire(null);
        defer lease.release();
        lease.invalidate();
    }

    var lease = try pool.acquire(null);
    defer lease.release();
    const listed = try lease.client.containers().list(.{});
    defer listed.deinit();
    try std.testing.expectEqual(0, listed.value.len);
}

test "ClientPool lazily negotiates version and captures request diagnostics" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    const addr: std.Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var listener = try addr.listen(io, .{ .reuse_address = true });
    defer listener.deinit(io);

    const responses = [_]MockResponse{
        .{
            .expected_target = "/version",
            .body = "{\"ApiVersion\":\"1.55\",\"MinAPIVersion\":\"1.44\"}",
        },
        .{
            .expected_target = "/_ping",
            .body = "OK",
        },
        .{
            .expected_target = "/v1.55/containers/missing/json",
            .status = .not_found,
            .body = "{\"message\":\"No such container: missing\"}",
        },
    };

    const thread = try std.Thread.spawn(.{}, runMockDocker, .{ io, &listener, &responses });
    defer thread.join();

    var pool = try ClientPool.init(allocator, io, .{
        .tcp = .{
            .host = "127.0.0.1",
            .port = listener.socket.address.getPort(),
        },
        .pool_size = 1,
    });
    defer pool.deinit();

    var diag: types.Diagnostic = undefined;
    {
        var lease = try pool.acquire(&diag);
        defer lease.release();

        try lease.client.system().ping();

        var diagnostic: dockerz.engine.RequestDiagnostic = .{};
        defer diagnostic.deinit();
        if (lease.client.requestScope(&diagnostic).containers().get("missing")) |parsed| {
            parsed.deinit();
            return error.ExpectedDockerFailure;
        } else |err| {
            const mapped = lease.captureScopedError(err, &diagnostic, &diag);
            try std.testing.expectEqual(error.DockerNotFound, mapped);
            try std.testing.expectEqual(@as(u16, 404), diag.status);
            try std.testing.expectEqualStrings("docker_not_found", diag.code);
            try std.testing.expectEqualStrings("No such container: missing", diag.message());
        }
    }
}

test "ClientPool supports opt-in Docker discovery, context precedence, and rejects ssh hosts" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash("remote", &digest, .{});
    const hex = std.fmt.bytesToHex(digest, .lower);
    const meta_dir_path = "contexts/meta/" ++ hex;
    try tmp.dir.createDirPath(io, meta_dir_path);
    try tmp.dir.writeFile(io, .{ .sub_path = "config.json", .data = "{\"currentContext\":\"remote\"}" });
    try tmp.dir.writeFile(io, .{
        .sub_path = meta_dir_path ++ "/meta.json",
        .data = "{\"Name\":\"remote\",\"Endpoints\":{\"docker\":{\"Host\":\"tcp://127.0.0.1:2375\"}}}",
    });

    // Relative tmp path converted to real path via dir.realPathFileAlloc.
    const real_dir = try tmp.dir.realPathFileAlloc(io, ".", std.testing.allocator);
    defer std.testing.allocator.free(real_dir);
    const real_dir_z = try std.testing.allocator.dupeSentinel(u8, real_dir, 0);
    defer std.testing.allocator.free(real_dir_z);

    var pool = try ClientPool.init(std.testing.allocator, io, .{
        .discover = true,
        .docker_config_dir = real_dir_z,
        .pool_size = 1,
    });
    defer pool.deinit();
    try std.testing.expectEqualStrings("config_current_context", pool.connectionSource());
    try std.testing.expectEqualStrings("remote", pool.contextName().?);

    try std.testing.expectError(error.UnsupportedDockerHostScheme, ClientPool.init(std.testing.allocator, io, .{
        .discover = true,
        .host = "ssh://user@example.invalid",
        .docker_config_dir = real_dir_z,
        .pool_size = 1,
    }));
}
