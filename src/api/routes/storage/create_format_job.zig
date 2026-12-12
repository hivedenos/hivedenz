const std = @import("std");
const httpz = @import("httpz");
const App = @import("../../../app.zig").App;
const types = @import("../../../features/storage/types.zig");
const format_http = @import("format_http.zig");

const Request = struct { confirmation_token: []const u8, erase_confirmed: bool };

pub fn handle(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    const input = try format_http.body(req, Request);
    const token = try types.parseFormatId(input.confirmation_token);
    if (!input.erase_confirmed) return error.InvalidRequest;
    const location = try req.arena.alloc(u8, "/api/v1/storage/format-jobs/".len + @sizeOf(types.FormatId));
    const id = try app.storage.queueFormat(token);
    res.header("Location", std.fmt.bufPrint(location, "/api/v1/storage/format-jobs/{s}", .{&id}) catch unreachable);
    res.header("Cache-Control", "no-store");
    res.status = 202;
    try res.json(.{ .id = @as([]const u8, &id) }, .{});
}
