const std = @import("std");
const httpz = @import("httpz");
const docker = @import("../features/docker/types.zig");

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

pub fn sendDynamic(
    res: *httpz.Response,
    status: u16,
    code: []const u8,
    message: []const u8,
) void {
    res.clearWriter();
    res.status = status;
    res.json(.{
        .@"error" = .{
            .code = code,
            .message = message,
        },
    }, .{}) catch {
        send(res, 503, "capacity_exhausted", "Resources temporarily exhausted.");
    };
}

pub fn sendDocker(res: *httpz.Response, diag: *const docker.Diagnostic) void {
    sendDynamic(res, diag.status, diag.code, diag.message());
}

pub fn from(res: *httpz.Response, err: anyerror) void {
    switch (err) {
        error.SambaDisabled => send(res, 403, "samba_disabled", "Open Samba settings in Network Shares to enable management."),
        error.SambaSettingsChanged => send(res, 409, "samba_settings_changed", "Reload Samba settings and review your changes. If you edited the Samba block on disk, restart Hivedenz first."),
        error.SambaSettingsUnavailable => send(res, 503, "samba_settings_unavailable", "Cannot safely read or write the Hivedenz configuration file. Check its location, ownership and permissions."),
        error.SambaSettingsUncertain => send(res, 500, "samba_settings_uncertain", "Settings may have been saved. Check the Hivedenz configuration file and restart the service before retrying."),
        error.SambaUnitUnsupported => send(res, 422, "samba_unit_unsupported", "Select a standard Samba service, or retain the service configured on the host."),
        error.SambaUnavailable => send(res, 503, "samba_unavailable", "Install Samba server tools and its configuration library on the host."),
        error.SambaSetupRequired => send(res, 409, "samba_setup_required", "Set up Samba registry integration before making changes."),
        error.SambaNotFound => send(res, 404, "samba_not_found", "The Samba share or account was not found."),
        error.SambaConflict => send(res, 409, "samba_conflict", "This name is in use, or the share is managed outside Hivedenz."),
        error.SambaUnsupported => send(res, 422, "samba_unsupported", "Check the standalone Samba configuration and confirm the Linux account is eligible."),
        error.SambaUnknownUser => send(res, 422, "samba_unknown_user", "Enroll the selected Samba user before granting access."),
        error.SambaMountNotApproved => send(res, 422, "samba_mount_not_approved", "Select an administrator-approved data mount."),
        error.SambaMountUnavailable => send(res, 409, "samba_mount_unavailable", "Select a mounted data filesystem and an existing directory with administrator-controlled ancestors."),
        error.SambaMountInUse => send(res, 409, "samba_mount_in_use", "Remove or move the managed Samba shares before unmounting this filesystem."),
        error.SambaPermission => send(res, 403, "samba_permission", "The daemon does not have permission to change Samba or Linux accounts."),
        error.SambaUncertain => send(res, 500, "samba_outcome_uncertain", "Samba may have changed. Refresh and inspect the host before retrying."),
        error.SambaFailure => send(res, 500, "samba_failure", "Samba rejected the operation. Check the host configuration and service logs."),
        error.SnapraidAuth => send(res, 502, "snapraid_auth", "SnapRAID Daemon rejected the configured credentials."),
        error.SnapraidIncompatible => send(res, 502, "snapraid_incompatible", "Unexpected SnapRAID Daemon protocol or configuration binding."),
        error.SnapraidTimeout => send(res, 504, "snapraid_timeout", "SnapRAID Daemon did not respond in time."),
        error.SnapraidUnreachable => send(res, 503, "snapraid_unreachable", "SnapRAID Daemon is unavailable."),
        error.SnapraidConflict => send(res, 409, "snapraid_conflict", "Check the array revision, ownership and current operation."),
        error.SnapraidUuidChange => send(res, 422, "snapraid_uuid_change_unsupported", "SnapRAID Daemon blocks tasks when a member UUID differs from stored content. Configuration unchanged."),
        error.SnapraidOutcomeUnknown => send(res, 502, "snapraid_outcome_unknown", "Check daemon tasks, settings and configuration before retrying."),
        error.SnapraidNotFound => send(res, 404, "snapraid_not_found", "SnapRAID resource not found."),
        error.SnapraidForbidden => send(res, 403, "snapraid_forbidden", "Operation disabled for this instance."),
        error.SnapraidUnsupported, error.UnsupportedSnapraidConfig => send(res, 422, "snapraid_unsupported", "The requested operation or configuration cannot be applied safely."),
        error.InvalidSnapraidConfig => send(res, 422, "snapraid_invalid_config", "Check array members, rules, options and approved target paths."),
        error.SnapraidConfirmationInvalid => send(res, 409, "snapraid_confirmation_invalid", "Preview again. Confirmation expired, changed or already used."),
        error.SnapraidBusy => send(res, 503, "snapraid_busy", "SnapRAID has pending work or reached capacity."),
        error.SnapraidProtected => send(res, 409, "snapraid_protected", "A SnapRAID reservation protects this storage."),
        error.MergerfsBranchChanged => send(res, 409, "mergerfs_branch_changed", "A selected mount changed. Refresh the branch list and review the pool again."),
        error.SnapraidTargetMismatch => send(res, 409, "snapraid_target_mismatch", "Verify backing mount, filesystem identity, capacity and destination contents."),
        error.SnapraidServiceFailure => send(res, 503, "snapraid_service_failure", "Cannot verify the approved SnapRAID service state."),
        error.SnapraidIoFailure => send(res, 500, "snapraid_io_failure", "Cannot access SnapRAID configuration or journal."),
        error.SnapraidDurabilityUnknown => send(res, 500, "snapraid_durability_unknown", "Inspect configuration and journal before continuing."),
        error.SnapraidPrecondition => send(res, 412, "snapraid_revision_changed", "Check If-Match or If-None-Match against the preview."),
        error.SnapraidReconcile => send(res, 409, "snapraid_reconciliation_required", "Maintenance held. Inspect the change, daemon tasks and on-disk configuration."),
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

        error.ExternalFstabChanged => send(
            res,
            409,
            "external_fstab_changed",
            "The fstab entry changed. Refresh the mount list and review the current source and options.",
        ),
        error.ExternalMountPermissionDenied => send(
            res,
            403,
            "external_mount_permission_denied",
            "The daemon does not have permission to change this mount.",
        ),
        error.ExternalMountProtected => send(
            res,
            403,
            "external_mount_protected",
            "Use the managed mount endpoint for owned mounts. External operations cannot change protected storage, and mounting requires an approved fstab target.",
        ),

        error.MountTargetInUse => send(
            res,
            409,
            "mount_conflict",
            "The mount name is already in use. Choose another name or unmount the existing filesystem first.",
        ),
        error.MountTargetNotDirectory => send(
            res,
            409,
            "mount_conflict",
            "The mount path exists but is not a directory. Choose another mount name.",
        ),
        error.MountTargetNotEmpty => send(
            res,
            409,
            "mount_conflict",
            "The mount folder is not empty. Choose another mount name or move its contents before retrying.",
        ),
        error.MountDeviceInUse => send(
            res,
            409,
            "mount_conflict",
            "The device is already mounted or belongs to a mounted Btrfs filesystem. Check the Mounts list.",
        ),
        error.MountDeviceBusy => send(
            res,
            409,
            "mount_conflict",
            "Linux reported the device or mount folder is busy. Check existing mounts and other uses of the device.",
        ),
        error.MountDeviceChanged => send(
            res,
            409,
            "mount_conflict",
            "The device changed while preparing the mount. Refresh the device inventory before retrying.",
        ),
        error.MountResultChanged => send(
            res,
            409,
            "mount_conflict",
            "The mount could not be verified after Linux accepted it. Check the Mounts list before retrying.",
        ),
        error.MountFstabConflict => send(
            res,
            409,
            "mount_conflict",
            "An fstab entry conflicts with this mount request. Check the saved source and options or choose another name.",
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
            "Unmount the filesystem using this loop device before releasing its attachment.",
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

        error.UnsupportedBtrfsSource => send(
            res,
            422,
            "unsupported_btrfs_source",
            "The source is not a verified standalone Btrfs filesystem.",
        ),

        error.BtrfsTopologyUnavailable => send(
            res,
            503,
            "btrfs_topology_unavailable",
            "Cannot verify the Btrfs source or its active block-device membership.",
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

        error.PartitionEditsDisabled => send(
            res,
            503,
            "partition_edits_disabled",
            "Partition changes are disabled.",
        ),
        error.PartitionPreviewCapacity => send(
            res,
            503,
            "partition_preview_capacity",
            "Too many pending confirmations. Wait for them to expire.",
        ),
        error.PartitionConfirmationInvalid => send(
            res,
            409,
            "partition_confirmation_invalid",
            "The confirmation is unknown, expired, used, or belongs to another operation.",
        ),
        error.PartitionTargetChanged => send(
            res,
            409,
            "partition_target_changed",
            "The device or partition table changed. Request a new preview.",
        ),
        error.PartitionEditBusy => send(
            res,
            409,
            "partition_edit_busy",
            "The disk or one of its partitions is in use, or a format job is active.",
        ),
        error.PartitionPersistentMount => send(
            res,
            409,
            "partition_persistent_mount",
            "Remove Hivedenz persistent mount entries for the disk and its partitions first.",
        ),
        error.PartitionTargetUnavailable => send(
            res,
            503,
            "partition_target_unavailable",
            "Could not verify the disk or read its partition table.",
        ),
        error.PartitionTargetIneligible => send(
            res,
            422,
            "partition_target_ineligible",
            "The disk or a partition is protected, read-only, not allowed, or unsupported.",
        ),
        error.PartitionNotFound => send(
            res,
            404,
            "partition_not_found",
            "The partition is not present on the selected disk.",
        ),
        error.UnsupportedPartitionTable, error.CorruptPartitionTable => send(
            res,
            422,
            "unsupported_partition_table",
            "The disk must have a valid supported GPT or be blank.",
        ),
        error.InvalidPartitionRange, error.PartitionOverlap, error.PartitionTableFull => send(
            res,
            422,
            "invalid_partition_layout",
            "The range is invalid, overlaps an existing partition, or the table is full.",
        ),
        error.PartitionWriteFailed => send(
            res,
            500,
            "partition_write_uncertain",
            "The disk may have changed. Inspect the on-disk table before retrying.",
        ),
        error.PartitionRereadFailed => send(
            res,
            500,
            "partition_rescan_failed",
            "The table was written, but Linux could not reload it. Inspect the disk and kernel state before retrying.",
        ),

        error.UnsupportedMediaType => send(
            res,
            415,
            "unsupported_media_type",
            "Expected application/json.",
        ),

        error.MergerfsUnavailable => send(
            res,
            503,
            "mergerfs_unavailable",
            "The configured mergerfs helper or FUSE is unavailable.",
        ),
        error.MergerfsReadOnly => send(
            res,
            409,
            "mergerfs_read_only",
            "The mergerfs mount is read-only and cannot be changed live.",
        ),
        error.MergerfsBranchInUse => send(
            res,
            409,
            "mergerfs_branch_in_use",
            "A managed mergerfs pool depends on this mount.",
        ),
        error.MergerfsPersistenceUnsupported => send(
            res,
            422,
            "mergerfs_persistence_unsupported",
            "The mergerfs branches do not have a supported boot configuration.",
        ),
        error.MergerfsUncertain => send(
            res,
            500,
            "mergerfs_uncertain",
            "The live mergerfs state may have changed. Inspect the mount before retrying.",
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

        error.DockerEventsDisabled => send(res, 503, "docker_events_disabled", "Enable Docker events in the server configuration."),
        error.DockerLogStreamBusy => send(res, 429, "docker_log_stream_busy", "Another live log session is active. Stop it or try again later."),
        error.DockerDownloadBusy => send(res, 429, "docker_download_busy", "Another container download is in progress."),
        error.DockerFilesystemTooLarge => send(res, 413, "docker_filesystem_too_large", "The requested directory or download exceeds the filesystem limits."),
        error.DockerFilesystemNotDirectory => send(res, 400, "docker_filesystem_not_directory", "The requested container path is not a directory."),
        error.DockerFilesystemNotRegularFile => send(res, 400, "docker_filesystem_not_regular_file", "The requested container path is not a regular file."),
        error.DockerFilesystemInvalidName => send(res, 422, "docker_filesystem_invalid_name", "The directory contains a name that cannot be represented as UTF-8."),
        error.DockerFilesystemInvalidArchive => send(res, 502, "docker_filesystem_invalid_archive", "Docker returned an invalid or incomplete archive."),
        error.DockerFilesystemStagingFailed => send(res, 500, "docker_filesystem_staging_failed", "The server could not prepare the container download."),
        error.DockerFilesystemPermissionDenied => send(res, 403, "docker_filesystem_permission_denied", "Permission denied while listing the container directory."),
        error.DockerFilesystemListingFailed => send(res, 502, "docker_filesystem_listing_failed", "The container could not list the requested directory."),
        error.DockerTerminalBusy => send(res, 429, "docker_terminal_busy", "Another container terminal is active."),
        error.DockerTerminalQueueFull => send(res, 429, "docker_terminal_queue_full", "The terminal has too much pending input."),
        error.DockerTerminalNotFound => send(res, 404, "docker_terminal_not_found", "The terminal session is unknown or has ended."),
        error.DockerJobsBusy => send(res, 503, "docker_jobs_busy", "The Docker job queue is full."),
        error.DockerJobNotFound => send(res, 404, "docker_job_not_found", "Docker job is unknown or expired."),
        error.DockerComposeInvalid => send(res, 422, "docker_compose_invalid", "Invalid or unsupported Compose definition."),
        error.DockerStackStoreDisabled => send(res, 503, "docker_stack_store_disabled", "Configure docker.compose_root to save and deploy Compose stacks."),
        error.DockerStackStorageUnavailable => send(res, 503, "docker_stack_storage_unavailable", "Cannot access saved stacks. Check the configured Compose directory."),
        error.DockerStackNotFound => send(res, 404, "docker_stack_not_found", "Saved Compose stack not found."),
        error.DockerComposeSourceNotFound => send(res, 404, "docker_compose_source_not_found", "The Compose source is no longer available to import. Refresh the folder list."),
        error.DockerStackRevisionConflict => send(res, 409, "docker_stack_revision_conflict", "This stack changed since it was opened. Compare your edits with the current saved revision."),
        error.DockerStackDeploying => send(res, 409, "docker_stack_deploying", "A stack operation is already in progress."),
        error.DockerStackLimit => send(res, 409, "docker_stack_limit", "The saved Compose stack or revision limit has been reached."),
        error.DockerStackFileTooLarge => send(res, 413, "docker_stack_file_too_large", "A Compose file can be at most 192 KiB."),
        error.DockerStackInvalid => send(res, 422, "docker_stack_invalid", "Enter a valid stack name and a non-empty Compose file."),
        error.DockerStackVariablesInvalid => send(res, 422, "docker_stack_variables_invalid", "Use unique Compose variable names and valid text values."),
        error.DockerStackVariablesTooLarge => send(res, 413, "docker_stack_variables_too_large", "Saved Compose variable names and values can use at most 32 KiB of JSON."),
        error.DockerStackDefinitionInvalid => send(res, 422, "docker_stack_definition_invalid", "The saved definition is invalid or unsupported by Dockerz. Review it before deploying."),
        error.DockerStackProjectReserved => send(res, 409, "docker_stack_project_reserved", "This Docker project namespace is reserved for saved stacks."),
        error.DockerDisabled => send(
            res,
            503,
            "docker_disabled",
            "Docker integration is disabled; configure docker in config.json to enable it.",
        ),
        error.DockerUnavailable => send(
            res,
            503,
            "docker_unavailable",
            "Docker daemon is unreachable.",
        ),
        error.DockerTimeout => send(
            res,
            504,
            "docker_timeout",
            "Docker daemon did not respond in time.",
        ),
        error.DockerNotFound => send(
            res,
            404,
            "docker_not_found",
            "Docker resource not found.",
        ),
        error.DockerConflict => send(
            res,
            409,
            "docker_conflict",
            "Docker resource state conflict.",
        ),
        error.DockerBadRequest => send(
            res,
            400,
            "docker_bad_request",
            "Docker rejected the request parameters.",
        ),
        error.DockerUnauthorized => send(
            res,
            502,
            "docker_unauthorized",
            "Docker rejected the registry or daemon credentials.",
        ),
        error.DockerForbidden => send(
            res,
            403,
            "docker_forbidden",
            "Docker denied the requested operation.",
        ),
        error.DockerApiError => send(
            res,
            502,
            "docker_api_error",
            "Docker daemon returned an unexpected error.",
        ),
        error.DockerIncompatible => send(
            res,
            502,
            "docker_incompatible",
            "Docker daemon API version or response is incompatible.",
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
