const std = @import("std");
const httpz = @import("httpz");
const App = @import("../../../app.zig").App;
const format_http = @import("format_http.zig");

pub fn handle(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    const formatter = app.storage.formatter orelse return error.FormatDisabled;
    const items = try formatter.candidates(req.arena);
    var json: std.json.Stringify = .{ .writer = res.writer() };
    try json.beginObject();
    try json.objectField("items");
    try json.beginArray();
    for (items) |*item| {
        try format_http.writeTarget(&json, formatter.targetId(&item.target), &item.target, item.reason);
    }
    try json.endArray();
    try json.endObject();
    res.content_type = .JSON;
}
