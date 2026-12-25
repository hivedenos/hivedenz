const std = @import("std");
const mounts = @import("../../platform/linux/mounts.zig");
const types = @import("types.zig");
const config_types = @import("../../config.zig");
const Config = config_types.Config;
const fstab = @import("../../platform/linux/storage/fstab.zig");
const loop = @import("../../platform/linux/storage/loop.zig");
const btrfs = @import("../../platform/linux/storage/btrfs.zig");
const drives = @import("../../platform/linux/storage/drives.zig");
const format_jobs = @import("format_jobs.zig");
const partition_edits = @import("partition_edits.zig");
const snapraid = @import("snapraid/types.zig");
const setup_catalog = @import("snapraid/setup_catalog.zig");
const Guard = @import("snapraid/guard.zig").Guard;
const block = @import("../../platform/linux/storage/block_targets.zig");
const mergerfs = @import("../../platform/linux/storage/mergerfs.zig");
const mergerfs_host = @import("../../platform/linux/storage/mergerfs_host.zig");
const mount_inventory = @import("../../platform/linux/storage/mounts.zig");
const external_mounts = @import("../../platform/linux/storage/external_mounts.zig");
const filesystems = @import("../../platform/linux/storage/filesystem.zig");

const linux = std.os.linux;

pub const volume_root = "/mnt";

pub const MountResult = struct {
    name: []const u8,
    device_path: []const u8,
    mount_path: []const u8,
    fs_type: []const u8,
    read_only: bool,
    persistent: bool,
};

pub const MergerfsMountResult = struct {
    name: []const u8,
    mount_path: []const u8,
    fs_type: []const u8 = "mergerfs",
    read_only: bool,
    persistent: bool,
    mergerfs_info: mergerfs.Info,
};

const MergerfsCapabilities = struct {
    allowed: bool,
    configured: bool,
    helper_available: bool,
    fuse_available: bool,
    mounted_branches_allowed: bool,
};

pub const MergerfsCandidate = struct {
    pub const ref_size = 32 + 1 + 20;

    mount_ref: []const u8,
    read_only: bool,
};

const BranchSet = struct {
    const Entry = struct {
        path: [:0]const u8,
        mode: mergerfs.Mode,
        pin: mergerfs_host.PinnedPath,
        owns_path: bool = false,
    };

    entries: [types.mergerfs_branch_limit]Entry = undefined,
    count: usize = 0,

    fn items(self: *const BranchSet) []const Entry {
        return self.entries[0..self.count];
    }

    fn close(self: *const BranchSet, allocator: std.mem.Allocator) void {
        for (self.items()) |branch| {
            branch.pin.close();
            if (branch.owns_path) allocator.free(branch.path);
        }
    }

    fn dependsOn(self: *const BranchSet, target: []const u8, id: ?u64) bool {
        for (self.items()) |branch| {
            if (types.pathWithin(branch.path, target) or
                (id != null and branch.pin.stat.mnt_id == id.?)) return true;
        }
        return false;
    }

    fn matches(self: *const BranchSet, info: mergerfs.Info) bool {
        if (info.branches.len != self.count) return false;
        for (self.items(), info.branches) |wanted, actual| {
            if (!std.mem.eql(u8, wanted.path, actual.path) or wanted.mode != actual.mode or
                actual.min_free_space != null) return false;
        }
        return true;
    }

    fn render(self: *const BranchSet, buffer: []u8) ![]const u8 {
        var writer: std.Io.Writer = .fixed(buffer);
        for (self.items(), 0..) |branch, index| {
            if (index != 0) try writer.writeByte(':');
            try writer.print("{s}={s}", .{ branch.path, @tagName(branch.mode) });
        }
        return writer.buffered();
    }

    fn usesLoop(
        self: *const BranchSet,
        io: std.Io,
        device: btrfs.Device,
        loop_name: []const u8,
    ) !bool {
        for (self.items()) |branch| {
            const stat = branch.pin.stat;
            if (stat.dev_major == 0) continue;
            if (device.major == stat.dev_major and device.minor == stat.dev_minor) return true;
            var path_buffer: ["/sys/dev/block/".len + 21]u8 = undefined;
            const path = try std.fmt.bufPrint(&path_buffer, "/sys/dev/block/{d}:{d}", .{
                stat.dev_major, stat.dev_minor,
            });
            const dir = std.Io.Dir.openDirAbsolute(io, path, .{}) catch |err| switch (err) {
                error.FileNotFound => continue,
                else => return err,
            };
            defer dir.close(io);
            var parent_buffer: [linux.PATH_MAX]u8 = undefined;
            if (try drives.partitionLink(io, dir, &parent_buffer)) |partition| {
                if (std.mem.eql(u8, partition.parent_name, loop_name)) return true;
            }
        }
        return false;
    }

    fn revalidate(self: *const BranchSet) !void {
        for (self.items()) |branch| {
            const current = mergerfs_host.openTrusted(branch.path, true) catch return error.Conflict;
            defer current.close();
            if (current.stat.mnt_id != branch.pin.stat.mnt_id or
                !mergerfs_host.sameInode(current.stat, branch.pin.stat)) return error.Conflict;
        }
    }
};

const BootMounts = struct {
    paths: [types.mergerfs_branch_limit][]const u8 = undefined,
    count: usize = 0,

    fn items(self: *const BootMounts) []const []const u8 {
        return self.paths[0..self.count];
    }

    fn add(self: *BootMounts, path: []const u8) void {
        for (self.items()) |prior| {
            if (std.mem.eql(u8, prior, path)) return;
        }
        self.paths[self.count] = path;
        self.count += 1;
    }
};

const Pool = struct {
    const source_prefix = "hivedenz-mergerfs-";
    const source_size = source_prefix.len + 32;
    const wire_size = types.mergerfs_branch_limit * (types.mergerfs_path_limit + "=RW:".len);

    source: [source_size]u8,
    branches: BranchSet,
    target_pin: mergerfs_host.PinnedPath,
    pending_branches: ?BranchSet = null,
    read_only: bool,
    busy: bool = true,

    fn deinit(self: *Pool, allocator: std.mem.Allocator) void {
        self.branches.close(allocator);
        self.target_pin.close();
        if (self.pending_branches) |*branches| branches.close(allocator);
        allocator.destroy(self);
    }
};

const LoopId = [32]u8;

pub const LoopMount = struct {
    name: []const u8,
    mount_path: []const u8,
};

pub const ObservedLoopMount = struct {
    mount_path: []const u8,
    device: []const u8,
    fs_type: []const u8,
    owned_name: ?[]const u8 = null,
};

pub const OwnedMountSnapshot = struct {
    name: []const u8,
    mount_path: []const u8,
    mount_id: ?u64,
    loop_id: ?LoopId,
};

pub const LoopView = struct {
    id: LoopId,
    image: []const u8,
    index: u32,
    read_only: bool,
    mounts: []const LoopMount = &.{},
    observed_mounts: []const ObservedLoopMount = &.{},

    pub fn write(self: LoopView, json: *std.json.Stringify) !void {
        var path: ["/dev/".len + loop.name_max]u8 = undefined;
        path[0.."/dev/".len].* = "/dev/".*;
        const device_name = loop.name(self.index, path["/dev/".len..]);
        try json.write(.{
            .id = @as([]const u8, &self.id),
            .image = self.image,
            .device_name = device_name,
            .device_path = path[0 .. "/dev/".len + device_name.len],
            .read_only = self.read_only,
            .mounts = self.mounts,
            .observed_mounts = self.observed_mounts,
        });
    }
};

pub const LoopImageView = struct {
    name: []const u8,
    size_bytes: u64,
    attached: bool,

    pub fn write(self: LoopImageView, json: *std.json.Stringify) !void {
        try json.write(.{
            .name = self.name,
            .size_bytes = self.size_bytes,
            .attached = self.attached,
        });
    }
};

const LoopRecord = struct {
    image: [:0]u8,
    attachment: loop.Attachment,

    fn view(
        self: LoopRecord,
        id: LoopId,
        image: []const u8,
        attached_mounts: []const LoopMount,
        observed_mounts: []const ObservedLoopMount,
    ) LoopView {
        return .{
            .id = id,
            .image = image,
            .index = self.attachment.index,
            .read_only = self.attachment.read_only,
            .mounts = attached_mounts,
            .observed_mounts = observed_mounts,
        };
    }
};

const OwnedMount = struct {
    mount_id: ?u64 = null,
    loop_id: ?LoopId = null,
    pinned_source: ?linux.fd_t = null,
    pool: ?*Pool = null,

    fn closeSource(self: OwnedMount, allocator: std.mem.Allocator) void {
        if (self.pinned_source) |fd| _ = linux.close(fd);
        if (self.pool) |pool| pool.deinit(allocator);
    }
};

const MountDevice = struct {
    device: btrfs.Device,
    parent_name: ?[]const u8 = null,
    parent: ?btrfs.Device = null,
};

const BtrfsUse = struct {
    io: std.Io,
    device: btrfs.Device,
    parent: ?btrfs.Device = null,
    children_of: ?[]const u8 = null,
    uuid: ?[]const u8 = null,
    found: bool = false,

    fn contains(self: *BtrfsUse) !bool {
        const members = btrfs.readMembers(self.io, null, self, visit) catch
            return error.BtrfsTopologyUnavailable;
        if (members == 0) {
            // An empty kernel device inventory cannot explain a visible Btrfs mount.
            const file = std.Io.Dir.openFileAbsolute(self.io, "/proc/self/mountinfo", .{}) catch
                return error.BtrfsTopologyUnavailable;
            defer file.close(self.io);
            var buffer: [8192]u8 = undefined;
            var reader = file.readerStreaming(self.io, &buffer);
            while (reader.interface.takeDelimiter('\n') catch return error.BtrfsTopologyUnavailable) |line| {
                const end = std.mem.indexOf(u8, line, " - ") orelse return error.BtrfsTopologyUnavailable;
                if (std.mem.startsWith(u8, line[end + 3 ..], "btrfs "))
                    return error.BtrfsTopologyUnavailable;
            }
        }
        return self.found;
    }

    fn visit(self: *BtrfsUse, uuid: []const u8, member: btrfs.Device) !void {
        if (self.found) return;
        if (std.meta.eql(member, self.device) or
            (self.parent != null and std.meta.eql(member, self.parent.?)) or
            (self.uuid != null and std.mem.eql(u8, uuid, self.uuid.?)))
        {
            self.found = true;
            return;
        }
        const parent_name = self.children_of orelse return;
        var path: ["/sys/dev/block/".len + 21]u8 = undefined;
        const name = try std.fmt.bufPrint(&path, "/sys/dev/block/{d}:{d}", .{ member.major, member.minor });
        const dir = try std.Io.Dir.openDirAbsolute(self.io, name, .{});
        defer dir.close(self.io);
        var parent_buffer: [linux.PATH_MAX]u8 = undefined;
        if (try drives.partitionLink(self.io, dir, &parent_buffer)) |link| {
            self.found = std.mem.eql(u8, link.parent_name, parent_name);
        }
    }
};

fn blockIdentity(fd: linux.fd_t) !btrfs.Device {
    var stat: linux.Statx = undefined;
    if (linux.errno(linux.statx(fd, "", linux.AT.EMPTY_PATH, .{ .TYPE = true }, &stat)) != .SUCCESS or
        !stat.mask.TYPE or stat.mode & linux.S.IFMT != linux.S.IFBLK)
        return error.NotBlockDevice;
    return .{ .major = stat.rdev_major, .minor = stat.rdev_minor };
}

fn readBlockIdentity(dir: std.Io.Dir, io: std.Io) !btrfs.Device {
    var buffer: [64]u8 = undefined;
    const value = std.mem.trim(u8, try dir.readFile(io, "dev", &buffer), " \t\r\n");
    const colon = std.mem.indexOfScalar(u8, value, ':') orelse return error.IoFailure;
    return .{
        .major = try std.fmt.parseUnsigned(u32, value[0..colon], 10),
        .minor = try std.fmt.parseUnsigned(u32, value[colon + 1 ..], 10),
    };
}

