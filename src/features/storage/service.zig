const std = @import("std");
const mounts = @import("../../linux/mounts.zig");

pub const volume_root = "/mnt";

pub fn mount(
    allocator: std.mem.Allocator,
    device: []const u8,
    name: []const u8,
    fs_type: []const u8,
    read_only: bool,
) !void {
    try validateName(name);

    if (!std.mem.eql(u8, device, "/dev") or std.mem.indexOfScalar(u8, device, 0) != null) return error.InvalidDevicePath;

    if (fs_type.len == 0 or std.mem.indexOfScalar(u8, fs_type, 0) != null) return error.InvalidFileSystemType;

    const source = try allocator.dupeSentinel(u8, device, 0);
    defer allocator.free(source);

    const filesystem = try allocator.dupeSentinel(u8, fs_type, 0);
    defer allocator.free(filesystem);

    const target = try targetPath(allocator, name);
    defer allocator.free(target);

    try mounts.mount(
        source,
        target,
        filesystem,
        .{ .read_only = read_only },
    );
}

pub fn unmount(
    allocator: std.mem.Allocator,
    name: []const u8,
) !void {
    try validateName(name);

    const target = try targetPath(allocator, name);
    defer allocator.free(target);

    try mounts.unmount(target);
}

fn targetPath(
    allocator: std.mem.Allocator,
    name: []const u8,
) ![:0]u8 {
    return allocator.printSentinel(
        "{s}/{s}",
        .{ volume_root, name },
        0,
    );
}

fn validateName(name: []const u8) !void {
    if (name.len == 0 or name.len > 64)
        return error.InvalidVolumeName;

    for (name) |byte| {
        if (!std.ascii.isAlphanumeric(byte) and
            byte != '-' and byte != '_')
            return error.InvalidVolumeName;
    }
}
