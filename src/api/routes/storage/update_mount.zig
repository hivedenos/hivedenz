const httpz = @import("httpz");
const App = @import("../../../app.zig").App;
const types = @import("../../../features/storage/types.zig");
const mount = @import("mount.zig");

const Request = struct {
    branches: mount.Present([]const mount.BranchInput) = .{},
    create_policy: mount.Present([]const u8) = .{},
};

pub fn handle(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    const name = req.param("name") orelse return error.InvalidRequest;
    const input = try mount.parseJson(Request, req);
    var buffer: mount.BranchBuffer = undefined;
    const update: types.MergerfsUpdate = if (input.branches.value) |branches| blk: {
        if (input.create_policy.value != null) return error.InvalidRequest;
        break :blk .{ .branches = try mount.parseBranches(&buffer, branches) };
    } else if (input.create_policy.value) |policy|
        .{ .create_policy = policy }
    else
        return error.InvalidRequest;

    const info = try app.storage.updateMergerfs(req.arena, name, update);
    defer info.deinit(req.arena);
    try res.json(.{ .mergerfs_info = info }, .{});
}
