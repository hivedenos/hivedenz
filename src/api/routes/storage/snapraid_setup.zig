const httpz = @import("httpz");
const App = @import("../../../app.zig").App;
const setup = @import("../../../features/storage/snapraid/setup.zig");
const catalog = @import("../../../features/storage/snapraid/setup_catalog.zig");
const host = @import("../../../platform/linux/storage/snapraid.zig");
const paths = @import("../../../features/storage/types.zig");
const mount = @import("mount.zig");

pub fn candidates(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    res.header("Cache-Control", "no-store");
    try res.json(.{ .items = try setup.list(&app.storage, req.arena) }, .{ .emit_null_optional_fields = false });
}

pub fn preview(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    const input = try mount.parseJson(setup.Request, req);
    var plan = try setup.prepare(&app.storage, req.arena, input);
    defer plan.deinit();
    const token = try app.storage.snapraid_setup_confirmations.issue(app.io, plan.digest);
    res.header("Cache-Control", "no-store");
    try res.json(.{
        .id = input.id,
        .targets = plan.review,
        .definition = plan.definition,
        .confirmation_token = @as([]const u8, &token),
        .expires_in_seconds = catalog.Confirmations.ttl_seconds,
    }, .{ .emit_null_optional_fields = false });
}

pub fn apply(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    const input = try mount.parseJson(setup.Request, req);
    const token = paths.parseFormatId(req.header("x-confirmation-token") orelse
        return error.SnapraidConfirmationInvalid) catch return error.SnapraidConfirmationInvalid;
    var plan = try setup.prepare(&app.storage, req.arena, input);
    defer plan.deinit();
    try app.storage.snapraid_setup_confirmations.consume(app.io, token, plan.digest);
    for (plan.targets) |target| {
        if (target.data != null) try host.ensureDataDirectory(target);
    }
    try app.storage.saveSnapraidCatalog(req.arena, &plan.snapshot);
    res.header("Cache-Control", "no-store");
    try res.json(.{ .id = input.id, .definition = plan.definition }, .{ .emit_null_optional_fields = false });
}

pub fn updateTarget(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    const id = req.param("id") orelse return error.InvalidRequest;
    const input = try mount.parseJson(setup.UpdateTargetRequest, req);
    try setup.updateTarget(&app.storage, req.arena, id, input);
    res.header("Cache-Control", "no-store");
    res.status = 204;
}

pub fn removeTarget(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    const id = req.param("id") orelse return error.InvalidRequest;
    try setup.removeTarget(&app.storage, req.arena, id);
    res.header("Cache-Control", "no-store");
    res.status = 204;
}
