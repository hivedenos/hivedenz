const std = @import("std");
const native = @import("btrfs_native");
const linux = std.os.linux;
const Dir = std.Io.Dir;

pub const ProbeError = error{ mount_changed, access_denied, unsupported, io_failed };

pub const Filesystem = struct {
    uuid: [36]u8,
    device_count: u64,
    sector_size_bytes: u32,
    node_size_bytes: u32,
};

pub const Info = struct {
    uuid: [36]u8,
    device_count: u64,
    sector_size_bytes: u32,
    node_size_bytes: u32,
    subvolume_id: u64,
};

pub fn filesystem(fd: linux.fd_t) ProbeError!Filesystem {
    var stat: native.struct_statfs = undefined;
    if (native.fstatfs(fd, &stat) != 0) return probeError(errno());
    if (stat.f_type != native.BTRFS_SUPER_MAGIC) return error.mount_changed;
    var info = std.mem.zeroes(native.struct_btrfs_ioctl_fs_info_args);
    const result = linux.errno(linux.ioctl(fd, native.HV_BTRFS_IOC_FS_INFO, @intFromPtr(&info)));
    if (result != .SUCCESS) return probeError(result);
    if (info.num_devices == 0 or info.sectorsize == 0 or info.nodesize == 0)
        return error.io_failed;
    return .{
        .uuid = uuidText(info.fsid),
        .device_count = info.num_devices,
        .sector_size_bytes = info.sectorsize,
        .node_size_bytes = info.nodesize,
    };
}

pub fn inspect(fd: linux.fd_t) ProbeError!Info {
    const fs = try filesystem(fd);
    var id: u64 = 0;
    switch (native.btrfs_util_subvolume_id_fd(fd, &id)) {
        native.BTRFS_UTIL_OK => {},
        native.BTRFS_UTIL_ERROR_NOT_BTRFS => return error.mount_changed,
        else => return probeError(errno()),
    }
    if (id == 0) return error.io_failed;
    return .{
        .uuid = fs.uuid,
        .device_count = fs.device_count,
        .sector_size_bytes = fs.sector_size_bytes,
        .node_size_bytes = fs.node_size_bytes,
        .subvolume_id = id,
    };
}

pub const Device = struct { major: u32, minor: u32 };

pub fn readMembers(io: std.Io, uuid: ?[]const u8, context: anytype, comptime visit: anytype) !usize {
    const root = Dir.openDirAbsolute(io, "/sys/fs/btrfs", .{ .iterate = uuid == null }) catch |err| {
        if (uuid == null and err == error.FileNotFound) return 0;
        return err;
    };
    defer root.close(io);
    if (uuid) |name| return readPool(io, root, name, context, visit);

    var count: usize = 0;
    var pools = root.iterate();
    while (try pools.next(io)) |entry| {
        if (!isUuid(entry.name)) continue;
        count += try readPool(io, root, entry.name, context, visit);
    }
    return count;
}

fn readPool(io: std.Io, root: Dir, uuid: []const u8, context: anytype, comptime visit: anytype) !usize {
    const pool = try root.openDir(io, uuid, .{});
    defer pool.close(io);
    const devices = try pool.openDir(io, "devices", .{ .iterate = true });
    defer devices.close(io);
    var members = devices.iterate();
    var count: usize = 0;
    while (try members.next(io)) |entry| {
        const node = try devices.openDir(io, entry.name, .{});
        defer node.close(io);
        var buffer: [64]u8 = undefined;
        const text = std.mem.trimEnd(u8, try node.readFile(io, "dev", &buffer), "\n");
        const colon = std.mem.indexOfScalar(u8, text, ':') orelse return error.InvalidBtrfsTopology;
        const major = try std.fmt.parseUnsigned(u32, text[0..colon], 10);
        const minor = try std.fmt.parseUnsigned(u32, text[colon + 1 ..], 10);
        if (major == 0) return error.InvalidBtrfsTopology;
        try visit(context, uuid, Device{ .major = major, .minor = minor });
        count += 1;
    }
    // A scanned but unmounted pool can have an empty devices directory.
    return count;
}

// Conventional Btrfs stores its primary and mirrors at 64 KiB, 64 MiB and 256 GiB.
const super_offsets = [_]u64{ 64 << 10, 64 << 20, 256 << 30 };
const super_size = 4096;

