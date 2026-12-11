const std = @import("std");
const httpz = @import("httpz");

pub fn send(
    res: *httpz.Response,
    status: u16,
    comptime code: []const u8,
    comptime message: []const u8,
) void {
    res.clearWriter();
    res.status = status;
    res.content_type = .JSON;
    res.body = "{\"error\":{\"code\":\"" ++ code ++
        "\",\"message\":\"" ++ message ++ "\"}}";
}

pub fn from(res: *httpz.Response, err: anyerror) void {
    switch (err) {
        error.MountedButPersistenceFailed => send(
            res,
            500,
            "mounted_but_persistence_failed",
            "Mounted, but fstab update failed or durability is uncertain. Inspect fstab before retrying.",
        ),
        error.UnmountedButPersistenceFailed => send(
            res,
            500,
            "unmounted_but_persistence_failed",
            "Unmounted, but fstab removal failed or durability is uncertain. Inspect fstab before retrying.",
        ),
        error.InvalidName, error.InvalidRequest => send(
            res,
            400,
            "invalid_request",
            "Invalid Request.",
        ),

        error.FileNotFound, error.DeviceNotFound => send(
            res,
            404,
            "not_found",
            "Resource not found.",
        ),

        error.Busy, error.Conflict, error.PathAlreadyExists => send(
            res,
            409,
            "mount_conflict",
            "Target is busy, occupied, or not owned by this daemon.",
        ),

        error.UnsupportedMediaType => send(
            res,
            415,
            "unsupported_media_type",
            "Expected application/json.",
        ),

        error.InvalidMount,
        error.UnsupportedFilesystem,
        error.NotBlockDevice,
        error.ReadOnly,
        => send(
            res,
            422,
            "invalid_mount",
            "The device, filesystem, or mount options are not supported.",
        ),

        error.OutOfMemory, error.SystemResources => send(
            res,
            503,
            "capacity_exhausted",
            "Resources temporarily exhausted.",
        ),

        else => {
            std.log.err(
                "API operation failed: {s}",
                .{@errorName(err)},
            );
            send(res, 500, "host_failure", "Host operation failed.");
        },
    }
}
