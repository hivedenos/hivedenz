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
        "/api/v1/storage/partitions",
        @import("routes/storage/list_partitions.zig").handle,
        .{},
    );
    try router.tryPost(
        "/api/v1/storage/partition-previews",
        @import("routes/storage/preview_partition.zig").handle,
        .{},
    );
    try router.tryPost(
        "/api/v1/storage/partitions",
        @import("routes/storage/create_partition.zig").handle,
        .{},
    );
    try router.tryDelete(
        "/api/v1/storage/partitions/:name",
        @import("routes/storage/delete_partition.zig").handle,
        .{},
    );

    try router.tryGet(
        "/api/v1/storage/filesystem-types",
        @import("routes/storage/list_filesystem_types.zig").handle,
        .{},
    );

    try router.tryGet(
        "/api/v1/storage/format-targets",
        @import("routes/storage/list_format_targets.zig").handle,
        .{},
    );
    try router.tryPost(
        "/api/v1/storage/format-previews",
        @import("routes/storage/preview_format.zig").handle,
        .{},
    );
    try router.tryPost(
        "/api/v1/storage/format-jobs",
        @import("routes/storage/create_format_job.zig").handle,
        .{},
    );
    try router.tryGet(
        "/api/v1/storage/format-jobs/:id",
        @import("routes/storage/get_format_job.zig").handle,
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

    try router.tryPatch(
        "/api/v1/storage/mounts/:name",
        @import("routes/storage/update_mount.zig").handle,
        .{},
    );

    try router.tryDelete(
        "/api/v1/storage/mounts/:name",
        @import("routes/storage/unmount.zig").handle,
        .{},
    );
}
