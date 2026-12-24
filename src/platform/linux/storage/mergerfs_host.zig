const std = @import("std");
const linux = std.os.linux;

pub const PinnedPath = struct {
    fd: linux.fd_t,
    stat: linux.Statx,

    pub fn close(self: PinnedPath) void {
        _ = linux.close(self.fd);
    }

    pub fn uniqueMountId(self: PinnedPath) ?u64 {
        var stat: linux.Statx = undefined;
        const result = linux.statx(self.fd, "", linux.AT.EMPTY_PATH, .{
            .MNT_ID_UNIQUE = true,
        }, &stat);
        if (linux.errno(result) != .SUCCESS or !stat.mask.MNT_ID_UNIQUE) return null;
        return stat.mnt_id;
    }
};

fn openAt(dir: linux.fd_t, path: [:0]const u8, directory: bool) !PinnedPath {
    const result = linux.openat(dir, path, .{
        .PATH = true,
        .CLOEXEC = true,
        .NOFOLLOW = true,
        .DIRECTORY = directory,
    }, 0);
    switch (linux.errno(result)) {
        .SUCCESS => {},
        .NOENT => return error.FileNotFound,
        else => return error.InvalidMount,
    }
    const fd: linux.fd_t = @intCast(result);
    errdefer _ = linux.close(fd);
    var stat: linux.Statx = undefined;
    switch (linux.errno(linux.statx(fd, "", linux.AT.EMPTY_PATH, .{
        .TYPE = true,
        .MODE = true,
        .MNT_ID = true,
        .UID = true,
        .INO = true,
    }, &stat))) {
        .SUCCESS => {},
        else => return error.InvalidMount,
    }
    if (!stat.mask.TYPE or !stat.mask.MODE or !stat.mask.MNT_ID or
        !stat.mask.UID or !stat.mask.INO) return error.InvalidMount;
    return .{ .fd = fd, .stat = stat };
}

/// Pin a symlink-free path. Ancestors must not allow an untrusted user to rename
/// the verified child. An administrator-owned sticky directory may contain it.
pub fn openTrusted(path: [:0]const u8, directory: bool) !PinnedPath {
    if (!std.fs.path.isAbsolute(path)) return error.InvalidMount;
    var parent = try openAt(linux.AT.FDCWD, "/", true);
    errdefer parent.close();
    const root_uid = parent.stat.uid;
    const daemon_uid = linux.geteuid();
    if (path.len == 1) return parent;

    var components = std.mem.splitScalar(u8, path[1..], '/');
    while (components.next()) |component| {
        const last = components.index == null;
        if (component.len == 0 or std.mem.eql(u8, component, ".") or
            std.mem.eql(u8, component, "..")) return error.InvalidMount;
        if (parent.stat.mode & 0o022 != 0 and parent.stat.mode & linux.S.ISVTX == 0)
            return error.InvalidMount;
        var name_buffer: [256]u8 = undefined;
        const name = try std.fmt.bufPrintSentinel(&name_buffer, "{s}", .{component}, 0);
        const child = try openAt(parent.fd, name, !last or directory);
        errdefer child.close();
        if (child.stat.uid != root_uid and child.stat.uid != daemon_uid)
            return error.InvalidMount;
        if (last and !directory) {
            if (child.stat.mode & linux.S.IFMT != linux.S.IFREG or
                child.stat.mode & 0o022 != 0 or child.stat.mode & 0o111 == 0)
                return error.InvalidMount;
        }
        parent.close();
        if (last) return child;
        parent = child;
    }
    unreachable;
}

pub fn sameInode(a: linux.Statx, b: linux.Statx) bool {
    return a.ino == b.ino and a.dev_major == b.dev_major and a.dev_minor == b.dev_minor;
}

pub fn helperAvailable(path: [:0]const u8) bool {
    const executable = openTrusted(path, false) catch return false;
    executable.close();
    return linux.errno(linux.faccessat(linux.AT.FDCWD, path, 1, 0)) == .SUCCESS;
}

