const std = @import("std");
const types = @import("features/storage/types.zig");
const snapraid = @import("features/storage/snapraid/types.zig");
const docker = @import("features/docker/types.zig");

pub const MergerfsBranch = struct {
    id: []const u8,
    path: [:0]const u8,
    mountpoint: ?[:0]const u8 = null,
    boot_stable: bool = false,
};

pub const Config = struct {
    port: u16 = 5882,
    snapraid_slots: []const snapraid.Slot = &.{},
    snapraid_targets: []const snapraid.Target = &.{},
    snapraid_root: [:0]const u8 = "/var/lib/hivedenz/snapraid",
    token_file: [:0]const u8,
    mount_root: [:0]const u8 = "/mnt/hivedenz",
    state_root: [:0]const u8 = "/run/hivedenz",
    loop_image_root: ?[:0]const u8 = null,
    enable_ext4_format: bool = false,
    format_disk_ids: []const []const u8 = &.{},
    enable_partition_edits: bool = false,
    partition_disk_ids: []const []const u8 = &.{},
    mergerfs_executable: ?[:0]const u8 = null,
    mergerfs_branches: []const MergerfsBranch = &.{},
    allowed_filesystems: []const []const u8 = &.{
        "ext4",
    },
    docker: ?docker.Config = null,
};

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

    const parsed = try std.json.parseFromSlice(
        Config,
        allocator,
        bytes,
        .{ .allocate = .alloc_always },
    );
    errdefer parsed.deinit();

    const config = parsed.value;
    try snapraid.validate(config.snapraid_root, config.snapraid_slots, config.snapraid_targets);
    if (config.docker) |docker_config| {
        try docker.validate(docker_config);
    }
    for (config.snapraid_slots) |slot| {
        if (std.mem.eql(u8, slot.config_path, path) or std.mem.eql(u8, slot.config_path, config.token_file))
            return error.InvalidConfiguration;
    }
    if (config.port == 0 or !std.fs.path.isAbsolute(config.token_file) or
        !std.fs.path.isAbsolute(config.mount_root) or std.mem.eql(u8, config.mount_root, "/") or
        std.mem.indexOfScalar(u8, config.token_file, 0) != null or
        std.mem.indexOfScalar(u8, config.mount_root, 0) != null or
        config.allowed_filesystems.len == 0)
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

    if (config.enable_ext4_format or config.enable_partition_edits) {
        if (!std.fs.path.isAbsolute(config.state_root) or
            std.mem.indexOfScalar(u8, config.state_root, 0) != null)
        {
            return error.InvalidConfiguration;
        }
    }
    try validateDiskIds(config.format_disk_ids, config.enable_ext4_format);
    try validateDiskIds(config.partition_disk_ids, config.enable_partition_edits);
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

fn validateDiskIds(ids: []const []const u8, enabled: bool) !void {
    if (ids.len > 64 or (enabled and ids.len == 0)) return error.InvalidConfiguration;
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
