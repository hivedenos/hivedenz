const std = @import("std");
const types = @import("features/storage/types.zig");
const snapraid = @import("features/storage/snapraid/types.zig");
const docker = @import("features/docker/types.zig");
const external = @import("platform/linux/storage/external_mounts.zig");
const samba = @import("features/shares/service.zig");

pub const MergerfsBranch = struct {
    id: []const u8,
    path: [:0]const u8,
    mountpoint: ?[:0]const u8 = null,
    boot_stable: bool = false,
};

pub const default_config_path = "/etc/hivedenz/config.json";

pub const Config = struct {
    ip: []const u8 = "127.0.0.1",
    port: u16 = 5882,
    snapraid_slots: []const snapraid.Slot = &.{},
    snapraid_targets: []const snapraid.Target = &.{},
    snapraid_root: [:0]const u8 = "/var/lib/hivedenz/snapraid",
    token_file: [:0]const u8 = "/etc/hivedenz/token",
    mount_root: [:0]const u8 = "/mnt/hivedenz",
    external_fstab_mounts: []const [:0]const u8 = &.{},
    state_root: [:0]const u8 = "/run/hivedenz",
    loop_image_root: ?[:0]const u8 = "/var/lib/hivedenz/loops",
    enable_ext4_format: bool = true,
    enable_loop_format: bool = true,
    format_disk_ids: []const []const u8 = &.{},
    enable_partition_edits: bool = true,
    partition_disk_ids: []const []const u8 = &.{},
    mergerfs_executable: ?[:0]const u8 = null,
    mergerfs_branches: []const MergerfsBranch = &.{},
    allow_mergerfs_mounted_branches: bool = true,
    allowed_filesystems: []const []const u8 = &.{},
    docker: ?docker.Config = null,
    shares: ?samba.Config = null,
};

pub fn parseListenAddress(ip: []const u8, port: u16) !std.Io.net.IpAddress {
    if (port == 0) return error.InvalidConfiguration;
    return std.Io.net.IpAddress.parse(ip, port) catch return error.InvalidConfiguration;
}

pub fn load(
    io: std.Io,
    allocator: std.mem.Allocator,
    path: []const u8,
) !std.json.Parsed(Config) {
    const bytes = try std.Io.Dir.cwd().readFileAlloc(
        io,
        path,
        allocator,
        .limited(64 * 1024),
    );
    defer allocator.free(bytes);

    return parseSlice(allocator, bytes, path);
}

pub fn loadOrDefault(
    io: std.Io,
    allocator: std.mem.Allocator,
    explicit_path: ?[]const u8,
) !std.json.Parsed(Config) {
    if (explicit_path) |path| {
        return load(io, allocator, path);
    }
    return load(io, allocator, default_config_path) catch |err| switch (err) {
        error.FileNotFound => {
            std.log.info("No config file at {s}; using auto-discovered defaults", .{default_config_path});
            return parseSlice(allocator, "{}", default_config_path);
        },
        else => return err,
    };
}

