const std = @import("std");
const mounts = @import("../../platform/linux/mounts.zig");
const types = @import("types.zig");
const Config = @import("../../config.zig").Config;
const fstab = @import("../../platform/linux/storage/fstab.zig");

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

pub const Service = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    root: [:0]u8,
    allowed_filesystems: []const []const u8,
    mutex: std.Io.Mutex = .init,
    owned: std.StringHashMapUnmanaged(?u64) = .empty,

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

        return .{
            .allocator = allocator,
            .io = io,
            .root = root,
            .allowed_filesystems = config.allowed_filesystems,
        };
    }
    pub fn deinit(self: *Service) void {
        var keys = self.owned.keyIterator();
        while (keys.next()) |key| {
            self.allocator.free(key.*);
        }

        self.owned.deinit(self.allocator);
        self.allocator.free(self.root);
    }

    pub fn mount(
        self: *Service,
        allocator: std.mem.Allocator,
        options: types.MountOptions,
    ) !MountResult {
        try types.validateName(options.name);
        try types.validateName(options.fs_type);
        try types.validateName(options.device_name);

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

        try self.validateDevice(allocator, options, source);
        const existing = try fstab.system.find(options.name, target);
        const already_persistent = existing != null;
        const is_persistent = already_persistent or options.persistent;
        const requested = if (is_persistent) try fstab.createEntry(.{
            .name = options.name,
            .source = source,
            .target = target,
            .fs_type = options.fs_type,
            .read_only = options.read_only,
        }) else null;
        if (existing) |*entry| {
            const desired = &requested.?;
            if (entry.read_only != desired.read_only or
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
            source,
            target,
            fs_type,
            options.read_only,
        ) catch |err| {
            if (created_directory) {
                std.Io.Dir.deleteDirAbsolute(self.io, target) catch |cleanup_error| {
                    std.log.warn("Mount directory cleanup failed: {s}", .{@errorName(cleanup_error)});
                };
            }

            return err;
        };
        self.owned.putAssumeCapacity(key, null);
        registered = true;

        const stat = try mounts.inspect(target);
        if ((stat.mode & linux.S.IFMT) != linux.S.IFDIR or
            stat.mnt_id == (try mounts.inspect(self.root)).mnt_id)
        {
            return error.Conflict;
        }

        self.owned.getPtr(key).?.* = stat.mnt_id;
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
                const mount_id = record orelse return error.Conflict;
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
            self.allocator.free(entry.key);
        }
    }

    fn validateDevice(
        self: *Service,
        scratch: std.mem.Allocator,
        options: types.MountOptions,
        source: [:0]const u8,
    ) !void {
        const sys_path = try scratch.printSentinel(
            "/sys/block/{s}",
            .{options.device_name},
            0,
        );
        const dir = try std.Io.Dir.openDirAbsolute(
            self.io,
            sys_path,
            .{},
        );
        defer dir.close(self.io);

        var buffer: [64]u8 = undefined;
        const device_text = std.mem.trim(
            u8,
            try dir.readFile(self.io, "dev", &buffer),
            " \t\r\n",
        );

        var numbers = std.mem.splitScalar(u8, device_text, ':');
        const major = try std.fmt.parseInt(
            u32,
            numbers.next() orelse return error.IoFailure,
            10,
        );
        const minor = try std.fmt.parseInt(
            u32,
            numbers.next() orelse return error.IoFailure,
            10,
        );

        const stat = try mounts.inspect(source);
        if ((stat.mode & linux.S.IFMT) != linux.S.IFBLK or
            stat.rdev_major != major or
            stat.rdev_minor != minor)
        {
            return error.NotBlockDevice;
        }

        const ro = std.mem.trim(
            u8,
            try dir.readFile(self.io, "ro", &buffer),
            " \t\r\n",
        );
        if (!options.read_only and std.mem.eql(u8, ro, "1")) {
            return error.ReadOnly;
        }

        if (try self.deviceMounted(major, minor)) {
            return error.Conflict;
        }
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