pub const Service = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    root: [:0]u8,
    external_fstab_mounts: []const [:0]const u8 = &.{},
    external_protected_paths: [7]?[]const u8 = @splat(null),
    config_path: []const u8 = config_types.default_config_path,
    allowed_filesystems: []const []const u8,
    mergerfs_executable: ?[:0]const u8,
    mergerfs_branches: []const config_types.MergerfsBranch,
    allow_mergerfs_mounted_branches: bool = true,
    enable_loop_format: bool = false,
    mergerfs_session: [32]u8 = undefined,
    snapraid_slots: []const snapraid.Slot,
    snapraid_targets: []const snapraid.Target,
    snapraid_root: [:0]const u8,
    snapraid_catalog: setup_catalog.Catalog = .{},
    snapraid_setup_confirmations: setup_catalog.Confirmations = .{},
    target_topology: std.Io.RwLock = .init,
    mutex: std.Io.Mutex = .init,
    owned: std.StringHashMapUnmanaged(OwnedMount) = .empty,
    loop_root: ?linux.fd_t,
    loop_mount_state_dir: ?[:0]u8 = null,
    loops: std.AutoHashMapUnmanaged(LoopId, LoopRecord) = .empty,
    formatter: ?*format_jobs.State = null,
    partition_editor: ?partition_edits.State = null,

    pub fn init(
        allocator: std.mem.Allocator,
        io: std.Io,
        config: Config,
    ) !Service {
        var session: [16]u8 = undefined;
        try io.randomSecure(&session);
        try std.Io.Dir.cwd().createDirPath(io, config.mount_root);

        const root = try std.Io.Dir.realPathFileAbsoluteAlloc(
            io,
            config.mount_root,
            allocator,
        );
        errdefer allocator.free(root);

        if (std.mem.eql(u8, root, "/")) {
            return error.InvalidConfiguration;
        }

        // _ = try mounts.inspect(root);

        const loop_root: ?linux.fd_t = if (config.loop_image_root) |path| blk: {
            std.Io.Dir.cwd().createDirPath(io, path) catch |err| {
                std.log.warn("Unable to create loop_image_root {s}: {s}", .{ path, @errorName(err) });
                break :blk null;
            };
            break :blk loop.openRoot(path) catch |err| {
                std.log.warn("Unable to open loop_image_root {s}: {s}", .{ path, @errorName(err) });
                break :blk null;
            };
        } else null;

        const loop_mount_state_dir: ?[:0]u8 = blk: {
            const state_path = try std.fmt.allocPrintSentinel(allocator, "{s}/loop-mounts", .{config.state_root}, 0);
            std.Io.Dir.cwd().createDirPath(io, state_path) catch |err| {
                std.log.warn("Unable to create loop mount state directory {s}: {s}", .{ state_path, @errorName(err) });
                allocator.free(state_path);
                break :blk null;
            };
            break :blk state_path;
        };

        var service: Service = .{
            .loop_root = loop_root,
            .loop_mount_state_dir = loop_mount_state_dir,
            .allocator = allocator,
            .io = io,
            .root = root,
            .external_fstab_mounts = config.external_fstab_mounts,
            .external_protected_paths = .{
                config.token_file,          config.state_root,                                         config.loop_image_root,                                   config.snapraid_root,
                config.mergerfs_executable, if (config.docker) |docker| docker.compose_root else null, if (config.docker) |docker| docker.socket_path else null,
            },
            .allowed_filesystems = config.allowed_filesystems,
            .mergerfs_executable = config.mergerfs_executable,
            .mergerfs_branches = config.mergerfs_branches,
            .allow_mergerfs_mounted_branches = config.allow_mergerfs_mounted_branches,
            .enable_loop_format = config.enable_loop_format,
            .mergerfs_session = std.fmt.bytesToHex(session, .lower),
            .snapraid_slots = config.snapraid_slots,
            .snapraid_targets = config.snapraid_targets,
            .snapraid_root = config.snapraid_root,
        };
        errdefer service.deinit();
        service.restoreLoops();
        service.adoptLoopMounts();
        return service;
    }
    pub fn deinit(self: *Service) void {
        if (self.formatter) |formatter| formatter.stop();
        self.snapraid_catalog.deinit();
        if (self.partition_editor) |*editor| editor.deinit();
        var keys = self.owned.keyIterator();
        while (keys.next()) |key| {
            self.allocator.free(key.*);
        }

        var owned = self.owned.valueIterator();
        while (owned.next()) |record| record.closeSource(self.allocator);
        self.owned.deinit(self.allocator);

        var records = self.loops.valueIterator();
        while (records.next()) |record| {
            record.attachment.deinit();
            self.allocator.free(record.image);
        }
        self.loops.deinit(self.allocator);
        if (self.loop_root) |root| loop.close(root);
        if (self.loop_mount_state_dir) |dir| self.allocator.free(dir);
        self.allocator.free(self.root);
    }

    pub fn loadSnapraidCatalog(self: *Service, discovered: bool) !void {
        self.snapraid_catalog = .{ .base = self.snapraid_targets, .discovered = discovered };
        try self.snapraid_catalog.load(self.allocator, self.io, self.snapraid_root, self.snapraid_slots);
        if (self.snapraid_catalog.snapshot) |snapshot| self.snapraid_targets = snapshot.effective;
    }

    /// The caller holds the exclusive target-topology lock. Requests and the
    /// formatter must not retain an old target slice across publication.
    pub fn saveSnapraidCatalog(
        self: *Service,
        scratch: std.mem.Allocator,
        pending: *?setup_catalog.Snapshot,
    ) !void {
        if (self.formatter) |formatter| {
            if (formatter.hasActiveJob()) return error.SnapraidBusy;
        }
        var durable = true;
        const snapshot = &pending.*.?;
        self.snapraid_catalog.write(scratch, self.snapraid_root, snapshot) catch |err| switch (err) {
            error.SnapraidDurabilityUnknown => durable = false,
            error.Conflict => return error.SnapraidConflict,
            else => return err,
        };
        self.snapraid_targets = snapshot.effective;
        if (self.formatter) |formatter| formatter.refreshReservations(self.guard());
        self.snapraid_catalog.install(snapshot.*);
        pending.* = null; // Ownership transferred, including on uncertain durability.
        if (!durable) return error.SnapraidDurabilityUnknown;
    }

    pub fn checkSnapraidSetupMount(self: *Service, path: []const u8, id: u64) !void {
        try self.protectSelectedBranch(path, id);
        for (self.snapraid_slots) |slot| {
            if (slot.credentials_file) |credentials| {
                if (pathOverlaps(path, credentials)) return error.SnapraidProtected;
            }
        }
    }

    pub fn canIdentifySnapraidSetupDisk(self: *Service, disk_id: []const u8) !bool {
        const parent = try block.findDisk(self.io, disk_id);
        return !try block.reservedDisk(self.io, std.mem.sliceTo(&parent, 0), self.guard().reservations());
    }

    fn guard(self: *const Service) Guard {
        return .{ .slots = self.snapraid_slots, .targets = self.snapraid_targets, .root = self.snapraid_root };
    }

    pub fn startFormatting(self: *Service, config: Config, config_path: []const u8) !void {
        if (!config.enable_ext4_format) return;
        const loop_source: ?format_jobs.LoopSource = if (config.enable_loop_format)
            .{ .context = self, .snapshot = snapshotManagedLoops }
        else
            null;
        self.formatter = try format_jobs.State.start(
            self.allocator,
            self.io,
            config.format_disk_ids,
            loop_source,
            config_path,
            .{ config.token_file, config.state_root, self.root },
            self.guard(),
        );
    }

    fn snapshotManagedLoops(context: *anyopaque, allocator: std.mem.Allocator) ![]const block.ManagedLoop {
        const self: *Service = @ptrCast(@alignCast(context));
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        const result = try allocator.alloc(block.ManagedLoop, self.loops.count());
        var count: usize = 0;
        errdefer {
            for (result[0..count]) |entry| allocator.free(entry.image);
            allocator.free(result);
        }
        var entries = self.loops.valueIterator();
        while (entries.next()) |record| {
            var name_buf: [loop.name_max]u8 = undefined;
            const dev_name = loop.name(record.attachment.index, &name_buf);
            var kernel_name: block.KernelName = @splat(0);
            @memcpy(kernel_name[0..dev_name.len], dev_name);
            result[count] = .{
                .name = kernel_name,
                .image = try allocator.dupe(u8, record.image),
            };
            count += 1;
        }
        return result;
    }

    pub fn startPartitionEdits(self: *Service, config: Config, config_path: []const u8) !void {
        if (!config.enable_partition_edits) return;
        self.partition_editor = try partition_edits.State.init(
            self.allocator,
            self.io,
            config.partition_disk_ids,
            config_path,
            .{ config.token_file, config.state_root, self.root },
        );
    }

    pub fn previewPartitionEdit(
        self: *Service,
        scratch: std.mem.Allocator,
        disk_name: []const u8,
        request: partition_edits.Request,
    ) !partition_edits.Preview {
        const reservations = self.guard().reservations();
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const editor = if (self.partition_editor) |*state| state else return error.PartitionEditsDisabled;
        try self.checkPartitionEditAvailability();
        return editor.preview(scratch, disk_name, request, reservations) catch |err|
            return partitionError(err);
    }

    pub fn applyPartitionEdit(
        self: *Service,
        scratch: std.mem.Allocator,
        token: types.FormatId,
        delete_name: ?[]const u8,
    ) !partition_edits.Details {
        const reservations = self.guard().reservations();
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const editor = if (self.partition_editor) |*state| state else return error.PartitionEditsDisabled;
        try self.checkPartitionEditAvailability();
        return editor.apply(scratch, token, delete_name, reservations) catch |err|
            return partitionError(err);
    }

    fn checkPartitionEditAvailability(self: *Service) !void {
        if (self.formatter) |formatter| {
            if (formatter.hasActiveJob()) return error.PartitionEditBusy;
        }
    }

    pub fn queueFormat(self: *Service, token: types.FormatId) !types.FormatId {
        const formatter = self.formatter orelse return error.FormatDisabled;
        const reservations = self.guard().reservations();
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return formatter.enqueue(token, reservations);
    }

    pub fn attachLoop(self: *Service, filename: []const u8, read_only: bool) !LoopView {
        try loop.validateImageName(filename);
        const root = self.loop_root orelse return error.LoopDisabled;

        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        const stored_name = try self.allocator.dupeSentinel(u8, filename, 0);
        errdefer self.allocator.free(stored_name);
        const image = try loop.Image.open(root, stored_name, read_only);
        defer image.deinit();
        try self.checkDuplicateLoop(image.identity);

        var random: [16]u8 = undefined;
        try self.io.randomSecure(&random);
        const id = std.fmt.bytesToHex(random, .lower);
        const entry = try self.loops.getOrPut(self.allocator, id);
        if (entry.found_existing) return error.SystemResources;
        errdefer _ = self.loops.remove(id);

        const attachment = try loop.attach(self.io, image, read_only);
        const record: LoopRecord = .{ .image = stored_name, .attachment = attachment };
        entry.value_ptr.* = record;
        self.saveLoopState();
        return record.view(id, filename, &.{}, &.{});
    }

    const ResolvedObservedMount = struct {
        mount_path: []const u8,
        device: []const u8,
        fs_type: []const u8,
        mount_id: ?u64,
        major: u32,
        minor: u32,
        dev_name: ?[]const u8,
        parent_name: ?[]const u8,
    };

    fn resolveObservedMounts(self: *Service, scratch: std.mem.Allocator) ![]ResolvedObservedMount {
        var listing = try mount_inventory.list(scratch, self.io, .{ .include_mount_ids = true });
        defer listing.deinit(scratch);

        var resolved: std.ArrayList(ResolvedObservedMount) = .empty;
        errdefer {
            for (resolved.items) |item| {
                scratch.free(item.mount_path);
                scratch.free(item.device);
                scratch.free(item.fs_type);
                if (item.dev_name) |name| scratch.free(name);
                if (item.parent_name) |name| scratch.free(name);
            }
            resolved.deinit(scratch);
        }

        for (listing.items) |item| {
            if (!std.mem.startsWith(u8, item.device, "/")) continue;
            const target = mounts.inspect(item.mount_point) catch continue;
            if (item.mount_id != null and item.mount_id.? != target.mnt_id) continue;
            const major, const minor = if (std.mem.eql(u8, item.fs_type, "btrfs")) btrfs: {
                var source_path: [linux.PATH_MAX]u8 = undefined;
                const path = std.fmt.bufPrintSentinel(&source_path, "{s}", .{item.device}, 0) catch continue;
                var source: linux.Statx = undefined;
                if (linux.errno(linux.statx(linux.AT.FDCWD, path, 0, .{ .TYPE = true }, &source)) != .SUCCESS or
                    !source.mask.TYPE or source.mode & linux.S.IFMT != linux.S.IFBLK)
                    continue;
                break :btrfs .{ source.rdev_major, source.rdev_minor };
            } else .{ target.dev_major, target.dev_minor };
            if (major == 0) continue;

            const dev_name_buf = block.deviceName(self.io, major, minor, false) catch null;
            const dev_name = if (dev_name_buf) |*buf|
                try scratch.dupe(u8, std.mem.sliceTo(buf, 0))
            else
                null;
            errdefer if (dev_name) |name| scratch.free(name);

            const parent_name: ?[]const u8 = blk: {
                var sys_path_buf: ["/sys/dev/block/".len + 21]u8 = undefined;
                const sys_path = std.fmt.bufPrint(&sys_path_buf, "/sys/dev/block/{d}:{d}", .{ major, minor }) catch break :blk null;
                const dir = std.Io.Dir.openDirAbsolute(self.io, sys_path, .{}) catch break :blk null;
                defer dir.close(self.io);
                var parent_buf: [linux.PATH_MAX]u8 = undefined;
                const part = (drives.partitionLink(self.io, dir, &parent_buf) catch null) orelse break :blk null;
                break :blk try scratch.dupe(u8, part.parent_name);
            };
            errdefer if (parent_name) |name| scratch.free(name);

            const device = if (dev_name) |name|
                try std.fmt.allocPrint(scratch, "/dev/{s}", .{name})
            else
                try scratch.dupe(u8, item.device);
            errdefer scratch.free(device);

            const mount_path = try scratch.dupe(u8, item.mount_point);
            errdefer scratch.free(mount_path);
            const fs_type = try scratch.dupe(u8, item.fs_type);
            errdefer scratch.free(fs_type);

            try resolved.append(scratch, .{
                .mount_path = mount_path,
                .device = device,
                .fs_type = fs_type,
                .mount_id = item.mount_id,
                .major = major,
                .minor = minor,
                .dev_name = dev_name,
                .parent_name = parent_name,
            });
        }

        return resolved.toOwnedSlice(scratch);
    }

    pub fn listLoops(self: *Service, scratch: std.mem.Allocator) ![]LoopView {
        if (self.loop_root == null) return error.LoopDisabled;
        const resolved_mounts = self.resolveObservedMounts(scratch) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => try scratch.alloc(ResolvedObservedMount, 0),
        };
        defer {
            for (resolved_mounts) |item| {
                scratch.free(item.mount_path);
                scratch.free(item.device);
                scratch.free(item.fs_type);
                if (item.dev_name) |name| scratch.free(name);
                if (item.parent_name) |name| scratch.free(name);
            }
            scratch.free(resolved_mounts);
        }

        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        const result = try scratch.alloc(LoopView, self.loops.count());
        var count: usize = 0;
        errdefer {
            for (result[0..count]) |item| {
                scratch.free(item.image);
                for (item.mounts) |m| {
                    scratch.free(m.name);
                    scratch.free(m.mount_path);
                }
                scratch.free(item.mounts);
                for (item.observed_mounts) |m| {
                    scratch.free(m.mount_path);
                    scratch.free(m.device);
                    scratch.free(m.fs_type);
                    if (m.owned_name) |name| scratch.free(name);
                }
                scratch.free(item.observed_mounts);
            }
            scratch.free(result);
        }
        var entries = self.loops.iterator();
        while (entries.next()) |entry| {
            const record = entry.value_ptr.*;
            const loop_id = entry.key_ptr.*;
            var loop_name_buf: [loop.name_max]u8 = undefined;
            const loop_name = loop.name(record.attachment.index, &loop_name_buf);
            const loop_dev: ?btrfs.Device = blockIdentity(record.attachment.fd) catch null;

            var attached: std.ArrayList(LoopMount) = .empty;
            errdefer {
                for (attached.items) |m| {
                    scratch.free(m.name);
                    scratch.free(m.mount_path);
                }
                attached.deinit(scratch);
            }
            var observed: std.ArrayList(ObservedLoopMount) = .empty;
            errdefer {
                for (observed.items) |m| {
                    scratch.free(m.mount_path);
                    scratch.free(m.device);
                    scratch.free(m.fs_type);
                    if (m.owned_name) |name| scratch.free(name);
                }
                observed.deinit(scratch);
            }

            var owned_it = self.owned.iterator();
            while (owned_it.next()) |owned_entry| {
                if (owned_entry.value_ptr.loop_id) |mounted| {
                    if (std.mem.eql(u8, &loop_id, &mounted)) {
                        const mount_name = try scratch.dupe(u8, owned_entry.key_ptr.*);
                        errdefer scratch.free(mount_name);
                        const mount_path = try std.fmt.allocPrint(scratch, "{s}/{s}", .{ self.root, mount_name });
                        try attached.append(scratch, .{
                            .name = mount_name,
                            .mount_path = mount_path,
                        });
                    }
                }
            }

            for (resolved_mounts) |rm| {
                const matches_loop = (loop_dev != null and rm.major == loop_dev.?.major and rm.minor == loop_dev.?.minor) or
                    (rm.dev_name != null and std.mem.eql(u8, rm.dev_name.?, loop_name)) or
                    (rm.parent_name != null and std.mem.eql(u8, rm.parent_name.?, loop_name));
                if (!matches_loop) continue;

                var owned_name: ?[]const u8 = null;
                var owned_match_it = self.owned.iterator();
                while (owned_match_it.next()) |owned_entry| {
                    const matched_by_id = rm.mount_id != null and
                        owned_entry.value_ptr.mount_id != null and
                        rm.mount_id.? == owned_entry.value_ptr.mount_id.?;
                    var expected_buf: [linux.PATH_MAX]u8 = undefined;
                    const expected_path = std.fmt.bufPrint(&expected_buf, "{s}/{s}", .{ self.root, owned_entry.key_ptr.* }) catch null;
                    const matched_by_path = expected_path != null and std.mem.eql(u8, rm.mount_path, expected_path.?);
                    if (matched_by_id or matched_by_path) {
                        owned_name = try scratch.dupe(u8, owned_entry.key_ptr.*);
                        break;
                    }
                }
                errdefer if (owned_name) |name| scratch.free(name);

                const mount_path = try scratch.dupe(u8, rm.mount_path);
                errdefer scratch.free(mount_path);
                const device = try scratch.dupe(u8, rm.device);
                errdefer scratch.free(device);
                const fs_type = try scratch.dupe(u8, rm.fs_type);
                errdefer scratch.free(fs_type);

                try observed.append(scratch, .{
                    .mount_path = mount_path,
                    .device = device,
                    .fs_type = fs_type,
                    .owned_name = owned_name,
                });
            }

            result[count] = record.view(
                loop_id,
                try scratch.dupe(u8, record.image),
                try attached.toOwnedSlice(scratch),
                try observed.toOwnedSlice(scratch),
            );
            count += 1;
        }
        return result;
    }

    pub fn listLoopImages(self: *Service, scratch: std.mem.Allocator) ![]LoopImageView {
        const root = self.loop_root orelse return error.LoopDisabled;

        const attached_identities = blk: {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);

            const ids = try scratch.alloc(loop.Identity, self.loops.count());
            var i: usize = 0;
            var records = self.loops.valueIterator();
            while (records.next()) |record| {
                ids[i] = record.attachment.identity;
                i += 1;
            }
            break :blk ids;
        };
        defer scratch.free(attached_identities);

        var dir = try loop.openIterableRoot(root);
        defer dir.close(self.io);

        var items: std.ArrayList(LoopImageView) = .empty;
        errdefer {
            for (items.items) |item| scratch.free(item.name);
            items.deinit(scratch);
        }

        var it = dir.iterate();
        while (try it.next(self.io)) |entry| {
            if (entry.kind != .file and entry.kind != .unknown) continue;
            loop.validateImageName(entry.name) catch continue;
            if (!loop.hasSupportedImageExtension(entry.name)) continue;

            var buf: [256]u8 = undefined;
            if (entry.name.len >= buf.len) continue;
            @memcpy(buf[0..entry.name.len], entry.name);
            buf[entry.name.len] = 0;
            const name_z: [:0]const u8 = buf[0..entry.name.len :0];

            const info = loop.inspectImage(root, name_z) catch continue;
            var is_attached = false;
            for (attached_identities) |identity| {
                if (identity.eql(info.identity)) {
                    is_attached = true;
                    break;
                }
            }

            try items.append(scratch, .{
                .name = try scratch.dupe(u8, entry.name),
                .size_bytes = info.size_bytes,
                .attached = is_attached,
            });
        }

        std.mem.sort(LoopImageView, items.items, {}, struct {
            fn lessThan(_: void, a: LoopImageView, b: LoopImageView) bool {
                return switch (std.ascii.orderIgnoreCase(a.name, b.name)) {
                    .lt => true,
                    .gt => false,
                    .eq => std.mem.order(u8, a.name, b.name) == .lt,
                };
            }
        }.lessThan);

        return items.toOwnedSlice(scratch);
    }

    pub fn snapshotOwnedMounts(self: *Service, scratch: std.mem.Allocator) ![]OwnedMountSnapshot {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        const result = try scratch.alloc(OwnedMountSnapshot, self.owned.count());
        var count: usize = 0;
        errdefer {
            for (result[0..count]) |item| {
                scratch.free(item.name);
                scratch.free(item.mount_path);
            }
            scratch.free(result);
        }
        var entries = self.owned.iterator();
        while (entries.next()) |entry| {
            const mount_name = try scratch.dupe(u8, entry.key_ptr.*);
            errdefer scratch.free(mount_name);
            const mount_path = try std.fmt.allocPrint(scratch, "{s}/{s}", .{ self.root, mount_name });
            result[count] = .{
                .name = mount_name,
                .mount_path = mount_path,
                .mount_id = entry.value_ptr.mount_id,
                .loop_id = entry.value_ptr.loop_id,
            };
            count += 1;
        }
        return result;
    }

    pub fn releaseLoop(
        self: *Service,
        scratch: std.mem.Allocator,
        text: []const u8,
        blocker: *?[]const u8,
    ) !void {
        blocker.* = null;
        if (text.len != @sizeOf(LoopId)) return error.FileNotFound;
        if (self.loop_root == null) return error.LoopDisabled;
        const id: LoopId = text[0..@sizeOf(LoopId)].*;
        if (self.guard().reservations().unresolved) return error.SnapraidProtected;
        if (self.snapraid_targets.len != 0) {
            // Loop IDs are never reassigned. Look up the same ID again at release.
            const index = blk: {
                self.mutex.lockUncancelable(self.io);
                defer self.mutex.unlock(self.io);
                const record = self.loops.get(id) orelse return error.FileNotFound;
                break :blk record.attachment.index;
            };
            var buffer: [loop.name_max]u8 = undefined;
            try self.guard().checkLoop(self.io, loop.name(index, &buffer));
        }

        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        const record = self.loops.get(id) orelse return error.FileNotFound;
        try self.checkLoopMounts(scratch, id, blocker);
        var name: [loop.name_max]u8 = undefined;
        const device = try blockIdentity(record.attachment.fd);
        const loop_name = loop.name(record.attachment.index, &name);
        if (self.formatter) |formatter| {
            if (formatter.overlapsMount(loop_name, null)) return error.LoopConflict;
        }
        var owned = self.owned.iterator();
        while (owned.next()) |entry| {
            const pool = entry.value_ptr.pool orelse continue;
            if (try pool.branches.usesLoop(self.io, device, loop_name)) {
                blocker.* = std.fmt.allocPrint(
                    scratch,
                    "Unmount or update mergerfs pool '{s}' before releasing this loop attachment.",
                    .{entry.key_ptr.*},
                ) catch null;
                return error.LoopMounted;
            }
            if (pool.pending_branches) |*pending| {
                if (try pending.usesLoop(self.io, device, loop_name)) {
                    blocker.* = std.fmt.allocPrint(
                        scratch,
                        "Unmount or update mergerfs pool '{s}' before releasing this loop attachment.",
                        .{entry.key_ptr.*},
                    ) catch null;
                    return error.LoopMounted;
                }
            }
        }
        var btrfs_use: BtrfsUse = .{
            .io = self.io,
            .device = device,
            .children_of = loop_name,
        };
        if (try btrfs_use.contains()) {
            blocker.* = std.fmt.allocPrint(
                scratch,
                "Unmount the Btrfs filesystem using this loop device before releasing its attachment.",
                .{},
            ) catch null;
            return error.LoopMounted;
        }
        try record.attachment.release();
        _ = self.loops.remove(id);
        self.allocator.free(record.image);
        self.saveLoopState();
    }

    fn checkDuplicateLoop(self: *Service, identity: loop.Identity) !void {
        var records = self.loops.valueIterator();
        while (records.next()) |record| {
            if (record.attachment.identity.eql(identity)) return error.DuplicateLoopImage;
        }
    }

    fn checkLoopMounts(self: *Service, scratch: std.mem.Allocator, id: LoopId, blocker: *?[]const u8) !void {
        var mounts_owned = self.owned.iterator();
        while (mounts_owned.next()) |entry| {
            if (entry.value_ptr.loop_id) |mounted| {
                if (std.mem.eql(u8, &id, &mounted)) {
                    blocker.* = std.fmt.allocPrint(
                        scratch,
                        "Unmount '{s}' ({s}/{s}) before releasing this loop attachment.",
                        .{ entry.key_ptr.*, self.root, entry.key_ptr.* },
                    ) catch null;
                    return error.LoopMounted;
                }
            }
        }
    }

    fn loopForDevice(self: *Service, device_name: []const u8) !?LoopId {
        var records = self.loops.iterator();
        while (records.next()) |record| {
            const attachment = record.value_ptr.attachment;
            var buffer: [loop.name_max]u8 = undefined;
            if (std.mem.eql(u8, device_name, loop.name(attachment.index, &buffer))) {
                try attachment.verify();
                return record.key_ptr.*;
            }
        }
        return null;
    }

    pub fn mount(
        self: *Service,
        allocator: std.mem.Allocator,
        options: types.MountOptions,
    ) !MountResult {
        try types.validateName(options.name);
        try types.validateName(options.fs_type);
        try types.validateName(options.device_name);
        const is_btrfs = std.mem.eql(u8, options.fs_type, "btrfs");
        if (options.subvolume_id) |id| {
            if (!is_btrfs or id == 0) return error.InvalidRequest;
        }

        if (!self.allowsFilesystem(options.fs_type) or
            std.mem.eql(u8, options.fs_type, "mergerfs")) return error.UnsupportedFilesystem;

        const source = try allocator.printSentinel(
            "/dev/{s}",
            .{options.device_name},
            0,
        );
        const target = try allocator.printSentinel(
            "{s}/{s}",
            .{ self.root, options.name },
            0,
        );
        const fs_type = try allocator.dupeSentinel(
            u8,
            options.fs_type,
            0,
        );

        const expected = try self.guard().expectedMount(target);
        if (expected) |member| {
            if (options.subvolume_id != null or
                (member.retired_disk_id != null and (!std.mem.eql(u8, options.fs_type, "ext4") or options.read_only)))
                return error.SnapraidProtected;
        }
        // Pin before probing the filesystem outside the storage mutex. The held
        // descriptor is compared with the selected device again under the lock.
        var pinned_source: ?linux.fd_t = null;
        defer if (pinned_source) |fd| {
            _ = linux.close(fd);
        };
        if (self.snapraid_targets.len != 0) {
            const node = try mounts.inspect(source);
            if (node.mode & linux.S.IFMT != linux.S.IFBLK) return error.NotBlockDevice;
            const major = node.rdev_major;
            const minor = node.rdev_minor;
            const parent = block.deviceName(self.io, major, minor, true) catch
                return error.SnapraidProtected;
            const fd = try block.openMember(source["/dev/".len..], major, minor);
            pinned_source = fd;
            try self.guard().verifyMount(self.io, expected, std.mem.sliceTo(&parent, 0), fd, major, minor);
        }
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.owned.contains(options.name)) return error.MountTargetInUse;
        var parent_buffer: [linux.PATH_MAX]u8 = undefined;
        const selected = try self.validateDevice(options, source, &parent_buffer);
        if (self.formatter) |formatter| {
            if (formatter.overlapsMount(options.device_name, selected.parent_name)) return error.FormatTargetBusy;
        }
        const loop_id = try self.loopForDevice(selected.parent_name orelse options.device_name);
        var pinned_path: [64]u8 = undefined;
        var uuid: [36]u8 = undefined;
        var btrfs_use: BtrfsUse = .{
            .io = self.io,
            .device = selected.device,
            .parent = selected.parent,
            .children_of = if (selected.parent == null) options.device_name else null,
        };
        if (try btrfs_use.contains()) return error.MountDeviceInUse;
        const mount_source = if (is_btrfs or pinned_source != null) src: {
            const fd = pinned_source orelse try block.openMember(
                source["/dev/".len..],
                selected.device.major,
                selected.device.minor,
            );
            pinned_source = fd;
            if (!std.meta.eql(selected.device, try blockIdentity(fd))) return error.MountDeviceChanged;
            if (is_btrfs) {
                uuid = try btrfs.standaloneUuid(fd);
                btrfs_use.uuid = &uuid;
                if (try btrfs_use.contains()) return error.MountDeviceInUse;
            }
            // Keep the source name resolvable for the lifetime of this owned mount.
            break :src try std.fmt.bufPrintSentinel(
                &pinned_path,
                "/proc/{d}/fd/{d}",
                .{ linux.getpid(), fd },
                0,
            );
        } else source;
        const existing = fstab.system.find(options.name, target) catch |err| switch (err) {
            error.Conflict => return error.MountFstabConflict,
            else => return err,
        };
        const already_persistent = existing != null;
        const is_persistent = already_persistent or options.persistent;
        if (loop_id != null and is_persistent) return error.PersistentLoopMount;
        const requested = if (is_persistent) try fstab.createEntry(.{
            .name = options.name,
            .source = source,
            .target = target,
            .fs_type = options.fs_type,
            .read_only = options.read_only,
            .subvolume_id = options.subvolume_id,
        }) else null;
        if (existing) |*entry| {
            const desired = &requested.?;
            if (entry.read_only != desired.read_only or entry.subvolume_id != desired.subvolume_id or
                !std.mem.eql(u8, fstab.text(&entry.source), fstab.text(&desired.source)) or
                !std.mem.eql(u8, fstab.text(&entry.fs_type), fstab.text(&desired.fs_type)))
                return error.MountFstabConflict;
        }
        // Reserve ownership storage before changing host state.
        const key = try self.allocator.dupe(u8, options.name);
        var registered = false;
        errdefer if (!registered) self.allocator.free(key);

        try self.owned.ensureUnusedCapacity(self.allocator, 1);
        const created_directory = try self.prepareMountTarget(target, true);

        mounts.mount(
            mount_source,
            target,
            fs_type,
            options.read_only,
            options.subvolume_id,
        ) catch |err| {
            if (created_directory) {
                std.Io.Dir.deleteDirAbsolute(self.io, target) catch |cleanup_error| {
                    std.log.warn("Mount directory cleanup failed: {s}", .{@errorName(cleanup_error)});
                };
            }

            return switch (err) {
                error.Busy => error.MountDeviceBusy,
                else => err,
            };
        };
        self.owned.putAssumeCapacity(key, .{ .loop_id = loop_id, .pinned_source = pinned_source });
        pinned_source = null;
        registered = true;

        const stat = try mounts.inspect(target);
        if ((stat.mode & linux.S.IFMT) != linux.S.IFDIR or
            stat.mnt_id == (try mounts.inspect(self.root)).mnt_id)
        {
            return error.MountResultChanged;
        }

        self.owned.getPtr(key).?.mount_id = stat.mnt_id;
        if (loop_id) |lid| {
            self.saveLoopMountState(options.name, stat.mnt_id, lid);
        }
        if (options.persistent) {
            fstab.system.add(&requested.?) catch |err| {
                std.log.err("Mounted, but fstab update failed: {s}", .{@errorName(err)});
                return error.MountedButPersistenceFailed;
            };
        }

        return .{
            .name = options.name,
            .device_path = source,
            .mount_path = target,
            .fs_type = options.fs_type,
            .read_only = options.read_only,
            .persistent = is_persistent,
        };
    }

    fn allowsFilesystem(self: *const Service, fs_type: []const u8) bool {
        for (self.allowed_filesystems) |fs| {
            if (std.mem.eql(u8, fs, fs_type)) return true;
        }
        return false;
    }

    pub fn mergerfsCapabilities(self: *const Service) MergerfsCapabilities {
        const executable = self.mergerfs_executable;
        return .{
            .allowed = self.allowsFilesystem("mergerfs"),
            .configured = executable != null and self.mergerfs_branches.len != 0,
            .helper_available = if (executable) |path| mergerfs_host.helperAvailable(path) else false,
            .fuse_available = mergerfs_host.fuseAvailable(),
            .mounted_branches_allowed = self.allow_mergerfs_mounted_branches,
        };
    }

    fn prepareMountTarget(self: *Service, target: [:0]const u8, allow_existing: bool) !bool {
        std.Io.Dir.createDirAbsolute(self.io, target, .default_dir) catch |err| switch (err) {
            error.PathAlreadyExists => {
                if (!allow_existing) return error.Conflict;
                const stat = try mounts.inspect(target);
                if (stat.mnt_id != (try mounts.inspect(self.root)).mnt_id)
                    return error.MountTargetInUse;
                if (stat.mode & linux.S.IFMT != linux.S.IFDIR)
                    return error.MountTargetNotDirectory;

                const dir = try std.Io.Dir.openDirAbsolute(self.io, target, .{
                    .iterate = true,
                    .follow_symlinks = false,
                });
                defer dir.close(self.io);
                var iterator = dir.iterate();
                if (try iterator.next(self.io) != null) return error.MountTargetNotEmpty;
                return false;
            },
            else => return err,
        };
        return true;
    }

    fn cleanupMountTarget(self: *const Service, target: [:0]const u8) void {
        std.Io.Dir.deleteDirAbsolute(self.io, target) catch |err| switch (err) {
            error.FileNotFound => {},
            else => std.log.warn("Mount directory cleanup failed: {s}", .{@errorName(err)}),
        };
    }

    fn resolveBranches(
        self: *const Service,
        scratch: std.mem.Allocator,
        target: []const u8,
        requested: []const types.MergerfsBranch,
        read_only: bool,
        boot_mounts: ?*BootMounts,
    ) !BranchSet {
        if (requested.len == 0 or requested.len > types.mergerfs_branch_limit)
            return error.InvalidRequest;
        var resolved: BranchSet = .{};
        errdefer resolved.close(self.allocator);
        for (requested) |branch| {
            try types.validateName(branch.id);
            const config = for (self.mergerfs_branches) |item| {
                if (std.mem.eql(u8, item.id, branch.id)) break item;
            } else return error.InvalidRequest;
            if (types.pathWithin(config.path, target) or types.pathWithin(target, config.path))
                return error.InvalidRequest;
            const pin = mergerfs_host.openTrusted(config.path, true) catch |err| switch (err) {
                error.FileNotFound => return error.FileNotFound,
                else => return error.InvalidMount,
            };
            errdefer pin.close();
            try self.guard().checkBranch(config.path, pin.stat);
            for (resolved.items()) |prior| {
                if (mergerfs_host.sameInode(pin.stat, prior.pin.stat) or
                    types.pathWithin(prior.path, config.path) or
                    types.pathWithin(config.path, prior.path)) return error.InvalidRequest;
            }
            const origin = (try mount_inventory.mountInfo(scratch, self.io, pin.stat.mnt_id)) orelse
                return error.Conflict;
            defer origin.deinit(scratch);
            if (std.mem.eql(u8, origin.fs_type, "fuse.mergerfs") or
                try mount_inventory.hasMergerfsBelow(self.io, config.path)) return error.InvalidMount;
            if (config.mountpoint) |mountpoint| {
                if (!std.mem.eql(u8, origin.mount_path, mountpoint)) return error.Conflict;
            } else if (!std.mem.eql(u8, origin.mount_path, "/") or
                types.pathWithin(config.path, self.root))
            {
                return error.InvalidMount;
            }
            if (!read_only and branch.mode != .RO and origin.read_only) return error.ReadOnly;

            if (boot_mounts) |mounts_at_boot| {
                if (!config.boot_stable or types.pathWithin(config.path, self.root))
                    return error.MergerfsPersistenceUnsupported;
                if (config.mountpoint) |mountpoint| {
                    if (!try matchesBootBacking(scratch, mountpoint, origin, pin.stat))
                        return error.MergerfsPersistenceUnsupported;
                    mounts_at_boot.add(mountpoint);
                }
            }

            resolved.entries[resolved.count] = .{
                .path = config.path,
                .mode = branch.mode,
                .pin = pin,
            };
            resolved.count += 1;
        }
        return resolved;
    }

    fn protectSelectedBranch(self: *Service, path: []const u8, mount_id: u64) !void {
        const managed = managed: {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            if (!types.pathWithin(path, self.root) or path.len <= self.root.len + 1)
                break :managed false;
            const name = path[self.root.len + 1 ..];
            const record = self.owned.get(name) orelse break :managed false;
            break :managed record.mount_id == mount_id and record.pool == null;
        };
        if (managed) return self.protectStoragePaths(path);
        return self.protectExternalPath(path);
    }

    fn selectedBranchReadOnly(
        self: *Service,
        scratch: std.mem.Allocator,
        path: []const u8,
        pin: mergerfs_host.PinnedPath,
    ) !bool {
        const backing = (try mount_inventory.mergerfsBacking(
            scratch,
            self.io,
            path,
            pin.stat.mnt_id,
        )) orelse return error.InvalidMount;
        if (!self.allowsFilesystem(backing.fs_type)) return error.UnsupportedFilesystem;
        try self.protectSelectedBranch(path, pin.stat.mnt_id);
        try self.guard().checkBranch(path, pin.stat);
        return backing.read_only;
    }

    pub fn mountRef(self: *const Service, buffer: *[MergerfsCandidate.ref_size]u8, id: u64) []const u8 {
        return std.fmt.bufPrint(buffer, "{s}:{d}", .{ &self.mergerfs_session, id }) catch unreachable;
    }

    pub fn mergerfsCandidate(
        self: *Service,
        scratch: std.mem.Allocator,
        item: mount_inventory.Mount,
        buffer: *[MergerfsCandidate.ref_size]u8,
    ) !?MergerfsCandidate {
        if (!self.allow_mergerfs_mounted_branches or !item.filesystem_root or
            !mount_inventory.isMergerfsBackingType(item.fs_type) or
            !self.allowsFilesystem(item.fs_type)) return null;
        types.validateMergerfsPath(item.mount_point) catch return null;
        const pin = mergerfs_host.openTrusted(item.mount_point, true) catch return null;
        defer pin.close();
        if (item.mount_id != pin.stat.mnt_id) return null;
        const id = pin.uniqueMountId() orelse return null;
        const read_only = self.selectedBranchReadOnly(scratch, item.mount_point, pin) catch |err|
            switch (err) {
                error.OutOfMemory => return err,
                else => return null,
            };
        return .{ .mount_ref = self.mountRef(buffer, id), .read_only = read_only };
    }

    fn resolveMountedBranches(
        self: *Service,
        scratch: std.mem.Allocator,
        target: []const u8,
        requested: []const types.MergerfsMountedBranch,
        read_only: bool,
    ) !BranchSet {
        var resolved: BranchSet = .{};
        errdefer resolved.close(self.allocator);
        for (requested) |branch| {
            const path = branch.mount_path;
            if (pathOverlaps(path, target)) return error.InvalidRequest;
            const pin = mergerfs_host.openTrusted(path, true) catch return error.MergerfsBranchChanged;
            errdefer pin.close();
            const id = pin.uniqueMountId() orelse return error.MergerfsBranchChanged;
            var buffer: [MergerfsCandidate.ref_size]u8 = undefined;
            if (!std.mem.eql(u8, branch.mount_ref, self.mountRef(&buffer, id)))
                return error.MergerfsBranchChanged;
            for (resolved.items()) |prior| {
                if (mergerfs_host.sameInode(pin.stat, prior.pin.stat) or
                    pathOverlaps(path, prior.path)) return error.InvalidRequest;
            }
            if (try self.selectedBranchReadOnly(scratch, path, pin)) {
                if (!read_only and branch.mode != .RO) return error.ReadOnly;
            }
            resolved.entries[resolved.count] = .{
                .path = try self.allocator.dupeSentinel(u8, path, 0),
                .mode = branch.mode,
                .pin = pin,
                .owns_path = true,
            };
            resolved.count += 1;
        }
        return resolved;
    }

    fn matchesBootBacking(
        allocator: std.mem.Allocator,
        target: []const u8,
        origin: mount_inventory.MountInfo,
        stat: linux.Statx,
    ) !bool {
        if (!mergerfs_host.systemdAvailable() or !std.mem.eql(u8, origin.root_path, "/") or
            (!std.mem.eql(u8, origin.fs_type, "ext4") and !std.mem.eql(u8, origin.fs_type, "xfs")) or
            !std.mem.startsWith(u8, origin.source, "/dev/")) return false;
        const source = try allocator.dupeSentinel(u8, origin.source, 0);
        defer allocator.free(source);
        var device: linux.Statx = undefined;
        if (linux.errno(linux.statx(linux.AT.FDCWD, source, 0, .{ .TYPE = true }, &device)) != .SUCCESS or
            !device.mask.TYPE or device.mode & linux.S.IFMT != linux.S.IFBLK or
            device.rdev_major != stat.dev_major or device.rdev_minor != stat.dev_minor) return false;
        return fstab.system.hasBootMount(target, origin.source, origin.fs_type);
    }

    pub fn mountMergerfs(
        self: *Service,
        allocator: std.mem.Allocator,
        options: types.MergerfsMountOptions,
    ) !MergerfsMountResult {
        try types.validateName(options.name);
        const count = switch (options.branches) {
            .configured => |branches| branches.len,
            .mounted => |branches| branches.len,
        };
        if (count == 0 or count > types.mergerfs_branch_limit) return error.InvalidRequest;
        if (options.create_policy) |policy| {
            if (!mergerfs.validPolicy(policy)) return error.InvalidRequest;
        }
        const executable = self.mergerfs_executable;
        const available = if (executable) |path|
            mergerfs_host.helperAvailable(path) and mergerfs_host.fuseAvailable()
        else
            false;
        switch (options.branches) {
            .configured => {
                if (!self.allowsFilesystem("mergerfs")) return error.UnsupportedFilesystem;
                if (self.mergerfs_branches.len == 0 or !available) return error.MergerfsUnavailable;
            },
            .mounted => {
                if (!self.allow_mergerfs_mounted_branches) return error.UnsupportedFilesystem;
                if (options.persistent) return error.MergerfsPersistenceUnsupported;
            },
        }

        const root = try mergerfs_host.openTrusted(self.root, true);
        defer root.close();
        if (root.stat.mode & 0o022 != 0) return error.InvalidMount;
        const target = try allocator.printSentinel("{s}/{s}", .{ self.root, options.name }, 0);
        try self.guard().checkPath(target);
        var branches: BranchSet = .{};
        defer branches.close(self.allocator);
        if (options.branches == .mounted) {
            branches = try self.resolveMountedBranches(
                allocator,
                target,
                options.branches.mounted,
                options.read_only,
            );
            if (!available) return error.MergerfsUnavailable;
        }
        const existing = try fstab.system.find(options.name, target);
        const persistent = options.persistent or existing != null;
        var boot_mounts: BootMounts = .{};
        if (options.branches == .configured) {
            branches = try self.resolveBranches(
                allocator,
                target,
                options.branches.configured,
                options.read_only,
                if (persistent) &boot_mounts else null,
            );
        } else if (persistent) {
            return error.MergerfsPersistenceUnsupported;
        }
        var wire_buffer: [Pool.wire_size]u8 = undefined;
        const wire = try branches.render(&wire_buffer);
        const requested = if (persistent) try fstab.createEntry(.{
            .name = options.name,
            .source = wire,
            .target = target,
            .fs_type = "mergerfs",
            .read_only = options.read_only,
            .create_policy = options.create_policy,
            .branch_mounts = boot_mounts.items(),
        }) else null;
        if (existing) |*entry| {
            if (!entry.equivalent(&requested.?)) return error.Conflict;
        }
        var random: [16]u8 = undefined;
        try self.io.randomSecure(&random);
        const pool, const created = reserved: {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            if (self.owned.contains(options.name)) return error.Conflict;
            const current_entry = try fstab.system.find(options.name, target);
            if ((current_entry == null) != (existing == null)) return error.Conflict;
            if (current_entry) |*entry| {
                if (!entry.equivalent(&existing.?)) return error.Conflict;
            }
            const key = try self.allocator.dupe(u8, options.name);
            errdefer self.allocator.free(key);
            try self.owned.ensureUnusedCapacity(self.allocator, 1);
            const slot = try self.allocator.create(Pool);
            errdefer self.allocator.destroy(slot);
            const created = try self.prepareMountTarget(target, existing != null);
            errdefer if (created) self.cleanupMountTarget(target);
            const target_pin = try mergerfs_host.openTrusted(target, true);
            errdefer target_pin.close();
            if (target_pin.stat.mnt_id != root.stat.mnt_id) return error.Conflict;
            slot.* = .{
                .source = Pool.source_prefix.* ++ std.fmt.bytesToHex(random, .lower),
                .target_pin = target_pin,
                .branches = branches,
                .read_only = options.read_only,
            };
            branches.count = 0;
            self.owned.putAssumeCapacity(key, .{ .pool = slot });
            break :reserved .{ slot, created };
        };

        const live = self.startPool(allocator, target, pool, executable.?, wire, options.create_policy) catch |err| {
            const removed = self.rollbackPool(target, pool);
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            if (!removed) {
                pool.busy = false;
                return error.MergerfsUncertain;
            }
            if (created) self.cleanupMountTarget(target);
            self.forget(options.name);
            return err;
        };
        defer self.finishPool(pool);
        {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            self.owned.getPtr(options.name).?.mount_id = live.id;
        }
        errdefer live.info.deinit(allocator);
        if (options.persistent and existing == null) {
            fstab.system.add(&requested.?) catch |err| {
                std.log.err("Mounted mergerfs, but fstab update failed: {s}", .{@errorName(err)});
                return error.MountedButPersistenceFailed;
            };
        }
        return .{
            .name = options.name,
            .mount_path = target,
            .read_only = options.read_only,
            .persistent = persistent,
            .mergerfs_info = live.info,
        };
    }

    fn startPool(
        self: *Service,
        allocator: std.mem.Allocator,
        target: [:0]const u8,
        pool: *const Pool,
        executable: [:0]const u8,
        wire: []const u8,
        create_policy: ?[]const u8,
    ) !struct { id: u64, info: mergerfs.Info } {
        try pool.branches.revalidate();
        try mergerfs_host.launch(allocator, self.io, .{
            .executable = executable,
            .target = target,
            .branches = wire,
            .source = &pool.source,
            .read_only = pool.read_only,
            .create_policy = create_policy,
        });
        const id = (try mount_inventory.mergerfsMountId(self.io, target, &pool.source)) orelse
            return error.InvalidMount;
        const control = try self.poolControl(allocator, target, pool, id);
        defer control.close();
        const info = control.read(allocator) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => return error.InvalidMount,
        };
        errdefer info.deinit(allocator);
        if (!pool.branches.matches(info)) return error.InvalidMount;
        if (create_policy) |policy| {
            if (!std.mem.eql(u8, policy, info.create_policy)) return error.InvalidMount;
        }
        try pool.branches.revalidate();
        try self.verifyPoolVisible(target, pool, id);
        return .{ .id = id, .info = info };
    }

    fn poolControl(
        self: *const Service,
        scratch: std.mem.Allocator,
        target: [:0]const u8,
        pool: *const Pool,
        id: u64,
    ) !mergerfs.Control {
        const fd = mount_inventory.openVerifiedMount(target, id) catch return error.Conflict;
        defer _ = linux.close(fd);
        if (!try mount_inventory.matchesMergerfsMount(
            scratch,
            self.io,
            target,
            id,
            pool.read_only,
            &pool.source,
        )) return error.Conflict;
        return mergerfs.Control.open(fd, id) catch return error.InvalidMount;
    }

    fn verifyPoolVisible(self: *const Service, target: [:0]const u8, pool: *const Pool, id: u64) !void {
        const fd = mount_inventory.openVerifiedMount(target, id) catch return error.Conflict;
        defer _ = linux.close(fd);
        // A mount ID can be reused after unmount; check the launch nonce while the FD pins it.
        if ((try mount_inventory.mergerfsMountId(self.io, target, &pool.source)) != id)
            return error.Conflict;
    }

    fn poolTargetIsUncovered(target: [:0]const u8, pool: *const Pool) bool {
        const current = mergerfs_host.openTrusted(target, true) catch |err|
            return err == error.FileNotFound;
        defer current.close();
        return current.stat.mnt_id == pool.target_pin.stat.mnt_id and
            mergerfs_host.sameInode(current.stat, pool.target_pin.stat);
    }

    fn rollbackPool(self: *Service, target: [:0]const u8, pool: *const Pool) bool {
        const result = mount_inventory.mergerfsMountId(self.io, target, &pool.source) catch return false;
        if (result) |id| {
            self.verifyPoolVisible(target, pool, id) catch return false;
            mounts.unmount(target) catch return false;
        }
        return poolTargetIsUncovered(target, pool);
    }

    fn finishPool(self: *Service, pool: *Pool) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        pool.busy = false;
    }

    fn transferBranches(self: *Service, pool: *Pool, applied: bool) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (applied) {
            pool.branches.close(self.allocator);
            pool.branches = pool.pending_branches.?;
        } else {
            pool.pending_branches.?.close(self.allocator);
        }
        pool.pending_branches = null;
    }

    pub fn updateMergerfs(
        self: *Service,
        allocator: std.mem.Allocator,
        name: []const u8,
        update: types.MergerfsUpdate,
    ) !mergerfs.Info {
        try types.validateName(name);
        switch (update) {
            .branches => |branches| if (branches.len == 0 or branches.len > types.mergerfs_branch_limit)
                return error.InvalidRequest,
            .create_policy => |policy| if (!mergerfs.validPolicy(policy)) return error.InvalidRequest,
        }
        const target = try allocator.printSentinel("{s}/{s}", .{ self.root, name }, 0);
        try self.guard().checkPath(target);
        const claim: struct { ?*Pool, u64 } = claimed: {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            const record = self.owned.get(name) orelse break :claimed .{ null, 0 };
            const pool = record.pool orelse return error.Conflict;
            if (pool.busy) return error.Conflict;
            const id = record.mount_id orelse return error.Conflict;
            if (pool.read_only) return error.MergerfsReadOnly;
            pool.busy = true;
            break :claimed .{ pool, id };
        };
        const maybe_pool, const id = claim;
        const claimed_pool = maybe_pool orelse {
            _ = mounts.inspect(target) catch |err| switch (err) {
                error.FileNotFound => return err,
                else => return error.Conflict,
            };
            return error.Conflict;
        };
        defer self.finishPool(claimed_pool);

        var proposed: BranchSet = .{};
        defer proposed.close(self.allocator);
        if (update == .branches) {
            proposed = try self.resolveBranches(allocator, target, update.branches, false, null);
        }
        return self.applyPoolUpdate(allocator, target, claimed_pool, id, update, &proposed);
    }

    fn applyPoolUpdate(
        self: *Service,
        allocator: std.mem.Allocator,
        target: [:0]const u8,
        pool: *Pool,
        id: u64,
        update: types.MergerfsUpdate,
        proposed: *BranchSet,
    ) !mergerfs.Info {
        const control = try self.poolControl(allocator, target, pool, id);
        defer control.close();
        if (pool.pending_branches) |*pending| {
            const current = control.read(allocator) catch return error.MergerfsUncertain;
            defer current.deinit(allocator);
            if (pending.matches(current)) {
                self.transferBranches(pool, true);
            } else if (pool.branches.matches(current)) {
                self.transferBranches(pool, false);
            } else return error.MergerfsUncertain;
        }
        switch (update) {
            .branches => {
                var buffer: [Pool.wire_size]u8 = undefined;
                const wire = try proposed.render(&buffer);
                try proposed.revalidate();
                {
                    self.mutex.lockUncancelable(self.io);
                    defer self.mutex.unlock(self.io);
                    pool.pending_branches = proposed.*;
                    proposed.count = 0;
                }
                control.setBranches(wire) catch |err| {
                    const mapped = poolWriteError(err);
                    if (mapped != error.MergerfsUncertain) self.transferBranches(pool, false);
                    return mapped;
                };
            },
            .create_policy => |policy| control.setPolicy(policy) catch |err| return poolWriteError(err),
        }

        const info = control.read(allocator) catch return error.MergerfsUncertain;
        errdefer info.deinit(allocator);
        self.verifyPoolVisible(target, pool, id) catch return error.MergerfsUncertain;
        switch (update) {
            .branches => {
                if (!pool.pending_branches.?.matches(info)) return error.MergerfsUncertain;
                pool.pending_branches.?.revalidate() catch return error.MergerfsUncertain;
                self.transferBranches(pool, true);
            },
            .create_policy => |policy| {
                if (!std.mem.eql(u8, policy, info.create_policy)) return error.MergerfsUncertain;
            },
        }
        return info;
    }

    fn unmountPool(
        self: *Service,
        target: [:0]const u8,
        name: []const u8,
        pool: *Pool,
        remove_persistent: bool,
    ) !void {
        var forgotten = false;
        defer if (!forgotten) self.finishPool(pool);
        const persistent = try fstab.system.find(name, target);
        const present = try mount_inventory.mergerfsMountId(self.io, target, &pool.source);
        if (present) |id| {
            try self.verifyPoolVisible(target, pool, id);
            try mounts.unmount(target);
        } else if (!poolTargetIsUncovered(target, pool)) return error.Conflict;

        const removed = if (remove_persistent and persistent != null)
            self.removePersistent(&persistent.?)
        else {};
        if (removed) |_| {
            if ((persistent == null or remove_persistent) and poolTargetIsUncovered(target, pool)) {
                self.cleanupMountTarget(target);
            }
        } else |_| {}
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.forget(name);
        forgotten = true;
        return removed;
    }

    fn checkBranchUnmount(self: *const Service, path: [:0]const u8, mount_id: ?u64) !void {
        var records = self.owned.valueIterator();
        while (records.next()) |record| {
            if (record.pool) |pool| {
                if (pool.branches.dependsOn(path, mount_id)) return error.MergerfsBranchInUse;
                if (pool.pending_branches) |*branches| {
                    if (branches.dependsOn(path, mount_id)) return error.MergerfsBranchInUse;
                }
            }
        }
        // Branch directories in a request are already held open, including before reservation.
    }

    fn protectExternalPath(self: *const Service, path: []const u8) !void {
        try external_mounts.validatePath(path);
        if (external_mounts.isSystemPath(path) or types.pathWithin(self.root, path))
            return error.ExternalMountProtected;
        return self.protectStoragePaths(path);
    }

    fn protectStoragePaths(self: *const Service, path: []const u8) !void {
        if (pathOverlaps(path, self.config_path)) return error.ExternalMountProtected;
        for (self.external_protected_paths) |maybe| {
            if (maybe) |protected| {
                if (pathOverlaps(path, protected)) return error.ExternalMountProtected;
            }
        }
        for (self.snapraid_slots) |slot| {
            if (pathOverlaps(path, slot.config_path)) return error.SnapraidProtected;
        }
        try self.guard().checkPath(path);
    }

    fn pathOverlaps(a: []const u8, b: []const u8) bool {
        return types.pathWithin(a, b) or types.pathWithin(b, a);
    }

    fn protectExternalDevice(self: *const Service, major: u32, minor: u32) !void {
        if (self.snapraid_targets.len == 0) return;
        const parent = block.deviceName(self.io, major, minor, true) catch return error.SnapraidProtected;
        if (block.reservedDisk(self.io, std.mem.sliceTo(&parent, 0), .{ .targets = self.snapraid_targets }) catch
            return error.SnapraidProtected) return error.SnapraidProtected;
        for (self.snapraid_targets) |target| {
            if (try block.uuidDevice(target)) |device| {
                if (device.rdev_major == major and device.rdev_minor == minor) return error.SnapraidProtected;
            }
        }
    }

    fn checkExternalBtrfsMember(self: *const Service, _: []const u8, device: btrfs.Device) !void {
        try self.protectExternalDevice(device.major, device.minor);
    }

    pub const ExternalTarget = struct {
        mount_path: []const u8,
        status: enum { mounted, occupied, protected, missing_entry, missing_directory, source_unavailable, unsupported, unavailable, ready },
        source: ?[]const u8 = null,
        fs_type: ?[]const u8 = null,
        read_only: ?bool = null,
        revision: ?[64]u8 = null,
    };

    pub fn describeExternalTarget(
        self: *const Service,
        scratch: std.mem.Allocator,
        path: [:0]const u8,
        observed: []const mount_inventory.Mount,
        known_filesystems: filesystems.Listing,
    ) !ExternalTarget {
        var item: ExternalTarget = .{ .mount_path = path, .status = .protected };
        self.protectExternalPath(path) catch return item;
        if (types.pathWithin(path, self.root)) return item;
        for (observed) |mount_item| {
            if (std.mem.eql(u8, mount_item.mount_point, path)) {
                item.status = .mounted;
                return item;
            }
        }
        for (observed) |mount_item| {
            if (types.pathWithin(mount_item.mount_point, path)) {
                item.status = .occupied;
                return item;
            }
        }

        var entry: fstab.ExternalMount = undefined;
        fstab.system.readExternal(path, &entry) catch |err| {
            item.status = switch (err) {
                error.FileNotFound => .missing_entry,
                error.DeviceNotFound => .source_unavailable,
                error.Conflict, error.UnsupportedFilesystem => .unsupported,
                else => .unavailable,
            };
            return item;
        };
        const fs_type = fstab.text(&entry.fs_type);
        item.fs_type = try scratch.dupe(u8, fs_type);
        item.source = try scratch.dupe(u8, fstab.text(&entry.source));
        item.read_only = entry.flags & linux.MS.RDONLY != 0;
        if (!self.allowsFilesystem(fs_type) or !known_filesystems.isBlockType(fs_type)) {
            item.status = .unsupported;
            return item;
        }
        const fd = external_mounts.openDirectory(path) catch |err| {
            item.status = if (err == error.FileNotFound) .missing_directory else .unavailable;
            return item;
        };
        _ = linux.close(fd);
        const source = externalSource(scratch, self.io, &entry) catch {
            item.status = .source_unavailable;
            return item;
        };
        self.protectExternalDevice(source.rdev_major, source.rdev_minor) catch {
            item.status = .protected;
            return item;
        };
        item.revision = entry.revision();
        item.status = .ready;
        return item;
    }

    pub fn externalUnmountAvailable(self: *Service, item: mount_inventory.Mount) bool {
        const id = item.mount_id orelse return false;
        self.protectExternalPath(item.mount_point) catch return false;
        var buffer: [linux.PATH_MAX]u8 = undefined;
        const target = external_mounts.Target.open(item.mount_point, &buffer) catch return false;
        defer target.close();
        const stat = target.inspect() catch return false;
        if (stat.mnt_id != id) return false;

        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.checkExternalUnmount(item.mount_point, target, stat, item.fs_type) catch return false;
        return true;
    }

    pub fn unmountExternal(self: *Service, scratch: std.mem.Allocator, path: [:0]const u8, expected_id: u64) !void {
        if (expected_id == 0) return error.InvalidRequest;
        try self.protectExternalPath(path);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        var buffer: [linux.PATH_MAX]u8 = undefined;
        const target = try external_mounts.Target.open(path, &buffer);
        defer target.close();
        const stat = try target.inspect();
        if (stat.mnt_id != expected_id) return error.Conflict;

        const info = (try mount_inventory.mountInfo(scratch, self.io, expected_id)) orelse return error.Conflict;
        defer info.deinit(scratch);
        if (!std.mem.eql(u8, info.mount_path, path)) return error.Conflict;
        if (!try filesystems.requiresDevice(self.io, info.fs_type)) return error.UnsupportedFilesystem;
        try self.checkExternalUnmount(path, target, stat, info.fs_type);
        if ((try target.inspect()).mnt_id != expected_id) return error.Conflict;
        try mounts.unmount(target.path);
    }

    // The caller holds the service mutex and has verified a visible block-filesystem mount.
    fn checkExternalUnmount(
        self: *const Service,
        path: [:0]const u8,
        target: external_mounts.Target,
        stat: linux.Statx,
        fs_type: []const u8,
    ) !void {
        if (types.pathWithin(path, self.root)) {
            const name = path[self.root.len + 1 ..];
            if (self.owned.get(name)) |record| {
                if (record.mount_id == null or record.mount_id.? == stat.mnt_id) return error.ExternalMountProtected;
            }
        }
        try self.checkBranchUnmount(path, stat.mnt_id);
        try self.guard().checkBranch(path, stat);
        if (std.mem.eql(u8, fs_type, "btrfs")) {
            if (self.snapraid_targets.len != 0) {
                const fs = mount_inventory.btrfsFilesystem(target.path, stat.mnt_id) catch return error.Conflict;
                const count = try btrfs.readMembers(self.io, &fs.uuid, @as(*const Service, self), checkExternalBtrfsMember);
                if (count != fs.device_count) return error.SnapraidProtected;
            }
        } else {
            // The mounted superblock's device identity, not its display source, is authoritative.
            _ = block.deviceName(self.io, stat.dev_major, stat.dev_minor, false) catch return error.NotBlockDevice;
            try self.protectExternalDevice(stat.dev_major, stat.dev_minor);
        }
    }

    fn externalSource(scratch: std.mem.Allocator, io: std.Io, entry: *const fstab.ExternalMount) !linux.Statx {
        const resolved_source = try std.Io.Dir.realPathFileAbsoluteAlloc(io, fstab.text(&entry.source), scratch);
        defer scratch.free(resolved_source);
        const stat = try mounts.inspect(resolved_source);
        if (stat.mode & linux.S.IFMT != linux.S.IFBLK or stat.rdev_major == 7) return error.NotBlockDevice;
        return stat;
    }

    pub fn mountExternal(self: *Service, scratch: std.mem.Allocator, path: [:0]const u8, revision: ?[]const u8) !void {
        try self.protectExternalPath(path);
        if (types.pathWithin(path, self.root)) return error.ExternalMountProtected;
        for (self.external_fstab_mounts) |allowed| {
            if (std.mem.eql(u8, path, allowed)) break;
        } else return error.ExternalMountProtected;

        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        var entry: fstab.ExternalMount = undefined;
        try fstab.system.readExternal(path, &entry);
        if (revision) |expected| {
            if (!std.mem.eql(u8, expected, &entry.revision())) return error.ExternalFstabChanged;
        }
        const fs_type = entry.fs_type[0..fstab.text(&entry.fs_type).len :0];
        if (!self.allowsFilesystem(fs_type) or !try filesystems.requiresDevice(self.io, fs_type))
            return error.UnsupportedFilesystem;
        const source_stat = try externalSource(scratch, self.io, &entry);
        const kernel_name = try block.deviceName(self.io, source_stat.rdev_major, source_stat.rdev_minor, false);
        const name = std.mem.sliceTo(&kernel_name, 0);
        const source = try scratch.printSentinel("/dev/{s}", .{name}, 0);
        var parent_buffer: [linux.PATH_MAX]u8 = undefined;
        const selected = try self.validateDevice(.{
            .name = name,
            .device_name = name,
            .fs_type = fs_type,
            .read_only = entry.flags & linux.MS.RDONLY != 0,
        }, source, &parent_buffer);
        if (selected.device.major != source_stat.rdev_major or selected.device.minor != source_stat.rdev_minor)
            return error.Conflict;
        if (self.formatter) |formatter| {
            if (formatter.overlapsMount(name, selected.parent_name)) return error.FormatTargetBusy;
        }
        try self.protectExternalDevice(selected.device.major, selected.device.minor);

        const fd = try block.openMember(name, selected.device.major, selected.device.minor);
        defer _ = linux.close(fd);
        if (!std.meta.eql(selected.device, try blockIdentity(fd))) return error.Conflict;
        var active: BtrfsUse = .{
            .io = self.io,
            .device = selected.device,
            .parent = selected.parent,
            .children_of = if (selected.parent == null) name else null,
        };
        var uuid: [36]u8 = undefined;
        if (std.mem.eql(u8, fs_type, "btrfs")) {
            uuid = try btrfs.standaloneUuid(fd);
            active.uuid = &uuid;
        }
        if (try active.contains()) return error.Conflict;

        // Open the existing directory itself for mount(2); never create or traverse symlinks.
        if (try mount_inventory.hasMountAtOrBelow(scratch, self.io, path)) return error.Conflict;
        const destination = try external_mounts.openDirectory(path);
        defer _ = linux.close(destination);
        if (try mount_inventory.hasMountAtOrBelow(scratch, self.io, path)) return error.Conflict;
        var target_buffer: [64]u8 = undefined;
        const target = try std.fmt.bufPrintSentinel(&target_buffer, "/proc/self/fd/{d}", .{destination}, 0);
        const data = entry.data[0..fstab.text(&entry.data).len :0];
        try mounts.mountWithOptions(source, target, fs_type, entry.flags, data);
    }

    pub fn unmount(
        self: *Service,
        scratch: std.mem.Allocator,
        name: []const u8,
        remove_persistent: bool,
    ) !void {
        try types.validateName(name);
        const target = try scratch.printSentinel("{s}/{s}", .{ self.root, name }, 0);
        try self.guard().checkPath(target);
        self.mutex.lockUncancelable(self.io);
        if (self.owned.get(name)) |record| {
            if (record.pool) |pool| {
                const busy = pool.busy;
                if (!busy) pool.busy = true;
                self.mutex.unlock(self.io);
                if (busy) return error.Conflict;
                return self.unmountPool(target, name, pool, remove_persistent);
            }
        }
        defer self.mutex.unlock(self.io);

        try self.checkBranchUnmount(target, null);
        const persistent = try fstab.system.find(name, target);
        const current = mounts.inspect(target) catch |err| switch (err) {
            error.FileNotFound => {
                if (persistent == null and !self.owned.contains(name)) {
                    return error.FileNotFound;
                }
                self.forget(name);
                if (remove_persistent) {
                    if (persistent) |*entry| try self.removePersistent(entry);
                }
                return;
            },
            else => return err,
        };
        if ((current.mode & linux.S.IFMT) != linux.S.IFDIR) return error.Conflict;
        const is_mounted = current.mnt_id != (try mounts.inspect(self.root)).mnt_id;
        if (is_mounted) {
            try self.checkBranchUnmount(target, current.mnt_id);
            if (self.owned.get(name)) |record| {
                const mount_id = record.mount_id orelse return error.Conflict;
                if (current.mnt_id != mount_id) return error.Conflict;
            } else {
                return error.Conflict;
            }
            try mounts.unmount(target);
            self.forget(name);
        } else {
            if (persistent == null) return error.Conflict;
            self.forget(name);
        }

        if (remove_persistent) {
            if (persistent) |*entry| try self.removePersistent(entry);
        }
        if (persistent != null and !remove_persistent) return;
        std.Io.Dir.deleteDirAbsolute(self.io, target) catch |err| {
            std.log.warn("Unmount directory cleanup failed: {s}", .{@errorName(err)});
        };
    }

    fn removePersistent(_: *Service, entry: *const fstab.Entry) !void {
        fstab.system.remove(entry) catch |err| {
            std.log.err("Unmounted, but fstab removal failed: {s}", .{@errorName(err)});
            return error.UnmountedButPersistenceFailed;
        };
    }

    fn forget(self: *Service, name: []const u8) void {
        if (self.owned.fetchRemove(name)) |entry| {
            entry.value.closeSource(self.allocator);
            self.allocator.free(entry.key);
        }
        self.removeLoopMountState(name);
    }

    const loop_state_filename = ".hivedenz-loops.json";
    const loop_state_tmp_filename = ".hivedenz-loops.json.tmp";

    const PersistedLoop = struct {
        id: []const u8,
        image: []const u8,
        read_only: bool,
    };

    const PersistedLoops = struct {
        items: []const PersistedLoop,
    };

    fn parseLoopId(text: []const u8) ?LoopId {
        if (text.len != @sizeOf(LoopId)) return null;
        for (text) |byte| {
            if (!((byte >= '0' and byte <= '9') or (byte >= 'a' and byte <= 'f'))) return null;
        }
        return text[0..@sizeOf(LoopId)].*;
    }

    fn saveLoopState(self: *Service) void {
        const root = self.loop_root orelse return;
        var dir = loop.openIterableRoot(root) catch |err| {
            std.log.warn("Unable to open loop_image_root for state update: {s}", .{@errorName(err)});
            return;
        };
        defer dir.close(self.io);

        if (self.loops.count() == 0) {
            dir.deleteFile(self.io, loop_state_filename) catch |err| switch (err) {
                error.FileNotFound => {},
                else => std.log.warn("Unable to remove loop state file: {s}", .{@errorName(err)}),
            };
            return;
        }

        const items = self.allocator.alloc(PersistedLoop, self.loops.count()) catch return;
        defer self.allocator.free(items);
        var count: usize = 0;
        var it = self.loops.iterator();
        while (it.next()) |entry| {
            items[count] = .{
                .id = entry.key_ptr,
                .image = entry.value_ptr.image,
                .read_only = entry.value_ptr.attachment.read_only,
            };
            count += 1;
        }

        const file = dir.createFile(self.io, loop_state_tmp_filename, .{ .truncate = true }) catch |err| {
            std.log.warn("Unable to stage loop state: {s}", .{@errorName(err)});
            return;
        };
        var closed = false;
        defer if (!closed) file.close(self.io);

        var payload: std.Io.Writer.Allocating = .init(self.allocator);
        defer payload.deinit();
        var json: std.json.Stringify = .{ .writer = &payload.writer };
        json.write(PersistedLoops{ .items = items[0..count] }) catch return;
        file.writeStreamingAll(self.io, payload.written()) catch |err| {
            std.log.warn("Unable to write loop state: {s}", .{@errorName(err)});
            return;
        };
        file.close(self.io);
        closed = true;
        dir.rename(loop_state_tmp_filename, dir, loop_state_filename, self.io) catch |err| {
            std.log.warn("Unable to commit loop state: {s}", .{@errorName(err)});
            dir.deleteFile(self.io, loop_state_tmp_filename) catch {};
        };
    }

    fn restoreLoops(self: *Service) void {
        const root = self.loop_root orelse return;
        var dir = loop.openIterableRoot(root) catch |err| {
            std.log.warn("Unable to open loop_image_root for restore: {s}", .{@errorName(err)});
            return;
        };
        defer dir.close(self.io);

        const bytes = dir.readFileAlloc(self.io, loop_state_filename, self.allocator, .limited(256 * 1024)) catch |err| switch (err) {
            error.FileNotFound => return,
            else => {
                std.log.warn("Unable to read loop state: {s}", .{@errorName(err)});
                return;
            },
        };
        defer self.allocator.free(bytes);

        const parsed = std.json.parseFromSlice(PersistedLoops, self.allocator, bytes, .{
            .ignore_unknown_fields = true,
        }) catch |err| {
            std.log.warn("Unable to parse loop state: {s}", .{@errorName(err)});
            return;
        };
        defer parsed.deinit();

        var pruned = false;
        for (parsed.value.items) |item| {
            const id = parseLoopId(item.id) orelse {
                std.log.warn("Skipping persisted loop with invalid ID", .{});
                pruned = true;
                continue;
            };
            loop.validateImageName(item.image) catch {
                std.log.warn("Skipping persisted loop with invalid image name '{s}'", .{item.image});
                pruned = true;
                continue;
            };
            if (self.loops.contains(id)) {
                pruned = true;
                continue;
            }

            const stored_name = self.allocator.dupeSentinel(u8, item.image, 0) catch continue;
            const image = loop.Image.open(root, stored_name, item.read_only) catch |err| {
                std.log.warn("Unable to reopen persisted loop image '{s}': {s}", .{ item.image, @errorName(err) });
                self.allocator.free(stored_name);
                pruned = true;
                continue;
            };
            defer image.deinit();

            self.checkDuplicateLoop(image.identity) catch {
                std.log.warn("Skipping duplicate persisted loop image '{s}'", .{item.image});
                self.allocator.free(stored_name);
                pruned = true;
                continue;
            };

            const attachment = loop.findAttached(self.io, image.identity, item.read_only) orelse
                loop.attach(self.io, image, item.read_only) catch |err| {
                    std.log.warn("Unable to reattach persisted loop image '{s}': {s}", .{ item.image, @errorName(err) });
                    self.allocator.free(stored_name);
                    continue;
                };

            self.loops.put(self.allocator, id, .{
                .image = stored_name,
                .attachment = attachment,
            }) catch {
                attachment.deinit();
                self.allocator.free(stored_name);
                continue;
            };
        }

        if (pruned) self.saveLoopState();
    }

    const LoopMountState = struct {
        name: []const u8,
        mount_id: u64,
        loop_id: ?[]const u8 = null,
    };

    fn saveLoopMountState(self: *Service, name: []const u8, mount_id: u64, loop_id: LoopId) void {
        const state_dir = self.loop_mount_state_dir orelse return;
        var dir = std.Io.Dir.openDirAbsolute(self.io, state_dir, .{}) catch |err| {
            std.log.warn("Unable to open loop mount state dir {s}: {s}", .{ state_dir, @errorName(err) });
            return;
        };
        defer dir.close(self.io);

        var tmp_buf: [128]u8 = undefined;
        const tmp_name = std.fmt.bufPrint(&tmp_buf, ".{s}.tmp", .{name}) catch return;
        const file = dir.createFile(self.io, tmp_name, .{ .truncate = true }) catch |err| {
            std.log.warn("Unable to stage loop mount state for {s}: {s}", .{ name, @errorName(err) });
            return;
        };
        var closed = false;
        defer if (!closed) file.close(self.io);

        var payload: std.Io.Writer.Allocating = .init(self.allocator);
        defer payload.deinit();
        var json: std.json.Stringify = .{ .writer = &payload.writer };
        json.write(LoopMountState{ .name = name, .mount_id = mount_id, .loop_id = &loop_id }) catch return;
        file.writeStreamingAll(self.io, payload.written()) catch |err| {
            std.log.warn("Unable to write loop mount state for {s}: {s}", .{ name, @errorName(err) });
            return;
        };
        file.close(self.io);
        closed = true;
        dir.rename(tmp_name, dir, name, self.io) catch |err| {
            std.log.warn("Unable to commit loop mount state for {s}: {s}", .{ name, @errorName(err) });
            dir.deleteFile(self.io, tmp_name) catch {};
        };
    }

    fn removeLoopMountState(self: *Service, name: []const u8) void {
        const state_dir = self.loop_mount_state_dir orelse return;
        var dir = std.Io.Dir.openDirAbsolute(self.io, state_dir, .{}) catch return;
        defer dir.close(self.io);
        dir.deleteFile(self.io, name) catch |err| switch (err) {
            error.FileNotFound => {},
            else => std.log.warn("Unable to remove loop mount state for {s}: {s}", .{ name, @errorName(err) }),
        };
    }

    fn adoptLoopMounts(self: *Service) void {
        const state_dir = self.loop_mount_state_dir orelse return;
        var dir = std.Io.Dir.openDirAbsolute(self.io, state_dir, .{ .iterate = true }) catch return;
        defer dir.close(self.io);

        const root_stat = mounts.inspect(self.root) catch return;
        var it = dir.iterate();
        while (it.next(self.io) catch null) |entry| {
            if (entry.kind != .file) continue;
            if (std.mem.startsWith(u8, entry.name, ".")) continue;

            const bytes = dir.readFileAlloc(self.io, entry.name, self.allocator, .limited(4096)) catch continue;
            defer self.allocator.free(bytes);
            const parsed = std.json.parseFromSlice(LoopMountState, self.allocator, bytes, .{}) catch {
                dir.deleteFile(self.io, entry.name) catch {};
                continue;
            };
            defer parsed.deinit();

            const saved = parsed.value;
            if (!std.mem.eql(u8, saved.name, entry.name)) {
                dir.deleteFile(self.io, entry.name) catch {};
                continue;
            }
            types.validateName(saved.name) catch {
                dir.deleteFile(self.io, entry.name) catch {};
                continue;
            };

            const target = std.fmt.allocPrintSentinel(self.allocator, "{s}/{s}", .{ self.root, saved.name }, 0) catch continue;
            defer self.allocator.free(target);
            const stat = mounts.inspect(target) catch {
                dir.deleteFile(self.io, entry.name) catch {};
                continue;
            };
            if ((stat.mode & linux.S.IFMT) != linux.S.IFDIR or
                stat.mnt_id == root_stat.mnt_id or
                stat.mnt_id != saved.mount_id)
            {
                dir.deleteFile(self.io, entry.name) catch {};
                continue;
            }
            if (self.owned.contains(saved.name)) continue;
            const restored_loop_id: ?LoopId = if (saved.loop_id) |raw_id| blk: {
                const parsed_id = parseLoopId(raw_id) orelse break :blk null;
                break :blk if (self.loops.contains(parsed_id)) parsed_id else null;
            } else null;
            const key = self.allocator.dupe(u8, saved.name) catch continue;
            self.owned.put(self.allocator, key, .{ .mount_id = stat.mnt_id, .loop_id = restored_loop_id }) catch {
                self.allocator.free(key);
                continue;
            };
        }
    }

    fn validateDevice(
        self: *Service,
        options: types.MountOptions,
        source: [:0]const u8,
        parent_buffer: []u8,
    ) !MountDevice {
        const prefix = "/sys/class/block/";
        var sys_path_buffer: [prefix.len + 64]u8 = undefined;
        const sys_path = try std.fmt.bufPrint(&sys_path_buffer, prefix ++ "{s}", .{options.device_name});
        const dir = try std.Io.Dir.openDirAbsolute(
            self.io,
            sys_path,
            .{},
        );
        defer dir.close(self.io);

        const device = try readBlockIdentity(dir, self.io);
        const stat = try mounts.inspect(source);
        if ((stat.mode & linux.S.IFMT) != linux.S.IFBLK or
            stat.rdev_major != device.major or
            stat.rdev_minor != device.minor)
        {
            return error.NotBlockDevice;
        }

        var buffer: [64]u8 = undefined;
        const ro = std.mem.trim(
            u8,
            try dir.readFile(self.io, "ro", &buffer),
            " \t\r\n",
        );
        if (!options.read_only and std.mem.eql(u8, ro, "1")) {
            return error.ReadOnly;
        }

        if (try self.deviceMounted(device.major, device.minor)) {
            return error.MountDeviceInUse;
        }

        const partition = try drives.partitionLink(self.io, dir, parent_buffer) orelse
            return .{ .device = device };
        const parent = try dir.openDir(self.io, "..", .{});
        defer parent.close(self.io);
        return .{
            .device = device,
            .parent_name = partition.parent_name,
            .parent = try readBlockIdentity(parent, self.io),
        };
    }

    fn deviceMounted(
        self: *Service,
        major: u32,
        minor: u32,
    ) !bool {
        const file = try std.Io.Dir.openFileAbsolute(
            self.io,
            "/proc/self/mountinfo",
            .{},
        );
        defer file.close(self.io);

        var buffer: [8192]u8 = undefined;
        var reader = file.readerStreaming(self.io, &buffer);

        while (try reader.interface.takeDelimiter('\n')) |line| {
            var fields = std.mem.tokenizeScalar(u8, line, ' ');
            _ = fields.next() orelse return error.IoFailure;
            _ = fields.next() orelse return error.IoFailure;

            var device = std.mem.splitScalar(
                u8,
                fields.next() orelse return error.IoFailure,
                ':',
            );
            const a = try std.fmt.parseInt(
                u32,
                device.next() orelse return error.IoFailure,
                10,
            );
            const b = try std.fmt.parseInt(
                u32,
                device.next() orelse return error.IoFailure,
                10,
            );

            if (a == major and b == minor) return true;
        }

        return false;
    }
};

