const std = @import("std");
const httpz = @import("httpz");
const App = @import("../../../app.zig").App;
const drives = @import("../../../platform/linux/storage/drives.zig");

pub fn handle(app: *App, _: *httpz.Request, res: *httpz.Response) !void {
    var listing = try drives.listPartitions(res.arena, app.io);
    defer listing.deinit(res.arena);

    var json: std.json.Stringify = .{ .writer = res.writer() };
    try json.beginObject();
    try json.objectField("items");
    try json.beginArray();
    var path: [std.fs.max_path_bytes]u8 = undefined;
    for (listing.items) |item| {
        try json.write(.{
            .name = item.name,
            .device_path = try std.fmt.bufPrint(&path, "/dev/{s}", .{item.name}),
            .parent_name = item.parent_name,
            .partition_number = item.partition_number,
            .size_bytes = item.size_bytes,
            .start_bytes = item.start_bytes,
            .read_only = item.read_only,
        });
    }
    try json.endArray();
    try json.endObject();
    res.content_type = .JSON;
}
