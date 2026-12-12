const std = @import("std");
const c = @import("linux_libc");
const xfs = @import("xfs.zig");
const btrfs = @import("btrfs.zig");
const linux = std.os.linux;

pub const Capacity = struct {
    total_bytes: u64,
    free_bytes: u64,
    available_bytes: u64,
};

pub const CapacityResult = union(enum) {
    not_queried,
    available: Capacity,
    failed: c_int,
    overflow,
};

pub const XfsGeometryResult = union(enum) {
    available: xfs.Geometry,
    failed: xfs.GeometryError,
};

pub const BtrfsInfoResult = union(enum) {
    available: btrfs.Info,
    failed: btrfs.ProbeError,
};

const ProbeError = error{ mount_changed, access_denied, unsupported, io_failed };

pub const Mount = struct {
    device: []const u8,
    mount_point: [:0]const u8,
    fs_type: []const u8,
    capacity: CapacityResult,
    mount_id: ?u64 = null,
    xfs_geometry: ?XfsGeometryResult = null,
    btrfs_info: ?BtrfsInfoResult = null,

    pub fn deinit(self: Mount, allocator: std.mem.Allocator) void {
        allocator.free(self.device);
        allocator.free(self.fs_type);
        allocator.free(self.mount_point);
    }
};

pub const Listing = struct {
    items: []Mount,

    pub fn deinit(self: *Listing, allocator: std.mem.Allocator) void {
        for (self.items) |item| {
            item.deinit(allocator);
        }
        allocator.free(self.items);
        self.* = undefined;
    }
};

fn readCapacity(mount_point: [:0]const u8) CapacityResult {
    var stats: c.struct_statvfs = undefined;

    if (c.statvfs(mount_point.ptr, &stats) != 0) {
        return .{ .failed = c.__errno_location().* };
    }

    const unit: u64 = @intCast(stats.f_frsize);
    const total = std.math.mul(u64, @intCast(stats.f_blocks), unit) catch return .overflow;
    const free = std.math.mul(u64, @intCast(stats.f_bfree), unit) catch return .overflow;
    const available = std.math.mul(u64, @intCast(stats.f_bavail), unit) catch return .overflow;

    return .{ .available = .{
        .available_bytes = available,
        .free_bytes = free,
        .total_bytes = total,
    } };
}

fn openVerifiedMount(path: [:0]const u8, mount_id: u64) ProbeError!linux.fd_t {
    const result = linux.openat(linux.AT.FDCWD, path, .{
        .ACCMODE = .RDONLY,
        .CLOEXEC = true,
        .DIRECTORY = true,
        .NOFOLLOW = true,
    }, 0);
    switch (linux.errno(result)) {
        .SUCCESS => {},
        .NOENT, .NOTDIR, .LOOP, .STALE => return error.mount_changed,
        .ACCES, .PERM => return error.access_denied,
        else => return error.io_failed,
    }
    const fd: linux.fd_t = @intCast(result);
    errdefer _ = linux.close(fd);

    var stat: linux.Statx = undefined;
    switch (linux.errno(linux.statx(fd, "", linux.AT.EMPTY_PATH, .{ .MNT_ID = true }, &stat))) {
        .SUCCESS => {},
        .NOSYS => return error.unsupported,
        .ACCES, .PERM => return error.access_denied,
        .STALE => return error.mount_changed,
        else => return error.io_failed,
    }
    if (!stat.mask.MNT_ID) return error.unsupported;
    if (stat.mnt_id != mount_id) return error.mount_changed;

    return fd;
}

fn readXfsGeometry(path: [:0]const u8, mount_id: u64) xfs.GeometryError!xfs.Geometry {
    const fd = try openVerifiedMount(path, mount_id);
    defer _ = linux.close(fd);
    return xfs.readGeometry(fd);
}

fn readBtrfsInfo(path: [:0]const u8, mount_id: u64) btrfs.ProbeError!btrfs.Info {
    const fd = try openVerifiedMount(path, mount_id);
    defer _ = linux.close(fd);
    return btrfs.inspect(fd);
}