pub fn fuseAvailable() bool {
    const result = linux.openat(linux.AT.FDCWD, "/dev/fuse", .{
        .ACCMODE = .RDWR,
        .CLOEXEC = true,
        .NOFOLLOW = true,
        .NONBLOCK = true,
    }, 0);
    if (linux.errno(result) != .SUCCESS) return false;
    defer _ = linux.close(@intCast(result));
    var stat: linux.Statx = undefined;
    return linux.errno(linux.statx(@intCast(result), "", linux.AT.EMPTY_PATH, .{ .TYPE = true }, &stat)) == .SUCCESS and
        stat.mask.TYPE and stat.mode & linux.S.IFMT == linux.S.IFCHR and
        stat.rdev_major == 10 and stat.rdev_minor == 229;
}

pub fn systemdAvailable() bool {
    const result = linux.openat(linux.AT.FDCWD, "/run/systemd/system", .{
        .DIRECTORY = true,
        .NOFOLLOW = true,
        .CLOEXEC = true,
        .PATH = true,
    }, 0);
    if (linux.errno(result) != .SUCCESS) return false;
    _ = linux.close(@intCast(result));
    return true;
}

pub fn launch(allocator: std.mem.Allocator, io: std.Io, options: struct {
    executable: [:0]const u8,
    target: [:0]const u8,
    branches: []const u8,
    source: []const u8,
    read_only: bool,
    create_policy: ?[]const u8,
}) !void {
    const executable = openTrusted(options.executable, false) catch return error.MergerfsUnavailable;
    defer executable.close();
    var env = std.process.Environ.Map.init(allocator);
    defer env.deinit();
    try env.put("PATH", "/usr/sbin:/usr/bin:/sbin:/bin");
    try env.put("LANG", "C");
    // Older mergerfs rejects explicit relatime; leave the Linux default in place.
    const mount_options = try allocator.print("{s},nodev,nosuid,noexec,fsname={s}{s}{s}", .{
        if (options.read_only) "ro" else "rw",
        options.source,
        if (options.create_policy != null) ",category.create=" else "",
        options.create_policy orelse "",
    });
    defer allocator.free(mount_options);
    var child = std.process.spawn(io, .{
        .exe = .{ .file = .{ .handle = executable.fd, .flags = .{ .nonblocking = false } } },
        .argv = &.{ options.executable, "-o", mount_options, options.branches, options.target },
        .cwd = .{ .path = "/" },
        .environ_map = &env,
        .pgid = 0,
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    }) catch |err| switch (err) {
        error.OutOfMemory, error.SystemResources => return err,
        else => return error.MergerfsUnavailable,
    };
    const pid = child.id.?;
    defer if (child.id != null) {
        _ = linux.kill(-pid, .KILL);
        child.kill(io);
    };
    const result = linux.pidfd_open(pid, 0);
    if (linux.errno(result) != .SUCCESS) return error.MergerfsUnavailable;
    const pidfd: linux.fd_t = @intCast(result);
    defer _ = linux.close(pidfd);

    const deadline = std.Io.Clock.awake.now(io).nanoseconds + 5 * std.time.ns_per_s;
    var pollfd: linux.pollfd = .{ .fd = pidfd, .events = linux.POLL.IN, .revents = 0 };
    while (true) {
        const remaining = deadline - std.Io.Clock.awake.now(io).nanoseconds;
        if (remaining <= 0) return error.MergerfsUnavailable;
        const ready = linux.poll(@ptrCast(&pollfd), 1, @intCast(@divCeil(remaining, std.time.ns_per_ms)));
        switch (linux.errno(ready)) {
            .SUCCESS => {
                if (ready == 0) return error.MergerfsUnavailable;
                break;
            },
            .INTR => continue,
            else => return error.MergerfsUnavailable,
        }
    }
    const term = child.wait(io) catch return error.MergerfsUnavailable;
    if (!term.success()) return error.InvalidMount;
}