pub fn parseSlice(
    allocator: std.mem.Allocator,
    bytes: []const u8,
    path: []const u8,
) !std.json.Parsed(Config) {
    const parsed = try std.json.parseFromSlice(
        Config,
        allocator,
        bytes,
        .{ .allocate = .alloc_always },
    );
    errdefer parsed.deinit();

    const config = parsed.value;
    if (config.shares) |shares| {
        samba.validate(shares) catch return error.InvalidConfiguration;
        if (std.mem.eql(u8, shares.config_path, path) or
            std.mem.eql(u8, shares.config_path, config.token_file)) return error.InvalidConfiguration;
    }
    _ = try parseListenAddress(config.ip, config.port);
    try snapraid.validate(config.snapraid_root, config.snapraid_slots, config.snapraid_targets);
    if (config.docker) |docker_config| {
        try docker.validate(docker_config);
    }
    for (config.snapraid_slots) |slot| {
        if (std.mem.eql(u8, slot.config_path, path) or std.mem.eql(u8, slot.config_path, config.token_file))
            return error.InvalidConfiguration;
    }
    if (!std.fs.path.isAbsolute(config.token_file) or
        !std.fs.path.isAbsolute(config.mount_root) or std.mem.eql(u8, config.mount_root, "/") or
        std.mem.indexOfScalar(u8, config.token_file, 0) != null or
        std.mem.indexOfScalar(u8, config.mount_root, 0) != null)
    {
        return error.InvalidConfiguration;
    }

    if (config.loop_image_root) |root| {
        if (!std.fs.path.isAbsolute(root) or
            std.mem.indexOfScalar(u8, root, 0) != null)
        {
            return error.InvalidConfiguration;
        }
    }

    if (config.enable_loop_format and (!config.enable_ext4_format or config.loop_image_root == null)) {
        return error.InvalidConfiguration;
    }

    if (config.enable_ext4_format or config.enable_partition_edits) {
        if (!std.fs.path.isAbsolute(config.state_root) or
            std.mem.indexOfScalar(u8, config.state_root, 0) != null)
        {
            return error.InvalidConfiguration;
        }
    }
    try validateDiskIds(config.format_disk_ids);
    try validateDiskIds(config.partition_disk_ids);
    if (config.external_fstab_mounts.len > 64) return error.InvalidConfiguration;
    for (config.external_fstab_mounts, 0..) |target, index| {
        external.validatePath(target) catch return error.InvalidConfiguration;
        if (external.isSystemPath(target) or types.pathWithin(target, config.mount_root) or
            types.pathWithin(config.mount_root, target)) return error.InvalidConfiguration;
        for (config.external_fstab_mounts[0..index]) |previous| {
            if (std.mem.eql(u8, target, previous)) return error.InvalidConfiguration;
        }
    }
    if (config.mergerfs_executable) |executable| try types.validateMergerfsPath(executable);
    if (config.mergerfs_branches.len > 64) return error.InvalidConfiguration;
    for (config.mergerfs_branches, 0..) |branch, index| {
        types.validateName(branch.id) catch return error.InvalidConfiguration;
        try types.validateMergerfsPath(branch.path);
        if (branch.mountpoint) |mountpoint| {
            try types.validateMergerfsPath(mountpoint);
            if (!types.pathWithin(branch.path, mountpoint)) return error.InvalidConfiguration;
        }
        for (config.mergerfs_branches[0..index]) |previous| {
            if (std.mem.eql(u8, branch.id, previous.id) or
                std.mem.eql(u8, branch.path, previous.path)) return error.InvalidConfiguration;
        }
    }

    for (config.allowed_filesystems) |fs| {
        try types.validateName(fs);
    }

    return parsed;
}

fn validateDiskIds(ids: []const []const u8) !void {
    if (ids.len > 64) return error.InvalidConfiguration;
    for (ids, 0..) |id, index| {
        if (id.len == 0 or id.len > 255) return error.InvalidConfiguration;
        if (!std.mem.eql(u8, id, std.mem.trim(u8, id, " "))) return error.InvalidConfiguration;
        for (id) |byte| {
            if (byte < ' ' or byte > '~') return error.InvalidConfiguration;
        }
        for (ids[0..index]) |previous| {
            if (std.mem.eql(u8, previous, id)) return error.InvalidConfiguration;
        }
    }
}

test "external mounts require distinct canonical fstab targets outside protected roots" {
    const allocator = std.testing.allocator;
    const path = "/etc/hivedenz/config.json";
    const parsed = try parseSlice(allocator, "{\"external_fstab_mounts\":[\"/srv/Back Up\"]}", path);
    defer parsed.deinit();
    try std.testing.expectEqualStrings("/srv/Back Up", parsed.value.external_fstab_mounts[0]);
    for ([_][]const u8{
        "{\"external_fstab_mounts\":[\"/etc/data\"]}",
        "{\"external_fstab_mounts\":[\"/mnt\"]}",
        "{\"external_fstab_mounts\":[\"/mnt/hivedenz/archive\"]}",
        "{\"external_fstab_mounts\":[\"/srv/a/../b\"]}",
        "{\"external_fstab_mounts\":[\"/srv/a\",\"/srv/a\"]}",
    }) |input| try std.testing.expectError(error.InvalidConfiguration, parseSlice(allocator, input, path));
}

