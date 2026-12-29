const std = @import("std");
const dockerz = @import("dockerz");

pub const default_socket_path: [:0]const u8 = "/var/run/docker.sock";
pub const max_pool_size: u8 = 16;
pub const max_message_bytes: usize = 512;
const max_response_body_bytes = 64 * 1024 * 1024;
const max_error_body_bytes = 1024 * 1024;
pub const project_name_limit = 64;
pub const yaml_limit = 192 * 1024;

pub fn validateProject(name: []const u8) !void {
    if (name.len == 0 or name.len > project_name_limit) return error.InvalidRequest;
    if (!std.ascii.isLower(name[0]) and !std.ascii.isDigit(name[0])) return error.InvalidRequest;
    for (name) |byte| {
        if (!std.ascii.isLower(byte) and !std.ascii.isDigit(byte) and byte != '-' and byte != '_') {
            return error.InvalidRequest;
        }
    }
}

pub const DockerzLabels = @FieldType(dockerz.compose.ExecutionOptions, "labels");

pub const TlsConfig = struct {
    ca_cert_path: ?[:0]const u8 = null,
    client_cert_path: ?[:0]const u8 = null,
    client_key_path: ?[:0]const u8 = null,
    insecure_skip_verify: bool = false,
};

pub const TcpConfig = struct {
    host: []const u8,
    port: u16 = 2375,
    tls: ?TlsConfig = null,
};

pub const ComposeLabels = struct {
    managed: []const u8 = "io.dockerz.managed",
    project: []const u8 = "com.docker.compose.project",
    service: []const u8 = "com.docker.compose.service",
    network: []const u8 = "com.docker.compose.network",
    hash: []const u8 = "com.dockerz.config-hash",

    pub fn toDockerz(self: ComposeLabels) DockerzLabels {
        return .{
            .managed = self.managed,
            .project = self.project,
            .service = self.service,
            .network = self.network,
            .hash = self.hash,
        };
    }
};

pub const Config = struct {
    socket_path: ?[:0]const u8 = null,
    tcp: ?TcpConfig = null,
    discover: bool = false,
    host: ?[]const u8 = null,
    context: ?[]const u8 = null,
    docker_config_dir: ?[:0]const u8 = null,
    pool_size: u8 = 4,
    api_version: ?[]const u8 = null,
    response_body_limit: usize = 8 * 1024 * 1024,
    error_body_limit: usize = max_error_body_bytes,
    enable_events: bool = false,
    compose_root: ?[:0]const u8 = null,
    compose_labels: ComposeLabels = .{},

    pub fn effectiveSocketPath(self: Config) [:0]const u8 {
        return self.socket_path orelse default_socket_path;
    }

    pub fn apiVersionPolicy(self: Config) !dockerz.engine.ApiVersionPolicy {
        const input = self.api_version orelse return .negotiate;
        const version = dockerz.engine.Version.parse_version(input) catch return error.InvalidConfiguration;
        if (!dockerz.engine.supported_versions.isSupported(version)) return error.InvalidConfiguration;
        return .{ .exact = version };
    }
};

pub const Error = error{
    DockerDisabled,
    DockerUnavailable,
    DockerTimeout,
    DockerNotFound,
    DockerConflict,
    DockerBadRequest,
    DockerUnauthorized,
    DockerForbidden,
    DockerApiError,
    DockerIncompatible,
};

pub const Diagnostic = struct {
    status: u16,
    code: []const u8,
    message_buf: [max_message_bytes]u8 = undefined,
    message_len: usize = 0,

    pub fn init(status: u16, code: []const u8, raw_message: []const u8) Diagnostic {
        var diag: Diagnostic = .{
            .status = status,
            .code = code,
        };
        const trimmed = std.mem.trim(u8, raw_message, " \t\r\n");
        var len: usize = 0;
        for (trimmed) |byte| {
            if (len >= max_message_bytes) break;
            if (byte == '\r' or byte == '\n' or byte == '\t') {
                diag.message_buf[len] = ' ';
                len += 1;
            } else if (byte >= 0x20 and byte != 0x7f) {
                diag.message_buf[len] = byte;
                len += 1;
            }
        }
        diag.message_len = len;
        return diag;
    }

    pub fn message(self: *const Diagnostic) []const u8 {
        return self.message_buf[0..self.message_len];
    }
};

pub fn validate(config: Config) !void {
    if (config.pool_size == 0 or config.pool_size > max_pool_size) {
        return error.InvalidConfiguration;
    }

    _ = try config.apiVersionPolicy();
    if (config.response_body_limit == 0 or config.response_body_limit > max_response_body_bytes or
        config.error_body_limit == 0 or config.error_body_limit > max_error_body_bytes)
    {
        return error.InvalidConfiguration;
    }

    if (config.socket_path != null and config.tcp != null) {
        return error.InvalidConfiguration;
    }

    if (config.discover and (config.socket_path != null or config.tcp != null)) {
        return error.InvalidConfiguration;
    }
    if (!config.discover and (config.host != null or config.context != null)) {
        return error.InvalidConfiguration;
    }
    if (config.host) |host| {
        if (host.len == 0 or std.mem.indexOfScalar(u8, host, 0) != null) return error.InvalidConfiguration;
    }
    if (config.context) |ctx| {
        if (ctx.len == 0 or std.mem.indexOfScalar(u8, ctx, 0) != null) return error.InvalidConfiguration;
    }
    if (config.docker_config_dir) |dir| try validateAbsolutePath(dir, true);

    if (config.tcp) |tcp| {
        if (tcp.port == 0 or tcp.host.len == 0) return error.InvalidConfiguration;
        std.Io.net.HostName.validate(tcp.host) catch return error.InvalidConfiguration;
        if (tcp.tls) |tls| {
            if (tls.ca_cert_path) |ca| try validateAbsolutePath(ca, false);
            const has_cert = tls.client_cert_path != null;
            const has_key = tls.client_key_path != null;
            if (has_cert != has_key) return error.InvalidConfiguration;
            if (tls.client_cert_path) |cert| try validateAbsolutePath(cert, false);
            if (tls.client_key_path) |key| try validateAbsolutePath(key, false);
        }
    } else {
        try validateAbsolutePath(config.effectiveSocketPath(), false);
    }

    if (config.compose_root) |root| try validateAbsolutePath(root, true);

    try validateComposeLabels(config.compose_labels);
}

