const std = @import("std");
const httpz = @import("httpz");
const App = @import("../../../app.zig").App;
const mounts = @import("../../../platform/linux/storage/mounts.zig");

pub fn handle(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    const query = req.query() catch |err| switch (err) {
        error.InvalidEscapeSequence => return error.InvalidRequest,
        else => return err,
    };
    const flag = query.get("include_xfs_geometry") orelse "false";
    const include_xfs_geometry = if (std.mem.eql(u8, flag, "true"))
        true
    else if (std.mem.eql(u8, flag, "false"))
        false
    else
        return error.InvalidRequest;
    var listing = try mounts.list(res.arena, app.io, .{
        .include_xfs_geometry = include_xfs_geometry,
    });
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

        try json.beginObject();
        try json.objectField("device");
        try json.write(item.device);
        try json.objectField("mount_path");
        try json.write(item.mount_point);
        try json.objectField("fs_type");
        try json.write(item.fs_type);
        try json.objectField("capacity");
        try json.write(capacity);
        try json.objectField("capacity_error");
        try json.write(capacity_error);
        try json.objectField("capacity_errno");
        try json.write(capacity_errno);
        if (item.xfs_geometry) |result| {
            try json.objectField("xfs_geometry");
            try json.write(if (result == .available) result.available else null);
            try json.objectField("xfs_geometry_error");
            try json.write(if (result == .failed) @as(?[]const u8, @errorName(result.failed)) else null);
        }
        try json.endObject();
    }

    try json.endArray();
    try json.endObject();
    res.content_type = .JSON;
}
