const std = @import("std");
const blkid = @import("ext4_native");
const btrfs = @import("btrfs.zig");
const snapraid = @import("../../../features/storage/snapraid/types.zig");
const linux = std.os.linux;
const Dir = std.Io.Dir;
const Allocator = std.mem.Allocator;

pub const KernelName = [64:0]u8;
const Text = [256:0]u8;
const block_info_limit: std.Io.Limit = .limited(8 * 1024 * 1024);

pub const Kind = enum { disk, partition };

const Device = struct {
    major: u32 = 0,
    minor: u32 = 0,

    fn parse(value: []const u8) !Device {
        const colon = std.mem.indexOfScalar(u8, value, ':') orelse
            return error.TargetMetadataUnavailable;
        return .{
            .major = try decimal(u32, value[0..colon]),
            .minor = try decimal(u32, value[colon + 1 ..]),
        };
    }

    fn eql(a: Device, b: Device) bool {
        return a.major == b.major and a.minor == b.minor;
    }

    fn backing(stat: linux.Statx) Device {
        return .{ .major = stat.dev_major, .minor = stat.dev_minor };
    }

    fn node(stat: linux.Statx) Device {
        return .{ .major = stat.rdev_major, .minor = stat.rdev_minor };
    }
};

pub const Target = struct {
    name: KernelName = @splat(0),
    parent_name: KernelName = @splat(0),
    kind: Kind = .disk,
    size_bytes: u64 = 0,
    sector_bytes: u32 = 0,
    partition_number: u32 = 0,
    start_bytes: u64 = 0,
    disk_id: Text = @splat(0),
    model: Text = @splat(0),
    serial: Text = @splat(0),
    wwn: Text = @splat(0),
    partition_uuid: Text = @splat(0),
    disk: Device = .{},
    device: Device = .{},
    diskseq: u64 = 0,
    sysfs_inode: u64 = 0,
    parent_size_bytes: u64 = 0,

    pub fn eql(a: Target, b: Target) bool {
        return a.kind == b.kind and a.device.eql(b.device) and a.disk.eql(b.disk) and
            a.diskseq == b.diskseq and a.sysfs_inode == b.sysfs_inode and
            a.size_bytes == b.size_bytes and a.sector_bytes == b.sector_bytes and
            a.parent_size_bytes == b.parent_size_bytes and a.start_bytes == b.start_bytes and
            a.partition_number == b.partition_number and
            sameZ(&a.name, &b.name) and sameZ(&a.parent_name, &b.parent_name) and
            sameZ(&a.disk_id, &b.disk_id) and sameZ(&a.partition_uuid, &b.partition_uuid);
    }

    pub fn fingerprint(self: *const Target, hash: *std.crypto.hash.Blake3) void {
        const numbers = .{
            @as(u8, @backingInt(self.kind)), self.device.major, self.device.minor,
            self.disk.major,                 self.disk.minor,   self.diskseq,
            self.sysfs_inode,                self.size_bytes,   self.sector_bytes,
            self.parent_size_bytes,          self.start_bytes,  self.partition_number,
        };
        inline for (numbers) |number| {
            var bytes: [@sizeOf(@TypeOf(number))]u8 = undefined;
            std.mem.writeInt(@TypeOf(number), &bytes, number, .little);
            hash.update(&bytes);
        }
        for ([_][]const u8{ &self.name, &self.parent_name, &self.disk_id, &self.partition_uuid }) |text| {
            hash.update(std.mem.sliceTo(text, 0));
            hash.update(&.{0});
        }
    }

    pub fn overlapsMount(self: *const Target, device_name: []const u8, parent: ?[]const u8) bool {
        const name = std.mem.sliceTo(&self.name, 0);
        if (same(name, device_name) or same(std.mem.sliceTo(&self.parent_name, 0), device_name)) {
            return true;
        }
        return self.kind == .disk and same(name, parent orelse return false);
    }
};

pub const Reason = enum {
    metadata_unavailable,
    unsupported_target,
    unsupported_geometry,
    missing_disk_id,
    ambiguous_disk_id,
    disk_not_allowed,
    protected_device,
    read_only,
    busy,
    has_partitions,
};

pub const Candidate = struct {
    target: Target,
    reason: ?Reason = null,
};

/// Reserve the whole backing disk even when the filesystem is offline, the array
/// has been archived, or the administrator has not yet assigned the target.
pub const Reservations = struct {
    targets: []const snapraid.Target = &.{},
    unresolved: bool = false,
    recovery_target_id: ?[]const u8 = null,

    pub fn protects(self: Reservations, disk: *const Target) bool {
        if (self.unresolved) return true;
        for (self.targets) |target| {
            if (target.retired_disk_id) |retired| {
                if (matchesDiskId(disk, retired)) return true;
                if (self.recovery_target_id) |id| {
                    if (same(target.id, id) and same(std.mem.sliceTo(&disk.disk_id, 0), target.disk_id))
                        continue;
                }
            }
            if (matchesDiskId(disk, target.disk_id)) return true;
        }
        return false;
    }
};

pub const ManagedLoop = struct {
    name: KernelName,
    image: []const u8,
};

pub const Policy = struct {
    disk_ids: []const []const u8,
    protected_paths: []const [:0]const u8,
    reservations: Reservations = .{},
    managed_loops: []const ManagedLoop = &.{},
};

pub const Claim = struct {
    fd: linux.fd_t,

    pub fn deinit(self: Claim) void {
        close(self.fd);
    }
};

pub fn list(io: std.Io, allocator: Allocator, policy: Policy) ![]Candidate {
    var items: std.ArrayList(Candidate) = .empty;
    defer items.deinit(allocator);
    try discover(io, allocator, policy, &items);
    for (items.items) |candidate| {
        if (candidate.reason == null) {
            try applySystemChecks(io, allocator, policy, items.items);
            try checkPartitionTables(items.items);
            break;
        }
    }
    std.mem.sort(Candidate, items.items, {}, lessThan);
    return items.toOwnedSlice(allocator);
}

fn discover(
    io: std.Io,
    allocator: Allocator,
    policy: Policy,
    items: *std.ArrayList(Candidate),
) !void {
    const root = try Dir.openDirAbsolute(io, "/sys/block", .{ .iterate = true });
    defer root.close(io);
    var complete_ids = true;
    var iterator = root.iterate();
    while (try iterator.next(io)) |entry| {
        const name = kernelName(entry.name) catch {
            complete_ids = false;
            continue;
        };
        try discoverDisk(io, allocator, root, name, policy.managed_loops, items, &complete_ids);
    }
    for (items.items) |*candidate| {
        candidate.reason = if (policy.reservations.protects(&candidate.target))
            .protected_device
        else
            authorizeWithLoops(candidate, items.items, complete_ids, policy.disk_ids, policy.managed_loops);
    }
}

/// Returns the approved disk followed by every child, in partition-number order.
pub fn editTargets(
    io: std.Io,
    allocator: Allocator,
    policy: Policy,
    disk_name: []const u8,
) ![]Target {
    _ = kernelName(disk_name) catch return error.UnsupportedTarget;
    var items: std.ArrayList(Candidate) = .empty;
    defer items.deinit(allocator);
    try discover(io, allocator, policy, &items);
    const group = try editGroup(items.items, disk_name);
    try checkEditSystem(io, allocator, policy, group);

    const disk = &group[0].target;
    const fd = try openDevice(std.mem.sliceTo(&disk.name, 0), disk.device, .{});
    defer close(fd);
    try checkEditTable(fd, group);

    const targets = try allocator.alloc(Target, group.len);
    for (targets, group) |*target, *candidate| target.* = candidate.target;
    return targets;
}

pub fn claimEdit(
    io: std.Io,
    allocator: Allocator,
    selected: []const Target,
    policy: Policy,
) !Claim {
    if (selected.len == 0 or selected[0].kind != .disk) return error.UnsupportedTarget;
    const disk = &selected[0];
    const name = std.mem.sliceTo(&disk.name, 0);
    _ = kernelName(name) catch return error.UnsupportedTarget;
    try revalidateEdit(io, allocator, selected, policy, null);
    const fd = try openDevice(name, disk.device, .{ .ACCMODE = .RDWR, .EXCL = true });
    errdefer close(fd);
    try verifyFd(fd, disk);
    try revalidateEdit(io, allocator, selected, policy, fd);
    try verifyFd(fd, disk);
    return .{ .fd = fd };
}

fn revalidateEdit(
    io: std.Io,
    allocator: Allocator,
    selected: []const Target,
    policy: Policy,
    held_fd: ?linux.fd_t,
) !void {
    var items: std.ArrayList(Candidate) = .empty;
    defer items.deinit(allocator);
    try discover(io, allocator, policy, &items);
    const group = try editGroup(items.items, std.mem.sliceTo(&selected[0].name, 0));
    if (selected.len != group.len) return error.TargetChanged;
    try checkEditSystem(io, allocator, policy, group);
    if (held_fd) |fd| {
        try checkEditTable(fd, group);
    } else {
        const disk = &group[0].target;
        const fd = try openDevice(std.mem.sliceTo(&disk.name, 0), disk.device, .{});
        defer close(fd);
        try checkEditTable(fd, group);
    }
    try matchEditSnapshot(selected, group);
}

fn editGroup(items: []Candidate, disk_name: []const u8) ![]Candidate {
    for (items, 0..) |*item, index| {
        if (!same(disk_name, std.mem.sliceTo(&item.target.name, 0))) continue;
        if (item.target.kind != .disk) return error.UnsupportedTarget;
        var end = index + 1;
        while (end < items.len and items[end].target.kind == .partition) : (end += 1) {}
        const group = items[index..end];
        if (item.reason == .has_partitions) item.reason = null;
        for (group) |*candidate| {
            if (candidate.reason == .metadata_unavailable) return error.TargetMetadataUnavailable;
        }
        std.mem.sort(Candidate, group[1..], {}, partitionLessThan);
        return group;
    }
    return error.TargetChanged;
}

fn partitionLessThan(_: void, a: Candidate, b: Candidate) bool {
    return a.target.partition_number < b.target.partition_number;
}

