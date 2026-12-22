const std = @import("std");
const block = @import("../../platform/linux/storage/block_targets.zig");
const table = @import("../../platform/linux/storage/partition_table.zig");
const fstab = @import("../../platform/linux/storage/fstab.zig");
const types = @import("types.zig");

const Id = types.FormatId;
const expiry_ns = 120 * std.time.ns_per_s;
const max_pending = 16;

pub const Request = union(enum) {
    create: struct { start_bytes: u64, size_bytes: u64 },
    delete: []const u8,
};

pub const Details = struct {
    disk_name: [64:0]u8,
    disk_id: [256:0]u8,
    disk_size_bytes: u64,
    partition_number: u32,
    start_bytes: u64,
    size_bytes: u64,
};

pub const Preview = struct { token: Id, details: Details };

const Selection = struct {
    token: Id,
    deadline_ns: i96,
    targets: []block.Target,
    action: table.Action,
    expected: table.Preview,
    delete_name: ?[64:0]u8,
};

/// The storage service serializes this state with mounts and format admission.
pub const State = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    disk_ids: []const []const u8,
    protected_paths: [4][:0]const u8,
    pending: [max_pending]?Selection = @splat(null),

    pub fn init(
        allocator: std.mem.Allocator,
        io: std.Io,
        disk_ids: []const []const u8,
        config_path: []const u8,
        other_paths: [3][:0]const u8,
    ) !State {
        const resolved_config = std.Io.Dir.cwd().realPathFileAlloc(io, config_path, allocator) catch |err| switch (err) {
            error.FileNotFound => try allocator.dupeSentinel(u8, config_path, 0),
            else => return err,
        };
        return .{
            .allocator = allocator,
            .io = io,
            .disk_ids = disk_ids,
            .protected_paths = .{
                resolved_config,
                other_paths[0],
                other_paths[1],
                other_paths[2],
            },
        };
    }

    pub fn deinit(self: *State) void {
        for (self.pending) |slot| {
            if (slot) |selection| self.allocator.free(selection.targets);
        }
        self.allocator.free(self.protected_paths[0]);
    }

    fn policy(self: *const State, reservations: block.Reservations) block.Policy {
        return .{
            .disk_ids = self.disk_ids,
            .protected_paths = &self.protected_paths,
            .reservations = reservations,
        };
    }

    fn now(self: *const State) i96 {
        return std.Io.Clock.boot.now(self.io).nanoseconds;
    }

    fn slotForPreview(self: *State, now_ns: i96) !*?Selection {
        for (&self.pending) |*slot| {
            if (slot.*) |selection| {
                if (selection.deadline_ns > now_ns) continue;
                self.allocator.free(selection.targets);
                slot.* = null;
            }
            return slot;
        }
        return error.PartitionPreviewCapacity;
    }

    pub fn preview(
        self: *State,
        scratch: std.mem.Allocator,
        disk_name: []const u8,
        request: Request,
        reservations: block.Reservations,
    ) !Preview {
        const slot = try self.slotForPreview(self.now());
        const targets = try block.editTargets(self.io, self.allocator, self.policy(reservations), disk_name);
        errdefer self.allocator.free(targets);
        const disk = &targets[0];
        var delete_name: ?[64:0]u8 = null;
        const action: table.Action = switch (request) {
            .create => |range| .{ .create = .{
                .start_bytes = range.start_bytes,
                .size_bytes = range.size_bytes,
            } },
            .delete => |name| find: {
                for (targets[1..]) |*partition| {
                    if (std.mem.eql(u8, std.mem.sliceTo(&partition.name, 0), name)) {
                        delete_name = partition.name;
                        break :find .{ .delete = partition.partition_number };
                    }
                }
                return error.PartitionNotFound;
            },
        };
        const claim = try block.claimEdit(self.io, scratch, targets, self.policy(reservations));
        defer claim.deinit();
        try rejectPersistent(targets);
        var prepared = try table.prepare(claim.fd, disk.size_bytes, disk.sector_bytes, action);
        defer prepared.deinit();
        var bytes: [16]u8 = undefined;
        try self.io.randomSecure(&bytes);
        const token = std.fmt.bytesToHex(bytes, .lower);
        slot.* = .{
            .token = token,
            .deadline_ns = self.now() + expiry_ns,
            .targets = targets,
            .action = action,
            .expected = prepared.preview,
            .delete_name = delete_name,
        };
        return .{ .token = token, .details = details(disk, &prepared.preview) };
    }

    fn take(self: *State, token: Id, delete_name: ?[]const u8, now_ns: i96) !Selection {
        for (&self.pending) |*slot| {
            const selection = slot.* orelse continue;
            if (!std.crypto.timing_safe.eql(Id, selection.token, token)) continue;
            if (selection.deadline_ns <= now_ns) {
                self.allocator.free(selection.targets);
                slot.* = null;
                return error.PartitionConfirmationInvalid;
            }
            if (selection.delete_name) |expected| {
                const provided = delete_name orelse return error.PartitionConfirmationInvalid;
                if (!std.mem.eql(u8, std.mem.sliceTo(&expected, 0), provided)) {
                    return error.PartitionConfirmationInvalid;
                }
            } else if (delete_name != null) return error.PartitionConfirmationInvalid;
            slot.* = null;
            return selection;
        }
        return error.PartitionConfirmationInvalid;
    }

    pub fn apply(
        self: *State,
        scratch: std.mem.Allocator,
        token: Id,
        delete_name: ?[]const u8,
        reservations: block.Reservations,
    ) !Details {
        const selection = try self.take(token, delete_name, self.now());
        defer self.allocator.free(selection.targets);
        const disk = &selection.targets[0];
        if (reservations.protects(disk)) return error.ProtectedTarget;
        const claim = try block.claimEdit(self.io, scratch, selection.targets, self.policy(reservations));
        defer claim.deinit();
        try rejectPersistent(selection.targets);
        // A table change after preview must be treated as a stale confirmation, including
        // changes that make the original range no longer preparable.
        var prepared = table.prepare(claim.fd, disk.size_bytes, disk.sector_bytes, selection.action) catch |err| switch (err) {
            error.UnsupportedPartitionTable, error.CorruptPartitionTable, error.InvalidPartitionRange, error.PartitionOverlap, error.PartitionNotFound, error.PartitionTableFull => return error.TargetChanged,
            else => return err,
        };
        defer prepared.deinit();
        if (!std.meta.eql(selection.expected, prepared.preview)) return error.TargetChanged;

        std.log.info("partition {s}: writing table on {s}, number={d}", .{
            @tagName(selection.action), std.mem.sliceTo(&disk.name, 0), prepared.preview.partition_number,
        });
        prepared.run() catch |err| {
            std.log.err("partition {s} on {s}: {s}", .{
                @tagName(selection.action), std.mem.sliceTo(&disk.name, 0), @errorName(err),
            });
            return err;
        };
        return details(disk, &prepared.preview);
    }
};

