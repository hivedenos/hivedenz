const httpz = @import("httpz");
const App = @import("../../../app.zig").App;

pub fn handle(
    app: *App,
    req: *httpz.Request,
    res: *httpz.Response,
) !void {
    const name = req.param("name") orelse
        return error.InvalidRequest;

    try app.storage.unmount(req.arena, name);
    res.status = 204;
}
