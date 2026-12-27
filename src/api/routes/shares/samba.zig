const httpz = @import("httpz");
const App = @import("../../../app.zig").App;
const samba = @import("../../../features/shares/service.zig");
const parseJson = @import("../storage/mount.zig").parseJson;

pub fn overview(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    try res.json(try samba.overview(app.shares, req.arena), .{});
}

pub fn setup(app: *App, _: *httpz.Request, res: *httpz.Response) !void {
    try samba.setup(app.shares);
    res.status = 204;
}

pub fn createShare(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    try samba.saveShare(app.shares, req.arena, null, try parseJson(samba.ShareInput, req));
    res.status = 204;
}

pub fn updateShare(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    const name = req.param("name") orelse return error.InvalidRequest;
    try samba.saveShare(app.shares, req.arena, name, try parseJson(samba.ShareInput, req));
    res.status = 204;
}

pub fn removeShare(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    const name = req.param("name") orelse return error.InvalidRequest;
    try samba.removeShare(app.shares, req.arena, name);
    res.status = 204;
}

pub fn enroll(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    try samba.enroll(app.shares, req.arena, try parseJson(samba.Enroll, req));
    res.status = 204;
}

pub fn changeUser(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    const username = req.param("username") orelse return error.InvalidRequest;
    try samba.changeUser(app.shares, req.arena, username, try parseJson(samba.AccountChange, req));
    res.status = 204;
}

pub fn removeUser(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    const username = req.param("username") orelse return error.InvalidRequest;
    try samba.removeUser(app.shares, req.arena, username);
    res.status = 204;
}
