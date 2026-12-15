//! A request-scoped snapshot. Configured roles survive outages; only an observed
//! split on the verified local filesystem can contribute daemon health.
const std = @import("std");
const t = @import("snapraid_types.zig");
const engine = @import("snapraid_config.zig");
const client = @import("snapraid_client.zig");
const host = @import("../../platform/linux/storage/snapraid.zig");
const block = @import("../../platform/linux/storage/block_targets.zig");
const mounts = @import("../../platform/linux/storage/mounts.zig");
const inspect = @import("../../platform/linux/mounts.zig").inspect;
const within = @import("types.zig").pathWithin;
const validateBranch = @import("types.zig").validateMergerfsPath;
const Allocator = std.mem.Allocator;
const Text = []const u8;
const Value = std.json.Value;
const linux = std.os.linux;
const Name = [64:0]u8;

fn same(x: Text, y: Text) bool {
    return std.mem.eql(u8, x, y);
}

const Local = struct {
    target: *const t.Target,
    parent: Name = @splat(0),
    device: Name = @splat(0),
    mount_id: ?u64 = null,
    assigned: bool = false,

    fn resolve(self: *Local, io: std.Io) !void {
        const identity = host.mountIdentity(self.target.*) catch {
            // A stable parent can still be displayed when the filesystem is offline.
            self.parent = try block.findDisk(io, self.target.disk_id);
            const hint = try block.uuidDevice(self.target.*) orelse return;
            const major = hint.rdev_major;
            const minor = hint.rdev_minor;
            const parent = try block.deviceName(io, major, minor, true);
            if (!std.mem.eql(u8, &parent, &self.parent)) return error.TargetChanged;
            const name = try block.deviceName(io, major, minor, false);
            const fd = try block.openMember(std.mem.sliceTo(&name, 0), major, minor);
            defer _ = linux.close(fd);
            if (!try host.uuidMatches(fd, self.target.uuid)) return error.TargetChanged;
            self.device = name;
            return;
        };
        self.parent = try block.deviceName(io, identity.major, identity.minor, true);
        self.device = try block.deviceName(io, identity.major, identity.minor, false);
        self.mount_id = identity.mount_id;
    }
};

const Role = enum { data, parity, content, reserved };
const Relationship = enum { direct, parent, branch };
const Entry = struct {
    local: *const Local,
    array_id: ?Text,
    logical_name: ?Text,
    role: Role,
    split: usize = 0,
    split_count: usize = 1,
    health: ?Text = null,
    resolution_error: ?Text = null,

    fn path(self: Entry) Text {
        const target = self.local.target;
        return switch (self.role) {
            .data => target.data.?,
            .parity => target.parity.?,
            .content => target.content.?,
            .reserved => target.mountpoint,
        };
    }

    fn write(self: Entry, json: *std.json.Stringify, relationship: Relationship, branch: ?Text) !void {
        try json.write(.{
            .array_id = self.array_id,
            .target_id = self.local.target.id,
            .logical_name = self.logical_name,
            .role = self.role,
            .relationship = relationship,
            .branch = branch,
            .health = self.health,
            .resolution_error = self.resolution_error,
        });
    }
};

pub const Subject = union(enum) {
    drive: Text,
    partition: struct { name: Text, parent: Text },
    mount: *const mounts.Mount,
};

