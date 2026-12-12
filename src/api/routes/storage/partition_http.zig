const std = @import("std");
const httpz = @import("httpz");
const edits = @import("../../../features/storage/partition_edits.zig");
const types = @import("../../../features/storage/types.zig");

const Details = struct {
    disk_name: []const u8,
    disk_id: []const u8,
    disk_size_bytes: u64,
    partition_number: u32,
    start_bytes: u64,
    size_bytes: u64,
};

pub fn details(target: *const edits.Details) Details {
    return .{
        .disk_name = std.mem.sliceTo(&target.disk_name, 0),
        .disk_id = std.mem.sliceTo(&target.disk_id, 0),
        .disk_size_bytes = target.disk_size_bytes,
        .partition_number = target.partition_number,
        .start_bytes = target.start_bytes,
        .size_bytes = target.size_bytes,
    };
}

pub fn confirmation(req: *httpz.Request) !types.FormatId {
    return types.parseFormatId(req.header("x-confirmation-token") orelse return error.InvalidRequest);
}