fn decodeMountField(token: []const u8) ![]const u8 {
    const bytes = @constCast(token);
    var read: usize = 0;
    var written: usize = 0;

    while (read < bytes.len) {
        if (bytes[read] == '\\') {
            if (bytes.len - read < 4) return error.InvalidMountEscape;
            const escape = bytes[read + 1 ..][0..3];
            bytes[written] =
                if (std.mem.eql(u8, escape, "040")) ' ' else if (std.mem.eql(u8, escape, "011")) '\t' else if (std.mem.eql(u8, escape, "012")) '\n' else if (std.mem.eql(u8, escape, "134")) '\\' else return error.InvalidMountEscape;
            read += 4;
        } else {
            bytes[written] = bytes[read];
            read += 1;
        }
        written += 1;
    }

    return bytes[0..written];
}

fn makeMount(allocator: std.mem.Allocator, fields: [3][]const u8, mount_id: ?u64) !Mount {
    const device = try allocator.dupe(u8, try decodeMountField(fields[0]));
    errdefer allocator.free(device);

    const mount_point = try allocator.dupeSentinel(u8, try decodeMountField(fields[1]), 0);
    errdefer allocator.free(mount_point);

    const fs_type = try allocator.dupe(u8, try decodeMountField(fields[2]));

    return .{
        .device = device,
        .capacity = .not_queried,
        .mount_point = mount_point,
        .fs_type = fs_type,
        .mount_id = mount_id,
    };
}

fn parseMount(allocator: std.mem.Allocator, mount_line: []u8) !Mount {
    var tokens = std.mem.tokenizeAny(u8, mount_line, " \t");
    var fields: [3][]const u8 = undefined;
    for (&fields) |*field| field.* = tokens.next() orelse return error.InvalidMountEntry;
    return makeMount(allocator, fields, null);
}

fn parseMountInfo(allocator: std.mem.Allocator, line: []u8) !Mount {
    const separator = std.mem.indexOf(u8, line, " - ") orelse return error.InvalidMountEntry;
    var before = std.mem.tokenizeScalar(u8, line[0..separator], ' ');
    var after = std.mem.tokenizeScalar(u8, line[separator + 3 ..], ' ');
    const id = std.fmt.parseUnsigned(u64, before.next() orelse return error.InvalidMountEntry, 10) catch return error.InvalidMountEntry;
    // Parent ID, major:minor and filesystem root precede the mount point.
    for (0..3) |_| _ = before.next() orelse return error.InvalidMountEntry;
    const mount_point = before.next() orelse return error.InvalidMountEntry;
    _ = before.next() orelse return error.InvalidMountEntry; // Mount options.
    const fs_type = after.next() orelse return error.InvalidMountEntry;
    const source = after.next() orelse return error.InvalidMountEntry;
    _ = after.next() orelse return error.InvalidMountEntry; // Superblock options.
    return makeMount(allocator, .{ source, mount_point, fs_type }, id);
}

fn parseMounts(
    allocator: std.mem.Allocator,
    content: []u8,
    comptime parse: fn (std.mem.Allocator, []u8) anyerror!Mount,
) ![]Mount {
    var mounts: std.ArrayList(Mount) = .empty;
    errdefer {
        for (mounts.items) |item| {
            item.deinit(allocator);
        }
        mounts.deinit(allocator);
    }

    var lines = std.mem.tokenizeScalar(u8, content, '\n');
    while (lines.next()) |line| {
        const mount = try parse(allocator, @constCast(line));
        errdefer mount.deinit(allocator);

        try mounts.append(allocator, mount);
    }

    return mounts.toOwnedSlice(allocator);
}

fn readMounts(allocator: std.mem.Allocator, io: std.Io, with_mount_ids: bool) ![]u8 {
    const path = if (with_mount_ids) "/proc/self/mountinfo" else "/proc/self/mounts";
    const file = try std.Io.Dir.openFileAbsolute(io, path, .{});
    defer file.close(io);

    var buffer: [4096]u8 = undefined;
    var reader = file.readerStreaming(io, &buffer);
    return reader.interface.allocRemaining(allocator, .unlimited);
}

