const httpz = @import("httpz");
const App = @import("../../../app.zig").App;
const edits = @import("../../../features/storage/partition_edits.zig");
const types = @import("../../../features/storage/types.zig");
const format_http = @import("format_http.zig");
const partition_http = @import("partition_http.zig");

const Request = struct {
    operation: enum { create, delete },
    disk_name: []const u8,
    partition_name: ?[]const u8 = null,
    start_bytes: ?u64 = null,
    size_bytes: ?u64 = null,
};

pub fn handle(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    const input = try format_http.body(req, Request);
    try types.validateName(input.disk_name);
    const request: edits.Request = switch (input.operation) {
        .create => blk: {
            if (input.partition_name != null) return error.InvalidRequest;
            break :blk .{ .create = .{
                .start_bytes = input.start_bytes orelse return error.InvalidRequest,
                .size_bytes = input.size_bytes orelse return error.InvalidRequest,
            } };
        },
        .delete => blk: {
            if (input.start_bytes != null or input.size_bytes != null) return error.InvalidRequest;
            const name = input.partition_name orelse return error.InvalidRequest;
            try types.validateName(name);
            break :blk .{ .delete = name };
        },
    };
    const preview = try app.storage.previewPartitionEdit(req.arena, input.disk_name, request);
    res.header("Cache-Control", "no-store");
    try res.json(.{
        .operation = input.operation,
        .partition_name = input.partition_name,
        .target = partition_http.details(&preview.details),
        .confirmation_token = @as([]const u8, &preview.token),
        .warning = switch (input.operation) {
            .create => "This changes the disk's partition table. No filesystem will be created.",
            .delete => "This removes the partition entry and makes its data inaccessible. It does not wipe the data.",
        },
    }, .{});
}
