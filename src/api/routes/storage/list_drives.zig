const std = @import("std");
const httpz = @import("httpz");
const App = @import("../../../app.zig").App;
const drives = @import("../../../platform/linux/storage/drives.zig");
const snapraid = @import("snapraid_info.zig");

pub fn handle(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    const info = try snapraid.snapshot(app, req);
    var listing = try drives.list(res.arena, app.io);
    defer listing.deinit(res.arena);

    var json: std.json.Stringify = .{ .writer = res.writer() };
    try json.beginObject();
    try json.objectField("items");
    try json.beginArray();

    for (listing.items) |item| {
        var path: [std.fs.max_path_bytes]u8 = undefined;
        const device_path = try std.fmt.bufPrint(&path, "/dev/{s}", .{item.name});

        try snapraid.writeItem(&json, if (info) |*s| s else null, .{ .drive = item.name }, .{
            .name = item.name,
            .device_path = device_path,
            .size_bytes = item.size_bytes,
            .removable = item.removable,
            .read_only = item.read_only,
        });
    }

    try json.endArray();
    try json.endObject();
    res.content_type = .JSON;
}