const Super = struct {
    fsid: [16]u8,
    device_uuid: [16]u8,
    device_id: u64,
};

/// The FD must be the same block device subsequently passed to the kernel mount.
pub fn standaloneUuid(fd: linux.fd_t) ![36]u8 {
    var size: u64 = 0;
    if (linux.errno(linux.ioctl(fd, native.HV_BTRFS_GET_SIZE, @intFromPtr(&size))) != .SUCCESS)
        return error.BtrfsTopologyUnavailable;
    var first: ?Super = null;
    for (super_offsets) |offset| {
        if (size < offset + super_size) break;
        var raw: [super_size]u8 = undefined;
        var done: usize = 0;
        while (done < raw.len) {
            const rc = linux.pread(fd, raw[done..].ptr, raw.len - done, @intCast(offset + done));
            switch (linux.errno(rc)) {
                .INTR => continue,
                .SUCCESS => if (rc == 0) return error.BtrfsTopologyUnavailable,
                else => return error.BtrfsTopologyUnavailable,
            }
            done += rc;
        }
        const found = try parseSuper(&raw, offset);
        if (first) |primary| {
            if (found) |mirror| {
                if (!std.meta.eql(primary, mirror)) return error.UnsupportedBtrfsSource;
            }
        } else {
            // The kernel uses the primary to identify the filesystem before assembling it.
            first = found orelse return error.UnsupportedBtrfsSource;
        }
    }
    return uuidText((first orelse return error.UnsupportedBtrfsSource).fsid);
}

fn parseSuper(raw: *const [super_size]u8, offset: u64) error{UnsupportedBtrfsSource}!?Super {
    if (number(u64, raw, native.HV_BTRFS_SB_MAGIC) != native.BTRFS_MAGIC) return null;
    if (!validChecksum(raw) or number(u64, raw, native.HV_BTRFS_SB_BYTENR) != offset or
        number(u64, raw, native.HV_BTRFS_SB_GENERATION) == 0 or
        number(u64, raw, native.HV_BTRFS_SB_NUM_DEVICES) != 1)
        return error.UnsupportedBtrfsSource;
    const flags = number(u64, raw, native.HV_BTRFS_SB_FLAGS);
    const incompatible = number(u64, raw, native.HV_BTRFS_SB_INCOMPAT);
    if (flags & (native.BTRFS_SUPER_FLAG_SEEDING | native.BTRFS_SUPER_FLAG_CHANGING_FSID |
        native.BTRFS_SUPER_FLAG_CHANGING_FSID_V2) != 0 or
        incompatible & (native.BTRFS_FEATURE_INCOMPAT_ZONED | native.BTRFS_FEATURE_INCOMPAT_METADATA_UUID) != 0)
        return error.UnsupportedBtrfsSource;
    const fsid = raw[native.HV_BTRFS_SB_FSID..][0..16].*;
    const device_uuid = raw[native.HV_BTRFS_SB_DEV_UUID..][0..16].*;
    const device_id = number(u64, raw, native.HV_BTRFS_SB_DEVID);
    if (device_id == 0 or std.mem.allEqual(u8, &fsid, 0) or std.mem.allEqual(u8, &device_uuid, 0) or
        !std.mem.eql(u8, &fsid, raw[native.HV_BTRFS_SB_DEV_FSID..][0..16]))
        return error.UnsupportedBtrfsSource;
    return .{ .fsid = fsid, .device_uuid = device_uuid, .device_id = device_id };
}

fn validChecksum(raw: *const [super_size]u8) bool {
    const data = raw[native.BTRFS_CSUM_SIZE..];
    var hash: [32]u8 = undefined;
    return switch (number(u16, raw, native.HV_BTRFS_SB_CSUM_TYPE)) {
        native.BTRFS_CSUM_TYPE_CRC32 => number(u32, raw, 0) == std.hash.crc.@"CRC-32/ISCSI".hash(data),
        native.BTRFS_CSUM_TYPE_XXHASH => number(u64, raw, 0) == std.hash.XxHash64.hash(0, data),
        native.BTRFS_CSUM_TYPE_SHA256 => blk: {
            std.crypto.hash.sha2.Sha256.hash(data, &hash, .{});
            break :blk std.mem.eql(u8, &hash, raw[0..32]);
        },
        native.BTRFS_CSUM_TYPE_BLAKE2 => blk: {
            std.crypto.hash.blake2.Blake2b256.hash(data, &hash, .{});
            break :blk std.mem.eql(u8, &hash, raw[0..32]);
        },
        else => false,
    };
}

