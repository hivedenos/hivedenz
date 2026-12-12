const std = @import("std");
const mounts = @import("../../platform/linux/mounts.zig");
const types = @import("types.zig");
const Config = @import("../../config.zig").Config;
const fstab = @import("../../platform/linux/storage/fstab.zig");
const loop = @import("../../platform/linux/storage/loop.zig");
const btrfs = @import("../../platform/linux/storage/btrfs.zig");
const drives = @import("../../platform/linux/storage/drives.zig");
const format_jobs = @import("format_jobs.zig");
const partition_edits = @import("partition_edits.zig");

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

const LoopId = [32]u8;

pub const LoopView = struct {
    id: LoopId,
    image: []const u8,
    index: u32,
    read_only: bool,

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
        });
    }
};

const LoopRecord = struct {
    image: [:0]u8,
    attachment: loop.Attachment,

    fn view(self: LoopRecord, id: LoopId, image: []const u8) LoopView {
        return .{
            .id = id,
            .image = image,
            .index = self.attachment.index,
            .read_only = self.attachment.read_only,
        };
    }
};

const OwnedMount = struct {
    mount_id: ?u64 = null,
    loop_id: ?LoopId = null,
    btrfs_source: ?linux.fd_t = null,

    fn closeSource(self: OwnedMount) void {
        if (self.btrfs_source) |fd| _ = linux.close(fd);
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
    allowed_filesystems: []const []const u8,
    mutex: std.Io.Mutex = .init,
    owned: std.StringHashMapUnmanaged(OwnedMount) = .empty,
    loop_root: ?linux.fd_t,
    loops: std.AutoHashMapUnmanaged(LoopId, LoopRecord) = .empty,
    formatter: ?*format_jobs.State = null,
    partition_editor: ?partition_edits.State = null,

    pub fn init(
        allocator: std.mem.Allocator,
        io: std.Io,
        config: Config,
    ) !Service {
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

        const loop_root = if (config.loop_image_root) |path| try loop.openRoot(path) else null;

        return .{
            .loop_root = loop_root,
            .allocator = allocator,
            .io = io,
            .root = root,
            .allowed_filesystems = config.allowed_filesystems,
        };
    }
    pub fn deinit(self: *Service) void {
        if (self.formatter) |formatter| formatter.stop();
        if (self.partition_editor) |*editor| editor.deinit();
        var keys = self.owned.keyIterator();
        while (keys.next()) |key| {
            self.allocator.free(key.*);
        }

        var owned = self.owned.valueIterator();
        while (owned.next()) |record| record.closeSource();
        self.owned.deinit(self.allocator);

        var records = self.loops.valueIterator();
        while (records.next()) |record| {
            record.attachment.deinit();
            self.allocator.free(record.image);
        }
        self.loops.deinit(self.allocator);
        if (self.loop_root) |root| loop.close(root);
        self.allocator.free(self.root);
    }

    pub fn startFormatting(self: *Service, config: Config, config_path: []const u8) !void {
        if (!config.enable_ext4_format) return;
        self.formatter = try format_jobs.State.start(
            self.allocator,
            self.io,
            config.format_disk_ids,
            config_path,
            .{ config.token_file, config.state_root, self.root },
        );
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
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const editor = if (self.partition_editor) |*state| state else return error.PartitionEditsDisabled;
        try self.checkPartitionEditAvailability();
        return editor.preview(scratch, disk_name, request) catch |err| return partitionError(err);
    }

    pub fn applyPartitionEdit(
        self: *Service,
        scratch: std.mem.Allocator,
        token: types.FormatId,
        delete_name: ?[]const u8,
    ) !partition_edits.Details {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const editor = if (self.partition_editor) |*state| state else return error.PartitionEditsDisabled;
        try self.checkPartitionEditAvailability();
        return editor.apply(scratch, token, delete_name) catch |err| return partitionError(err);
    }

    fn checkPartitionEditAvailability(self: *Service) !void {
        if (self.formatter) |formatter| {
            if (formatter.hasActiveJob()) return error.PartitionEditBusy;
        }
    }

    pub fn queueFormat(self: *Service, token: types.FormatId) !types.FormatId {
        const formatter = self.formatter orelse return error.FormatDisabled;
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return formatter.enqueue(token);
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
        return record.view(id, filename);
    }

    pub fn listLoops(self: *Service, scratch: std.mem.Allocator) ![]LoopView {
        if (self.loop_root == null) return error.LoopDisabled;
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        const result = try scratch.alloc(LoopView, self.loops.count());
        var count: usize = 0;
        errdefer {
            for (result[0..count]) |item| scratch.free(item.image);
            scratch.free(result);
        }
        var entries = self.loops.iterator();
        while (entries.next()) |entry| {
            const record = entry.value_ptr.*;
            result[count] = record.view(entry.key_ptr.*, try scratch.dupe(u8, record.image));
            count += 1;
        }
        return result;
    }

    pub fn releaseLoop(self: *Service, text: []const u8) !void {
        if (text.len != @sizeOf(LoopId)) return error.FileNotFound;
        if (self.loop_root == null) return error.LoopDisabled;
        const id: LoopId = text[0..@sizeOf(LoopId)].*;

        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        const record = self.loops.get(id) orelse return error.FileNotFound;
        try self.checkLoopMounts(id);
        var name: [loop.name_max]u8 = undefined;
        var btrfs_use: BtrfsUse = .{
            .io = self.io,
            .device = try blockIdentity(record.attachment.fd),
            .children_of = loop.name(record.attachment.index, &name),
        };
        if (try btrfs_use.contains()) return error.LoopMounted;
        try record.attachment.release();
        _ = self.loops.remove(id);
        self.allocator.free(record.image);
    }

    fn checkDuplicateLoop(self: *Service, identity: loop.Identity) !void {
        var records = self.loops.valueIterator();
        while (records.next()) |record| {
            if (record.attachment.identity.eql(identity)) return error.DuplicateLoopImage;
        }
    }

    fn checkLoopMounts(self: *Service, id: LoopId) !void {
        var mounts_owned = self.owned.valueIterator();
        while (mounts_owned.next()) |record| {
            if (record.loop_id) |mounted| {
                if (std.mem.eql(u8, &id, &mounted)) return error.LoopMounted;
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

        var permitted = false;
        for (self.allowed_filesystems) |fs| {
            if (std.mem.eql(u8, fs, options.fs_type)) {
                permitted = true;
            }
        }

        if (!permitted) return error.UnsupportedFilesystem;

        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        if (self.owned.contains(options.name)) {
            return error.Conflict;
        }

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

        var parent_buffer: [linux.PATH_MAX]u8 = undefined;
        const selected = try self.validateDevice(options, source, &parent_buffer);
        if (self.formatter) |formatter| {
            if (formatter.overlapsMount(options.device_name, selected.parent_name)) return error.FormatTargetBusy;
        }
        const loop_id = try self.loopForDevice(selected.parent_name orelse options.device_name);
        var btrfs_source: ?linux.fd_t = null;
        defer if (btrfs_source) |fd| {
            _ = linux.close(fd);
        };
        var pinned_path: [64]u8 = undefined;
        var uuid: [36]u8 = undefined;
        var btrfs_use: BtrfsUse = .{
            .io = self.io,
            .device = selected.device,
            .parent = selected.parent,
            .children_of = if (selected.parent == null) options.device_name else null,
        };
        if (try btrfs_use.contains()) return error.Conflict;
        const mount_source = if (is_btrfs) src: {
            const result = linux.openat(linux.AT.FDCWD, source, .{
                .CLOEXEC = true,
                .NONBLOCK = true,
                .NOFOLLOW = true,
            }, 0);
            switch (linux.errno(result)) {
                .SUCCESS => {},
                .NOENT, .NXIO, .NODEV => return error.DeviceNotFound,
                .ACCES, .PERM => return error.AccessDenied,
                .LOOP => return error.NotBlockDevice,
                else => return error.IoFailure,
            }
            const fd: linux.fd_t = @intCast(result);
            btrfs_source = fd;
            if (!std.meta.eql(selected.device, try blockIdentity(fd))) return error.Conflict;
            uuid = try btrfs.standaloneUuid(fd);
            btrfs_use.uuid = &uuid;
            if (try btrfs_use.contains()) return error.Conflict;
            // Keep the source name resolvable for the lifetime of this owned mount.
            break :src try std.fmt.bufPrintSentinel(
                &pinned_path,
                "/proc/{d}/fd/{d}",
                .{ linux.getpid(), fd },
                0,
            );
        } else source;
        const existing = try fstab.system.find(options.name, target);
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
                return error.Conflict;
        }
        // Reserve ownership storage before changing host state.
        const key = try self.allocator.dupe(u8, options.name);
        var registered = false;
        errdefer if (!registered) self.allocator.free(key);

        try self.owned.ensureUnusedCapacity(self.allocator, 1);
        var created_directory = true;
        std.Io.Dir.createDirAbsolute(self.io, target, .default_dir) catch |err| switch (err) {
            error.PathAlreadyExists => {
                if (!already_persistent) return error.Conflict;
                const stat = try mounts.inspect(target);
                if ((stat.mode & linux.S.IFMT) != linux.S.IFDIR or
                    stat.mnt_id != (try mounts.inspect(self.root)).mnt_id)
                    return error.Conflict;
                const dir = try std.Io.Dir.openDirAbsolute(self.io, target, .{ .iterate = true });
                defer dir.close(self.io);
                var iterator = dir.iterate();
                if (try iterator.next(self.io) != null) return error.Conflict;
                created_directory = false;
            },
            else => return err,
        };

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

            return err;
        };
        self.owned.putAssumeCapacity(key, .{ .loop_id = loop_id, .btrfs_source = btrfs_source });
        btrfs_source = null;
        registered = true;

        const stat = try mounts.inspect(target);
        if ((stat.mode & linux.S.IFMT) != linux.S.IFDIR or
            stat.mnt_id == (try mounts.inspect(self.root)).mnt_id)
        {
            return error.Conflict;
        }

        self.owned.getPtr(key).?.mount_id = stat.mnt_id;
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

    pub fn unmount(
        self: *Service,
        scratch: std.mem.Allocator,
        name: []const u8,
        remove_persistent: bool,
    ) !void {
        try types.validateName(name);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        const target = try scratch.printSentinel("{s}/{s}", .{ self.root, name }, 0);
        const persistent = try fstab.system.find(name, target);
        const current = mounts.inspect(target) catch |err| switch (err) {
            error.FileNotFound => {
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
            entry.value.closeSource();
            self.allocator.free(entry.key);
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
            return error.Conflict;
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

fn partitionError(err: anyerror) anyerror {
    return switch (err) {
        error.TargetMetadataUnavailable, error.PartitionProbeFailed, error.AccessDenied, error.PermissionDenied => error.PartitionTargetUnavailable,
        error.UnsupportedTarget, error.TargetNotAllowed, error.ProtectedTarget, error.UnsupportedGeometry, error.ReadOnly => error.PartitionTargetIneligible,
        error.TargetChanged, error.PartitionTableChanged => error.PartitionTargetChanged,
        error.Busy => error.PartitionEditBusy,
        else => err,
    };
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
            "\"device_name\":\"loop42\",\"device_path\":\"/dev/loop42\",\"read_only\":false}",
        output.written(),
    );
}
