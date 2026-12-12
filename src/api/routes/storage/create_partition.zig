const httpz = @import("httpz");
const App = @import("../../../app.zig").App;
const partition_http = @import("partition_http.zig");

pub fn handle(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    const token = try partition_http.confirmation(req);
    const target = try app.storage.applyPartitionEdit(req.arena, token, null);
    res.status = 201;
    try res.json(partition_http.details(&target), .{});
}
