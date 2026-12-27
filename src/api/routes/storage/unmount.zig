const std = @import("std");
const httpz = @import("httpz");
const App = @import("../../../app.zig").App;
const samba = @import("../../../features/shares/service.zig");
const storage = @import("../../../features/storage/types.zig");

pub fn handle(
    app: *App,
    req: *httpz.Request,
    res: *httpz.Response,
) !void {
    const name = req.param("name") orelse
        return error.InvalidRequest;

    const query = try req.query();
    const flag = query.get("remove_persistent") orelse "false";
    const remove_persistent = if (std.mem.eql(u8, flag, "true"))
        true
    else if (std.mem.eql(u8, flag, "false"))
        false
    else
        return error.InvalidRequest;
    if (app.shares != null) {
        try storage.validateName(name);
        const target = try req.arena.print("{s}/{s}", .{ app.storage.root, name });
        try samba.protectUnmount(app.shares, req.arena, target);
    }
    try app.storage.unmount(req.arena, name, remove_persistent);
    res.status = 204;
}
