const std = @import("std");
const c = @import("linux_libc");
const xfs = @import("xfs.zig");
const btrfs = @import("btrfs.zig");
const mergerfs = @import("mergerfs.zig");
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

pub const MergerfsInfoResult = union(enum) {
    available: mergerfs.Info,
    failed: mergerfs.ProbeError,
};

const ProbeError = error{ mount_changed, access_denied, unsupported, io_failed };

pub const MountInfo = struct {
    mount_path: []const u8,
    root_path: []const u8,
    source: []const u8,
    fs_type: []const u8,
    read_only: bool,

    pub fn deinit(self: MountInfo, allocator: std.mem.Allocator) void {
        allocator.free(self.fs_type);
        allocator.free(self.source);
        allocator.free(self.root_path);
        allocator.free(self.mount_path);
    }
};

pub const Mount = struct {
    device: []const u8,
    mount_point: [:0]const u8,
    fs_type: []const u8,
    capacity: CapacityResult,
    mount_id: ?u64 = null,
    xfs_geometry: ?XfsGeometryResult = null,
    btrfs_info: ?BtrfsInfoResult = null,
    mergerfs_info: ?MergerfsInfoResult = null,
    filesystem_root: bool = false,

    pub fn deinit(self: Mount, allocator: std.mem.Allocator) void {
        if (self.mergerfs_info) |result| {
            if (result == .available) result.available.deinit(allocator);
        }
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

pub fn openVerifiedMount(path: [:0]const u8, mount_id: u64) ProbeError!linux.fd_t {
    return openVerifiedMountWithAccess(path, mount_id, true);
}

fn openVerifiedMountWithAccess(
    path: [:0]const u8,
    mount_id: u64,
    path_only: bool,
) ProbeError!linux.fd_t {
    const result = linux.openat(linux.AT.FDCWD, path, .{
        .ACCMODE = .RDONLY,
        .CLOEXEC = true,
        .DIRECTORY = true,
        .NOFOLLOW = true,
        .PATH = path_only,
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
    const sync: u32 = if (path_only) linux.AT.STATX_DONT_SYNC else linux.AT.STATX_SYNC_AS_STAT;
    const status = linux.statx(fd, "", linux.AT.EMPTY_PATH | sync, .{ .MNT_ID = true }, &stat);
    switch (linux.errno(status)) {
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
    const fd = try openVerifiedMountWithAccess(path, mount_id, false);
    defer _ = linux.close(fd);
    return xfs.readGeometry(fd);
}

fn readBtrfsInfo(path: [:0]const u8, mount_id: u64) btrfs.ProbeError!btrfs.Info {
    const fd = try openVerifiedMountWithAccess(path, mount_id, false);
    defer _ = linux.close(fd);
    return btrfs.inspect(fd);
}

fn openMergerfsRoot(mount: *const Mount, mount_id: u64) ProbeError!linux.fd_t {
    // In a non-root bind, `.mergerfs` may be a regular file on a backing branch.
    if (!mount.filesystem_root) return error.unsupported;
    return openVerifiedMount(mount.mount_point, mount_id);
}

fn readMergerfsInfo(
    allocator: std.mem.Allocator,
    path: [:0]const u8,
    mount_id: u64,
    root: linux.fd_t,
) (mergerfs.ProbeError || std.mem.Allocator.Error)!mergerfs.Info {
    const control = try mergerfs.Control.open(root, mount_id);
    defer control.close();

    const info = try control.read(allocator);
    errdefer info.deinit(allocator);

    // Keep the original root pinned so an unmount cannot recycle its ID during the probe.
    const current_root = try openVerifiedMount(path, mount_id);
    _ = linux.close(current_root);
    return info;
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

const MountInfoFields = struct {
    id: u64,
    device_number: []const u8,
    mount_point: []const u8,
    source: []const u8,
    fs_type: []const u8,
    read_only: bool,
    root_path: []const u8,
    mount_options: []const u8,

    fn isMergerfs(self: MountInfoFields) bool {
        return isMergerfsType(self.fs_type);
    }

    fn matchesPool(self: MountInfoFields, path: []const u8, source: []const u8) !bool {
        if (!std.mem.eql(u8, self.root_path, "/") or !self.isMergerfs()) return false;
        if (!std.mem.eql(u8, path, try decodeMountField(self.mount_point))) return false;
        return std.mem.eql(u8, source, try decodeMountField(self.source));
    }
};

fn isMergerfsType(fs_type: []const u8) bool {
    return std.mem.eql(u8, fs_type, "fuse.mergerfs");
}

fn isReadOnly(options: []const u8) bool {
    // The kernel puts the access mode first in both option fields.
    const mode_end = std.mem.indexOfScalar(u8, options, ',') orelse options.len;
    return std.mem.eql(u8, options[0..mode_end], "ro");
}

fn hasSafeOptions(options: []const u8) bool {
    var nodev = false;
    var nosuid = false;
    var noexec = false;
    var tokens = std.mem.splitScalar(u8, options, ',');
    while (tokens.next()) |token| {
        if (std.mem.eql(u8, token, "nodev")) nodev = true;
        if (std.mem.eql(u8, token, "nosuid")) nosuid = true;
        if (std.mem.eql(u8, token, "noexec")) noexec = true;
    }
    return nodev and nosuid and noexec;
}

fn mountInfoFields(line: []const u8) !MountInfoFields {
    const separator = std.mem.indexOf(u8, line, " - ") orelse return error.InvalidMountEntry;
    var before = std.mem.tokenizeScalar(u8, line[0..separator], ' ');
    var after = std.mem.tokenizeScalar(u8, line[separator + 3 ..], ' ');
    const id_text = before.next() orelse return error.InvalidMountEntry;
    const id = std.fmt.parseUnsigned(u64, id_text, 10) catch return error.InvalidMountEntry;
    _ = before.next() orelse return error.InvalidMountEntry; // Parent ID.
    const device_number = before.next() orelse return error.InvalidMountEntry;
    const root = before.next() orelse return error.InvalidMountEntry;
    const mount_point = before.next() orelse return error.InvalidMountEntry;
    const mount_options = before.next() orelse return error.InvalidMountEntry;
    const fs_type = after.next() orelse return error.InvalidMountEntry;
    const source = after.next() orelse return error.InvalidMountEntry;
    const super_options = after.next() orelse return error.InvalidMountEntry;
    return .{
        .id = id,
        .device_number = device_number,
        .mount_point = mount_point,
        .source = source,
        .fs_type = fs_type,
        .read_only = isReadOnly(mount_options) or isReadOnly(super_options),
        .root_path = root,
        .mount_options = mount_options,
    };
}

fn parseMountInfo(allocator: std.mem.Allocator, line: []u8) !Mount {
    const fields = try mountInfoFields(line);
    var mount = try makeMount(
        allocator,
        .{ fields.source, fields.mount_point, fields.fs_type },
        fields.id,
    );
    mount.filesystem_root = std.mem.eql(u8, fields.root_path, "/");
    return mount;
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

pub fn mountInfo(allocator: std.mem.Allocator, io: std.Io, mount_id: u64) !?MountInfo {
    const buffer = try readMounts(allocator, io, true);
    defer allocator.free(buffer);
    const fields = (try findMountInfo(buffer, mount_id)) orelse return null;

    const mount_path = try allocator.dupe(u8, try decodeMountField(fields.mount_point));
    errdefer allocator.free(mount_path);
    const root_path = try allocator.dupe(u8, try decodeMountField(fields.root_path));
    errdefer allocator.free(root_path);
    const source = try allocator.dupe(u8, try decodeMountField(fields.source));
    errdefer allocator.free(source);
    const fs_type = try allocator.dupe(u8, try decodeMountField(fields.fs_type));
    return .{
        .mount_path = mount_path,
        .root_path = root_path,
        .source = source,
        .fs_type = fs_type,
        .read_only = fields.read_only,
    };
}

pub fn isMergerfsBackingType(fs_type: []const u8) bool {
    return std.mem.eql(u8, fs_type, "ext4") or std.mem.eql(u8, fs_type, "xfs");
}

/// Verify the pinned mount's exact path and reject aliases and nested mounts.
pub fn mergerfsBacking(
    allocator: std.mem.Allocator,
    io: std.Io,
    path: []const u8,
    id: u64,
) !?struct { fs_type: []const u8, read_only: bool } {
    const buffer = try readMounts(allocator, io, true);
    defer allocator.free(buffer);
    const fields = (try findMountInfo(buffer, id)) orelse return null;
    if (!isMergerfsBackingType(fields.fs_type) or !std.mem.eql(u8, fields.root_path, "/") or
        !std.mem.eql(u8, fields.mount_point, path)) return null;

    var lines = std.mem.tokenizeScalar(u8, buffer, '\n');
    while (lines.next()) |line| {
        const other = try mountInfoFields(line);
        if (other.id == id) continue;
        if (std.mem.eql(u8, other.device_number, fields.device_number) or
            std.mem.eql(u8, other.mount_point, path) or strictDescendant(path, other.mount_point))
            return null;
    }
    return .{
        .fs_type = if (std.mem.eql(u8, fields.fs_type, "ext4")) "ext4" else "xfs",
        .read_only = fields.read_only,
    };
}

/// Checks the kernel table; keep the path's verified mount FD pinned across this check.
pub fn matchesMergerfsMount(
    allocator: std.mem.Allocator,
    io: std.Io,
    path: []const u8,
    mount_id: u64,
    read_only: bool,
    source: []const u8,
) !bool {
    const buffer = try readMounts(allocator, io, true);
    defer allocator.free(buffer);
    const fields = (try findMountInfo(buffer, mount_id)) orelse return false;
    return fields.read_only == read_only and
        hasSafeOptions(fields.mount_options) and try fields.matchesPool(path, source);
}

fn findMountInfo(buffer: []u8, mount_id: u64) !?MountInfoFields {
    var lines = std.mem.tokenizeScalar(u8, buffer, '\n');
    while (lines.next()) |line| {
        const fields = try mountInfoFields(line);
        if (fields.id == mount_id) return fields;
    }
    return null;
}

/// Finds a launcher nonce without opening the pool or waiting for the FUSE connection.
pub fn mergerfsMountId(io: std.Io, path: []const u8, source: []const u8) !?u64 {
    const allocator = std.heap.page_allocator;
    const buffer = try readMounts(allocator, io, true);
    defer allocator.free(buffer);
    var lines = std.mem.tokenizeScalar(u8, buffer, '\n');
    while (lines.next()) |line| {
        const fields = try mountInfoFields(line);
        if (try fields.matchesPool(path, source)) return fields.id;
    }
    return null;
}

pub fn hasMergerfsBelow(io: std.Io, path: []const u8) !bool {
    const allocator = std.heap.page_allocator;
    const buffer = try readMounts(allocator, io, true);
    defer allocator.free(buffer);
    var lines = std.mem.tokenizeScalar(u8, buffer, '\n');
    while (lines.next()) |line| {
        const fields = try mountInfoFields(line);
        if (!fields.isMergerfs()) continue;
        if (strictDescendant(path, try decodeMountField(fields.mount_point))) return true;
    }
    return false;
}

/// Reject overmounts of an existing mount or a directory containing a mount.
pub fn hasMountAtOrBelow(allocator: std.mem.Allocator, io: std.Io, path: []const u8) !bool {
    const buffer = try readMounts(allocator, io, true);
    defer allocator.free(buffer);
    var lines = std.mem.tokenizeScalar(u8, buffer, '\n');
    while (lines.next()) |line| {
        const fields = try mountInfoFields(line);
        const point = try decodeMountField(fields.mount_point);
        if (std.mem.eql(u8, path, point) or strictDescendant(path, point)) return true;
    }
    return false;
}

pub fn btrfsFilesystem(path: [:0]const u8, mount_id: u64) !btrfs.Filesystem {
    const fd = try openVerifiedMountWithAccess(path, mount_id, false);
    defer _ = linux.close(fd);
    return btrfs.filesystem(fd);
}

fn strictDescendant(parent: []const u8, path: []const u8) bool {
    if (path.len <= parent.len or !std.mem.startsWith(u8, path, parent)) return false;
    return std.mem.eql(u8, parent, "/") or path[parent.len] == '/';
}

fn inspectMergerfsMounts(allocator: std.mem.Allocator, io: std.Io, items: []Mount) !void {
    const Pending = struct { mount: *Mount, root: linux.fd_t };
    var pending: std.AutoHashMapUnmanaged(u64, Pending) = .empty;
    defer {
        var entries = pending.valueIterator();
        while (entries.next()) |entry| _ = linux.close(entry.root);
        pending.deinit(allocator);
    }

    for (items) |*mount| {
        if (!isMergerfsType(mount.fs_type)) continue;
        const id = mount.mount_id.?;
        const root = openMergerfsRoot(mount, id) catch |err| {
            mount.mergerfs_info = .{ .failed = err };
            continue;
        };
        errdefer _ = linux.close(root);
        try pending.putNoClobber(allocator, id, .{ .mount = mount, .root = root });
        mount.mergerfs_info = .{ .failed = error.mount_changed };
    }
    if (pending.count() == 0) return;

    // IDs can be reused after unmount. Confirm the subtype and source in a fresh table
    // while holding the FDs, with just one extra snapshot for the entire listing.
    const snapshot = readMounts(allocator, io, true) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => {
            var entries = pending.valueIterator();
            while (entries.next()) |entry| {
                entry.mount.mergerfs_info = .{ .failed = error.io_failed };
            }
            return;
        },
    };
    defer allocator.free(snapshot);
    var lines = std.mem.tokenizeScalar(u8, snapshot, '\n');
    while (lines.next()) |line| {
        const fields = mountInfoFields(line) catch continue;
        const pending_entry = pending.fetchRemove(fields.id) orelse continue;
        const mount, const root = .{ pending_entry.value.mount, pending_entry.value.root };
        defer _ = linux.close(root);
        if (!(fields.matchesPool(mount.mount_point, mount.device) catch false)) continue;
        mount.mergerfs_info = if (readMergerfsInfo(allocator, mount.mount_point, fields.id, root)) |info|
            .{ .available = info }
        else |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => |probe_error| .{ .failed = probe_error },
        };
    }
}

pub fn list(
    allocator: std.mem.Allocator,
    io: std.Io,
    options: struct {
        include_capacity: bool = true,
        include_mount_ids: bool = false,
        include_xfs_geometry: bool = false,
        include_btrfs_info: bool = false,
        include_mergerfs_info: bool = false,
    },
) !Listing {
    const with_mount_ids = options.include_mount_ids or
        options.include_xfs_geometry or options.include_btrfs_info or options.include_mergerfs_info;
    const buffer = try readMounts(allocator, io, with_mount_ids);
    defer allocator.free(buffer);

    const items = if (with_mount_ids)
        try parseMounts(allocator, buffer, parseMountInfo)
    else
        try parseMounts(allocator, buffer, parseMount);

    var listing: Listing = .{ .items = items };
    errdefer listing.deinit(allocator);
    for (items) |*mount| {
        if (options.include_capacity) mount.capacity = readCapacity(mount.mount_point);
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

    if (options.include_mergerfs_info) try inspectMergerfsMounts(allocator, io, items);
    return listing;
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

test "mergerfs mountinfo matches the decoded target and nonce on the filesystem root only" {
    var pool = ("91 42 0:44 / /media/My\\040Pool rw,nodev,nosuid,noexec" ++
        " - fuse.mergerfs exact\\040nonce ro,user_id=0").*;
    const fields = try mountInfoFields(&pool);
    try std.testing.expect(try fields.matchesPool("/media/My Pool", "exact nonce"));
    try std.testing.expect(fields.read_only);
    try std.testing.expect(hasSafeOptions(fields.mount_options));

    var unrelated = "92 42 0:44 / /media/MyPool rw - fuse.mergerfs other rw,user_id=0".*;
    const unrelated_fields = try mountInfoFields(&unrelated);
    try std.testing.expect(!try unrelated_fields.matchesPool("/media/MyPool", "exact"));
    try std.testing.expect(!unrelated_fields.read_only);
    try std.testing.expect(!hasSafeOptions(unrelated_fields.mount_options));

    var bind = "93 42 0:44 /private /media/bind ro - fuse.mergerfs exact rw".*;
    const bound_mount = try parseMountInfo(std.testing.allocator, &bind);
    defer bound_mount.deinit(std.testing.allocator);
    try std.testing.expectError(
        error.unsupported,
        openMergerfsRoot(&bound_mount, 93),
    );

    var generic_fuse = "94 42 0:45 / /mnt/generic ro - fuse exact rw".*;
    const generic_fields = try mountInfoFields(&generic_fuse);
    try std.testing.expect(!try generic_fields.matchesPool("/mnt/generic", "exact"));
}

test "mergerfs branch descendant paths follow directory components" {
    try std.testing.expect(strictDescendant("/mnt/branch", "/mnt/branch/nested"));
    try std.testing.expect(strictDescendant("/", "/mnt"));
    try std.testing.expect(!strictDescendant("/mnt/branch", "/mnt/branch-other"));
    try std.testing.expect(!strictDescendant("/mnt/branch", "/mnt/branch"));
    try std.testing.expect(!strictDescendant("/", "/"));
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