pub const Snapshot = struct {
    entries: std.ArrayList(Entry) = .empty,
    issue: ?Text = null,

    pub fn load(a: Allocator, io: std.Io, slots: []const t.Slot, targets: []const t.Target) !Snapshot {
        var snapshot: Snapshot = .{};
        const locals = try a.alloc(Local, targets.len);
        for (locals, targets) |*local, *target| {
            local.* = .{ .target = target };
            local.resolve(io) catch |err| switch (err) {
                error.DeviceNotFound => {},
                else => snapshot.issue = "target_identity_unverified",
            };
        }
        for (slots) |slot| {
            const bytes = (host.read(a, slot.config_path) catch |err| {
                if (err == error.OutOfMemory) return err;
                snapshot.issue = "config_unavailable";
                continue;
            }) orelse continue;
            const def = engine.parse(a, bytes, targets) catch |err| {
                if (err == error.OutOfMemory) return err;
                snapshot.issue = "config_unresolved";
                continue;
            };
            if (def.unknown_directives != 0) snapshot.issue = "config_unresolved";
            const start = snapshot.entries.items.len;
            try snapshot.addDefinition(a, slot.id, locals, def);
            // The client checks version and pinned engine_conf before we use any disks.
            var scratch = std.heap.ArenaAllocator.init(std.heap.page_allocator);
            defer scratch.deinit();
            const disks = observe(scratch.allocator(), io, slot) catch |err| {
                if (err == error.OutOfMemory) return err;
                for (snapshot.entries.items[start..]) |*entry| {
                    if (entry.resolution_error == null) entry.resolution_error = @errorName(err);
                }
                continue;
            };
            for (snapshot.entries.items[start..]) |*entry| {
                if (entry.resolution_error != null or entry.role == .content) continue;
                const health = matchDisk(entry.*, disks) catch {
                    entry.resolution_error = "daemon_identity_mismatch";
                    continue;
                };
                entry.health = try a.dupe(u8, health);
            }
        }
        for (locals) |*local| {
            if (local.assigned) continue;
            try snapshot.entries.append(a, .{
                .local = local,
                .array_id = null,
                .logical_name = null,
                .role = .reserved,
                .resolution_error = if (local.mount_id == null) "mount_unverified" else null,
            });
        }
        return snapshot;
    }

    fn addDefinition(self: *Snapshot, a: Allocator, id: Text, locals: []Local, def: engine.Definition) !void {
        for (def.data) |disk| try self.add(a, locals, disk.target_id, id, disk.name, .data, 0);
        for (def.parity) |disk| {
            const name = if (disk.level == 1) "parity" else try a.print("{d}-parity", .{disk.level});
            for (disk.targets, 0..) |target, i| {
                try self.add(a, locals, target, id, name, .parity, i);
                self.entries.lastPtr().?.split_count = disk.targets.len;
            }
        }
        for (def.content) |target| try self.add(a, locals, target, id, null, .content, 0);
    }

    fn add(
        self: *Snapshot,
        a: Allocator,
        locals: []Local,
        target: Text,
        id: Text,
        logical: ?Text,
        role: Role,
        split: usize,
    ) !void {
        const local = for (locals) |*item| {
            if (same(item.target.id, target)) break item;
        } else return error.InvalidSnapraidConfig;
        var entry: Entry = .{
            .local = local,
            .logical_name = logical,
            .array_id = id,
            .role = role,
            .split = split,
            .resolution_error = if (local.mount_id == null) "mount_unverified" else null,
        };
        if (local.assigned) {
            for (self.entries.items) |*prior| {
                if (prior.local == local and !same(prior.array_id.?, id)) {
                    prior.resolution_error = "conflicting_arrays";
                    prior.health = null;
                    entry.resolution_error = "conflicting_arrays";
                }
            }
        }
        local.assigned = true;
        try self.entries.append(a, entry);
    }

    pub fn write(self: *const Snapshot, json: *std.json.Stringify, subject: Subject) !void {
        try json.objectField("snapraid_info");
        try json.beginArray();
        var issue = self.issue;
        for (self.entries.items) |entry| {
            const local = entry.local;
            const device = std.mem.sliceTo(&local.device, 0);
            const parent = std.mem.sliceTo(&local.parent, 0);
            switch (subject) {
                .drive => |name| if (same(name, parent)) {
                    try entry.write(json, if (same(device, parent)) .direct else .parent, null);
                },
                .partition => |part| if (same(part.name, device) and same(part.parent, parent)) {
                    try entry.write(json, .direct, null);
                },
                .mount => |mount| if (same(mount.mount_point, local.target.mountpoint)) {
                    if (local.mount_id != null and local.mount_id == mount.mount_id) {
                        try entry.write(json, .direct, null);
                    } else issue = "mount_unverified";
                },
            }
        }
        if (subject == .mount and self.entries.items.len != 0) {
            if (subject.mount.mergerfs_info) |result| switch (result) {
                .failed => issue = "branches_unavailable",
                .available => |pool| for (pool.branches) |branch| {
                    validateBranch(branch.path) catch {
                        issue = "branch_unverified";
                        continue;
                    };
                    var buffer: [linux.PATH_MAX]u8 = undefined;
                    const path = std.mem.printSentinel(&buffer, "{s}", .{branch.path}, 0) catch {
                        issue = "branch_unverified";
                        continue;
                    };
                    const stat = inspect(path) catch {
                        issue = "branch_unverified";
                        continue;
                    };
                    if (stat.mode & linux.S.IFMT != linux.S.IFDIR) {
                        issue = "branch_unverified";
                        continue;
                    }
                    for (self.entries.items) |entry| {
                        if (entry.local.mount_id != stat.mnt_id) continue;
                        if (within(path, entry.path()) or within(entry.path(), path))
                            try entry.write(json, .branch, path);
                    }
                },
            };
        }
        try json.endArray();
        try json.objectField("snapraid_info_error");
        try json.write(issue);
    }
};

