const std = @import("std");
const filesystems = @import("platform/linux/storage/filesystem.zig");
const drives = @import("platform/linux/storage/drives.zig");
const storage = @import("features/storage/service.zig");

pub fn main(init: std.process.Init) !void {
    var args = init.minimal.args.iterate();
    _ = args.next();
    const command = args.next() orelse "filesystems";

    if (std.mem.eql(u8, command, "serve")) {
        const config_mod = @import("config.zig");
        const explicit_config = args.next();
        const config_path = explicit_config orelse config_mod.default_config_path;
        if (args.next() != null) return error.InvalidArgument;

        const parsed = try config_mod.loadOrDefault(
            init.io,
            init.gpa,
            explicit_config,
        );
        defer parsed.deinit();

        var discovered = try @import("discovery.zig").discover(init.gpa, init.io, parsed.value);
        defer discovered.deinit();
        const cfg = discovered.config;

        var app = try @import("app.zig").App.init(init.gpa, init.io, cfg);
        defer app.deinit();
        app.storage.config_path = config_path;
        try @import("features/storage/snapraid/state.zig").startup(init.gpa, init.io, cfg);
        try app.storage.loadSnapraidCatalog(parsed.value.snapraid_targets.len == 0);
        try app.storage.startFormatting(cfg, config_path);
        try app.storage.startPartitionEdits(cfg, config_path);

        return @import("api/server.zig").run(init.gpa, &app);
    }

    if (std.mem.eql(u8, command, "shares-check")) {
        const mount = args.next() orelse return error.InvalidArguments;
        const path = args.next() orelse return error.InvalidArguments;
        const uuid = args.next() orelse return error.InvalidArguments;
        const root = args.next() orelse return error.InvalidArguments;
        if (args.next() != null) return error.InvalidArguments;
        @import("features/shares/service.zig").checkMount(mount, path, uuid, root) catch
            std.process.exit(1);
        return;
    }

    if (args.next() != null) return error.InvalidArguments;
    const list_drives = std.mem.eql(u8, command, "drives");
    if (!list_drives and !std.mem.eql(u8, command, "filesystems"))
        return error.InvalidArguments;

    var buffer: [4096]u8 = undefined;
    var stdout = std.Io.File.Writer.init(
        .stdout(),
        init.io,
        &buffer,
    );

    if (list_drives) {
        var listing = try drives.list(init.gpa, init.io);
        defer listing.deinit(init.gpa);
        try stdout.interface.writeAll("DEVICE\tSIZE_BYTES\tREMOVABLE\tREAD_ONLY\n");
        for (listing.items) |item| {
            try stdout.interface.print("/dev/{s}\t{d}\t{}\t{}\n", .{
                item.name,
                item.size_bytes,
                item.removable,
                item.read_only,
            });
        }
    } else {
        var listing = try filesystems.list(init.gpa, init.io);
        defer listing.deinit(init.gpa);
        for (listing.items) |item| {
            try stdout.interface.print("{s}\tRequires Device: {}\n", .{
                item.name,
                item.requires_device,
            });
        }
    }
    try stdout.interface.flush();
}

test {
    _ = @import("config.zig");
    _ = @import("features/shares/service.zig");
    _ = @import("features/shares/settings.zig");
    _ = @import("discovery.zig");
    _ = @import("features/auth/service.zig");
    _ = @import("features/storage/snapraid/state.zig");
    _ = @import("features/storage/snapraid/migrations.zig");
    _ = @import("features/storage/snapraid/changes.zig");
    _ = @import("features/storage/snapraid/activation.zig");
    _ = @import("features/storage/snapraid/types.zig");
    _ = @import("features/storage/snapraid/inventory.zig");
    _ = @import("features/storage/snapraid/client.zig");
    _ = @import("features/storage/snapraid/config.zig");
    _ = @import("platform/linux/storage/snapraid.zig");
    _ = @import("api/routes/storage/snapraid_daemon.zig");
    _ = filesystems;
    _ = drives;
    _ = storage;
    _ = @import("features/storage/types.zig");
    _ = @import("platform/linux/storage/fstab.zig");
    _ = @import("platform/linux/storage/mounts.zig");
    _ = @import("platform/linux/storage/xfs.zig");
    _ = @import("platform/linux/storage/btrfs.zig");
    _ = @import("platform/linux/storage/mergerfs.zig");
    _ = @import("platform/linux/storage/loop.zig");
    _ = @import("platform/linux/storage/ext4.zig");
    _ = @import("platform/linux/storage/block_targets.zig");
    _ = @import("features/storage/format_jobs.zig");
    _ = @import("features/storage/partition_edits.zig");
    _ = @import("platform/linux/storage/partition_table.zig");
    _ = @import("features/docker/types.zig");
    _ = @import("features/docker/client_pool.zig");
    _ = @import("features/docker/service.zig");
    _ = @import("api/routes/docker/http.zig");
    _ = @import("api/routes/docker/jobs.zig");
}