fn poolWriteError(err: anyerror) anyerror {
    return switch (err) {
        error.read_only => error.MergerfsReadOnly,
        error.invalid_data, error.value_too_large => error.InvalidRequest,
        error.unsupported, error.access_denied => error.InvalidMount,
        else => error.MergerfsUncertain,
    };
}

fn partitionError(err: anyerror) anyerror {
    return switch (err) {
        error.TargetMetadataUnavailable, error.PartitionProbeFailed, error.AccessDenied, error.PermissionDenied => error.PartitionTargetUnavailable,
        error.UnsupportedTarget, error.TargetNotAllowed, error.ProtectedTarget, error.UnsupportedGeometry, error.ReadOnly => error.PartitionTargetIneligible,
        error.TargetChanged, error.PartitionTableChanged => error.PartitionTargetChanged,
        error.Busy => error.PartitionEditBusy,
        else => err,
    };
}

test "block mount target reuses an empty directory left by a previous boot" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(root);
    var service: Service = .{
        .allocator = allocator,
        .io = io,
        .root = root,
        .loop_root = null,
        .allowed_filesystems = &.{"ext4"},
        .mergerfs_executable = null,
        .mergerfs_branches = &.{},
        .snapraid_slots = &.{},
        .snapraid_targets = &.{},
        .snapraid_root = "/var/lib/hivedenz/snapraid",
    };
    const target = try allocator.printSentinel("{s}/loop0", .{root}, 0);
    defer allocator.free(target);

    try tmp.dir.createDir(io, "loop0", .default_dir);
    try std.testing.expect(!try service.prepareMountTarget(target, true));

    try tmp.dir.writeFile(io, .{ .sub_path = "loop0/.keep", .data = "keep" });
    try std.testing.expectError(error.MountTargetNotEmpty, service.prepareMountTarget(target, true));
    var contents: [4]u8 = undefined;
    try std.testing.expectEqualStrings("keep", try tmp.dir.readFile(io, "loop0/.keep", &contents));

    try tmp.dir.createDir(io, "empty", .default_dir);
    try tmp.dir.symLink(io, "empty", "alias", .{});
    const alias = try allocator.printSentinel("{s}/alias", .{root}, 0);
    defer allocator.free(alias);
    try std.testing.expectError(error.MountTargetNotDirectory, service.prepareMountTarget(alias, true));

    // The existing procfs mount is on a different mount ID than its parent.
    var system_root: [1:0]u8 = "/".*;
    service.root = &system_root;
    try std.testing.expectError(error.MountTargetInUse, service.prepareMountTarget("/proc", true));
}