fn details(disk: *const block.Target, layout: *const table.Preview) Details {
    return .{
        .disk_name = disk.name,
        .disk_id = disk.disk_id,
        .disk_size_bytes = disk.size_bytes,
        .partition_number = layout.partition_number,
        .start_bytes = layout.start_bytes,
        .size_bytes = layout.size_bytes,
    };
}

fn rejectPersistent(targets: []const block.Target) !void {
    for (targets) |*target| {
        var buffer: ["/dev/".len + 64]u8 = undefined;
        const path = try std.fmt.bufPrint(&buffer, "/dev/{s}", .{std.mem.sliceTo(&target.name, 0)});
        if (try fstab.system.hasManagedSource(path)) return error.PartitionPersistentMount;
    }
}

test "snapraid ambiguity invalidates an already confirmed partition edit before claim" {
    const allocator = std.testing.allocator;
    var state: State = .{
        .allocator = allocator,
        .io = std.testing.io,
        .disk_ids = &.{},
        .protected_paths = undefined,
    };
    const token: Id = @splat('1');
    const targets = try allocator.alloc(block.Target, 1);
    targets[0] = .{};
    state.pending[0] = .{
        .token = token,
        .deadline_ns = state.now() + expiry_ns,
        .targets = targets,
        .action = .{ .create = .{ .start_bytes = 1024, .size_bytes = 1024 } },
        .expected = std.mem.zeroes(table.Preview),
        .delete_name = null,
    };
    try std.testing.expectError(error.ProtectedTarget, state.apply(allocator, token, null, .{
        .unresolved = true,
    }));
    try std.testing.expectError(error.PartitionConfirmationInvalid, state.apply(allocator, token, null, .{}));
}

test "partition confirmations are single-use, operation-bound and expire" {
    const allocator = std.testing.allocator;
    var state: State = .{
        .allocator = allocator,
        .io = std.testing.io,
        .disk_ids = &.{},
        .protected_paths = undefined,
    };
    const token: Id = @splat('1');
    const expired: Id = @splat('2');
    var expected_name: [64:0]u8 = @splat(0);
    expected_name[0..4].* = "sda1".*;
    state.pending[0] = .{
        .token = token,
        .deadline_ns = 10,
        .targets = try allocator.alloc(block.Target, 0),
        .action = .{ .delete = 1 },
        .expected = std.mem.zeroes(table.Preview),
        .delete_name = expected_name,
    };
    state.pending[1] = state.pending[0];
    state.pending[1].?.token = expired;
    state.pending[1].?.targets = try allocator.alloc(block.Target, 0);
    try std.testing.expectError(error.PartitionConfirmationInvalid, state.take(token, null, 0));
    try std.testing.expectError(error.PartitionConfirmationInvalid, state.take(token, "sda2", 0));
    try std.testing.expectError(error.PartitionConfirmationInvalid, state.take(expired, "sda1", 10));
    const accepted = try state.take(token, "sda1", 0);
    defer allocator.free(accepted.targets);
    try std.testing.expectError(error.PartitionConfirmationInvalid, state.take(token, "sda1", 0));
}
