const std = @import("std");
const client = @import("../../../features/storage/snapraid/client.zig");
const httpz = @import("httpz");
const App = @import("../../../app.zig").App;
const filesystems = @import("../../../platform/linux/storage/filesystem.zig");

pub fn handle(
    app: *App,
    _: *httpz.Request,
    res: *httpz.Response,
) !void {
    var listing = try filesystems.list(res.arena, app.io);
    defer listing.deinit(res.arena);

    const slots = app.storage.snapraid_slots;
    const instances = try res.arena.alloc(std.json.Value, slots.len);
    for (slots, instances) |slot, *instance| {
        instance.* = try client.capability(res.arena, app.io, slot);
    }

    const format_targets: []const []const u8 = &.{ "disk", "partition" };
    try res.json(.{
        .items = listing.items,
        .mount_allowlist = app.storage.allowed_filesystems,
        .mergerfs = app.storage.mergerfsCapabilities(),
        .snapraid = .{ .configured = slots.len != 0, .instances = instances },
        .formatters = .{.{
            .name = "ext4",
            .supported_targets = format_targets,
            .enabled_targets = if (app.storage.formatter != null) format_targets else &.{},
        }},
    }, .{});
}
