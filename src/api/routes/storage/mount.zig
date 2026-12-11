const std = @import("std");
const httpz = @import("httpz");
const App = @import("../../../app.zig").App;

const Request = struct {
    device_name: []const u8,
    name: []const u8,
    fs_type: []const u8,
    read_only: bool = true,
    persistent: bool = false,
};

pub fn handle(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    const content_type = req.header("content-type") orelse return error.UnsupportedMediaType;

    var parts = std.mem.splitScalar(u8, content_type, ';');
    if (!std.ascii.eqlIgnoreCase(
        std.mem.trim(u8, parts.first(), " \t"),
        "application/json",
    )) {
        return error.UnsupportedMediaType;
    }

    const input = (req.json(Request) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return error.InvalidRequest,
    }) orelse return error.InvalidRequest;

    const result = try app.storage.mount(req.arena, .{
        .device_name = input.device_name,
        .name = input.name,
        .fs_type = input.fs_type,
        .read_only = input.read_only,
        .persistent = input.persistent,
    });

    try res.json(result, .{});
    res.status = 201;
}
