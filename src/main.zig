const std = @import("std");
const filesystems = @import("features/storage/filesystem.zig");
const drives = @import("features/storage/drives.zig");
const storage = @import("features/storage/service.zig");

pub fn main(init: std.process.Init) !void {
    var args = init.minimal.args.iterate();
    _ = args.next();
    const command = args.next() orelse "filesystems";
    if (args.next() != null) return error.InvalidArguments;
    const list_drives = std.mem.eql(u8, command, "drives");
    if (!list_drives and !std.mem.eql(u8, command, "filesystems"))
        return error.InvalidArguments;

    var buffer: [4096]u8 = undefined;
    var stdout = std.Io.File.Writer.init(
        .stdout(),
        init.io,
        &buffer,
    );

    if (list_drives) {
        var listing = try drives.list(init.gpa, init.io);
        defer listing.deinit(init.gpa);
        try stdout.interface.writeAll("DEVICE\tSIZE_BYTES\tREMOVABLE\tREAD_ONLY\n");
        for (listing.items) |item| {
            try stdout.interface.print("/dev/{s}\t{d}\t{}\t{}\n", .{
                item.name,
                item.size_bytes,
                item.removable,
                item.read_only,
            });
        }
    } else {
        var listing = try filesystems.list(init.gpa, init.io);
        defer listing.deinit(init.gpa);
        for (listing.items) |item| {
            try stdout.interface.print("{s}\tRequires Device: {}\n", .{
                item.name,
                item.requires_device,
            });
        }
    }
    try stdout.interface.flush();
}

test {
    _ = filesystems;
    _ = drives;
    _ = storage;
}
