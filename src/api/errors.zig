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

        error.InvalidLoopImage => send(
            res,
            400,
            "invalid_loop_image",
            "Expected the filename of a regular image in the configured loop directory.",
        ),

        error.DuplicateLoopImage => send(
            res,
            409,
            "duplicate_loop_image",
            "The backing image already has a managed loop attachment.",
        ),

        error.LoopMounted => send(
            res,
            409,
            "loop_mounted",
            "Unmount the Hivedenz-managed filesystem before releasing its loop attachment.",
        ),

        error.LoopIdentityChanged, error.LoopConflict => send(
            res,
            409,
            "loop_conflict",
            "The loop device is busy or no longer matches the expected attachment.",
        ),

        error.PersistentLoopMount => send(
            res,
            422,
            "persistent_loop_mount",
            "Managed loop devices cannot use persistent mount entries.",
        ),

        error.LoopDisabled => send(
            res,
            503,
            "loop_disabled",
            "Configure loop_image_root to enable loop attachments.",
        ),

        error.LoopUnavailable => send(
            res,
            503,
            "loop_unavailable",
            "The host loop devices or required kernel interfaces are unavailable.",
        ),

        error.LoopPermissionDenied => send(
            res,
            503,
            "loop_permission_denied",
            "The daemon lacks access to the image or loop devices.",
        ),

        error.LoopUnsupported => send(
            res,
            501,
            "loop_unsupported",
            "The host kernel does not support the required loop ioctl.",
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
