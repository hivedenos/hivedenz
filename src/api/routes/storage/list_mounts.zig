const std = @import("std");
const httpz = @import("httpz");
const App = @import("../../../app.zig").App;
const mounts = @import("../../../platform/linux/storage/mounts.zig");

pub fn handle(app: *App, _: *httpz.Request, res: *httpz.Response) !void {
    var listing = try mounts.list(res.arena, app.io);
    defer listing.deinit(res.arena);

    var json: std.json.Stringify = .{ .writer = res.writer() };
    try json.beginObject();
    try json.objectField("items");
    try json.beginArray();

    for (listing.items) |item| {
        var capacity: ?mounts.Capacity = null;
        var capacity_error: ?[]const u8 = null;
        var capacity_errno: ?c_int = null;

        switch (item.capacity) {
            .available => |value| capacity = value,
            .failed => |value| {
                capacity_error = "statvfs_failed";
                capacity_errno = value;
            },
            .overflow => capacity_error = "capacity_overflow",
            .not_queried => unreachable,
        }

        try json.write(.{
            .device = item.device,
            .mount_path = item.mount_point,
            .fs_type = item.fs_type,
            .capacity = capacity,
            .capacity_error = capacity_error,
            .capacity_errno = capacity_errno,
        });
    }

    try json.endArray();
    try json.endObject();
    res.content_type = .JSON;
}