fn matchEditSnapshot(selected: []const Target, group: []const Candidate) !void {
    if (selected.len != group.len) return error.TargetChanged;
    for (selected, group) |*expected, *actual| {
        if (!expected.eql(actual.target)) return error.TargetChanged;
    }
}

fn checkEditSystem(
    io: std.Io,
    allocator: Allocator,
    policy: Policy,
    group: []Candidate,
) !void {
    try checkEditCandidates(group);
    try applySystemChecks(io, allocator, policy, group);
    for (group) |*candidate| try enforce(candidate.reason);
}

fn checkEditCandidates(group: []const Candidate) !void {
    const disk = &group[0].target;
    for (group) |*candidate| try enforce(candidate.reason);
    if (disk.sector_bytes < 512 or !std.math.isPowerOfTwo(disk.sector_bytes)) {
        return error.UnsupportedGeometry;
    }
    for (group, 0..) |*candidate, index| {
        const target = &candidate.target;
        if (target.start_bytes % disk.sector_bytes != 0 or
            target.size_bytes % disk.sector_bytes != 0) return error.UnsupportedGeometry;
        if (index == 0) continue;
        // Refuse ambiguous kernel topology even when the reported extents do not overlap.
        if (target.partition_number <= group[index - 1].target.partition_number or
            !sameZ(&target.parent_name, &disk.name)) return error.TargetMetadataUnavailable;
        for (group[0..index]) |*previous| {
            if (target.device.eql(previous.target.device) or
                sameZ(&target.name, &previous.target.name)) return error.TargetMetadataUnavailable;
        }
    }
}

fn checkEditTable(fd: linux.fd_t, group: []Candidate) !void {
    const disk = &group[0].target;
    try verifyFd(fd, disk);
    if (try probePartitionTableMode(fd, group[1..], .edit)) return error.ProtectedTarget;
    try verifyFd(fd, disk);
}

pub fn claim(io: std.Io, allocator: Allocator, selected: Target, policy: Policy) !Claim {
    try revalidate(io, allocator, selected, policy);
    const fd = try openDevice(std.mem.sliceTo(&selected.name, 0), selected.device, .{
        .ACCMODE = .RDWR,
        .EXCL = true,
    });
    errdefer close(fd);
    try verifyFd(fd, &selected);
    try revalidate(io, allocator, selected, policy);
    try verifyFd(fd, &selected);
    return .{ .fd = fd };
}

fn revalidate(io: std.Io, allocator: Allocator, selected: Target, policy: Policy) !void {
    const candidates = try list(io, allocator, policy);
    defer allocator.free(candidates);
    for (candidates) |*candidate| {
        if (!sameZ(&candidate.target.name, &selected.name)) continue;
        if (candidate.reason == .metadata_unavailable) return error.TargetMetadataUnavailable;
        if (!selected.eql(candidate.target)) return error.TargetChanged;
        return enforce(candidate.reason);
    }
    return error.TargetChanged;
}

fn enforce(reason: ?Reason) !void {
    return switch (reason orelse return) {
        .metadata_unavailable => error.TargetMetadataUnavailable,
        .unsupported_target, .has_partitions => error.UnsupportedTarget,
        .unsupported_geometry => error.UnsupportedGeometry,
        .missing_disk_id, .ambiguous_disk_id, .disk_not_allowed => error.TargetNotAllowed,
        .protected_device => error.ProtectedTarget,
        .read_only => error.ReadOnly,
        .busy => error.Busy,
    };
}

/// A udev link is a conservative guard/hint, never proof of a positive match.
pub fn uuidDevice(target: snapraid.Target) !?linux.Statx {
    var buffer: [linux.PATH_MAX]u8 = undefined;
    const path = std.mem.printSentinel(&buffer, "/dev/disk/by-uuid/{s}", .{target.uuid}, 0) catch
        return error.SnapraidProtected;
    var stat: linux.Statx = undefined;
    switch (linux.errno(linux.statx(linux.AT.FDCWD, path, 0, .{ .TYPE = true }, &stat))) {
        .NOENT => return null,
        .SUCCESS => {},
        else => return error.SnapraidProtected,
    }
    if (!stat.mask.TYPE or stat.mode & linux.S.IFMT != linux.S.IFBLK)
        return error.SnapraidProtected;
    return stat;
}

/// Scan the kernel inventory, including partitions and virtual devices. A udev
/// link can expose a conflict but cannot prove either absence or uniqueness.
pub fn verifyRecoveryIdentity(io: std.Io, target: snapraid.Target, allow_present: bool) !void {
    const retired = target.retired_disk_id orelse return error.SnapraidProtected;
    if (retired.len == 0 or !isUuid(target.uuid)) return error.SnapraidProtected;

    const blocks = try Dir.openDirAbsolute(io, "/sys/dev/block", .{ .iterate = true });
    defer blocks.close(io);
    var replacement_seq: ?u64 = null;
    var match_seq: ?u64 = null;
    var match_device: ?Device = null;
    var iterator = blocks.iterate();
    while (try iterator.next(io)) |entry| {
        const dir = try blocks.openDir(io, entry.name, .{});
        defer dir.close(io);
        const device = try Device.parse(entry.name);
        if (!device.eql(try readDevice(io, dir))) return error.TargetChanged;
        var buffer: [linux.PATH_MAX]u8 = undefined;
        const event = try readValue(dir, io, "uevent", &buffer);
        const name = try kernelName(try eventValue(event, "DEVNAME=") orelse return error.TargetChanged);
        const kind = try eventValue(event, "DEVTYPE=") orelse return error.TargetChanged;
        const seq = try decimal(u64, try eventValue(event, "DISKSEQ=") orelse return error.TargetChanged);
        if (seq == 0) return error.TargetChanged;
        if (same(kind, "disk")) {
            var disk: Target = .{};
            try readDiskId(io, dir, &disk);
            if (matchesDiskId(&disk, retired)) return error.SnapraidProtected;
            if (matchesDiskId(&disk, target.disk_id)) {
                if (replacement_seq != null or !same(std.mem.sliceTo(&disk.disk_id, 0), target.disk_id))
                    return error.SnapraidProtected;
                const n = try blocks.readLink(io, entry.name, &buffer);
                if (!try physicalPath(buffer[0..n], "../../devices/") or try hasEntries(dir, io, "slaves"))
                    return error.SnapraidProtected;
                replacement_seq = seq;
            }
        } else if (!same(kind, "partition")) return error.TargetChanged;

        const bytes = try sectorBytes(try readValue(dir, io, "size", &buffer));
        // Unbound loop devices have no readable sectors or backing store.
        if (bytes == 0 and device.major == 7) continue;
        const fd = try openMember(std.mem.sliceTo(&name, 0), device.major, device.minor);
        defer close(fd);
        if (device.major == 11) {
            // An empty SCSI optical drive can report nonzero capacity.
            switch (try checked(linux.ioctl(fd, 0x5326, std.math.maxInt(c_int)))) { // CDROM_DRIVE_STATUS
                1, 2 => continue, // CDS_NO_DISC, CDS_TRAY_OPEN
                4 => {}, // CDS_DISC_OK
                else => return error.TargetMetadataUnavailable,
            }
        }
        if (bytes == 0 or try blockIoctl(fd, linux.IOCTL.IOR(0x12, 114, usize), u64) != bytes)
            return error.TargetChanged;
        const matched = try probeRecoveryUuid(fd, target.uuid);
        if (try blockIoctl(fd, linux.IOCTL.IOR(0x12, 128, u64), u64) != seq)
            return error.TargetChanged;
        if (!matched) continue;
        if (!allow_present or match_seq != null) return error.SnapraidProtected;
        match_seq = seq;
        match_device = device;
    }
    // DISKSEQ identifies one disk generation and is shared by its partitions.
    if (replacement_seq == null or (allow_present and match_seq != replacement_seq))
        return error.SnapraidProtected;
    if (try uuidDevice(target)) |stat| {
        const device = match_device orelse return error.SnapraidProtected;
        if (!device.eql(.node(stat))) return error.SnapraidProtected;
    }
}

fn probeRecoveryUuid(fd: linux.fd_t, uuid: []const u8) !bool {
    const probe = blkid.blkid_new_probe() orelse return error.TargetMetadataUnavailable;
    defer blkid.blkid_free_probe(probe);
    if (blkid.blkid_probe_set_device(probe, fd, 0, 0) != 0 or
        blkid.blkid_probe_enable_superblocks(probe, 1) != 0 or
        blkid.blkid_probe_set_superblocks_flags(probe, blkid.BLKID_SUBLKS_UUID | blkid.BLKID_SUBLKS_TYPE) != 0)
        return error.TargetMetadataUnavailable;
    switch (blkid.blkid_do_safeprobe(probe)) {
        1 => return false, // No signature.
        0 => {},
        else => return error.TargetMetadataUnavailable, // Ambiguous or unreadable.
    }
    if (blkid.blkid_probe_has_value(probe, "UUID") == 0) return false;
    var actual: [*c]const u8 = null;
    if (blkid.blkid_probe_lookup_value(probe, "UUID", &actual, null) != 0)
        return error.TargetMetadataUnavailable;
    return std.ascii.eqlIgnoreCase(try blkidText(actual), uuid);
}

pub fn openMember(name: [:0]const u8, major: u32, minor: u32) !linux.fd_t {
    return openDevice(name, .{ .major = major, .minor = minor }, .{ .NONBLOCK = true });
}

fn openDevice(name: [:0]const u8, expected: Device, flags: linux.O) !linux.fd_t {
    const dev_dir = try openAt(linux.AT.FDCWD, "/dev", .{
        .PATH = true,
        .DIRECTORY = true,
        .NOFOLLOW = true,
    });
    defer close(dev_dir);
    // Reject non-block nodes before opening for I/O, then verify the actual held descriptor.
    try verifyNode(expected, try statAt(dev_dir, name, linux.AT.SYMLINK_NOFOLLOW));
    var options = flags;
    options.NOFOLLOW = true;
    const fd = try openAt(dev_dir, name, options);
    errdefer close(fd);
    try verifyNode(expected, try statAt(fd, "", linux.AT.EMPTY_PATH));
    return fd;
}