pub fn list(
    allocator: std.mem.Allocator,
    io: std.Io,
    options: struct { include_xfs_geometry: bool = false, include_btrfs_info: bool = false },
) !Listing {
    const with_mount_ids = options.include_xfs_geometry or options.include_btrfs_info;
    const buffer = try readMounts(allocator, io, with_mount_ids);
    defer allocator.free(buffer);

    const items = if (with_mount_ids)
        try parseMounts(allocator, buffer, parseMountInfo)
    else
        try parseMounts(allocator, buffer, parseMount);

    for (items) |*mount| {
        mount.capacity = readCapacity(mount.mount_point);
        if (mount.mount_id) |id| {
            if (options.include_xfs_geometry and std.mem.eql(u8, mount.fs_type, "xfs")) {
                mount.xfs_geometry = if (readXfsGeometry(mount.mount_point, id)) |geometry|
                    .{ .available = geometry }
                else |err|
                    .{ .failed = err };
            } else if (options.include_btrfs_info and std.mem.eql(u8, mount.fs_type, "btrfs")) {
                mount.btrfs_info = if (readBtrfsInfo(mount.mount_point, id)) |info|
                    .{ .available = info }
                else |err|
                    .{ .failed = err };
            }
        }
    }

    return .{
        .items = items,
    };
}

test "parseMount extracts the first three fields" {
    var line = "/dev/nvme0n1p7 / ext4 rw,relatime 0 0".*;
    const mount = try parseMount(std.testing.allocator, &line);
    defer mount.deinit(std.testing.allocator);

    try std.testing.expectEqualStrings("/dev/nvme0n1p7", mount.device);
    try std.testing.expectEqualStrings("/", mount.mount_point);
    try std.testing.expectEqualStrings("ext4", mount.fs_type);
}

test "parseMount decodes escapes without splitting escaped spaces" {
    var line =
        "/dev/My\\040Disk /media/a\\011b\\012c\\134d ext4 rw 0 0".*;
    const mount = try parseMount(std.testing.allocator, &line);
    defer mount.deinit(std.testing.allocator);

    try std.testing.expectEqualStrings("/dev/My Disk", mount.device);
    try std.testing.expectEqualStrings(
        "/media/a\tb\nc\\d",
        mount.mount_point,
    );
    try std.testing.expectEqualStrings("ext4", mount.fs_type);
}

test "parseMount accepts repeated whitespace and virtual filesystems" {
    var line = " \ttmpfs\t  /dev/shm \ttmpfs rw,nosuid 0 0".*;
    const mount = try parseMount(std.testing.allocator, &line);
    defer mount.deinit(std.testing.allocator);

    try std.testing.expectEqualStrings("tmpfs", mount.device);
    try std.testing.expectEqualStrings("/dev/shm", mount.mount_point);
    try std.testing.expectEqualStrings("tmpfs", mount.fs_type);
}

test "parseMount rejects missing fields" {
    const examples = [_][]const u8{
        "",
        "   \t",
        "/dev/sda1",
        "/dev/sda1 /mnt",
    };

    for (examples) |example| {
        const line = try std.testing.allocator.dupe(u8, example);
        defer std.testing.allocator.free(line);

        try std.testing.expectError(
            error.InvalidMountEntry,
            parseMount(std.testing.allocator, line),
        );
    }
}

test "parseMount rejects truncated and unsupported escapes" {
    const examples = [_][]const u8{
        "/dev/sda1 /mnt\\ ext4 rw 0 0",
        "/dev/sda1 /mnt\\0 ext4 rw 0 0",
        "/dev/sda1 /mnt\\04 ext4 rw 0 0",
        "/dev/sda1 /mnt\\999 ext4 rw 0 0",
    };

    for (examples) |example| {
        const line = try std.testing.allocator.dupe(u8, example);
        defer std.testing.allocator.free(line);

        try std.testing.expectError(
            error.InvalidMountEscape,
            parseMount(std.testing.allocator, line),
        );
    }
}

test "parseMounts preserves entries and handles an unterminated last line" {
    var text = ("/dev/sda1 / ext4 rw 0 0\n" ++
        "\n" ++
        "tmpfs /run tmpfs rw 0 0\n" ++
        "/dev/sdb1 /media/My\\040Disk xfs rw 0 0").*;

    const mounts = try parseMounts(std.testing.allocator, &text, parseMount);
    defer {
        for (mounts) |mount| {
            mount.deinit(std.testing.allocator);
        }
        std.testing.allocator.free(mounts);
    }

    try std.testing.expectEqual(@as(usize, 3), mounts.len);
    try std.testing.expectEqualStrings("/dev/sda1", mounts[0].device);
    try std.testing.expectEqualStrings("/", mounts[0].mount_point);
    try std.testing.expectEqualStrings("ext4", mounts[0].fs_type);

    try std.testing.expectEqualStrings("tmpfs", mounts[1].device);
    try std.testing.expectEqualStrings("/run", mounts[1].mount_point);
    try std.testing.expectEqualStrings("tmpfs", mounts[1].fs_type);

    try std.testing.expectEqualStrings("/dev/sdb1", mounts[2].device);
    try std.testing.expectEqualStrings(
        "/media/My Disk",
        mounts[2].mount_point,
    );
    try std.testing.expectEqualStrings("xfs", mounts[2].fs_type);
}

