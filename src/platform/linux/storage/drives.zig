const std = @import("std");

pub const Drive = struct {
    name: []const u8,
    size_bytes: u64,
    removable: bool,
    read_only: bool,
};

pub const Partition = struct {
    name: []const u8,
    parent_name: []const u8,
    partition_number: u32,
    size_bytes: u64,
    start_bytes: u64,
    read_only: bool,

    fn deinit(self: Partition, allocator: std.mem.Allocator) void {
        allocator.free(self.name);
        allocator.free(self.parent_name);
    }
};

pub const PartitionListing = struct {
    items: []Partition,

    pub fn deinit(self: *PartitionListing, allocator: std.mem.Allocator) void {
        for (self.items) |item| item.deinit(allocator);
        allocator.free(self.items);
        self.* = undefined;
    }
};

pub const PartitionLink = struct {
    number: u32,
    parent_name: []const u8,
};

/// Resolves parentage from the opened sysfs directory, never from the device name.
pub fn partitionLink(io: std.Io, dir: std.Io.Dir, parent_buffer: []u8) !?PartitionLink {
    var buffer: [64]u8 = undefined;
    const value = dir.readFile(io, "partition", &buffer) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    const number = try std.fmt.parseInt(u32, std.mem.trim(u8, value, " \t\r\n"), 10);
    if (number == 0) return error.InvalidPartitionNumber;

    const parent = try dir.openDir(io, "..", .{});
    defer parent.close(io);
    const length = try parent.realPath(io, parent_buffer);
    return .{ .number = number, .parent_name = std.fs.path.basename(parent_buffer[0..length]) };
}

pub const Listing = struct {
    items: []Drive,

    pub fn deinit(self: *Listing, allocator: std.mem.Allocator) void {
        for (self.items) |item| allocator.free(item.name);
        allocator.free(self.items);
        self.* = undefined;
    }
};

fn parseSize(text: []const u8) !u64 {
    const sectors = try std.fmt.parseInt(u64, std.mem.trim(u8, text, " \t\r\n"), 10);
    // Linux reports size in 512-byte sectors, independent of logical block size.
    return std.math.mul(u64, sectors, 512);
}

fn parseFlag(text: []const u8) !bool {
    const value = std.mem.trim(u8, text, " \t\r\n");
    if (std.mem.eql(u8, value, "0")) return false;
    if (std.mem.eql(u8, value, "1")) return true;
    return error.InvalidDriveFlag;
}

fn readDrive(dir: std.Io.Dir, io: std.Io) !Drive {
    var buffer: [64]u8 = undefined;
    const size_bytes = try parseSize(try dir.readFile(io, "size", &buffer));
    const removable = try parseFlag(try dir.readFile(io, "removable", &buffer));
    const read_only = try parseFlag(try dir.readFile(io, "ro", &buffer));
    return .{
        .name = "",
        .size_bytes = size_bytes,
        .removable = removable,
        .read_only = read_only,
    };
}

fn lessThan(_: void, a: Drive, b: Drive) bool {
    return std.mem.lessThan(u8, a.name, b.name);
}

/// Lists whole block devices, including virtual devices, but not partitions.
/// Mounted and unmounted devices are both included; this is not a free-space list.
pub fn list(allocator: std.mem.Allocator, io: std.Io) !Listing {
    const root = try std.Io.Dir.openDirAbsolute(io, "/sys/block", .{ .iterate = true });
    defer root.close(io);

    var items: std.ArrayList(Drive) = .empty;
    errdefer {
        for (items.items) |item| allocator.free(item.name);
        items.deinit(allocator);
    }

    var iterator = root.iterate();
    while (try iterator.next(io)) |entry| {
        const dir = root.openDir(io, entry.name, .{}) catch |err| switch (err) {
            error.FileNotFound => continue, // Device removed during enumeration.
            else => return err,
        };
        defer dir.close(io);

        var drive = readDrive(dir, io) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => return err,
        };
        drive.name = try allocator.dupe(u8, entry.name);
        errdefer allocator.free(drive.name);
        try items.append(allocator, drive);
    }

    std.mem.sort(Drive, items.items, {}, lessThan);
    return .{ .items = try items.toOwnedSlice(allocator) };
}

/// Lists partitions independently of formatting policy and /dev node availability.
pub fn listPartitions(allocator: std.mem.Allocator, io: std.Io) !PartitionListing {
    const root = try std.Io.Dir.openDirAbsolute(io, "/sys/class/block", .{ .iterate = true });
    defer root.close(io);
    return listPartitionsAt(allocator, io, root);
}

