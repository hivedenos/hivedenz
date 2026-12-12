const std = @import("std");
const httpz = @import("httpz");
const block = @import("../../../platform/linux/storage/block_targets.zig");
const types = @import("../../../features/storage/types.zig");

pub fn body(req: *httpz.Request, comptime T: type) !T {
    const content_type = req.header("content-type") orelse return error.UnsupportedMediaType;
    var parts = std.mem.splitScalar(u8, content_type, ';');
    const media_type = std.mem.trim(u8, parts.first(), " \t");
    if (!std.ascii.eqlIgnoreCase(media_type, "application/json")) return error.UnsupportedMediaType;
    return (req.json(T) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return error.InvalidRequest,
    }) orelse error.InvalidRequest;
}

pub fn writeTarget(
    json: *std.json.Stringify,
    id: types.FormatId,
    target: *const block.Target,
    reason: ?block.Reason,
) !void {
    const name = std.mem.sliceTo(&target.name, 0);
    var device_path: ["/dev/".len + 64]u8 = undefined;
    const path = std.fmt.bufPrint(&device_path, "/dev/{s}", .{name}) catch unreachable;
    try json.write(.{
        .id = @as([]const u8, &id),
        .kind = target.kind,
        .device_name = name,
        .device_path = path,
        .parent_name = std.mem.sliceTo(&target.parent_name, 0),
        .disk_id = optionalText(&target.disk_id),
        .model = optionalText(&target.model),
        .serial = optionalText(&target.serial),
        .wwn = optionalText(&target.wwn),
        .size_bytes = target.size_bytes,
        .partition_number = if (target.kind == .partition) target.partition_number else null,
        .start_bytes = if (target.kind == .partition) target.start_bytes else null,
        .eligible = reason == null,
        .reason = reason,
    });
}

fn optionalText(bytes: []const u8) ?[]const u8 {
    const value = std.mem.sliceTo(bytes, 0);
    if (value.len == 0 or !std.unicode.utf8ValidateSlice(value)) return null;
    return value;
}
