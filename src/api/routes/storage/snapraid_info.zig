const std = @import("std");
const httpz = @import("httpz");
const App = @import("../../../app.zig").App;
const inventory = @import("../../../features/storage/snapraid/inventory.zig");

pub fn flag(value: ?[]const u8) !bool {
    const text = value orelse return false;
    if (std.mem.eql(u8, text, "true")) return true;
    if (std.mem.eql(u8, text, "false")) return false;
    return error.InvalidRequest;
}

pub fn snapshot(app: *App, req: *httpz.Request) !?inventory.Snapshot {
    const query = req.query() catch |err| switch (err) {
        error.InvalidEscapeSequence => return error.InvalidRequest,
        else => return err,
    };
    if (!try flag(query.get("include_snapraid_info"))) return null;
    return try inventory.Snapshot.load(
        req.arena,
        app.io,
        app.storage.snapraid_slots,
        app.storage.snapraid_targets,
    );
}

pub fn writeItem(
    json: *std.json.Stringify,
    info: ?*const inventory.Snapshot,
    subject: inventory.Subject,
    fields: anytype,
) !void {
    try json.beginObject();
    inline for (@typeInfo(@TypeOf(fields)).@"struct".field_names) |key| {
        try json.objectField(key);
        try json.write(@field(fields, key));
    }
    if (info) |data| try data.write(json, subject);
    try json.endObject();
}