fn listPartitionsAt(
    allocator: std.mem.Allocator,
    io: std.Io,
    root: std.Io.Dir,
) !PartitionListing {
    var items: std.ArrayList(Partition) = .empty;
    errdefer {
        for (items.items) |item| item.deinit(allocator);
        items.deinit(allocator);
    }

    var iterator = root.iterate();
    while (try iterator.next(io)) |entry| {
        const dir = root.openDir(io, entry.name, .{}) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => return err,
        };
        defer dir.close(io);

        const partition = readPartition(allocator, io, dir, entry.name) catch |err| switch (err) {
            error.FileNotFound => continue, // Partition disappeared while reading its attributes.
            else => return err,
        } orelse continue;
        errdefer partition.deinit(allocator);
        try items.append(allocator, partition);
    }

    std.mem.sort(Partition, items.items, {}, struct {
        fn less(_: void, a: Partition, b: Partition) bool {
            return std.mem.lessThan(u8, a.name, b.name);
        }
    }.less);
    return .{ .items = try items.toOwnedSlice(allocator) };
}

fn readPartition(
    allocator: std.mem.Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    name: []const u8,
) !?Partition {
    var parent_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const link = try partitionLink(io, dir, &parent_buffer) orelse return null;

    var buffer: [64]u8 = undefined;
    const size_bytes = try parseSize(try dir.readFile(io, "size", &buffer));
    const start_bytes = try parseSize(try dir.readFile(io, "start", &buffer));
    const read_only = try parseFlag(try dir.readFile(io, "ro", &buffer));
    const owned_name = try allocator.dupe(u8, name);
    errdefer allocator.free(owned_name);
    return .{
        .name = owned_name,
        .parent_name = try allocator.dupe(u8, link.parent_name),
        .partition_number = link.number,
        .size_bytes = size_bytes,
        .start_bytes = start_bytes,
        .read_only = read_only,
    };
}

test "partition inventory follows sysfs parentage and skips disks and removed nodes" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    var fixture = std.testing.tmpDir(.{});
    defer fixture.cleanup();

    try fixture.dir.createDirPath(io, "devices/nvme0n1/nvme0n1p2");
    try fixture.dir.createDirPath(io, "devices/loop4/loop4p1");
    try fixture.dir.createDirPath(io, "class/block");
    try fixture.dir.symLink(io, "../../devices/nvme0n1", "class/block/nvme0n1", .{});
    try fixture.dir.symLink(io, "../../devices/nvme0n1/nvme0n1p2", "class/block/nvme0n1p2", .{});
    try fixture.dir.symLink(io, "../../devices/loop4/loop4p1", "class/block/loop4p1", .{});
    try fixture.dir.symLink(io, "../../devices/removed", "class/block/removed", .{});

    for ([_]struct { path: []const u8, number: []const u8, flag: []const u8 }{
        .{ .path = "devices/nvme0n1/nvme0n1p2", .number = "2\n", .flag = "0\n" },
        .{ .path = "devices/loop4/loop4p1", .number = "1\n", .flag = "1\n" },
    }) |entry| {
        const dir = try fixture.dir.openDir(io, entry.path, .{});
        defer dir.close(io);
        try dir.writeFile(io, .{ .sub_path = "partition", .data = entry.number });
        try dir.writeFile(io, .{ .sub_path = "ro", .data = entry.flag });
        try dir.writeFile(io, .{ .sub_path = "start", .data = "2048\n" });
        try dir.writeFile(io, .{ .sub_path = "size", .data = "8192\n" });
    }

    const root = try fixture.dir.openDir(io, "class/block", .{ .iterate = true });
    defer root.close(io);
    var listing = try listPartitionsAt(allocator, io, root);
    defer listing.deinit(allocator);
    try std.testing.expectEqual(2, listing.items.len);
    const loop_partition = listing.items[0];
    try std.testing.expectEqualStrings("loop4p1", loop_partition.name);
    try std.testing.expectEqualStrings("loop4", loop_partition.parent_name);
    try std.testing.expectEqual(1, loop_partition.partition_number);
    try std.testing.expect(loop_partition.read_only);

    const nvme_partition = listing.items[1];
    try std.testing.expectEqualStrings("nvme0n1p2", nvme_partition.name);
    try std.testing.expectEqualStrings("nvme0n1", nvme_partition.parent_name);
    try std.testing.expectEqual(2, nvme_partition.partition_number);
    try std.testing.expectEqual(1024 * 1024, nvme_partition.start_bytes);
    try std.testing.expectEqual(4 * 1024 * 1024, nvme_partition.size_bytes);
    try std.testing.expect(!nvme_partition.read_only);
}

test "sysfs capacity uses 512-byte sectors and rejects overflow" {
    try std.testing.expectEqual(@as(u64, 1024), try parseSize("2\n"));
    try std.testing.expectEqual(@as(u64, 0), try parseSize("0\n"));
    try std.testing.expectError(error.Overflow, parseSize("18446744073709551615\n"));
    try std.testing.expectError(error.InvalidCharacter, parseSize("invalid\n"));
}

test "sysfs flags reject malformed values" {
    try std.testing.expect(!try parseFlag("0\n"));
    try std.testing.expect(try parseFlag("1\n"));
    try std.testing.expectError(error.InvalidDriveFlag, parseFlag("2\n"));
    try std.testing.expectError(error.InvalidDriveFlag, parseFlag(""));
}
