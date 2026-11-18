const std = @import("std");
const filesystems = @import("features/storage/filesystem.zig");

pub fn main(init: std.process.Init) !void {
    var listing = try filesystems.list(init.gpa, init.io);
    defer listing.deinit(init.gpa);

    var buffer: [4096]u8 = undefined;
    var stdout = std.Io.File.Writer.init(
        .stdout(),
        init.io,
        &buffer,
    );

    for (listing.items) |item| {
        try stdout.interface.print("{s}\tRequires Device: {}\n", .{
            item.name,
            item.requires_device,
        });
    }
    try stdout.interface.flush();
}

test {
    _ = filesystems;
}