test "external mounts refuse protected paths and unapproved fstab targets" {
    const allocator = std.testing.allocator;
    var root: [13:0]u8 = "/mnt/hivedenz".*;
    var service: Service = .{
        .allocator = allocator,
        .io = std.testing.io,
        .root = &root,
        .external_fstab_mounts = &.{"/srv/archive"},
        .external_protected_paths = .{ "/mnt/app/state", null, null, null, null, null, null },
        .loop_root = null,
        .allowed_filesystems = &.{"ext4"},
        .mergerfs_executable = null,
        .mergerfs_branches = &.{},
        .snapraid_slots = &.{},
        .snapraid_targets = &.{},
        .snapraid_root = "/var/lib/hivedenz/snapraid",
    };
    try std.testing.expectError(error.ExternalMountProtected, service.unmountExternal(allocator, "/", 1));
    try std.testing.expectError(error.ExternalMountProtected, service.unmountExternal(allocator, "/mnt/app", 1));
    try std.testing.expectError(error.ExternalMountProtected, service.mountExternal(allocator, "/srv/other", null));
    try std.testing.expectError(error.InvalidRequest, service.unmountExternal(allocator, "/srv/../etc", 1));
    try std.testing.expectError(error.InvalidRequest, service.unmountExternal(allocator, "/srv", 0));

    const mounted: mount_inventory.Mount = .{
        .device = "/dev/example",
        .mount_point = "/srv/archive/subvol",
        .fs_type = "ext4",
        .capacity = .not_queried,
    };
    const exact = try service.describeExternalTarget(allocator, mounted.mount_point, &.{mounted}, .{ .items = &.{} });
    try std.testing.expectEqual(.mounted, exact.status);
    const parent = try service.describeExternalTarget(allocator, "/srv/archive", &.{mounted}, .{ .items = &.{} });
    try std.testing.expectEqual(.occupied, parent.status);
    try std.testing.expect(parent.revision == null);
}

