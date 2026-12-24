const std = @import("std");
const httpz = @import("httpz");
const App = @import("../../../app.zig").App;
const mounts = @import("../../../platform/linux/storage/mounts.zig");
const filesystems = @import("../../../platform/linux/storage/filesystem.zig");
const block = @import("../../../platform/linux/storage/block_targets.zig");
const mount_sys = @import("../../../platform/linux/mounts.zig");
const snapraid = @import("snapraid_info.zig");
const linux = std.os.linux;
const DevicePathBuffer = ["/dev/".len + @typeInfo(block.KernelName).array.len]u8;

fn blockDevicePath(io: std.Io, item: mounts.Mount, buffer: *DevicePathBuffer) ?[]const u8 {
    if (!std.mem.startsWith(u8, item.device, "/")) return null;
    const target = mount_sys.inspect(item.mount_point) catch return null;
    if (item.mount_id != target.mnt_id) return null;
    const major, const minor = if (std.mem.eql(u8, item.fs_type, "btrfs")) btrfs: {
        // Btrfs uses an anonymous superblock dev_t; resolve its reported source instead.
        var source_path: [linux.PATH_MAX]u8 = undefined;
        const path = std.fmt.bufPrintSentinel(&source_path, "{s}", .{item.device}, 0) catch
            return null;
        var source: linux.Statx = undefined;
        if (linux.errno(linux.statx(linux.AT.FDCWD, path, 0, .{ .TYPE = true }, &source)) !=
            .SUCCESS or !source.mask.TYPE or source.mode & linux.S.IFMT != linux.S.IFBLK)
            return null;
        break :btrfs .{ source.rdev_major, source.rdev_minor };
    } else .{ target.dev_major, target.dev_minor };
    if (major == 0) return null;
    const name = block.deviceName(io, major, minor, false) catch return null;
    return std.fmt.bufPrint(buffer, "/dev/{s}", .{std.mem.sliceTo(&name, 0)}) catch unreachable;
}

pub fn handle(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    const query = req.query() catch |err| switch (err) {
        error.InvalidEscapeSequence => return error.InvalidRequest,
        else => return err,
    };
    const xfs = try snapraid.flag(query.get("include_xfs_geometry"));
    const btrfs = try snapraid.flag(query.get("include_btrfs_info"));
    const mergerfs = try snapraid.flag(query.get("include_mergerfs_info"));
    const candidates = try snapraid.flag(query.get("include_mergerfs_candidates"));
    const external = try snapraid.flag(query.get("include_external_mounts"));
    const info = try snapraid.snapshot(app, req);
    var listing = try mounts.list(res.arena, app.io, .{
        .include_mount_ids = true,
        .include_xfs_geometry = xfs,
        .include_btrfs_info = btrfs,
        .include_mergerfs_info = mergerfs or (info != null and app.storage.snapraid_targets.len != 0),
    });
    defer listing.deinit(res.arena);
    const owned = try app.storage.snapshotOwnedMounts(res.arena);
    var types = if (external) try filesystems.list(res.arena, app.io) else null;
    defer if (types) |*value| value.deinit(res.arena);

    var json: std.json.Stringify = .{ .writer = res.writer() };
    try json.beginObject();
    try json.objectField("items");
    try json.beginArray();

    for (listing.items) |item| {
        var capacity: ?mounts.Capacity = null;
        var capacity_error: ?[]const u8 = null;
        var capacity_errno: ?c_int = null;

        switch (item.capacity) {
            .available => |value| capacity = value,
            .failed => |value| {
                capacity_error = "statvfs_failed";
                capacity_errno = value;
            },
            .overflow => capacity_error = "capacity_overflow",
            .not_queried => unreachable,
        }

        try json.beginObject();
        try json.objectField("device");
        try json.write(item.device);
        try json.objectField("block_device_path");
        var device_path: DevicePathBuffer = undefined;
        try json.write(blockDevicePath(app.io, item, &device_path));
        try json.objectField("mount_path");
        try json.write(item.mount_point);
        try json.objectField("mount_id");
        try json.write(item.mount_id);
        try json.objectField("fs_type");
        try json.write(item.fs_type);
        if (candidates) {
            const Candidate = @import("../../../features/storage/service.zig").MergerfsCandidate;
            var buffer: [Candidate.ref_size]u8 = undefined;
            if (try app.storage.mergerfsCandidate(res.arena, item, &buffer)) |candidate| {
                try json.objectField("mergerfs_candidate");
                try json.write(candidate);
            }
        }
        try json.objectField("capacity");
        try json.write(capacity);
        try json.objectField("capacity_error");
        try json.write(capacity_error);
        try json.objectField("capacity_errno");
        try json.write(capacity_errno);
        var owned_name: ?[]const u8 = null;
        var loop_id_slice: ?[]const u8 = null;
        for (owned) |entry| {
            const matched = if (item.mount_id) |id|
                entry.mount_id != null and entry.mount_id.? == id
            else
                std.mem.eql(u8, item.mount_point, entry.mount_path);
            if (matched) {
                owned_name = entry.name;
                if (entry.loop_id) |*lid| loop_id_slice = lid[0..];
                break;
            }
        }
        try json.objectField("owned_name");
        try json.write(owned_name);
        try json.objectField("loop_id");
        try json.write(loop_id_slice);
        if (types) |known| {
            try json.objectField("external_unmount");
            try json.write(owned_name == null and known.isBlockType(item.fs_type) and app.storage.externalUnmountAvailable(item));
        }
        if (item.xfs_geometry) |result| {
            try json.objectField("xfs_geometry");
            try json.write(if (result == .available) result.available else null);
            try json.objectField("xfs_geometry_error");
            try json.write(if (result == .failed) @as(?[]const u8, @errorName(result.failed)) else null);
        }
        if (item.btrfs_info) |result| {
            try json.objectField("btrfs_info");
            try json.write(if (result == .available) result.available else null);
            try json.objectField("btrfs_info_error");
            try json.write(if (result == .failed) @as(?[]const u8, @errorName(result.failed)) else null);
        }
        if (mergerfs) {
            if (item.mergerfs_info) |result| {
                try json.objectField("mergerfs_info");
                try json.write(if (result == .available) result.available else null);
                try json.objectField("mergerfs_info_error");
                try json.write(if (result == .failed) @as(?[]const u8, @errorName(result.failed)) else null);
            }
        }
        if (info) |*snapshot| try snapshot.write(&json, .{ .mount = &item });
        try json.endObject();
    }

    try json.endArray();
    if (types) |known| {
        try json.objectField("external_targets");
        try json.beginArray();
        for (app.storage.external_fstab_mounts) |path| {
            try json.write(try app.storage.describeExternalTarget(res.arena, path, listing.items, known));
        }
        try json.endArray();
    }
    try json.endObject();
    res.content_type = .JSON;
}