fn verifyNode(expected: Device, stat: linux.Statx) !void {
    if (stat.mode & linux.S.IFMT != linux.S.IFBLK or !expected.eql(.node(stat))) {
        return error.TargetChanged;
    }
}

fn verifyFd(fd: linux.fd_t, selected: *const Target) !void {
    try verifyGeometry(fd, selected);
    const read_only = try blockIoctl(fd, linux.IOCTL.IO(0x12, 94), c_int); // BLKROGET
    if (read_only != 0) return error.ReadOnly;
}

fn verifyGeometry(fd: linux.fd_t, target: *const Target) !void {
    const sequence = try blockIoctl(fd, linux.IOCTL.IOR(0x12, 128, u64), u64); // BLKGETDISKSEQ
    const bytes = try blockIoctl(fd, linux.IOCTL.IOR(0x12, 114, usize), u64); // BLKGETSIZE64
    const sector = try blockIoctl(fd, linux.IOCTL.IO(0x12, 104), u32); // BLKSSZGET
    if (sequence != target.diskseq or bytes != target.size_bytes or
        sector != target.sector_bytes) return error.TargetChanged;
}

fn blockIoctl(fd: linux.fd_t, request: u32, comptime T: type) !T {
    var value: T = 0;
    _ = try checked(linux.ioctl(fd, request, @intFromPtr(&value)));
    return value;
}

