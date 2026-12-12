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
            "Managed loop devices and their partitions cannot use persistent mount entries.",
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

        error.FormatDisabled => send(
            res,
            503,
            "format_disabled",
            "Ext4 formatting is disabled; configure the daemon to enable it.",
        ),
        error.FormatPreviewCapacity => send(
            res,
            503,
            "format_preview_capacity",
            "Too many outstanding format confirmations. Wait for them to expire.",
        ),
        error.FormatConfirmationInvalid => send(
            res,
            409,
            "format_confirmation_invalid",
            "The confirmation is unknown, expired, or already used.",
        ),
        error.FormatJobBusy, error.FormatTargetBusy => send(
            res,
            409,
            "format_busy",
            "A format job is active or the selected target is in use.",
        ),
        error.FormatTargetChanged => send(
            res,
            409,
            "format_target_changed",
            "The target is no longer available as shown. Refresh the target list.",
        ),
        error.FormatPersistentMount => send(
            res,
            409,
            "format_persistent_mount",
            "Remove the Hivedenz persistent mount configuration before formatting.",
        ),
        error.TargetMetadataUnavailable => send(
            res,
            503,
            "format_target_unavailable",
            "Required target identity or safety information is unavailable.",
        ),
        error.UnsupportedFormat => send(res, 422, "unsupported_format", "Only ext4 can be formatted."),
        error.UnsupportedGeometry => send(
            res,
            422,
            "unsupported_format_geometry",
            "The target size or sector geometry is unsupported.",
        ),
        error.UnsupportedFormatTarget, error.TargetNotAllowed, error.ProtectedTarget, error.FormatReadOnly => send(
            res,
            422,
            "format_target_ineligible",
            "The target is protected, read-only, not allowed, or unsupported.",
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
