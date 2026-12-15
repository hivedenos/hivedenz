const std = @import("std");
const t = @import("snapraid_types.zig");
const engine = @import("snapraid_config.zig");
const host = @import("../../platform/linux/storage/snapraid.zig");
const block = @import("../../platform/linux/storage/block_targets.zig");
const mounts = @import("../../platform/linux/mounts.zig");
const within = @import("types.zig").pathWithin;
const linux = std.os.linux;

/// The administrator's immutable target list is the union of current, proposed,
/// offline and retained disks. Neither ownership nor daemon availability narrows it.
pub const Guard = struct {
    slots: []const t.Slot = &.{},
    targets: []const t.Target = &.{},
    root: [:0]const u8 = "/var/lib/hivedenz/snapraid",

    pub fn reservations(self: Guard) block.Reservations {
        return .{ .targets = self.targets, .unresolved = !self.resolved() };
    }

    fn resolved(self: Guard) bool {
        for (self.slots) |slot| {
            var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
            defer arena.deinit();
            const a = arena.allocator();
            const bytes = (host.read(a, slot.config_path) catch return false) orelse continue;
            const definition = engine.parse(a, bytes, self.targets) catch return false;
            // An unrecognized external topology may use devices outside the allowlist.
            if (definition.unknown_directives != 0) return false;
        }
        return true;
    }

    pub fn checkPath(self: Guard, path: []const u8) !void {
        if (!self.resolved()) return error.SnapraidProtected;
        for (self.targets) |target| {
            if (overlaps(path, target.mountpoint)) return error.SnapraidProtected;
        }
    }

    /// Check the exact mounted backing as well as lexical paths: a bind alias can
    /// expose a parity or content file even when the branch names look unrelated.
    pub fn checkBranch(self: Guard, path: []const u8, stat: linux.Statx) !void {
        for (self.targets) |target| {
            if (target.parity) |p| if (overlaps(path, p)) return error.SnapraidProtected;
            if (target.content) |p| if (overlaps(path, p)) return error.SnapraidProtected;
            if (within(path, target.mountpoint)) {
                const backing = host.mountIdentity(target) catch return error.SnapraidProtected;
                if (backing.mount_id != stat.mnt_id) return error.SnapraidProtected;
            } else if (within(target.mountpoint, path)) {
                return error.SnapraidProtected;
            } else if (try mounted(target)) |actual| {
                if (actual.dev_major == stat.dev_major and actual.dev_minor == stat.dev_minor)
                    return error.SnapraidProtected;
            }
        }
    }

    /// Only the registered filesystem can be mounted at a reserved location.
    pub fn expectedMount(self: Guard, path: []const u8) !?t.Target {
        if (!self.resolved()) return error.SnapraidProtected;
        for (self.targets) |target| {
            if (std.mem.eql(u8, path, target.mountpoint)) return target;
            if (overlaps(path, target.mountpoint)) return error.SnapraidProtected;
        }
        return null;
    }

    pub fn verifyMount(
        self: Guard,
        io: std.Io,
        expected: ?t.Target,
        parent: []const u8,
        fd: linux.fd_t,
        major: u32,
        minor: u32,
    ) !void {
        if (expected) |target| {
            block.verifyParentDisk(io, major, minor, target.disk_id) catch
                return error.SnapraidProtected;
            if (!(host.uuidMatches(fd, target.uuid) catch return error.SnapraidProtected))
                return error.SnapraidProtected;
            if (target.retired_disk_id != null) try block.verifyRecoveryIdentity(io, target, true);
            return;
        }
        const reserved = block.reservedDisk(io, parent, .{ .targets = self.targets }) catch
            return error.SnapraidProtected;
        for (self.targets) |target| {
            // Another partition on the same parent may be independently mountable.
            if (reserved and (host.uuidMatches(fd, target.uuid) catch return error.SnapraidProtected))
                return error.SnapraidProtected;
            if (try block.uuidDevice(target)) |device| {
                if (major == device.rdev_major and minor == device.rdev_minor)
                    return error.SnapraidProtected;
            }
        }
    }

    pub fn checkLoop(self: Guard, io: std.Io, name: []const u8) !void {
        for (self.targets) |target| {
            if (try mounted(target)) |stat| {
                if (stat.dev_major == 0) {
                    // Btrfs uses an anonymous device number for mounted subvolumes.
                    const id = host.mountIdentity(target) catch return error.SnapraidProtected;
                    try rejectLoop(io, name, id.major, id.minor);
                } else try rejectLoop(io, name, stat.dev_major, stat.dev_minor);
            }
            if (try block.uuidDevice(target)) |device| {
                try rejectLoop(io, name, device.rdev_major, device.rdev_minor);
            }
        }
    }
};

fn rejectLoop(io: std.Io, name: []const u8, major: u32, minor: u32) !void {
    if (major == 0) return error.SnapraidProtected;
    const parent = block.deviceName(io, major, minor, true) catch return error.SnapraidProtected;
    if (std.mem.eql(u8, name, std.mem.sliceTo(&parent, 0))) return error.SnapraidProtected;
}

fn overlaps(a: []const u8, b: []const u8) bool {
    return within(a, b) or within(b, a);
}

fn mounted(target: t.Target) !?linux.Statx {
    const stat = mounts.inspect(target.mountpoint) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return error.SnapraidProtected,
    };
    if (stat.mode & linux.S.IFMT != linux.S.IFDIR) return error.SnapraidProtected;
    const parent = std.fs.path.dirname(target.mountpoint) orelse return error.SnapraidProtected;
    var buffer: [linux.PATH_MAX]u8 = undefined;
    const path = std.mem.printSentinel(&buffer, "{s}", .{parent}, 0) catch
        return error.SnapraidProtected;
    const above = mounts.inspect(path) catch return error.SnapraidProtected;
    return if (stat.mnt_id == above.mnt_id) null else stat;
}

test "snapraid mount guard separates siblings, exact binding, shadowing and metadata" {
    const guard: Guard = .{ .targets = &.{.{
        .id = "data",
        .disk_id = "abc",
        .uuid = "def",
        .mountpoint = "/mnt/media",
        .content = "/mnt/media/meta/content",
        .parity = "/mnt/media/parity",
    }} };
    try std.testing.expectEqualStrings("data", (try guard.expectedMount("/mnt/media")).?.id);
    try std.testing.expect(try guard.expectedMount("/mnt/media2") == null);
    try std.testing.expectError(error.SnapraidProtected, guard.expectedMount("/mnt"));
    try std.testing.expectError(error.SnapraidProtected, guard.expectedMount("/mnt/media/other"));
    try std.testing.expectError(error.SnapraidProtected, guard.checkPath("/mnt/media"));
    try std.testing.expectError(error.SnapraidProtected, guard.checkBranch("/mnt/media/meta", undefined));
    try std.testing.expectError(error.SnapraidProtected, guard.checkBranch("/mnt/media/parity", undefined));
}
