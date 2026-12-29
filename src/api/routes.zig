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

    const arrays = @import("routes/storage/snapraid_arrays.zig");
    const daemon = @import("routes/storage/snapraid_daemon.zig");
    const setup = @import("routes/storage/snapraid_setup.zig");
    const base = "/api/v1/storage/snapraid";
    const collection = base ++ "/arrays";
    const item = collection ++ "/:id";
    try router.tryGet(base ++ "/slots", arrays.slots, .{});
    try router.tryGet(base ++ "/targets", arrays.targets, .{});
    const exclusive = App.dispatchTopologyExclusive;
    try router.tryPatch(base ++ "/targets/:id", setup.updateTarget, .{ .dispatcher = exclusive });
    try router.tryDelete(base ++ "/targets/:id", setup.removeTarget, .{ .dispatcher = exclusive });
    try router.tryGet(base ++ "/setup-candidates", setup.candidates, .{});
    try router.tryPost(base ++ "/setup-previews", setup.preview, .{});
    try router.tryPost(base ++ "/setup", setup.apply, .{ .dispatcher = exclusive });
    try router.tryPost(base ++ "/array-previews", arrays.preview, .{});
    try router.tryGet(collection, daemon.list, .{});
    try router.tryPost(collection, arrays.create, .{});
    try router.tryGet(item, daemon.detail, .{});
    try router.tryPut(item, arrays.edit, .{});
    try router.tryPatch(item, arrays.edit, .{});
    try router.tryDelete(item, arrays.remove, .{});
    try router.tryGet(item ++ "/config", arrays.config, .{});
    try router.tryPost(item ++ "/changes", arrays.change, .{});
    try router.tryGet(base ++ "/changes/:change_id", arrays.status, .{});
    try router.tryPost(base ++ "/changes/:change_id/confirm", arrays.confirm, .{});
    try router.tryGet(item ++ "/tasks", daemon.tasks, .{});
    try router.tryGet(item ++ "/settings", daemon.settings, .{});
    try router.tryPatch(item ++ "/settings", daemon.patchSettings, .{});
    try router.tryPost(item ++ "/previews", daemon.preview, .{});
    try router.tryPost(item ++ "/jobs", daemon.jobs, .{});

    try router.tryGet("/api/v1/storage/loop-images", loops.listImages, .{});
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
        .{ .dispatcher = exclusive },
    );

    const external_mounts = @import("routes/storage/external_mounts.zig");
    try router.tryPost("/api/v1/storage/external-mounts", external_mounts.mount, .{});
    try router.tryPost("/api/v1/storage/external-mounts/unmount", external_mounts.unmount, .{
        .dispatcher = exclusive,
    });

    const samba = @import("routes/shares/samba.zig");
    const smb = "/api/v1/shares/samba";
    try router.tryGet(smb, samba.overview, .{ .dispatcher = exclusive });
    try router.tryGet(smb ++ "/settings", samba.getSettings, .{ .dispatcher = exclusive });
    try router.tryPut(smb ++ "/settings", samba.saveSettings, .{ .dispatcher = exclusive });
    try router.tryPost(smb ++ "/setup", samba.setup, .{ .dispatcher = exclusive });
    try router.tryPost(smb ++ "/shares", samba.createShare, .{ .dispatcher = exclusive });
    try router.tryPut(smb ++ "/shares/:name", samba.updateShare, .{ .dispatcher = exclusive });
    try router.tryDelete(smb ++ "/shares/:name", samba.removeShare, .{ .dispatcher = exclusive });
    try router.tryPost(smb ++ "/users", samba.enroll, .{ .dispatcher = exclusive });
    try router.tryPatch(smb ++ "/users/:username", samba.changeUser, .{ .dispatcher = exclusive });
    try router.tryDelete(smb ++ "/users/:username", samba.removeUser, .{ .dispatcher = exclusive });

    const docker_base = "/api/v1/docker";
    const docker_stacks = @import("routes/docker/stacks.zig");
    try router.tryPost(docker_base ++ "/compose-inspection", docker_stacks.inspectDefinition, .{});
    const stacks_path = docker_base ++ "/stacks";
    try router.tryGet(stacks_path, docker_stacks.list, .{});
    try router.tryGet(stacks_path ++ "/:project", docker_stacks.get, .{});
    try router.tryPut(stacks_path ++ "/:project", docker_stacks.save, .{});
    try router.tryPost(stacks_path ++ "/:project/preview", docker_stacks.preview, .{});
    try router.tryPost(stacks_path ++ "/:project/deploy", docker_stacks.deploy, .{});
    try router.tryPost(stacks_path ++ "/:project/teardown", docker_stacks.teardown, .{});
    const sources_path = docker_base ++ "/compose-sources";
    try router.tryGet(sources_path, docker_stacks.listSources, .{});
    try router.tryGet(sources_path ++ "/:project", docker_stacks.readSource, .{});

    const docker_jobs = @import("routes/docker/jobs.zig");
    try router.tryGet(docker_jobs.status_path ++ ":id", docker_jobs.handle(.status), .{});
    try router.tryPost(docker_base ++ "/images/pull", docker_jobs.handle(.pull), .{});
    try router.tryPost(docker_base ++ "/system/disk-usage", docker_jobs.handle(.disk_usage), .{});
    try router.tryPost(docker_base ++ "/compose/:project/up", docker_jobs.handle(.up), .{});
    try router.tryPost(docker_base ++ "/compose/:project/down", docker_jobs.handle(.down), .{});
    const docker_system = @import("routes/docker/system.zig");
    try router.tryGet(docker_base ++ "/system/ping", docker_system.ping, .{});
    try router.tryGet(docker_base ++ "/system/version", docker_system.version, .{});
    try router.tryGet(docker_base ++ "/system/info", docker_system.info, .{});
    try router.tryGet(docker_base ++ "/events", docker_system.events, .{});

    const docker_containers = @import("routes/docker/containers.zig");
    const containers_path = docker_base ++ "/containers";
    const container_item = containers_path ++ "/:id";
    try router.tryGet(containers_path, docker_containers.list, .{});
    try router.tryPost(containers_path, docker_containers.create, .{});
    try router.tryPost(containers_path ++ "/prune", docker_containers.prune, .{});
    try router.tryGet(container_item, docker_containers.get, .{});
    const monitoring = @import("routes/docker/monitoring.zig");
    try router.tryGet(container_item ++ "/top", monitoring.handle(.processes), .{});
    try router.tryGet(container_item ++ "/changes", monitoring.handle(.changes), .{});
    try router.tryGet(container_item ++ "/stats", monitoring.handle(.stats), .{});
    const operations = @import("routes/docker/operations.zig");
    try router.tryPost(container_item ++ "/update", operations.update, .{});
    try router.tryPost(container_item ++ "/exec", operations.startExec, .{});
    try router.tryGet(container_item ++ "/exec/:exec_id", operations.execStatus, .{});
    const transfers = @import("routes/docker/transfers.zig");
    const uploads_path = docker_base ++ "/uploads";
    try router.tryPost(uploads_path, transfers.createUpload, .{});
    try router.tryPut(uploads_path ++ "/:id", transfers.appendUpload, .{});
    try router.tryPost(uploads_path ++ "/:id/complete", transfers.completeUpload, .{});
    try router.tryDelete(uploads_path ++ "/:id", transfers.cancelUpload, .{});
    try router.tryGet(container_item ++ "/export", transfers.exportFilesystem, .{});
    try router.tryGet(container_item ++ "/logs", docker_containers.logs, .{});
    try router.tryGet(container_item ++ "/logs/follow", @import("routes/docker/log_stream.zig").handle, .{});
    const files = @import("routes/docker/files.zig");
    try router.tryGet(container_item ++ "/files", files.list, .{});
    try router.tryGet(container_item ++ "/files/content", files.content, .{});
    try router.tryGet(container_item ++ "/files/archive", files.archive, .{});
    const terminal = @import("routes/docker/terminal.zig");
    const terminal_path = container_item ++ "/terminal";
    const terminal_item = terminal_path ++ "/:session";
    try router.tryPost(terminal_path, terminal.start, .{});
    try router.tryPost(terminal_item ++ "/input", terminal.input, .{});
    try router.tryPost(terminal_item ++ "/resize", terminal.resize, .{});
    try router.tryDelete(terminal_item, terminal.close, .{});
    try router.tryPost(container_item ++ "/wait", docker_jobs.handle(.container_wait), .{});
    try router.tryPost(container_item ++ "/start", docker_containers.start, .{});
    try router.tryPost(container_item ++ "/stop", docker_containers.stop, .{});
    try router.tryPost(container_item ++ "/restart", docker_containers.restart, .{});
    try router.tryPost(container_item ++ "/pause", docker_containers.pause, .{});
    try router.tryPost(container_item ++ "/unpause", docker_containers.unpause, .{});
    try router.tryPost(container_item ++ "/kill", docker_containers.kill, .{});
    try router.tryPost(container_item ++ "/rename", docker_containers.rename, .{});
    try router.tryDelete(container_item, docker_containers.remove, .{});

    const docker_images = @import("routes/docker/images.zig");
    const images_path = docker_base ++ "/images";
    const image_item = images_path ++ "/:id";
    try router.tryGet(images_path, docker_images.list, .{});
    try router.tryGet(images_path ++ "/search", docker_images.search, .{});
    try router.tryPost(images_path ++ "/prune", docker_images.prune, .{});
    try router.tryGet(image_item, docker_images.get, .{});
    try router.tryGet(image_item ++ "/history", docker_images.history, .{});
    try router.tryPost(image_item ++ "/tag", docker_images.tag, .{});
    try router.tryDelete(image_item, docker_images.remove, .{});

    const docker_networks = @import("routes/docker/networks.zig");
    const networks_path = docker_base ++ "/networks";
    const network_item = networks_path ++ "/:id";
    try router.tryGet(networks_path, docker_networks.list, .{});
    try router.tryPost(networks_path, docker_networks.create, .{});
    try router.tryPost(networks_path ++ "/prune", docker_networks.prune, .{});
    try router.tryGet(network_item, docker_networks.get, .{});
    try router.tryDelete(network_item, docker_networks.remove, .{});
    try router.tryPost(network_item ++ "/connect", docker_networks.connect, .{});
    try router.tryPost(network_item ++ "/disconnect", docker_networks.disconnect, .{});

    const docker_volumes = @import("routes/docker/volumes.zig");
    const volumes_path = docker_base ++ "/volumes";
    const volume_item = volumes_path ++ "/:name";
    try router.tryGet(volumes_path, docker_volumes.list, .{});
    try router.tryPost(volumes_path, docker_volumes.create, .{});
    try router.tryPost(volumes_path ++ "/prune", docker_volumes.prune, .{});
    try router.tryGet(volume_item, docker_volumes.get, .{});
    try router.tryDelete(volume_item, docker_volumes.remove, .{});
}
