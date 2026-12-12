const std = @import("std");
const native = @import("xfs_native");
const linux = std.os.linux;

pub const Geometry = struct {
    uuid: [36]u8,
    block_size_bytes: u32,
    data_blocks: u64,
    allocation_groups: u32,
    sector_size_bytes: u32,
};

pub const GeometryError = error{ mount_changed, access_denied, unsupported, io_failed };

pub fn readGeometry(fd: linux.fd_t) GeometryError!Geometry {
    var stat: native.struct_statfs = undefined;
    if (native.fstatfs(fd, &stat) != 0) return error.io_failed;
    if (stat.f_type != native.XFS_SUPER_MAGIC) return error.mount_changed;

    var geometry: native.struct_xfs_fsop_geom = undefined;
    switch (linux.errno(linux.ioctl(fd, native.HV_XFS_IOC_FSGEOMETRY, @intFromPtr(&geometry)))) {
        .SUCCESS => return fromNative(&geometry),
        .ACCES, .PERM => return error.access_denied,
        .NOTTY, .OPNOTSUPP, .NOSYS => return error.unsupported,
        else => return error.io_failed,
    }
}

fn fromNative(geometry: *const native.struct_xfs_fsop_geom) Geometry {
    const hex = std.fmt.bytesToHex(geometry.uuid, .lower);
    var uuid: [36]u8 = undefined;
    _ = std.fmt.bufPrint(&uuid, "{s}-{s}-{s}-{s}-{s}", .{
        hex[0..8], hex[8..12], hex[12..16], hex[16..20], hex[20..32],
    }) catch unreachable;
    return .{
        .uuid = uuid,
        .block_size_bytes = geometry.blocksize,
        .data_blocks = geometry.datablocks,
        .allocation_groups = geometry.agcount,
        .sector_size_bytes = geometry.sectsize,
    };
}

test "XFS geometry rejects an open non-XFS filesystem" {
    const fd = linux.openat(linux.AT.FDCWD, "/proc", .{ .DIRECTORY = true }, 0);
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(fd));
    defer _ = linux.close(@intCast(fd));
    try std.testing.expectError(error.mount_changed, readGeometry(@intCast(fd)));
}

test "XFS geometry preserves UUID byte order and 64-bit block counts" {
    var raw: native.struct_xfs_fsop_geom = std.mem.zeroes(native.struct_xfs_fsop_geom);
    raw.uuid = .{ 0, 17, 34, 51, 68, 85, 102, 119, 136, 153, 170, 187, 204, 221, 238, 255 };
    raw.blocksize = 4096;
    raw.datablocks = 0x1_0000_0017;
    raw.agcount = 7;
    raw.sectsize = 512;
    const geometry = fromNative(&raw);
    try std.testing.expectEqualStrings("00112233-4455-6677-8899-aabbccddeeff", &geometry.uuid);
    try std.testing.expectEqual(@as(u32, 4096), geometry.block_size_bytes);
    try std.testing.expectEqual(@as(u64, 0x1_0000_0017), geometry.data_blocks);
    try std.testing.expectEqual(@as(u32, 7), geometry.allocation_groups);
    try std.testing.expectEqual(@as(u32, 512), geometry.sector_size_bytes);
}