fn observe(a: Allocator, io: std.Io, slot: t.Slot) !Value {
    _ = try client.binding(a, io, slot);
    return client.request(a, io, slot, .GET, "/v2/disks", null);
}

fn matchesNode(local: *const Local, node: Text) bool {
    if (!std.mem.startsWith(u8, node, "/dev/")) return false;
    return same(node[5..], std.mem.sliceTo(&local.device, 0)) or
        same(node[5..], std.mem.sliceTo(&local.parent, 0));
}

/// The daemon may report the partition or its physical parent. Never treat a
/// logical disk name, cached UUID or device node on its own as proof of health.
fn matchDisk(entry: Entry, disks: Value) !Text {
    const list = if (entry.role == .data) "data_disks" else "parity_disks";
    var result: ?Text = null;
    for ((try client.field(disks, list, .array)).array.items) |disk| {
        const name = (try client.field(disk, "name", .string)).string;
        if (!same(name, entry.logical_name.?)) continue;
        if (result != null) return error.TargetChanged;
        const splits = (try client.field(disk, "splits", .array)).array.items;
        if (entry.split_count != splits.len or entry.split >= splits.len) return error.TargetChanged;
        const split = splits[entry.split];
        const path = (try client.field(split, "path", .string)).string;
        const normalized = if (entry.role == .data) std.mem.trimEnd(u8, path, "/") else path;
        if (!same(normalized, entry.path())) return error.TargetChanged;
        const uuid = (try client.field(split, "uuid", .string)).string;
        if (!std.ascii.eqlIgnoreCase(uuid, entry.local.target.uuid)) return error.TargetChanged;
        if (split.object.get("stored_uuid")) |stored| {
            if (stored != .string or (stored.string.len != 0 and
                !std.ascii.eqlIgnoreCase(stored.string, uuid))) return error.TargetChanged;
        }
        var matched = false;
        for ((try client.field(disk, "devices", .array)).array.items) |device| {
            if (device != .object) return error.TargetChanged;
            if (device.object.get("split_index")) |index| {
                if (index != .integer or index.integer < 0 or index.integer >= splits.len)
                    return error.TargetChanged;
                if (index.integer != entry.split) continue;
            } else if (splits.len != 1) return error.TargetChanged;
            const node = (try client.field(device, "node", .string)).string;
            if (matched or !matchesNode(entry.local, node)) return error.TargetChanged;
            if (device.object.get("ids")) |ids| {
                if (ids != .array) return error.TargetChanged;
                var verified = ids.array.items.len == 0;
                for (ids.array.items) |id| {
                    if (id != .string) return error.TargetChanged;
                    if (std.ascii.eqlIgnoreCase(id.string, uuid) or
                        same(id.string, entry.local.target.disk_id)) verified = true;
                }
                if (!verified) return error.TargetChanged;
            }
            matched = true;
        }
        if (!matched) return error.TargetChanged;
        result = (try client.field(disk, "health", .string)).string;
    }
    return result orelse error.TargetChanged;
}

