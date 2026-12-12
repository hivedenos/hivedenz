const std = @import("std");
const types = @import("features/storage/types.zig");

pub const Config = struct {
    port: u16 = 5882,
    token_file: [:0]const u8,
    mount_root: [:0]const u8 = "/mnt/hivedenz",
    state_root: [:0]const u8 = "/run/hivedenz",
    loop_image_root: ?[:0]const u8 = null,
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

    for (config.allowed_filesystems) |fs| {
        try types.validateName(fs);
    }

    return parsed;
}