fn number(comptime T: type, raw: *const [super_size]u8, comptime offset: usize) T {
    return std.mem.readInt(T, raw[offset..][0..@sizeOf(T)], .little);
}

fn uuidText(uuid: [16]u8) [36]u8 {
    const hex = std.fmt.bytesToHex(uuid, .lower);
    var text: [36]u8 = undefined;
    _ = std.fmt.bufPrint(&text, "{s}-{s}-{s}-{s}-{s}", .{
        hex[0..8], hex[8..12], hex[12..16], hex[16..20], hex[20..32],
    }) catch unreachable;
    return text;
}

fn isUuid(text: []const u8) bool {
    if (text.len != 36) return false;
    for (text, 0..) |byte, index| switch (index) {
        8, 13, 18, 23 => if (byte != '-') return false,
        else => if (!std.ascii.isHex(byte)) return false,
    };
    return true;
}

fn errno() linux.E {
    return @fromBackingInt(@as(u16, @intCast(native.__errno_location().*)));
}

fn probeError(code: linux.E) ProbeError {
    return switch (code) {
        .ACCES, .PERM => error.access_denied,
        .NOTTY, .OPNOTSUPP, .NOSYS => error.unsupported,
        .NOENT, .STALE => error.mount_changed,
        else => error.io_failed,
    };
}

fn sealSuper(raw: *[super_size]u8) void {
    std.mem.writeInt(u32, raw[0..4], std.hash.crc.@"CRC-32/ISCSI".hash(raw[native.BTRFS_CSUM_SIZE..]), .little);
}

test "Btrfs standalone preflight rejects damaged, multi-device, seed and zoned superblocks" {
    const offset = super_offsets[0];
    var raw: [super_size]u8 = @splat(0);
    std.mem.writeInt(u64, raw[native.HV_BTRFS_SB_MAGIC..][0..8], native.BTRFS_MAGIC, .little);
    std.mem.writeInt(u64, raw[native.HV_BTRFS_SB_BYTENR..][0..8], offset, .little);
    std.mem.writeInt(u64, raw[native.HV_BTRFS_SB_GENERATION..][0..8], 9, .little);
    std.mem.writeInt(u64, raw[native.HV_BTRFS_SB_DEVID..][0..8], 1, .little);
    @memset(raw[native.HV_BTRFS_SB_FSID..][0..16], 0x12);
    @memset(raw[native.HV_BTRFS_SB_DEV_FSID..][0..16], 0x12);
    @memset(raw[native.HV_BTRFS_SB_DEV_UUID..][0..16], 0x89);
    std.mem.writeInt(u64, raw[native.HV_BTRFS_SB_NUM_DEVICES..][0..8], 1, .little);
    sealSuper(&raw);
    const info = (try parseSuper(&raw, offset)).?;
    try std.testing.expectEqualStrings("12121212-1212-1212-1212-121212121212", &uuidText(info.fsid));
    try std.testing.expectError(error.UnsupportedBtrfsSource, parseSuper(&raw, super_offsets[1]));
    raw[super_size - 1] = 1;
    try std.testing.expectError(error.UnsupportedBtrfsSource, parseSuper(&raw, offset));
    inline for (.{
        .{ native.HV_BTRFS_SB_NUM_DEVICES, 2 },
        .{ native.HV_BTRFS_SB_FLAGS, native.BTRFS_SUPER_FLAG_SEEDING },
        .{ native.HV_BTRFS_SB_INCOMPAT, native.BTRFS_FEATURE_INCOMPAT_ZONED },
    }) |case| {
        var changed = raw;
        std.mem.writeInt(u64, changed[case[0]..][0..8], case[1], .little);
        sealSuper(&changed);
        try std.testing.expectError(error.UnsupportedBtrfsSource, parseSuper(&changed, offset));
    }
}

test "Btrfs mounted inspection rejects an open non-Btrfs filesystem" {
    const result = linux.openat(linux.AT.FDCWD, "/proc", .{ .DIRECTORY = true }, 0);
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(result));
    const fd: linux.fd_t = @intCast(result);
    defer _ = linux.close(fd);
    try std.testing.expectError(error.mount_changed, inspect(fd));
}
