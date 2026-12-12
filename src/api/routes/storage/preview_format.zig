const std = @import("std");
const httpz = @import("httpz");
const App = @import("../../../app.zig").App;
const types = @import("../../../features/storage/types.zig");
const format_http = @import("format_http.zig");

const Request = struct { target_id: []const u8, fs_type: []const u8 };

pub fn handle(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    const input = try format_http.body(req, Request);
    const id = try types.parseFormatId(input.target_id);
    if (!std.mem.eql(u8, input.fs_type, "ext4")) return error.UnsupportedFormat;
    const formatter = app.storage.formatter orelse return error.FormatDisabled;
    const preview = try formatter.preview(req.arena, id);
    var json: std.json.Stringify = .{ .writer = res.writer() };
    try json.beginObject();
    try json.objectField("confirmation_token");
    try json.write(@as([]const u8, &preview.token));
    try json.objectField("fs_type");
    try json.write("ext4");
    try json.objectField("warning");
    try json.write("Formatting erases the selected filesystem and makes its data inaccessible.");
    try json.objectField("target");
    try format_http.writeTarget(&json, id, &preview.target, null);
    try json.endObject();
    res.header("Cache-Control", "no-store");
    res.content_type = .JSON;
}
