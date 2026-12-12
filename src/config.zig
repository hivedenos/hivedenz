const std = @import("std");
const types = @import("features/storage/types.zig");

pub const Config = struct {
    port: u16 = 5882,
    token_file: [:0]const u8,
    mount_root: [:0]const u8 = "/mnt/hivedenz",
    state_root: [:0]const u8 = "/run/hivedenz",
    loop_image_root: ?[:0]const u8 = null,
    enable_ext4_format: bool = false,
    format_disk_ids: []const []const u8 = &.{},
    enable_partition_edits: bool = false,
    partition_disk_ids: []const []const u8 = &.{},
    allowed_filesystems: []const []const u8 = &.{
        "ext4",
    },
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
