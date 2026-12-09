const std = @import("std");
const mounts = @import("../../linux/mounts.zig");
const types = @import("types.zig");
const Config = @import("../../config.zig").Config;

const linux = std.os.linux;

pub const volume_root = "/mnt";

pub const MountResult = struct {
    name: []const u8,
    device_path: []const u8,
    mount_path: []const u8,
    fs_type: []const u8,
    read_only: bool,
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
        // Reserve ownership storage before changing host state.
        const key = try self.allocator.dupe(u8, options.name);
        var registered = false;
        errdefer if (!registered) self.allocator.free(key);

        try self.owned.ensureUnusedCapacity(self.allocator, 1);
        try std.Io.Dir.createDirAbsolute(
            self.io,
            target,
            .default_dir,
        );

        mounts.mount(
            source,
            target,
            fs_type,
            options.read_only,
        ) catch |err| {
            std.Io.Dir.deleteDirAbsolute(self.io, target) catch |cleanup_error| {
                std.log.warn(
                    "Mount directory cleanup failed: {s}",
                    .{@errorName(cleanup_error)},
                );
            };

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

        return .{
            .name = options.name,
            .device_path = source,
            .mount_path = target,
            .fs_type = options.fs_type,
            .read_only = options.read_only,
        };
    }

    pub fn unmount(
        self: *Service,
        scratch: std.mem.Allocator,
        name: []const u8,
    ) !void {
        try types.validateName(name);

        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        const target = try scratch.printSentinel(
            "{s}/{s}",
            .{ self.root, name },
            0,
        );

        const current = mounts.inspect(target) catch |err| switch (err) {
            error.FileNotFound => {
                self.forget(name);
                return;
            },
            else => return err,
        };

        const record = self.owned.get(name) orelse
            return error.Conflict;
        const mount_id = record orelse return error.Conflict;

        if ((current.mode & linux.S.IFMT) != linux.S.IFDIR or
            current.mnt_id != mount_id)
        {
            return error.Conflict;
        }

        try mounts.unmount(target);
        self.forget(name);

        // Directory cleanup cannot undo a completed unmount.
        std.Io.Dir.deleteDirAbsolute(self.io, target) catch |err| {
            std.log.warn(
                "Unmount directory cleanup failed: {s}",
                .{@errorName(err)},
            );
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
