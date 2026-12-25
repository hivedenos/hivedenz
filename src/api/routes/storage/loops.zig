const std = @import("std");
const httpz = @import("httpz");
const App = @import("../../../app.zig").App;
const errors = @import("../../errors.zig");

const AttachRequest = struct {
    image: []const u8,
    read_only: bool = false,
};

pub fn attach(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    const content_type = req.header("content-type") orelse return error.UnsupportedMediaType;
    var parts = std.mem.splitScalar(u8, content_type, ';');
    const media_type = std.mem.trim(u8, parts.first(), " \t");
    if (!std.ascii.eqlIgnoreCase(media_type, "application/json")) {
        return error.UnsupportedMediaType;
    }

    const input = (req.json(AttachRequest) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return error.InvalidRequest,
    }) orelse return error.InvalidRequest;

    const attachment = try app.storage.attachLoop(input.image, input.read_only);
    var json: std.json.Stringify = .{ .writer = res.writer() };
    try attachment.write(&json);
    res.content_type = .JSON;
    res.status = 201;
}

pub fn list(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    const attachments = try app.storage.listLoops(req.arena);
    var json: std.json.Stringify = .{ .writer = res.writer() };
    try json.beginObject();
    try json.objectField("items");
    try json.beginArray();
    for (attachments) |attachment| try attachment.write(&json);
    try json.endArray();
    try json.endObject();
    res.content_type = .JSON;
}

pub fn listImages(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    const images = try app.storage.listLoopImages(req.arena);
    var json: std.json.Stringify = .{ .writer = res.writer() };
    try json.beginObject();
    try json.objectField("items");
    try json.beginArray();
    for (images) |image| try image.write(&json);
    try json.endArray();
    try json.endObject();
    res.content_type = .JSON;
}

pub fn release(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    const id = req.param("id") orelse return error.InvalidRequest;
    var blocker: ?[]const u8 = null;
    app.storage.releaseLoop(req.arena, id, &blocker) catch |err| {
        if (err == error.LoopMounted) {
            if (blocker) |msg| {
                errors.sendDynamic(res, 409, "loop_mounted", msg);
                return;
            }
        }
        return err;
    };
    res.status = 202;
    // Further users of the block device can keep its backing attached after this request.
    res.content_type = .JSON;
    res.body = "{\"state\":\"detach_requested\"}";
}