fn validateAbsolutePath(path: [:0]const u8, disallow_root: bool) !void {
    if (path.len == 0 or !std.fs.path.isAbsolute(path)) {
        return error.InvalidConfiguration;
    }
    if (disallow_root and std.mem.eql(u8, path, "/")) {
        return error.InvalidConfiguration;
    }
    if (std.mem.indexOfScalar(u8, path, 0) != null) {
        return error.InvalidConfiguration;
    }
}

fn validateComposeLabels(labels: ComposeLabels) !void {
    const keys = [_][]const u8{
        labels.managed,
        labels.project,
        labels.service,
        labels.network,
        labels.hash,
    };
    for (keys, 0..) |key, index| {
        if (key.len == 0 or key.len > 255) return error.InvalidConfiguration;
        for (key) |byte| {
            if (byte <= ' ' or byte > '~') return error.InvalidConfiguration;
        }
        for (keys[0..index]) |previous| {
            if (std.mem.eql(u8, previous, key)) return error.InvalidConfiguration;
        }
    }
}

test "validate accepts default unix config and valid tcp tls config" {
    try validate(.{});
    try validate(.{
        .socket_path = "/run/docker.sock",
        .pool_size = 2,
        .compose_root = "/var/lib/hivedenz/compose",
    });
    try validate(.{
        .tcp = .{
            .host = "docker.internal",
            .port = 2376,
            .tls = .{
                .ca_cert_path = "/etc/hivedenz/docker/ca.pem",
                .client_cert_path = "/etc/hivedenz/docker/cert.pem",
                .client_key_path = "/etc/hivedenz/docker/key.pem",
            },
        },
        .pool_size = 8,
    });
}

test "validate bounds buffered Engine response limits, discovery flags, and version pins" {
    try validate(.{ .api_version = "1.55", .response_body_limit = 1024, .error_body_limit = 512 });
    try validate(.{ .discover = true, .host = "tcp://127.0.0.1:2375", .docker_config_dir = "/etc/docker" });
    try std.testing.expectError(error.InvalidConfiguration, validate(.{ .discover = true, .socket_path = "/var/run/docker.sock" }));
    try std.testing.expectError(error.InvalidConfiguration, validate(.{ .discover = true, .tcp = .{ .host = "127.0.0.1" } }));
    try std.testing.expectError(error.InvalidConfiguration, validate(.{ .host = "tcp://127.0.0.1:2375" }));
    try std.testing.expectError(error.InvalidConfiguration, validate(.{ .context = "remote" }));
    try std.testing.expectError(error.InvalidConfiguration, validate(.{ .docker_config_dir = "relative" }));
    try std.testing.expectError(error.InvalidConfiguration, validate(.{ .api_version = "v1.55" }));
    try std.testing.expectError(error.InvalidConfiguration, validate(.{ .api_version = "1.0" }));
    try std.testing.expectError(error.InvalidConfiguration, validate(.{ .response_body_limit = max_response_body_bytes + 1 }));
    try std.testing.expectError(error.InvalidConfiguration, validate(.{ .error_body_limit = 0 }));
}

test "validate rejects ambiguous or malformed docker config" {
    try std.testing.expectError(error.InvalidConfiguration, validate(.{
        .socket_path = "/var/run/docker.sock",
        .tcp = .{ .host = "localhost", .port = 2375 },
    }));
    try std.testing.expectError(error.InvalidConfiguration, validate(.{
        .socket_path = "relative/docker.sock",
    }));
    try std.testing.expectError(error.InvalidConfiguration, validate(.{
        .pool_size = 0,
    }));
    try std.testing.expectError(error.InvalidConfiguration, validate(.{
        .pool_size = max_pool_size + 1,
    }));
    try std.testing.expectError(error.InvalidConfiguration, validate(.{
        .tcp = .{ .host = "localhost", .port = 0 },
    }));
    try std.testing.expectError(error.InvalidConfiguration, validate(.{
        .tcp = .{
            .host = "docker.internal",
            .port = 2376,
            .tls = .{ .client_cert_path = "/etc/docker/cert.pem" },
        },
    }));
    try std.testing.expectError(error.InvalidConfiguration, validate(.{
        .compose_root = "/",
    }));
    try std.testing.expectError(error.InvalidConfiguration, validate(.{
        .compose_labels = .{
            .managed = "dup.key",
            .hash = "dup.key",
        },
    }));
    try std.testing.expectError(error.InvalidConfiguration, validate(.{
        .compose_labels = .{
            .managed = "",
        },
    }));
}

test "Diagnostic sanitizes and bounds docker error messages" {
    const diag = Diagnostic.init(409, "docker_conflict", "  name\nin\tuse\x07  ");
    try std.testing.expectEqual(@as(u16, 409), diag.status);
    try std.testing.expectEqualStrings("docker_conflict", diag.code);
    try std.testing.expectEqualStrings("name in use", diag.message());
}