test "snapraid split observation requires matching UUID, device and split index" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var target: t.Target = .{
        .id = "p2",
        .uuid = "abc",
        .disk_id = "stable",
        .mountpoint = "/p2",
        .parity = "/p2/file",
    };
    var local: Local = .{ .target = &target, .mount_id = 5 };
    local.parent[0..3].* = "sdb".*;
    local.device[0..4].* = "sdb1".*;
    var entry: Entry = .{
        .local = &local,
        .array_id = "media",
        .logical_name = "parity",
        .role = .parity,
        .split = 1,
        .split_count = 2,
    };
    const disks = try std.json.parseFromSliceLeaky(Value, a,
        \\{"parity_disks":[{"name":"parity","health":"passed",
        \\ "splits":[{"path":"/p1/file"},{"path":"/p2/file","uuid":"ABC"}],
        \\ "devices":[{"node":"/dev/sda","split_index":0},{"node":"/dev/sdb1","split_index":1,"ids":["stable"]}]}]}
    , .{});
    try std.testing.expectEqualStrings("passed", try matchDisk(entry, disks));
    target.uuid = "wrong";
    try std.testing.expectError(error.TargetChanged, matchDisk(entry, disks));
    target.uuid = "abc";
    target.disk_id = "reused-node";
    try std.testing.expectError(error.TargetChanged, matchDisk(entry, disks));
    target.disk_id = "stable";
    local.device[2] = 'c';
    try std.testing.expectError(error.TargetChanged, matchDisk(entry, disks));
    entry.split = 0;
    try std.testing.expectError(error.TargetChanged, matchDisk(entry, disks));
}

test "snapraid offline content remains on its parent but never on a sibling partition" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const target: t.Target = .{
        .id = "metadata",
        .disk_id = "stable",
        .uuid = "abc",
        .mountpoint = "/data",
        .content = "/data/content",
    };
    var locals = [_]Local{.{ .target = &target }};
    locals[0].parent[0..3].* = "sdb".*;
    locals[0].device[0..4].* = "sdb1".*;
    var snapshot: Snapshot = .{};
    try snapshot.addDefinition(a, "media", &locals, .{
        .data = &.{},
        .parity = &.{},
        .content = &.{"metadata"},
    });
    var out: std.Io.Writer.Allocating = .init(a);
    var json: std.json.Stringify = .{ .writer = &out.writer };
    try json.beginArray();
    const subjects = [_]Subject{
        .{ .drive = "sdb" },
        .{ .partition = .{ .name = "sdb1", .parent = "sdb" } },
        .{ .partition = .{ .name = "sdb2", .parent = "sdb" } },
    };
    for (subjects) |subject| {
        try json.beginObject();
        try snapshot.write(&json, subject);
        try json.endObject();
    }
    try json.endArray();
    const rows = (try std.json.parseFromSliceLeaky(Value, a, out.written(), .{})).array.items;
    const parent = rows[0].object.get("snapraid_info").?.array.items[0].object;
    const part = rows[1].object.get("snapraid_info").?.array.items[0].object;
    try std.testing.expectEqualStrings("parent", parent.get("relationship").?.string);
    try std.testing.expectEqualStrings("content", parent.get("role").?.string);
    try std.testing.expectEqualStrings("direct", part.get("relationship").?.string);
    try std.testing.expectEqualStrings("mount_unverified", part.get("resolution_error").?.string);
    try std.testing.expectEqual(0, rows[2].object.get("snapraid_info").?.array.items.len);
}
