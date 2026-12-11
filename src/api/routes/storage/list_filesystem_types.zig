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

    try res.json(.{ .items = listing.items }, .{});
}
