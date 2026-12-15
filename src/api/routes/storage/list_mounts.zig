const std = @import("std");
const httpz = @import("httpz");
const App = @import("../../../app.zig").App;
const mounts = @import("../../../platform/linux/storage/mounts.zig");
const snapraid = @import("snapraid_info.zig");

pub fn handle(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    const query = req.query() catch |err| switch (err) {
        error.InvalidEscapeSequence => return error.InvalidRequest,
        else => return err,
    };
    const xfs = try snapraid.flag(query.get("include_xfs_geometry"));
    const btrfs = try snapraid.flag(query.get("include_btrfs_info"));
    const mergerfs = try snapraid.flag(query.get("include_mergerfs_info"));
    const info = try snapraid.snapshot(app, req);
    var listing = try mounts.list(res.arena, app.io, .{
        .include_xfs_geometry = xfs,
        .include_btrfs_info = btrfs,
        .include_mergerfs_info = mergerfs or (info != null and app.storage.snapraid_targets.len != 0),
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
        if (item.btrfs_info) |result| {
            try json.objectField("btrfs_info");
            try json.write(if (result == .available) result.available else null);
            try json.objectField("btrfs_info_error");
            try json.write(if (result == .failed) @as(?[]const u8, @errorName(result.failed)) else null);
        }
        if (mergerfs) {
            if (item.mergerfs_info) |result| {
                try json.objectField("mergerfs_info");
                try json.write(if (result == .available) result.available else null);
                try json.objectField("mergerfs_info_error");
                try json.write(if (result == .failed) @as(?[]const u8, @errorName(result.failed)) else null);
            }
        }
        if (info) |*snapshot| try snapshot.write(&json, .{ .mount = &item });
        try json.endObject();
    }

    try json.endArray();
    try json.endObject();
    res.content_type = .JSON;
}