test "loop REST response includes a string ID and canonical device path" {
    const view: LoopView = .{
        .id = "0123456789abcdef0123456789abcdef".*,
        .image = "fixture.img",
        .index = 42,
        .read_only = false,
    };
    var output: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer output.deinit();
    var json: std.json.Stringify = .{ .writer = &output.writer };
    try view.write(&json);
    try std.testing.expectEqualStrings(
        "{\"id\":\"0123456789abcdef0123456789abcdef\",\"image\":\"fixture.img\"," ++
            "\"device_name\":\"loop42\",\"device_path\":\"/dev/loop42\",\"read_only\":false,\"mounts\":[]}",
        output.written(),
    );
}

test "listLoopImages filters by extension, regular files, and attached identity" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    const allocator = std.testing.allocator;

    try tmp.dir.writeFile(io, .{ .sub_path = "b.raw", .data = "123" });
    try tmp.dir.writeFile(io, .{ .sub_path = "a.img", .data = "12345" });
    try tmp.dir.writeFile(io, .{ .sub_path = "c.ISO", .data = "1234" });
    try tmp.dir.writeFile(io, .{ .sub_path = "notes.txt", .data = "skip" });
    try tmp.dir.symLink(io, "a.img", "alias.img", .{});
    try tmp.dir.createDir(io, "dir.img", .default_dir);

    const attached_info = try loop.inspectImage(tmp.dir.handle, "a.img");

    var service: Service = .{
        .loop_root = tmp.dir.handle,
        .loop_mount_state_dir = null,
        .allocator = allocator,
        .io = io,
        .root = "/mnt/hivedenz",
        .allowed_filesystems = &.{},
        .mergerfs_executable = null,
        .mergerfs_branches = &.{},
        .snapraid_slots = &.{},
        .snapraid_targets = &.{},
        .snapraid_root = "/var/lib/hivedenz/snapraid",
    };
    defer service.loops.deinit(allocator);

    const id: LoopId = "0123456789abcdef0123456789abcdef".*;
    try service.loops.put(allocator, id, .{
        .image = try allocator.dupeSentinel(u8, "a.img", 0),
        .attachment = .{
            .fd = -1,
            .index = 0,
            .identity = attached_info.identity,
            .read_only = true,
        },
    });
    defer allocator.free(service.loops.get(id).?.image);

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const images = try service.listLoopImages(arena.allocator());

    try std.testing.expectEqual(@as(usize, 3), images.len);
    try std.testing.expectEqualStrings("a.img", images[0].name);
    try std.testing.expectEqual(@as(u64, 5), images[0].size_bytes);
    try std.testing.expect(images[0].attached);

    try std.testing.expectEqualStrings("b.raw", images[1].name);
    try std.testing.expectEqual(@as(u64, 3), images[1].size_bytes);
    try std.testing.expect(!images[1].attached);

    try std.testing.expectEqualStrings("c.ISO", images[2].name);
    try std.testing.expectEqual(@as(u64, 4), images[2].size_bytes);
    try std.testing.expect(!images[2].attached);
}

