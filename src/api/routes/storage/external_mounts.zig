const httpz = @import("httpz");
const App = @import("../../../app.zig").App;
const parseJson = @import("mount.zig").parseJson;

pub fn mount(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    const input = try parseJson(struct { mount_path: []const u8, revision: ?[]const u8 = null }, req);
    const path = try req.arena.dupeSentinel(u8, input.mount_path, 0);
    app.storage.mountExternal(req.arena, path, input.revision) catch |err| return externalError(err);
    res.status = 204;
}

pub fn unmount(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    const input = try parseJson(struct { mount_path: []const u8, mount_id: u64 }, req);
    const path = try req.arena.dupeSentinel(u8, input.mount_path, 0);
    app.storage.unmountExternal(req.arena, path, input.mount_id) catch |err| return externalError(err);
    res.status = 204;
}

fn externalError(err: anyerror) anyerror {
    return switch (err) {
        error.AccessDenied, error.PermissionDenied => error.ExternalMountPermissionDenied,
        else => err,
    };
}
