const std = @import("std");

pub const Drive = struct {
    name: []const u8,
    size_bytes: u64,
    removable: bool,
    read_only: bool,
};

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