test "saveLoopState persists attachments and restoreLoops prunes missing or invalid entries" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    const allocator = std.testing.allocator;

    try tmp.dir.writeFile(io, .{ .sub_path = "a.img", .data = "12345" });
    const attached_info = try loop.inspectImage(tmp.dir.handle, "a.img");

    var service: Service = .{
        .loop_root = tmp.dir.handle,
        .loop_mount_state_dir = null,
        .allocator = allocator,
        .io = io,
        .root = "/mnt/hivedenz",
        .allowed_filesystems = &.{},
        .mergerfs_executable = null,
        .mergerfs_branches = &.{},
        .snapraid_slots = &.{},
        .snapraid_targets = &.{},
        .snapraid_root = "/var/lib/hivedenz/snapraid",
    };
    defer service.loops.deinit(allocator);

    const id: LoopId = "0123456789abcdef0123456789abcdef".*;
    try service.loops.put(allocator, id, .{
        .image = try allocator.dupeSentinel(u8, "a.img", 0),
        .attachment = .{
            .fd = -1,
            .index = 0,
            .identity = attached_info.identity,
            .read_only = true,
        },
    });
    defer allocator.free(service.loops.get(id).?.image);

    service.saveLoopState();
    const saved = try tmp.dir.readFileAlloc(io, Service.loop_state_filename, allocator, .limited(4096));
    defer allocator.free(saved);
    try std.testing.expect(std.mem.indexOf(u8, saved, "\"id\":\"0123456789abcdef0123456789abcdef\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, saved, "\"image\":\"a.img\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, saved, "\"read_only\":true") != null);

    // State file is ignored by listLoopImages.
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const images = try service.listLoopImages(arena.allocator());
    try std.testing.expectEqual(@as(usize, 1), images.len);

    // Clearing loops and saving removes the state file.
    allocator.free(service.loops.fetchRemove(id).?.value.image);
    service.saveLoopState();
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, Service.loop_state_filename, .{}));

    // restoreLoops prunes invalid IDs and missing images.
    try tmp.dir.writeFile(io, .{
        .sub_path = Service.loop_state_filename,
        .data = "{\"items\":[{\"id\":\"bad\",\"image\":\"a.img\",\"read_only\":false},{\"id\":\"0123456789abcdef0123456789abcdef\",\"image\":\"missing.img\",\"read_only\":false}]}",
    });
    service.restoreLoops();
    try std.testing.expectEqual(@as(usize, 0), service.loops.count());
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, Service.loop_state_filename, .{}));
}