fn discoverDisk(
    io: std.Io,
    allocator: Allocator,
    root: Dir,
    name: KernelName,
    managed_loops: []const ManagedLoop,
    items: *std.ArrayList(Candidate),
    complete_ids: *bool,
) !void {
    const kernel_name = std.mem.sliceTo(&name, 0);
    const dir = root.openDir(io, kernel_name, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    defer dir.close(io);
    const managed_loop = findManagedLoop(managed_loops, kernel_name);
    var disk: Candidate = .{ .target = .{ .name = name, .parent_name = name } };
    readDiskId(io, dir, &disk.target) catch |err| {
        try checkMetadataError(err);
        complete_ids.* = false;
        disk.reason = .metadata_unavailable;
    };
    if (managed_loop) |entry| {
        if (disk.target.disk_id[0] == 0) setLoopDiskId(&disk.target.disk_id, entry.image);
    }
    readDisk(io, root, dir, managed_loop != null, &disk) catch |err| {
        try checkMetadataError(err);
        disk.reason = .metadata_unavailable;
    };
    const disk_index = items.items.len;
    try items.append(allocator, disk);
    const partition_start = items.items.len;
    var unknown_partition = false;
    var iterator = dir.iterate();
    while (try iterator.next(io)) |entry| {
        if (entry.kind != .directory) continue;
        const child = dir.openDir(io, entry.name, .{ .follow_symlinks = false }) catch |err| {
            try checkMetadataError(err);
            unknown_partition = true;
            continue;
        };
        defer child.close(io);
        var buffer: [64]u8 = undefined;
        const number = readValue(child, io, "partition", &buffer) catch |err| {
            if (err == error.FileNotFound) continue;
            try checkMetadataError(err);
            unknown_partition = true;
            continue;
        };
        const partition_name = kernelName(entry.name) catch {
            unknown_partition = true;
            continue;
        };
        var candidate = disk;
        candidate.target.kind = .partition;
        candidate.target.name = partition_name;
        candidate.target.size_bytes = 0;
        candidate.target.device = .{};
        readPartition(io, child, number, &candidate) catch |err| {
            try checkMetadataError(err);
            unknown_partition = true;
            candidate.reason = .metadata_unavailable;
        };
        try items.append(allocator, candidate);
    }
    const partitions = items.items[partition_start..];
    if (unknown_partition) {
        for (items.items[disk_index..]) |*candidate| candidate.reason = .metadata_unavailable;
    } else if (partitions.len != 0) {
        if (disk.reason == null) items.items[disk_index].reason = .has_partitions;
        rejectOverlapping(partitions);
    }
}

fn readDiskId(io: std.Io, dir: Dir, target: *Target) !void {
    // Prefer a kernel WWID over a serial. Never use a kernel name as an authorization ID.
    target.wwn = try optionalText(io, dir, &.{ "wwid", "device/wwid" });
    target.serial = try optionalText(io, dir, &.{ "serial", "device/serial" });
    target.disk_id = if (target.wwn[0] != 0) target.wwn else target.serial;
    if (target.disk_id[0] == 0) {
        const backing = try optionalText(io, dir, &.{"loop/backing_file"});
        const backing_slice = std.mem.sliceTo(&backing, 0);
        if (backing_slice.len > 0 and backing_slice.len <= target.disk_id.len - 1 - "loop:".len) {
            setLoopDiskId(&target.disk_id, backing_slice);
            target.serial = target.disk_id;
        }
    }
}

fn matchesDiskId(disk: *const Target, id: []const u8) bool {
    return id.len != 0 and (same(id, std.mem.sliceTo(&disk.disk_id, 0)) or
        same(id, std.mem.sliceTo(&disk.wwn, 0)) or same(id, std.mem.sliceTo(&disk.serial, 0)));
}

/// In contrast to destructive authorization, a secondary ID collision is
/// sufficient to reserve a disk, but never sufficient to identify a member.
pub fn findDisk(io: std.Io, id: []const u8) !KernelName {
    const is_loop = std.mem.startsWith(u8, id, "loop:");
    const root = try Dir.openDirAbsolute(io, "/sys/block", .{ .iterate = true });
    defer root.close(io);
    var result: ?KernelName = null;
    var iterator = root.iterate();
    while (try iterator.next(io)) |entry| {
        const dir = try root.openDir(io, entry.name, .{});
        defer dir.close(io);
        var disk: Target = .{};
        try readDiskId(io, dir, &disk);
        if (!matchesDiskId(&disk, id)) continue;
        if (result != null or !same(std.mem.sliceTo(&disk.disk_id, 0), id))
            return error.TargetMetadataUnavailable;
        var link: [linux.PATH_MAX]u8 = undefined;
        const n = try root.readLink(io, entry.name, &link);
        const valid_type = if (is_loop)
            std.mem.startsWith(u8, entry.name, "loop") and (try readDevice(io, dir)).major == 7
        else
            try physicalPath(link[0..n], "../devices/");
        if (!valid_type or try hasEntries(dir, io, "slaves"))
            return error.UnsupportedTarget;
        result = try kernelName(entry.name);
    }
    return result orelse error.DeviceNotFound;
}

pub fn deviceName(io: std.Io, major: u32, minor: u32, parent: bool) !KernelName {
    var path: [64]u8 = undefined;
    const sys = try std.mem.print(&path, "/sys/dev/block/{d}:{d}", .{ major, minor });
    const dir = try Dir.openDirAbsolute(io, sys, .{});
    defer dir.close(io);
    const device = try readDevice(io, dir);
    if (device.major != major or device.minor != minor) return error.TargetChanged;
    var buffer: [linux.PATH_MAX]u8 = undefined;
    const event = try readValue(dir, io, "uevent", &buffer);
    if (parent and same(try eventValue(event, "DEVTYPE=") orelse "", "partition")) {
        const disk = try dir.openDir(io, "..", .{});
        defer disk.close(io);
        const info = try readValue(disk, io, "uevent", &buffer);
        return kernelName(try eventValue(info, "DEVNAME=") orelse return error.TargetChanged);
    }
    return kernelName(try eventValue(event, "DEVNAME=") orelse return error.TargetChanged);
}

pub fn verifyParentDisk(io: std.Io, major: u32, minor: u32, disk_id: []const u8) !void {
    const expected = try findDisk(io, disk_id);
    const parent = try deviceName(io, major, minor, true);
    if (!sameZ(&parent, &expected)) return error.TargetChanged;
}

/// Reads the canonical ID, then applies the same uniqueness and physical-disk
/// checks used to verify an already registered filesystem.
pub fn discoverParentDiskId(io: std.Io, major: u32, minor: u32, result: *Text) !void {
    const parent = try deviceName(io, major, minor, true);
    var path: [96]u8 = undefined;
    const sys = try std.mem.print(&path, "/sys/block/{s}", .{std.mem.sliceTo(&parent, 0)});
    const dir = try Dir.openDirAbsolute(io, sys, .{});
    defer dir.close(io);
    var disk: Target = .{};
    try readDiskId(io, dir, &disk);
    const id = std.mem.sliceTo(&disk.disk_id, 0);
    if (id.len == 0) return error.TargetMetadataUnavailable;
    try verifyParentDisk(io, major, minor, id);
    result.* = disk.disk_id;
}

pub fn reservedDisk(io: std.Io, name: []const u8, reservations: Reservations) !bool {
    if (reservations.unresolved) return true;
    if (reservations.targets.len == 0) return false;
    var path: [96]u8 = undefined;
    const sys = try std.mem.print(&path, "/sys/block/{s}", .{name});
    const dir = try Dir.openDirAbsolute(io, sys, .{});
    defer dir.close(io);
    var disk: Target = .{};
    try readDiskId(io, dir, &disk);
    return reservations.protects(&disk);
}

fn readDisk(io: std.Io, root: Dir, dir: Dir, is_managed_loop: bool, disk: *Candidate) !void {
    const target = &disk.target;
    var text: [linux.PATH_MAX]u8 = undefined;
    const link_len = try root.readLink(io, std.mem.sliceTo(&target.name, 0), &text);
    const physical = try physicalPath(text[0..link_len], "../devices/");
    const stacked = try hasEntries(dir, io, "slaves");
    target.model = optionalText(io, dir, &.{ "model", "device/model" }) catch |err| blk: {
        try checkMetadataError(err);
        break :blk @splat(0); // Display-only; never used to authorize a disk.
    };
    target.device = try readDevice(io, dir);
    target.disk = target.device;
    target.size_bytes = try sectorBytes(try readValue(dir, io, "size", &text));
    target.parent_size_bytes = target.size_bytes;
    target.sector_bytes = try decimal(u32, try readValue(dir, io, "queue/logical_block_size", &text));
    target.diskseq = try decimal(u64, try readValue(dir, io, "diskseq", &text));
    if (target.diskseq == 0) return error.TargetMetadataUnavailable;
    try diskAttributes(io, dir, disk);
    if ((!physical and !is_managed_loop) or stacked or target.size_bytes == 0 or target.sector_bytes == 0) {
        disk.reason = .unsupported_target;
    }
}

fn readPartition(io: std.Io, dir: Dir, number: []const u8, partition: *Candidate) !void {
    const target = &partition.target;
    var text: [64]u8 = undefined;
    target.device = try readDevice(io, dir);
    target.partition_number = try decimal(u32, number);
    target.size_bytes = try sectorBytes(try readValue(dir, io, "size", &text));
    target.start_bytes = try sectorBytes(try readValue(dir, io, "start", &text));
    const end = try std.math.add(u64, target.start_bytes, target.size_bytes);
    if (target.partition_number == 0 or end > target.parent_size_bytes) {
        return error.TargetMetadataUnavailable;
    }
    try diskAttributes(io, dir, partition);
    // On a 64-bit kernel the kernfs inode includes the generation of the sysfs node, so
    // removing and re-adding a partition invalidates the snapshot even without PARTUUID.
    if (@bitSizeOf(usize) < 64 or target.size_bytes == 0) {
        partition.reason = .unsupported_target;
    }
}

fn diskAttributes(io: std.Io, dir: Dir, candidate: *Candidate) !void {
    const target = &candidate.target;
    const stat = try statAt(dir.handle, "", linux.AT.EMPTY_PATH);
    if (!stat.mask.INO or stat.ino == 0) return error.TargetMetadataUnavailable;
    target.sysfs_inode = stat.ino;
    var text: [linux.PATH_MAX]u8 = undefined;
    const uevent = try readValue(dir, io, "uevent", &text);
    const name = (try eventValue(uevent, "DEVNAME=")) orelse return error.TargetMetadataUnavailable;
    const kind = (try eventValue(uevent, "DEVTYPE=")) orelse return error.TargetMetadataUnavailable;
    const sequence = (try eventValue(uevent, "DISKSEQ=")) orelse return error.TargetMetadataUnavailable;
    if (!same(name, std.mem.sliceTo(&target.name, 0)) or !same(kind, @tagName(target.kind)) or
        try decimal(u64, sequence) != target.diskseq) return error.TargetMetadataUnavailable;
    if (target.kind == .partition) {
        const number = (try eventValue(uevent, "PARTN=")) orelse return error.TargetMetadataUnavailable;
        if (try decimal(u32, number) != target.partition_number) return error.TargetMetadataUnavailable;
        if (try eventValue(uevent, "PARTUUID=")) |id| target.partition_uuid = try fixed(Text, id);
    }
    const ro = try readValue(dir, io, "ro", &text);
    if (!same(ro, "0") and !same(ro, "1")) return error.TargetMetadataUnavailable;
    const busy = try hasEntries(dir, io, "holders");
    if (candidate.reason == null) {
        if (same(ro, "1")) candidate.reason = .read_only else if (busy) candidate.reason = .busy;
    }
}

fn findManagedLoop(managed_loops: []const ManagedLoop, name: []const u8) ?ManagedLoop {
    for (managed_loops) |entry| {
        if (same(std.mem.sliceTo(&entry.name, 0), name)) return entry;
    }
    return null;
}

fn setLoopDiskId(dest: *Text, image: []const u8) void {
    const prefix = "loop:";
    @memcpy(dest[0..prefix.len], prefix);
    const max_image = dest.len - 1 - prefix.len;
    const copy_len = @min(image.len, max_image);
    @memcpy(dest[prefix.len .. prefix.len + copy_len], image[0..copy_len]);
    dest[prefix.len + copy_len] = 0;
}

fn authorizeWithLoops(
    candidate: *const Candidate,
    items: []const Candidate,
    complete_ids: bool,
    ids: []const []const u8,
    managed_loops: []const ManagedLoop,
) ?Reason {
    if (candidate.reason == .metadata_unavailable or candidate.reason == .unsupported_target) {
        return candidate.reason;
    }
    const target = &candidate.target;
    if (findManagedLoop(managed_loops, std.mem.sliceTo(&target.parent_name, 0)) != null) {
        if (!complete_ids) return .metadata_unavailable;
        return candidate.reason;
    }
    return authorize(candidate, items, complete_ids, ids);
}

fn authorize(
    candidate: *const Candidate,
    items: []const Candidate,
    complete_ids: bool,
    ids: []const []const u8,
) ?Reason {
    if (candidate.reason == .metadata_unavailable or candidate.reason == .unsupported_target) {
        return candidate.reason;
    }
    const target = &candidate.target;
    const id = std.mem.sliceTo(&target.disk_id, 0);
    if (id.len == 0) return .missing_disk_id;
    if (ids.len > 0 and !oneOf(id, ids)) return .disk_not_allowed;
    if (!complete_ids) return .metadata_unavailable;
    for (items) |*other| {
        if (other.target.kind != .disk or sameZ(&other.target.name, &target.parent_name)) continue;
        if (matchesDiskId(&other.target, id)) return .ambiguous_disk_id;
    }
    return candidate.reason;
}

fn rejectOverlapping(partitions: []Candidate) void {
    for (partitions, 0..) |*a, i| {
        for (partitions[i + 1 ..]) |*b| {
            // Ends were checked while reading sysfs. A corrupt table can expose aliases; an
            // exclusive claim on one partition does not claim another partition's sectors.
            if (a.target.start_bytes < b.target.start_bytes + b.target.size_bytes and
                b.target.start_bytes < a.target.start_bytes + a.target.size_bytes and
                a.target.size_bytes != 0 and b.target.size_bytes != 0)
            {
                a.reason = .unsupported_target;
                b.reason = .unsupported_target;
            }
        }
    }
}

fn checkPartitionTables(candidates: []Candidate) !void {
    // Discovery stores each disk immediately before its sysfs child partitions.
    var disk_index: usize = 0;
    while (disk_index < candidates.len) {
        const first = disk_index + 1;
        var end = first;
        while (end < candidates.len and candidates[end].target.kind == .partition) : (end += 1) {}
        const partitions = candidates[first..end];
        for (partitions) |*candidate| {
            if (candidate.reason != null) continue;
            const protected = containsFirmware(&candidates[disk_index].target, partitions) catch |err| {
                try checkMetadataError(err);
                markUnavailable(partitions);
                break;
            };
            if (protected) {
                for (partitions) |*partition| {
                    if (partition.reason == null) partition.reason = .protected_device;
                }
            }
            break;
        }
        disk_index = end;
    }
}

fn containsFirmware(disk: *const Target, partitions: []Candidate) !bool {
    // Read the table through a descriptor with verified identity, never through an untrusted
    // path or a userspace cache. The parent remains read-only even while we claim its child.
    const fd = try openDevice(std.mem.sliceTo(&disk.name, 0), disk.device, .{});
    defer close(fd);
    try verifyGeometry(fd, disk);
    const protected = try probePartitionTable(fd, partitions);
    try verifyGeometry(fd, disk);
    return protected;
}

fn probePartitionTable(fd: linux.fd_t, partitions: []Candidate) !bool {
    return probePartitionTableMode(fd, partitions, .format);
}

fn probePartitionTableMode(
    fd: linux.fd_t,
    partitions: []Candidate,
    mode: enum { format, edit },
) !bool {
    const probe = blkid.blkid_new_probe() orelse return error.TargetMetadataUnavailable;
    defer blkid.blkid_free_probe(probe);
    if (blkid.blkid_probe_set_device(probe, fd, 0, 0) != 0) return error.TargetMetadataUnavailable;
    const table = blkid.blkid_probe_get_partitions(probe) orelse {
        // The binary probe returns null both for errors and an absent table. Use
        // the status-bearing probe to allow only the latter, and only without
        // kernel children. The GPT editor independently checks for signatures.
        if (mode != .edit or partitions.len != 0) return error.TargetMetadataUnavailable;
        if (blkid.blkid_probe_enable_superblocks(probe, 0) != 0 or
            blkid.blkid_probe_enable_partitions(probe, 1) != 0 or
            blkid.blkid_do_fullprobe(probe) != 1) return error.TargetMetadataUnavailable;
        return false;
    };
    const main_table = blkid.blkid_partlist_get_table(table) orelse
        return error.TargetMetadataUnavailable;
    const scheme = try blkidText(blkid.blkid_parttable_get_type(main_table));
    const gpt = same(scheme, "gpt");
    if (!gpt and !same(scheme, "dos")) return error.TargetMetadataUnavailable;
    // A hybrid GPT can also carry independently typed primary MBR entries.
    if (gpt and try primaryMbrEfi(fd, mode == .edit)) return true;

    const count = std.math.cast(usize, blkid.blkid_partlist_numof_partitions(table)) orelse
        return error.TargetMetadataUnavailable;
    for (0..count) |index| {
        const entry = blkid.blkid_partlist_get_partition(table, @intCast(index)) orelse
            return error.TargetMetadataUnavailable;
        if (gpt) {
            const id = try blkidText(blkid.blkid_partition_get_type_string(entry));
            if (!isUuid(id)) return error.TargetMetadataUnavailable;
            if (std.ascii.eqlIgnoreCase(id, "c12a7328-f81f-11d2-ba4b-00a0c93ec93b") or
                std.ascii.eqlIgnoreCase(id, "21686148-6449-6e6f-744e-656564454649")) return true;
        } else {
            const type_id = blkid.blkid_partition_get_type(entry);
            if (type_id <= 0 or type_id > 255) return error.TargetMetadataUnavailable;
            if (type_id == 0xef) return true;
        }
    }

    if (mode == .edit and !gpt) return error.UnsupportedTarget;
    if (count != partitions.len) return error.TargetMetadataUnavailable;
    for (partitions) |*partition| {
        const snapshot = &partition.target;
        const number = std.math.cast(c_int, snapshot.partition_number) orelse
            return error.TargetMetadataUnavailable;
        const entry = blkid.blkid_partlist_get_partition_by_partno(table, number) orelse
            return error.TargetMetadataUnavailable;
        const start = std.math.cast(u64, blkid.blkid_partition_get_start(entry)) orelse
            return error.TargetMetadataUnavailable;
        const size = std.math.cast(u64, blkid.blkid_partition_get_size(entry)) orelse
            return error.TargetMetadataUnavailable;
        if (try std.math.mul(u64, start, 512) != snapshot.start_bytes) {
            return error.TargetMetadataUnavailable;
        }
        const id = std.mem.sliceTo(&snapshot.partition_uuid, 0);
        if (mode == .edit or id.len != 0) {
            const uuid = try blkidText(blkid.blkid_partition_get_uuid(entry));
            if (id.len != 0 and !std.ascii.eqlIgnoreCase(id, uuid)) {
                return error.TargetMetadataUnavailable;
            }
            if (mode == .edit) {
                if (!isUuid(uuid)) return error.TargetMetadataUnavailable;
                // Linux need not publish PARTUUID in sysfs, but the edit snapshot must
                // still notice an on-disk identity change.
                snapshot.partition_uuid = try fixed(Text, uuid);
            }
        }
        const size_bytes = try std.math.mul(u64, size, 512);
        if (blkid.blkid_partition_is_extended(entry) != 0) {
            // Linux shrinks the DOS extended container's exposed range. It holds EBR data,
            // not a standalone filesystem extent, so never allow formatting it.
            if (snapshot.size_bytes > size_bytes) return error.TargetMetadataUnavailable;
            partition.reason = .unsupported_target;
        } else if (snapshot.size_bytes != size_bytes) {
            return error.TargetMetadataUnavailable;
        }
    }
    return false;
}

fn blkidText(text: [*c]const u8) ![]const u8 {
    if (text == null) return error.TargetMetadataUnavailable;
    return std.mem.span(text);
}

fn primaryMbrEfi(fd: linux.fd_t, require_protective: bool) !bool {
    var sector: [512]u8 = undefined;
    if (try checked(linux.pread(fd, &sector, sector.len, 0)) != sector.len) {
        return error.TargetMetadataUnavailable;
    }
    if (sector[510] != 0x55 or sector[511] != 0xaa) {
        if (require_protective) return error.UnsupportedTarget;
        return false;
    }
    var protective_count: usize = 0;
    var other_entry = false;
    for (0..4) |index| {
        const offset = 446 + 16 * index;
        const entry = sector[offset..][0..16];
        switch (entry[4]) {
            0xef => return true,
            0xee => protective_count += 1,
            else => if (!std.mem.allEqual(u8, entry, 0)) {
                other_entry = true;
            },
        }
    }
    if (require_protective and (protective_count != 1 or other_entry)) {
        return error.UnsupportedTarget;
    }
    return false;
}

fn lessThan(_: void, a: Candidate, b: Candidate) bool {
    return std.mem.lessThan(u8, std.mem.sliceTo(&a.target.name, 0), std.mem.sliceTo(&b.target.name, 0));
}

const Mount = struct {
    id: u64,
    device: Device,
    fs: []const u8,
    options: []const u8,

    fn parse(line: []const u8) !Mount {
        const separator = std.mem.indexOf(u8, line, " - ") orelse
            return error.TargetMetadataUnavailable;
        var before = std.mem.tokenizeScalar(u8, line[0..separator], ' ');
        var after = std.mem.tokenizeScalar(u8, line[separator + 3 ..], ' ');
        const id = try decimal(u64, before.next() orelse return error.TargetMetadataUnavailable);
        _ = before.next() orelse return error.TargetMetadataUnavailable; // Parent mount ID.
        const device = try Device.parse(before.next() orelse return error.TargetMetadataUnavailable);
        const fs = after.next() orelse return error.TargetMetadataUnavailable;
        _ = after.next() orelse return error.TargetMetadataUnavailable; // Source may be an alias.
        const options = after.next() orelse return error.TargetMetadataUnavailable;
        return .{ .id = id, .device = device, .fs = fs, .options = options };
    }
};

const DeviceSet = std.AutoHashMapUnmanaged(Device, void);

const System = struct {
    io: std.Io,
    allocator: Allocator,
    mounts: []const u8,
    blocks: Dir,
    busy: DeviceSet = .empty,
    protected: DeviceSet = .empty,
    journals_checked: bool = false,

    fn init(self: *System, policy: Policy) !void {
        var lines = std.mem.tokenizeScalar(u8, self.mounts, '\n');
        while (lines.next()) |line| {
            const mount = try Mount.parse(line);
            if (mount.device.major != 0) try self.busy.put(self.allocator, mount.device, {});
        }
        try self.readSwap();
        try self.readBtrfsBusy();
        for ([_][:0]const u8{ "/", "/boot", "/boot/efi", "/efi" }) |path| {
            try self.protectPath(path);
        }
        for (policy.protected_paths) |path| try self.protectPath(path);
        // Keep the observed device guarded as well as the expected ID on drift.
        for (policy.reservations.targets) |target| {
            try self.protectPath(target.mountpoint);
            if (try uuidDevice(target)) |stat| try self.protectDevice(.node(stat), 0);
        }
    }

    fn readSwap(self: *System) !void {
        const text = try readProc(self.io, self.allocator, "/proc/swaps");
        defer self.allocator.free(text);
        var lines = std.mem.tokenizeScalar(u8, text, '\n');
        const header = lines.next() orelse return error.TargetMetadataUnavailable;
        if (!std.mem.startsWith(u8, header, "Filename\t")) return error.TargetMetadataUnavailable;
        while (lines.next()) |line| {
            var words = std.mem.tokenizeAny(u8, line, " \t");
            const encoded = words.next() orelse return error.TargetMetadataUnavailable;
            const kind = words.next() orelse return error.TargetMetadataUnavailable;
            var buffer: [linux.PATH_MAX]u8 = undefined;
            const stat = try statAt(linux.AT.FDCWD, try decodePath(&buffer, encoded), 0);
            const device: Device = if (same(kind, "partition") and stat.mode & linux.S.IFMT == linux.S.IFBLK)
                .node(stat)
            else if (same(kind, "file") and stat.mode & linux.S.IFMT == linux.S.IFREG)
                .backing(stat)
            else
                return error.TargetMetadataUnavailable;
            try self.busy.put(self.allocator, device, {});
        }
    }

    fn readBtrfsBusy(self: *System) !void {
        // Btrfs reports an anonymous dev_t for subvolumes in mountinfo.
        if (try btrfs.readMembers(self.io, null, self, addBtrfsBusy) != 0) return;
        var lines = std.mem.tokenizeScalar(u8, self.mounts, '\n');
        while (lines.next()) |line| {
            if (same((try Mount.parse(line)).fs, "btrfs")) return error.TargetMetadataUnavailable;
        }
    }

    fn addBtrfsBusy(self: *System, _: []const u8, member: btrfs.Device) !void {
        try self.busy.put(self.allocator, .{ .major = member.major, .minor = member.minor }, {});
    }

    fn protectPath(self: *System, path: [:0]const u8) !void {
        const fd = try openExistingAncestor(path);
        defer close(fd);
        const stat = try statAt(fd, "", linux.AT.EMPTY_PATH);
        if (!stat.mask.MNT_ID) return error.TargetMetadataUnavailable;
        var lines = std.mem.tokenizeScalar(u8, self.mounts, '\n');
        while (lines.next()) |line| {
            const mount = try Mount.parse(line);
            if (mount.id != stat.mnt_id) continue;
            if (same(mount.fs, "btrfs")) return self.protectBtrfs(fd, stat.mode);
            if (!mount.device.eql(.backing(stat))) return error.TargetMetadataUnavailable;
            // Explicitly known in-memory filesystems cannot mask missing host root topology.
            if (!same(path, "/") and oneOf(mount.fs, &.{ "tmpfs", "ramfs", "devtmpfs" })) return;
            if (mount.device.major == 0) return error.TargetMetadataUnavailable;
            if (!oneOf(mount.fs, &.{
                "ext2", "ext3", "ext4", "xfs", "vfat", "msdos", "exfat", "ntfs3",
            })) return error.TargetMetadataUnavailable;
            try self.protectDevice(mount.device, 0);
            if (same(mount.fs, "xfs")) try self.protectXfsExtras(mount.options);
            if (same(mount.fs, "ext4") or same(mount.fs, "ext3")) try self.protectExternalJournals();
            return;
        }
        return error.TargetMetadataUnavailable;
    }

    fn protectXfsExtras(self: *System, options: []const u8) !void {
        var items = std.mem.tokenizeScalar(u8, options, ',');
        while (items.next()) |option| {
            if (!std.mem.startsWith(u8, option, "logdev=") and
                !std.mem.startsWith(u8, option, "rtdev=")) continue;
            const offset = std.mem.indexOfScalar(u8, option, '=').? + 1;
            var buffer: [linux.PATH_MAX]u8 = undefined;
            const stat = try statAt(linux.AT.FDCWD, try decodePath(&buffer, option[offset..]), 0);
            if (stat.mode & linux.S.IFMT != linux.S.IFBLK) return error.TargetMetadataUnavailable;
            try self.protectDevice(.node(stat), 0);
        }
    }

    fn protectExternalJournals(self: *System) !void {
        if (self.journals_checked) return;
        const journals = try Dir.openDirAbsolute(self.io, "/proc/fs/jbd2", .{ .iterate = true });
        defer journals.close(self.io);
        const block = try Dir.openDirAbsolute(self.io, "/sys/class/block", .{});
        defer block.close(self.io);
        var iterator = journals.iterate();
        while (try iterator.next(self.io)) |entry| {
            // Kernel names external journals for their device and internal ones device-inode.
            const node = block.openDir(self.io, entry.name, .{}) catch |err| switch (err) {
                error.FileNotFound => {
                    const dash = std.mem.lastIndexOfScalar(u8, entry.name, '-') orelse return err;
                    _ = try decimal(u64, entry.name[dash + 1 ..]);
                    const fs_node = try block.openDir(self.io, entry.name[0..dash], .{});
                    fs_node.close(self.io);
                    continue;
                },
                else => return err,
            };
            defer node.close(self.io);
            // Entries do not identify their owning filesystem. Protect all external journals.
            try self.protectDevice(try readDevice(self.io, node), 0);
        }
        self.journals_checked = true;
    }

    fn protectBtrfs(self: *System, path_fd: linux.fd_t, mode: u16) !void {
        if (mode & linux.S.IFMT != linux.S.IFDIR and mode & linux.S.IFMT != linux.S.IFREG) {
            return error.TargetMetadataUnavailable;
        }
        var proc_path: [64]u8 = undefined;
        const path = try std.mem.printSentinel(&proc_path, "/proc/self/fd/{d}", .{path_fd}, 0);
        const fd = try openAt(linux.AT.FDCWD, path, .{ .NONBLOCK = true });
        defer close(fd);
        const info = btrfs.filesystem(fd) catch return error.TargetMetadataUnavailable;
        const count = try btrfs.readMembers(self.io, &info.uuid, self, addBtrfsProtected);
        if (count != info.device_count) return error.TargetMetadataUnavailable;
    }

    fn addBtrfsProtected(self: *System, _: []const u8, member: btrfs.Device) !void {
        try self.protectDevice(.{ .major = member.major, .minor = member.minor }, 0);
    }

    fn protectDevice(self: *System, device: Device, depth: u8) !void {
        if (self.protected.contains(device)) return;
        if (device.major == 0 or depth == 32) return error.TargetMetadataUnavailable;
        var dev_text: [32]u8 = undefined;
        const name = try std.mem.print(&dev_text, "{d}:{d}", .{ device.major, device.minor });
        const dir = try self.blocks.openDir(self.io, name, .{});
        defer dir.close(self.io);
        if (!device.eql(try readDevice(self.io, dir))) return error.TargetMetadataUnavailable;
        var buffer: [linux.PATH_MAX]u8 = undefined;
        const partition = readValue(dir, self.io, "partition", &buffer) catch |err| switch (err) {
            error.FileNotFound => null,
            else => return err,
        };
        if (partition != null) {
            const parent = try dir.openDir(self.io, "..", .{});
            defer parent.close(self.io);
            try self.protectDevice(try readDevice(self.io, parent), depth + 1);
        } else {
            const n = try self.blocks.readLink(self.io, name, &buffer);
            const physical = try physicalPath(buffer[0..n], "../../devices/");
            if (!physical) {
                // Only known virtual stacks can be assumed to report every backing device in
                // slaves. For example, a file-backed loop has no slave for its backing file.
                const topology = dir.openDir(self.io, "dm", .{}) catch |err| switch (err) {
                    error.FileNotFound => try dir.openDir(self.io, "md", .{}),
                    else => return err,
                };
                topology.close(self.io);
            }
            const slaves = try dir.openDir(self.io, "slaves", .{ .iterate = true });
            defer slaves.close(self.io);
            var iterator = slaves.iterate();
            var has_slave = false;
            while (try iterator.next(self.io)) |entry| {
                const slave = try slaves.openDir(self.io, entry.name, .{});
                defer slave.close(self.io);
                try self.protectDevice(try readDevice(self.io, slave), depth + 1);
                has_slave = true;
            }
            if (!physical and !has_slave) return error.TargetMetadataUnavailable;
        }
        try self.protected.put(self.allocator, device, {});
    }

    fn reason(self: *const System, target: *const Target) ?Reason {
        if (self.protected.contains(target.disk) or self.protected.contains(target.device)) {
            return .protected_device;
        }
        // A whole-device consumer blocks its partitions, but a sibling consumer does not.
        if (self.busy.contains(target.device) or self.busy.contains(target.disk)) return .busy;
        return null;
    }
};

fn applySystemChecks(
    io: std.Io,
    allocator: Allocator,
    policy: Policy,
    candidates: []Candidate,
) !void {
    const mounts = readProc(io, allocator, "/proc/self/mountinfo") catch |err| {
        try checkMetadataError(err);
        markUnavailable(candidates);
        return;
    };
    defer allocator.free(mounts);
    const blocks = Dir.openDirAbsolute(io, "/sys/dev/block", .{}) catch |err| {
        try checkMetadataError(err);
        markUnavailable(candidates);
        return;
    };
    defer blocks.close(io);
    var system: System = .{ .io = io, .allocator = allocator, .mounts = mounts, .blocks = blocks };
    defer system.busy.deinit(allocator);
    defer system.protected.deinit(allocator);
    system.init(policy) catch |err| {
        try checkMetadataError(err);
        markUnavailable(candidates);
        return;
    };
    for (candidates) |*candidate| {
        if (candidate.reason == null) candidate.reason = system.reason(&candidate.target);
    }
}

fn markUnavailable(candidates: []Candidate) void {
    for (candidates) |*candidate| {
        if (candidate.reason == null) candidate.reason = .metadata_unavailable;
    }
}

fn readProc(io: std.Io, allocator: Allocator, path: []const u8) ![]u8 {
    const file = try Dir.openFileAbsolute(io, path, .{});
    defer file.close(io);
    // procfs can report a zero file size for a nonempty snapshot.
    var reader = file.readerStreaming(io, &.{});
    const text = reader.interface.allocRemaining(allocator, block_info_limit) catch |err| switch (err) {
        error.ReadFailed => return reader.err.?,
        else => return err,
    };
    errdefer allocator.free(text);
    if (text.len == 0 or text[text.len - 1] != '\n') return error.TargetMetadataUnavailable;
    return text;
}

test "mount inventory reads nonempty procfs content despite its zero stat size" {
    const allocator = std.testing.allocator;
    const mountinfo = try readProc(std.testing.io, allocator, "/proc/self/mountinfo");
    defer allocator.free(mountinfo);
    var lines = std.mem.tokenizeScalar(u8, mountinfo, '\n');
    const first = lines.next() orelse return error.TargetMetadataUnavailable;
    const mount = try Mount.parse(first);
    try std.testing.expect(mount.id != 0);
}

fn openExistingAncestor(path: [:0]const u8) !linux.fd_t {
    var buffer: [linux.PATH_MAX]u8 = undefined;
    if (path.len == 0 or path.len >= buffer.len) return error.TargetMetadataUnavailable;
    var len = std.mem.trimEnd(u8, path, "/").len;
    if (len == 0) len = 1; // Preserve the root slash.
    @memcpy(buffer[0..len], path[0..len]);
    while (true) {
        buffer[len] = 0;
        const candidate = buffer[0..len :0];
        const result = linux.openat(linux.AT.FDCWD, candidate, .{ .PATH = true, .CLOEXEC = true }, 0);
        if (linux.errno(result) != .NOENT) return @intCast(try checked(result));
        // If this entry itself is a dangling symlink, its backing filesystem is unknown.
        var stat: linux.Statx = undefined;
        const link = linux.statx(linux.AT.FDCWD, candidate, linux.AT.SYMLINK_NOFOLLOW, .{
            .TYPE = true,
        }, &stat);
        if (linux.errno(link) != .NOENT) return error.TargetMetadataUnavailable;
        if (len == 1 and (buffer[0] == '/' or buffer[0] == '.')) return error.TargetMetadataUnavailable;
        if (std.mem.lastIndexOfScalar(u8, candidate, '/')) |slash| {
            len = @max(1, std.mem.trimEnd(u8, candidate[0..slash], "/").len);
        } else {
            buffer[0] = '.';
            len = 1;
        }
    }
}

fn decodePath(buffer: []u8, encoded: []const u8) ![:0]const u8 {
    if (!std.mem.startsWith(u8, encoded, "/") or encoded.len >= buffer.len) {
        return error.TargetMetadataUnavailable;
    }
    var read: usize = 0;
    var write: usize = 0;
    while (read < encoded.len) : (write += 1) {
        if (encoded[read] == '\\') {
            if (read + 4 > encoded.len) return error.TargetMetadataUnavailable;
            buffer[write] = std.fmt.parseInt(u8, encoded[read + 1 ..][0..3], 8) catch
                return error.TargetMetadataUnavailable;
            read += 4;
        } else {
            buffer[write] = encoded[read];
            read += 1;
        }
        if (buffer[write] == 0) return error.TargetMetadataUnavailable;
    }
    buffer[write] = 0;
    return buffer[0..write :0];
}

fn physicalPath(path: []const u8, prefix: []const u8) !bool {
    if (!std.mem.startsWith(u8, path, prefix)) return error.TargetMetadataUnavailable;
    return !std.mem.startsWith(u8, path[prefix.len..], "virtual/");
}

fn isUuid(text: []const u8) bool {
    if (text.len != 36) return false;
    for (text, 0..) |byte, i| {
        switch (i) {
            8, 13, 18, 23 => if (byte != '-') return false,
            else => if (!std.ascii.isHex(byte)) return false,
        }
    }
    return true;
}

fn readDevice(io: std.Io, dir: Dir) !Device {
    var buffer: [64]u8 = undefined;
    const device = try Device.parse(try readValue(dir, io, "dev", &buffer));
    if (device.major == 0) return error.TargetMetadataUnavailable;
    return device;
}

fn hasEntries(dir: Dir, io: std.Io, path: []const u8) !bool {
    const child = try dir.openDir(io, path, .{ .iterate = true });
    defer child.close(io);
    var iterator = child.iterate();
    return try iterator.next(io) != null;
}

fn eventValue(event: []const u8, key: []const u8) !?[]const u8 {
    var lines = std.mem.splitScalar(u8, event, '\n');
    var value: ?[]const u8 = null;
    while (lines.next()) |line| {
        if (!std.mem.startsWith(u8, line, key)) continue;
        if (value != null) return error.TargetMetadataUnavailable;
        value = line[key.len..];
    }
    return value;
}

fn optionalText(io: std.Io, dir: Dir, paths: []const []const u8) !Text {
    var buffer: [linux.PATH_MAX]u8 = undefined;
    for (paths) |path| {
        const value = readValue(dir, io, path, &buffer) catch |err| switch (err) {
            error.FileNotFound, error.NotDir, error.Unexpected => continue,
            else => return err,
        };
        if (value.len != 0) return fixed(Text, value);
    }
    return @splat(0);
}

fn readValue(dir: Dir, io: std.Io, path: []const u8, buffer: []u8) ![]const u8 {
    const text = try dir.readFile(io, path, buffer);
    if (text.len == buffer.len or std.mem.indexOfScalar(u8, text, 0) != null) {
        return error.TargetMetadataUnavailable;
    }
    return std.mem.trim(u8, text, " \t\r\n");
}

fn decimal(comptime T: type, text: []const u8) !T {
    if (text.len == 0) return error.TargetMetadataUnavailable;
    for (text) |byte| if (!std.ascii.isDigit(byte)) return error.TargetMetadataUnavailable;
    return std.fmt.parseInt(T, text, 10) catch return error.TargetMetadataUnavailable;
}

fn sectorBytes(text: []const u8) !u64 {
    // Sysfs starts and lengths are expressed in 512-byte sectors, regardless of BLKSSZGET.
    return std.math.mul(u64, try decimal(u64, text), 512);
}

fn fixed(comptime T: type, text: []const u8) !T {
    var result: T = @splat(0);
    if (text.len > result.len or !std.unicode.utf8ValidateSlice(text)) {
        return error.TargetMetadataUnavailable;
    }
    for (text) |byte| if (std.ascii.isControl(byte)) return error.TargetMetadataUnavailable;
    @memcpy(result[0..text.len], text);
    return result;
}

fn kernelName(text: []const u8) !KernelName {
    if (text.len == 0 or !std.ascii.isAlphanumeric(text[0])) return error.TargetMetadataUnavailable;
    for (text) |byte| {
        if (!std.ascii.isAlphanumeric(byte) and byte != '-' and byte != '_' and byte != '.') {
            return error.TargetMetadataUnavailable;
        }
    }
    return fixed(KernelName, text);
}

fn oneOf(value: []const u8, values: []const []const u8) bool {
    for (values) |entry| if (same(value, entry)) return true;
    return false;
}

fn same(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

fn sameZ(a: []const u8, b: []const u8) bool {
    return same(std.mem.sliceTo(a, 0), std.mem.sliceTo(b, 0));
}

fn statAt(dir: linux.fd_t, name: [:0]const u8, flags: u32) !linux.Statx {
    var stat: linux.Statx = undefined;
    _ = try checked(linux.statx(dir, name, flags, .{ .TYPE = true, .INO = true, .MNT_ID = true }, &stat));
    if (!stat.mask.TYPE) return error.TargetMetadataUnavailable;
    return stat;
}

fn openAt(dir: linux.fd_t, name: [:0]const u8, flags: linux.O) !linux.fd_t {
    var options = flags;
    options.CLOEXEC = true;
    return @intCast(try checked(linux.openat(dir, name, options, 0)));
}

fn close(fd: linux.fd_t) void {
    // Linux releases the descriptor even on EINTR; retrying could close a recycled FD.
    _ = linux.close(fd);
}

fn checked(result: usize) !usize {
    return switch (linux.errno(result)) {
        .SUCCESS => result,
        .ACCES, .PERM => error.AccessDenied,
        .BUSY => error.Busy,
        .ROFS => error.ReadOnly,
        .NOENT, .NXIO, .NODEV, .LOOP, .NOTBLK => error.TargetChanged,
        .MFILE, .NFILE, .NOMEM => error.SystemResources,
        else => error.TargetMetadataUnavailable,
    };
}

fn checkMetadataError(err: anyerror) !void {
    switch (err) {
        error.Canceled, error.OutOfMemory, error.SystemResources => return err,
        else => {}, // The caller marks the affected authorization data unavailable.
    }
}

test "snapraid reserves offline parents, child partitions and secondary identity aliases" {
    const reservations: Reservations = .{ .targets = &.{.{
        .id = "bay",
        .disk_id = "aaa",
        .uuid = "absent",
        .mountpoint = "/offline",
    }} };
    var target: Target = .{ .disk_id = try fixed(Text, "aaa") };
    try std.testing.expect(reservations.protects(&target));
    target.kind = .partition;
    try std.testing.expect(reservations.protects(&target));
    target.disk_id = try fixed(Text, "bbb");
    try std.testing.expect(!reservations.protects(&target));
    target.serial = try fixed(Text, "aaa");
    try std.testing.expect(reservations.protects(&target));
}

test "recovery exempts only the replacement and never an old alias or another reservation" {
    const recovery: snapraid.Target = .{
        .id = "bay",
        .disk_id = "new",
        .retired_disk_id = "old",
        .uuid = "absent",
        .mountpoint = "/offline",
    };
    var reservations: Reservations = .{ .targets = &.{recovery} };
    var disk: Target = .{ .disk_id = try fixed(Text, "new") };
    try std.testing.expect(reservations.protects(&disk));
    reservations.recovery_target_id = recovery.id;
    try std.testing.expect(!reservations.protects(&disk));
    disk.serial = try fixed(Text, "old");
    try std.testing.expect(reservations.protects(&disk));
    disk.disk_id = try fixed(Text, "other");
    disk.serial = try fixed(Text, "new");
    try std.testing.expect(reservations.protects(&disk));
    disk.disk_id = try fixed(Text, "new");
    reservations.unresolved = true;
    try std.testing.expect(reservations.protects(&disk));
    reservations.unresolved = false;
    reservations.targets = &.{ recovery, .{
        .id = "sibling",
        .disk_id = "new",
        .uuid = "other",
        .mountpoint = "/sibling",
    } };
    try std.testing.expect(reservations.protects(&disk));
    reservations.recovery_target_id = "sibling";
    reservations.targets = reservations.targets[1..];
    try std.testing.expect(reservations.protects(&disk));
}

fn testFingerprint(target: *const Target) [32]u8 {
    var hash = std.crypto.hash.Blake3.init(.{});
    target.fingerprint(&hash);
    var out: [32]u8 = undefined;
    hash.final(&out);
    return out;
}

test "selection identity changes on hotplug, partition recreation, resize or rename" {
    const target: Target = .{
        .name = try kernelName("nvme0n1p7"),
        .parent_name = try kernelName("nvme0n1"),
        .kind = .partition,
        .disk = .{ .major = 259, .minor = 0 },
        .device = .{ .major = 259, .minor = 7 },
        .disk_id = try fixed(Text, "eui.00112233"),
        .partition_uuid = try fixed(Text, "1e07b2fa-0d25-45a1-9cce-81073a93eb05"),
        .diskseq = 17,
        .sysfs_inode = 2000,
        .size_bytes = 16 * 1024 * 1024,
        .parent_size_bytes = 128 * 1024 * 1024,
        .start_bytes = 4 * 1024 * 1024,
        .sector_bytes = 4096,
        .partition_number = 7,
    };
    const fingerprint = testFingerprint(&target);
    var display_change = target;
    display_change.model = try fixed(Text, "Label unrelated to selection");
    try std.testing.expect(target.eql(display_change));
    try std.testing.expectEqual(fingerprint, testFingerprint(&display_change));
    var changes: [5]Target = @splat(target);
    changes[0].diskseq += 1;
    changes[1].sysfs_inode += 1;
    changes[2].start_bytes += 512;
    changes[3].size_bytes -= 512;
    changes[4].name = try kernelName("nvme0n1p8");
    for (&changes) |*changed| {
        try std.testing.expect(!target.eql(changed.*));
        try std.testing.expect(!same(&fingerprint, &testFingerprint(changed)));
    }
    try std.testing.expect(target.overlapsMount("nvme0n1", null));
    try std.testing.expect(target.overlapsMount("nvme0n1p7", "nvme0n1"));
    try std.testing.expect(!target.overlapsMount("nvme0n1p8", "nvme0n1"));
    const whole: Target = .{ .name = target.parent_name, .parent_name = target.parent_name };
    try std.testing.expect(whole.overlapsMount("nvme0n1p7", "nvme0n1"));
    try std.testing.expect(!whole.overlapsMount("nvme1n1p7", "nvme1n1"));
}

test "authorization rejects an ID shared with a different disk's serial" {
    const disk: KernelName = try kernelName("sda");
    const id = try fixed(Text, "2727377");
    const items = [_]Candidate{
        .{ .target = .{ .name = disk, .parent_name = disk, .disk_id = id, .wwn = id } },
        .{ .target = .{
            .name = try kernelName("sdb"),
            .parent_name = try kernelName("sdb"),
            .disk_id = try fixed(Text, "naa.4455"),
            .wwn = try fixed(Text, "naa.4455"),
            .serial = id,
        } },
        .{ .target = .{
            .name = try kernelName("sda1"),
            .parent_name = disk,
            .kind = .partition,
            .disk_id = id,
        } },
    };
    const allowed = &.{"2727377"};
    try std.testing.expectEqual(null, authorize(&items[2], &.{ items[0], items[2] }, true, allowed));
    try std.testing.expectEqual(.ambiguous_disk_id, authorize(&items[2], &items, true, allowed));
    try std.testing.expectEqual(.metadata_unavailable, authorize(&items[2], &items, false, allowed));
}

test "authorizeWithLoops admits managed loops without format_disk_ids and rejects unmanaged loops" {
    const loop_name = try kernelName("loop0");
    const other_loop = try kernelName("loop1");
    const managed = [_]ManagedLoop{.{ .name = loop_name, .image = "disk1.img" }};
    var managed_candidate: Candidate = .{ .target = .{
        .name = loop_name,
        .parent_name = loop_name,
    } };
    setLoopDiskId(&managed_candidate.target.disk_id, "disk1.img");
    try std.testing.expectEqualStrings("loop:disk1.img", std.mem.sliceTo(&managed_candidate.target.disk_id, 0));
    try std.testing.expectEqual(null, authorizeWithLoops(&managed_candidate, &.{managed_candidate}, true, &.{}, &managed));
    try std.testing.expectEqual(.metadata_unavailable, authorizeWithLoops(&managed_candidate, &.{managed_candidate}, false, &.{}, &managed));

    const unmanaged_candidate: Candidate = .{
        .target = .{ .name = other_loop, .parent_name = other_loop },
        .reason = .unsupported_target,
    };
    try std.testing.expectEqual(.unsupported_target, authorizeWithLoops(&unmanaged_candidate, &.{unmanaged_candidate}, true, &.{}, &managed));
}

test "edit guard admits partitioned disks only when every member passes policy" {
    const name = try kernelName("sda");
    const id = try fixed(Text, "naa.4455");
    const allowed = &.{"naa.4455"};
    const disk: Device = .{ .major = 8, .minor = 0 };
    var items = [_]Candidate{
        .{ .target = .{
            .name = name,
            .parent_name = name,
            .disk_id = id,
            .device = disk,
            .disk = disk,
            .sector_bytes = 512,
            .size_bytes = 16384,
        }, .reason = .has_partitions },
        .{ .target = .{
            .kind = .partition,
            .name = try kernelName("sda2"),
            .parent_name = name,
            .disk_id = id,
            .disk = disk,
            .device = .{ .major = 8, .minor = 2 },
            .partition_number = 2,
            .start_bytes = 8192,
            .size_bytes = 4096,
        } },
        .{ .target = .{
            .kind = .partition,
            .name = try kernelName("sda1"),
            .parent_name = name,
            .disk_id = id,
            .disk = disk,
            .device = .{ .major = 8, .minor = 1 },
            .partition_number = 1,
            .start_bytes = 4096,
            .size_bytes = 4096,
        } },
    };
    try std.testing.expectEqual(.has_partitions, authorize(&items[0], &items, true, allowed));
    const group = try editGroup(&items, "sda");
    try checkEditCandidates(group);
    var snapshot: [3]Target = undefined;
    for (&snapshot, group) |*target, *candidate| target.* = candidate.target;
    try std.testing.expectEqual(Kind.disk, snapshot[0].kind);
    try std.testing.expectEqual(@as(u32, 1), snapshot[1].partition_number);
    try std.testing.expectEqual(@as(u32, 2), snapshot[2].partition_number);

    var system: System = .{
        .io = std.testing.io,
        .allocator = std.testing.allocator,
        .mounts = "",
        .blocks = undefined,
    };
    defer system.busy.deinit(system.allocator);
    defer system.protected.deinit(system.allocator);
    try system.busy.put(system.allocator, group[2].target.device, {});
    for (group) |*candidate| candidate.reason = system.reason(&candidate.target);
    try std.testing.expectError(error.Busy, checkEditCandidates(group));
    try system.busy.put(system.allocator, disk, {});
    try std.testing.expectEqual(.busy, system.reason(&group[0].target));
    try system.protected.put(system.allocator, disk, {});
    for (group) |*candidate| candidate.reason = system.reason(&candidate.target);
    try std.testing.expectError(error.ProtectedTarget, checkEditCandidates(group));

    for (group) |*candidate| candidate.reason = null;
    group[2].reason = .read_only;
    try std.testing.expectError(error.ReadOnly, checkEditCandidates(group));
    group[2].reason = .metadata_unavailable;
    try std.testing.expectError(error.TargetMetadataUnavailable, editGroup(&items, "sda"));
    group[2].reason = .unsupported_target;
    try std.testing.expectError(error.UnsupportedTarget, checkEditCandidates(group));
    group[2].reason = null;

    try matchEditSnapshot(&snapshot, group);
    try std.testing.expectError(error.TargetChanged, matchEditSnapshot(&snapshot, group[0..2]));
    group[2].target.sysfs_inode += 1;
    try std.testing.expectError(error.TargetChanged, matchEditSnapshot(&snapshot, group));
    group[2].target.sysfs_inode -= 1;
    group[2].target.start_bytes += 512;
    try std.testing.expectError(error.TargetChanged, matchEditSnapshot(&snapshot, group));
}

test "overlapping sibling extents are rejected while adjacent extents are safe" {
    var partitions = [_]Candidate{
        .{ .target = .{ .start_bytes = 512, .size_bytes = 4096 } },
        .{ .target = .{ .start_bytes = 4096, .size_bytes = 4096 } },
        .{ .target = .{ .start_bytes = 8192, .size_bytes = 4096 } },
    };
    rejectOverlapping(&partitions);
    try std.testing.expectEqual(.unsupported_target, partitions[0].reason);
    try std.testing.expectEqual(.unsupported_target, partitions[1].reason);
    try std.testing.expectEqual(null, partitions[2].reason);
}

test "protected ancestry reaches the physical disk through a slave partition" {
    const io = std.testing.io;
    var fixture = std.testing.tmpDir(.{});
    defer fixture.cleanup();
    const sys = fixture.dir;
    try sys.createDirPath(io, "dev/block");
    try sys.createDirPath(io, "devices/pci/block/sdb/slaves");
    try sys.createDirPath(io, "devices/pci/block/sdb/sdb1");
    try sys.createDirPath(io, "devices/virtual/block/dm-2/slaves");
    try sys.createDirPath(io, "devices/virtual/block/dm-2/dm");
    try sys.writeFile(io, .{ .sub_path = "devices/pci/block/sdb/dev", .data = "8:16\n" });
    try sys.writeFile(io, .{ .sub_path = "devices/pci/block/sdb/sdb1/dev", .data = "8:17\n" });
    try sys.writeFile(io, .{ .sub_path = "devices/pci/block/sdb/sdb1/partition", .data = "1\n" });
    try sys.writeFile(io, .{ .sub_path = "devices/virtual/block/dm-2/dev", .data = "253:2\n" });
    try sys.symLink(io, "../../devices/pci/block/sdb", "dev/block/8:16", .{});
    try sys.symLink(io, "../../devices/pci/block/sdb/sdb1", "dev/block/8:17", .{});
    try sys.symLink(io, "../../devices/virtual/block/dm-2", "dev/block/253:2", .{});
    try sys.symLink(io, "../../../../pci/block/sdb/sdb1", "devices/virtual/block/dm-2/slaves/sdb1", .{});
    const blocks = try sys.openDir(io, "dev/block", .{});
    defer blocks.close(io);
    const allocator = std.testing.allocator;
    var snapshot: System = .{ .io = io, .allocator = allocator, .mounts = "", .blocks = blocks };
    defer snapshot.protected.deinit(allocator);
    const disk: Device = .{ .major = 8, .minor = 16 };
    const mounted_partition: Device = .{ .major = 8, .minor = 17 };
    const sibling: Target = .{
        .kind = .partition,
        .disk = disk,
        .device = .{ .major = 8, .minor = 18 },
    };
    try snapshot.busy.put(allocator, mounted_partition, {});
    defer snapshot.busy.deinit(allocator);
    try std.testing.expectEqual(null, snapshot.reason(&sibling));
    try snapshot.protectDevice(.{ .major = 253, .minor = 2 }, 0);
    try std.testing.expectEqual(.protected_device, snapshot.reason(&sibling));
}

test "partition-table checks protect MBR EFI and reject unmatched partition geometry" {
    const io = std.testing.io;
    var fixture = std.testing.tmpDir(.{});
    defer fixture.cleanup();
    const file = try fixture.dir.createFile(io, "table.img", .{ .read = true });
    defer file.close(io);
    try file.setLength(io, 64 * 1024 * 1024);
    try std.testing.expect(!try probePartitionTableMode(file.handle, &.{}, .edit));
    var mbr: [512]u8 = @splat(0);
    const type_offset = 446 + 4;
    mbr[type_offset] = 0xef;
    std.mem.writeInt(u32, mbr[454..458], 2048, .little);
    std.mem.writeInt(u32, mbr[458..462], 8192, .little);
    mbr[510..512].* = .{ 0x55, 0xaa };
    try file.writePositionalAll(io, &mbr, 0);
    var partitions = [_]Candidate{.{ .target = .{
        .kind = .partition,
        .partition_number = 1,
        .start_bytes = 2048 * 512,
        .size_bytes = 8192 * 512,
    } }};
    try std.testing.expect(try probePartitionTable(file.handle, &partitions));
    try std.testing.expect(try probePartitionTableMode(file.handle, &partitions, .edit));

    mbr[type_offset] = 0x83;
    try file.writePositionalAll(io, &mbr, 0);
    try std.testing.expect(!try probePartitionTable(file.handle, &partitions));
    try std.testing.expectError(
        error.UnsupportedTarget,
        probePartitionTableMode(file.handle, &partitions, .edit),
    );
    partitions[0].target.start_bytes += 512;
    try std.testing.expectError(
        error.TargetMetadataUnavailable,
        probePartitionTable(file.handle, &partitions),
    );

    // A non-EFI hybrid MBR may still alias GPT disk extents.
    mbr[type_offset + 16] = 0xee;
    try file.writePositionalAll(io, &mbr, 0);
    try std.testing.expectError(error.UnsupportedTarget, primaryMbrEfi(file.handle, true));
    mbr[type_offset] = 0xef;
    try file.writePositionalAll(io, &mbr, 0);
    try std.testing.expect(try primaryMbrEfi(file.handle, true));
}

test "readDiskId derives loop:<backing_file> when wwid and serial are absent" {
    const io = std.testing.io;
    var fixture = std.testing.tmpDir(.{});
    defer fixture.cleanup();
    try fixture.dir.createDirPath(io, "loop");
    const backing = try fixture.dir.createFile(io, "loop/backing_file", .{});
    defer backing.close(io);
    try backing.writePositionalAll(io, "/var/lib/hivedenz/loops/disk1.img\n", 0);

    var target: Target = .{};
    try readDiskId(io, fixture.dir, &target);
    try std.testing.expectEqualStrings("loop:/var/lib/hivedenz/loops/disk1.img", std.mem.sliceTo(&target.disk_id, 0));
    try std.testing.expectEqualStrings("loop:/var/lib/hivedenz/loops/disk1.img", std.mem.sliceTo(&target.serial, 0));

    // A managed loop image name in disk_id still matches a backing_file reservation via serial.
    setLoopDiskId(&target.disk_id, "disk1.img");
    const reservations: Reservations = .{ .targets = &.{.{
        .id = "d1",
        .disk_id = "loop:/var/lib/hivedenz/loops/disk1.img",
        .uuid = "uuid",
        .mountpoint = "/mnt/d1",
        .data = "/mnt/d1/files",
    }} };
    try std.testing.expect(reservations.protects(&target));
}
