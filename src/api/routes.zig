const httpz = @import("httpz");
const App = @import("../app.zig").App;

const listDrives = @import("routes/storage/list_drives.zig");
const loops = @import("routes/storage/loops.zig");
const mount = @import("routes/storage/mount.zig");

pub fn register(
    router: *httpz.Router(*App, httpz.Action(*App)),
) !void {
    try router.tryGet(
        "/api/v1/storage/drives",
        listDrives.handle,
        .{},
    );

    try router.tryGet(
        "/api/v1/storage/filesystem-types",
        @import("routes/storage/list_filesystem_types.zig").handle,
        .{},
    );

    try router.tryGet("/api/v1/storage/loops", loops.list, .{});
    try router.tryPost("/api/v1/storage/loops", loops.attach, .{});
    try router.tryDelete("/api/v1/storage/loops/:id", loops.release, .{});

    try router.tryGet(
        "/api/v1/storage/mounts",
        @import("routes/storage/list_mounts.zig").handle,
        .{},
    );

    try router.tryPost(
        "/api/v1/storage/mounts",
        mount.handle,
        .{},
    );

    try router.tryDelete(
        "/api/v1/storage/mounts/:name",
        @import("routes/storage/unmount.zig").handle,
        .{},
    );
}