test "parseSlice defaults ip to 127.0.0.1 and port to 5882" {
    const parsed = try parseSlice(
        std.testing.allocator,
        \\{"token_file":"/etc/hivedenz/token"}
    ,
        "/etc/hivedenz/config.json",
    );
    defer parsed.deinit();

    try std.testing.expectEqualStrings("127.0.0.1", parsed.value.ip);
    try std.testing.expectEqual(@as(u16, 5882), parsed.value.port);
}

test "parseSlice accepts custom IPv4 and IPv6 listen addresses" {
    const ipv4 = try parseSlice(
        std.testing.allocator,
        \\{"ip":"0.0.0.0","port":8080,"token_file":"/etc/hivedenz/token"}
    ,
        "/etc/hivedenz/config.json",
    );
    defer ipv4.deinit();
    const addr4 = try parseListenAddress(ipv4.value.ip, ipv4.value.port);
    try std.testing.expectEqual([4]u8{ 0, 0, 0, 0 }, addr4.ip4.bytes);
    try std.testing.expectEqual(@as(u16, 8080), addr4.ip4.port);

    const ipv6 = try parseSlice(
        std.testing.allocator,
        \\{"ip":"::1","port":8443,"token_file":"/etc/hivedenz/token"}
    ,
        "/etc/hivedenz/config.json",
    );
    defer ipv6.deinit();
    const addr6 = try parseListenAddress(ipv6.value.ip, ipv6.value.port);
    try std.testing.expectEqual(@as(u16, 8443), addr6.ip6.port);
}

test "parseSlice rejects invalid ip or zero port" {
    try std.testing.expectError(
        error.InvalidConfiguration,
        parseSlice(
            std.testing.allocator,
            \\{"ip":"not-an-ip","port":5882,"token_file":"/etc/hivedenz/token"}
        ,
            "/etc/hivedenz/config.json",
        ),
    );
    try std.testing.expectError(
        error.InvalidConfiguration,
        parseSlice(
            std.testing.allocator,
            \\{"ip":"","port":5882,"token_file":"/etc/hivedenz/token"}
        ,
            "/etc/hivedenz/config.json",
        ),
    );
    try std.testing.expectError(
        error.InvalidConfiguration,
        parseSlice(
            std.testing.allocator,
            \\{"ip":"127.0.0.1","port":0,"token_file":"/etc/hivedenz/token"}
        ,
            "/etc/hivedenz/config.json",
        ),
    );
}

test "parseSlice accepts empty JSON object with smart defaults" {
    const parsed = try parseSlice(
        std.testing.allocator,
        "{}",
        "/etc/hivedenz/config.json",
    );
    defer parsed.deinit();

    try std.testing.expectEqualStrings("127.0.0.1", parsed.value.ip);
    try std.testing.expectEqual(@as(u16, 5882), parsed.value.port);
    try std.testing.expectEqualStrings("/etc/hivedenz/token", parsed.value.token_file);
    try std.testing.expect(parsed.value.enable_ext4_format);
    try std.testing.expect(parsed.value.enable_loop_format);
    try std.testing.expect(parsed.value.enable_partition_edits);
}

test "parseSlice validates enable_loop_format prerequisites" {
    const valid = try parseSlice(
        std.testing.allocator,
        \\{"token_file":"/etc/hivedenz/token","loop_image_root":"/var/lib/hivedenz/loops","enable_ext4_format":true,"enable_loop_format":true}
    ,
        "/etc/hivedenz/config.json",
    );
    defer valid.deinit();
    try std.testing.expect(valid.value.enable_loop_format);

    try std.testing.expectError(
        error.InvalidConfiguration,
        parseSlice(
            std.testing.allocator,
            \\{"token_file":"/etc/hivedenz/token","loop_image_root":null,"enable_ext4_format":true,"enable_loop_format":true}
        ,
            "/etc/hivedenz/config.json",
        ),
    );
    try std.testing.expectError(
        error.InvalidConfiguration,
        parseSlice(
            std.testing.allocator,
            \\{"token_file":"/etc/hivedenz/token","loop_image_root":"/var/lib/hivedenz/loops","enable_ext4_format":false,"enable_loop_format":true}
        ,
            "/etc/hivedenz/config.json",
        ),
    );
}
