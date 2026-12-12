const httpz = @import("httpz");
const App = @import("../../../app.zig").App;
const types = @import("../../../features/storage/types.zig");
const partition_http = @import("partition_http.zig");

pub fn handle(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    const name = req.param("name") orelse return error.InvalidRequest;
    try types.validateName(name);
    const token = try partition_http.confirmation(req);
    _ = try app.storage.applyPartitionEdit(req.arena, token, name);
    res.status = 204;
}