test "parseMounts accepts empty input" {
    var text: [0]u8 = .{};
    const mounts = try parseMounts(std.testing.allocator, &text, parseMount);
    defer std.testing.allocator.free(mounts);

    try std.testing.expectEqual(@as(usize, 0), mounts.len);
}

test "parseMounts cleans up when a later entry is invalid" {
    var text = ("/dev/sda1 / ext4 rw 0 0\n" ++
        "missing-fields\n").*;

    try std.testing.expectError(
        error.InvalidMountEntry,
        parseMounts(std.testing.allocator, &text, parseMount),
    );
}

test "readMounts reads a parseable procfs mount table" {
    const allocator = std.testing.allocator;

    const text = try readMounts(allocator, std.testing.io, false);
    defer allocator.free(text);

    const mounts = try parseMounts(allocator, text, parseMount);
    defer {
        for (mounts) |mount| {
            mount.deinit(allocator);
        }
        allocator.free(mounts);
    }

    try std.testing.expect(mounts.len > 0);
    for (mounts) |mount| {
        try std.testing.expect(mount.device.len > 0);
        try std.testing.expect(mount.mount_point.len > 0);
        try std.testing.expect(mount.fs_type.len > 0);
        try std.testing.expectEqual(@as(u8, '/'), mount.mount_point[0]);
    }
}

test "list returns usable mounts and deinit releases ownership" {
    var listing = try list(std.testing.allocator, std.testing.io, .{});
    defer listing.deinit(std.testing.allocator);

    try std.testing.expect(listing.items.len > 0);
    for (listing.items) |mount| {
        try std.testing.expect(mount.device.len > 0);
        try std.testing.expect(mount.mount_point.len > 0);
        try std.testing.expect(mount.fs_type.len > 0);
        try std.testing.expectEqual(@as(u8, '/'), mount.mount_point[0]);
    }
}

test "mountinfo keeps stacked XFS identities separate and decodes escapes" {
    var text = ("51 42 8:1 / /media/My\\040Disk rw shared:3 - xfs /dev/My\\040Disk rw\n" ++
        "52 51 0:44 / /media/My\\040Disk rw - tmpfs tmpfs rw\n").*;
    var listing: Listing = .{
        .items = try parseMounts(std.testing.allocator, &text, parseMountInfo),
    };
    defer listing.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 2), listing.items.len);
    const xfs_mount, const overmount = .{ listing.items[0], listing.items[1] };
    try std.testing.expectEqualStrings("/media/My Disk", xfs_mount.mount_point);
    try std.testing.expectEqualStrings("/dev/My Disk", xfs_mount.device);
    try std.testing.expectEqualStrings("xfs", xfs_mount.fs_type);
    try std.testing.expectEqualStrings(xfs_mount.mount_point, overmount.mount_point);
    try std.testing.expectEqual(@as(?u64, 51), xfs_mount.mount_id);
    try std.testing.expectEqual(@as(?u64, 52), overmount.mount_id);
}

test "XFS probe rejects a mount directory with a different mount ID" {
    try std.testing.expectError(error.mount_changed, readXfsGeometry("/", 0));
}

test "Listing ownership handles every allocation failure" {
    const scenario = struct {
        fn run(allocator: std.mem.Allocator) !void {
            const buffer = try allocator.dupe(
                u8,
                "/dev/sda1 / ext4 rw 0 0\n" ++
                    "/dev/sdb1 /media/My\\040Disk xfs rw 0 0\n",
            );
            defer allocator.free(buffer);
            // Covers failures before ownership transfers to Listing.
            const items = try parseMounts(allocator, buffer, parseMount);

            var listing: Listing = .{
                .items = items,
            };
            defer listing.deinit(allocator);

            try std.testing.expectEqualStrings(
                "/media/My Disk",
                listing.items[1].mount_point,
            );
        }
    };

    try std.testing.checkAllAllocationFailures(
        std.testing.allocator,
        scenario.run,
        .{},
    );
}
