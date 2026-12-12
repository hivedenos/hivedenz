const std = @import("std");
const httpz = @import("httpz");
const App = @import("../../../app.zig").App;
const types = @import("../../../features/storage/types.zig");

pub fn handle(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    const formatter = app.storage.formatter orelse return error.FormatDisabled;
    const id = types.parseFormatId(req.param("id") orelse return error.FileNotFound) catch
        return error.FileNotFound;
    const job = try formatter.status(id);
    var json: std.json.Stringify = .{ .writer = res.writer() };
    try json.beginObject();
    try json.objectField("id");
    try json.write(@as([]const u8, &job.id));
    try json.objectField("state");
    try json.write(@tagName(job.state));
    switch (job.state) {
        .queued, .running => {},
        .succeeded => |metadata| {
            try json.objectField("uuid");
            try json.write(@as([]const u8, &metadata.uuid));
            try json.objectField("size_bytes");
            try json.write(metadata.size_bytes);
        },
        .failed => |failure| {
            try json.objectField("failure");
            try json.write(failure);
        },
    }
    try json.endObject();
    res.header("Cache-Control", "no-store");
    res.content_type = .JSON;
}
