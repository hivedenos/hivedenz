const std = @import("std");

pub const FileSystem = struct {
    name: []const u8,
    requires_device: bool,
};

pub const Listing = struct {
    items: []FileSystem,

    pub fn isBlockType(self: Listing, name: []const u8) bool {
        for (self.items) |entry| {
            if (std.mem.eql(u8, entry.name, name)) return entry.requires_device;
        }
        return false;
    }

    pub fn deinit(self: *Listing, allocator: std.mem.Allocator) void {
        for (self.items) |item| {
            allocator.free(item.name);
        }
        allocator.free(self.items);
        self.* = undefined;
    }
};

fn parseLine(line: []const u8) !FileSystem {
    var tokens = std.mem.tokenizeAny(u8, line, " \t\n\r");

    const first = tokens.next() orelse return error.InvalidFileSystemEntry;
    const nodev = std.mem.eql(u8, first, "nodev");
    const name = if (nodev)
        tokens.next() orelse return error.InvalidFileSystemEntry
    else
        first;

    if (tokens.next() != null)
        return error.InvalidFileSystemEntry;

    return .{
        .name = name,
        .requires_device = !nodev,
    };
}

pub fn list(allocator: std.mem.Allocator, io: std.Io) !Listing {
    const file = try std.Io.Dir.openFileAbsolute(
        io,
        "/proc/filesystems",
        .{},
    );
    defer file.close(io);

    var buffer: [4096]u8 = undefined;
    var reader = file.readerStreaming(io, &buffer);

    var items: std.ArrayList(FileSystem) = .empty;
    errdefer {
        for (items.items) |item| {
            allocator.free(item.name);
        }
        items.deinit(allocator);
    }

    while (try reader.interface.takeDelimiter('\n')) |line| {
        const parsed = try parseLine(line);
        const name = try allocator.dupe(u8, parsed.name);
        errdefer allocator.free(name);

        try items.append(allocator, .{
            .name = name,
            .requires_device = parsed.requires_device,
        });
    }

    return .{
        .items = try items.toOwnedSlice(allocator),
    };
}

pub fn requiresDevice(io: std.Io, name: []const u8) !bool {
    const file = try std.Io.Dir.openFileAbsolute(io, "/proc/filesystems", .{});
    defer file.close(io);
    var buffer: [4096]u8 = undefined;
    var reader = file.readerStreaming(io, &buffer);
    while (try reader.interface.takeDelimiter('\n')) |line| {
        const entry = try parseLine(line);
        if (std.mem.eql(u8, entry.name, name)) return entry.requires_device;
    }
    return false;
}

test "parse device-backed and nodev entries" {
    const disk = try parseLine("\text4\n");
    try std.testing.expectEqualStrings("ext4", disk.name);
    try std.testing.expect(disk.requires_device);

    const virtual = try parseLine("nodev\tproc\n");
    try std.testing.expectEqualStrings("proc", virtual.name);
    try std.testing.expect(!virtual.requires_device);

    try std.testing.expectError(
        error.InvalidFileSystemEntry,
        parseLine("nodev\n"),
    );
    try std.testing.expectError(
        error.InvalidFileSystemEntry,
        parseLine("ext4 extra\n"),
    );
}
