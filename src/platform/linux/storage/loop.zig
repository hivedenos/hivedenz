const std = @import("std");
const c = @import("linux_libc");
const linux = std.os.linux;

pub const name_max = "loop".len + 10;
const claim_attempts = 8;

pub const Identity = struct {
    device: u64,
    inode: u64,

    fn fromStat(stat: linux.Statx) Identity {
        // LOOP_GET_STATUS64 uses Linux's huge_encode_dev (new_encode_dev).
        const major: u64 = stat.dev_major;
        const minor: u64 = stat.dev_minor;
        return .{
            .device = (major << 8) | (minor & 0xff) | ((minor & ~@as(u64, 0xff)) << 12),
            .inode = stat.ino,
        };
    }

    pub fn eql(a: Identity, b: Identity) bool {
        return a.device == b.device and a.inode == b.inode;
    }
};

pub const ImageInfo = struct {
    size_bytes: u64,
    identity: Identity,
};

pub fn hasSupportedImageExtension(filename: []const u8) bool {
    const extensions = [_][]const u8{ ".img", ".raw", ".iso" };
    for (extensions) |ext| {
        if (std.ascii.endsWithIgnoreCase(filename, ext)) return true;
    }
    return false;
}

pub fn openIterableRoot(root: linux.fd_t) !std.Io.Dir {
    const fd = try openAt(root, ".", .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .NOFOLLOW = true });
    return .{ .handle = fd };
}

pub fn inspectImage(root: linux.fd_t, filename: [:0]const u8) !ImageInfo {
    const path_fd = try openAt(root, filename, .{ .PATH = true, .NOFOLLOW = true });
    defer close(path_fd);
    var stat: linux.Statx = undefined;
    _ = try checked(linux.statx(path_fd, "", linux.AT.EMPTY_PATH, .{
        .TYPE = true,
        .INO = true,
        .SIZE = true,
    }, &stat));
    if (!stat.mask.TYPE or !stat.mask.INO or !stat.mask.SIZE) return error.LoopUnavailable;
    if (stat.mode & linux.S.IFMT != linux.S.IFREG) return error.InvalidLoopImage;
    return .{
        .size_bytes = stat.size,
        .identity = .fromStat(stat),
    };
}

pub const Image = struct {
    fd: linux.fd_t,
    identity: Identity,

    pub fn open(root: linux.fd_t, filename: [:0]const u8, read_only: bool) !Image {
        // O_PATH lets us reject FIFOs and device nodes without opening them for I/O.
        const path_fd = try openAt(root, filename, .{ .PATH = true, .NOFOLLOW = true });
        defer close(path_fd);
        const stat = try inspect(path_fd);
        if (stat.mode & linux.S.IFMT != linux.S.IFREG) return error.InvalidLoopImage;

        // Reopen the pinned inode, not the directory entry, which could have been replaced.
        var path: ["/proc/self/fd/".len + 10 + 1]u8 = undefined;
        const proc_path = std.mem.printSentinel(&path, "/proc/self/fd/{d}", .{path_fd}, 0) catch
            unreachable;
        const fd = openAt(linux.AT.FDCWD, proc_path, .{
            .ACCMODE = if (read_only) .RDONLY else .RDWR,
        }) catch |err| switch (err) {
            error.FileNotFound => return error.LoopUnavailable,
            else => return err,
        };
        return .{ .fd = fd, .identity = .fromStat(stat) };
    }

    pub fn deinit(self: Image) void {
        close(self.fd);
    }
};

pub const Attachment = struct {
    fd: linux.fd_t,
    index: u32,
    identity: Identity,
    read_only: bool,

    pub fn verify(self: Attachment) !void {
        var status: c.struct_loop_info64 = undefined;
        _ = try ioctl(self.fd, c.LOOP_GET_STATUS64, @intFromPtr(&status));
        try verifyStatus(self, &status);
    }

    pub fn release(self: Attachment) !void {
        try self.verify();
        _ = try ioctl(self.fd, c.LOOP_CLR_FD, 0);
        self.deinit();
    }

    pub fn deinit(self: Attachment) void {
        // The configured AUTOCLEAR flag also handles daemon exit and setup failures.
        close(self.fd);
    }
};

pub fn validateImageName(filename: []const u8) !void {
    if (filename.len == 0 or filename.len > 255) return error.InvalidLoopImage;
    if (!std.ascii.isAlphanumeric(filename[0])) return error.InvalidLoopImage;
    for (filename[1..]) |byte| {
        if (!std.ascii.isAlphanumeric(byte) and byte != '.' and byte != '-' and byte != '_') {
            return error.InvalidLoopImage;
        }
    }
}

pub fn openRoot(path: [:0]const u8) !linux.fd_t {
    return openAt(linux.AT.FDCWD, path, .{ .PATH = true, .DIRECTORY = true, .NOFOLLOW = true });
}

pub fn close(fd: linux.fd_t) void {
    // Linux releases the descriptor even on EINTR; retrying could close a recycled FD.
    _ = linux.close(fd);
}

pub fn name(index: u32, buffer: *[name_max]u8) []const u8 {
    return std.fmt.bufPrint(buffer, "loop{d}", .{index}) catch unreachable;
}

pub fn attach(io: std.Io, image: Image, read_only: bool) !Attachment {
    const control = openAt(linux.AT.FDCWD, "/dev/loop-control", .{
        .ACCMODE = .RDWR,
        .NOFOLLOW = true,
    }) catch |err| switch (err) {
        error.FileNotFound => return error.LoopUnavailable,
        else => return err,
    };
    defer close(control);
    const sys = std.Io.Dir.openDirAbsolute(io, "/sys/block", .{}) catch
        return error.LoopUnavailable;
    defer sys.close(io);
    const context: Claim = .{
        .io = io,
        .sys = sys,
        .control = control,
        .image = image,
        .read_only = read_only,
    };
    return claimWithRetry(&context, Claim.attempt);
}

pub fn findAttached(io: std.Io, identity: Identity, read_only: bool) ?Attachment {
    var sys = std.Io.Dir.openDirAbsolute(io, "/sys/block", .{ .iterate = true }) catch return null;
    defer sys.close(io);

    var it = sys.iterate();
    while (it.next(io) catch null) |entry| {
        if (!std.mem.startsWith(u8, entry.name, "loop")) continue;
        const suffix = entry.name["loop".len..];
        if (suffix.len == 0) continue;
        const index = std.fmt.parseInt(u32, suffix, 10) catch continue;

        var path: ["/dev/".len + name_max + 1]u8 = undefined;
        const device_path = std.mem.printSentinel(&path, "/dev/loop{d}", .{index}, 0) catch continue;
        const fd = openAt(linux.AT.FDCWD, device_path, .{
            .ACCMODE = .RDWR,
            .NOFOLLOW = true,
            .NONBLOCK = true,
        }) catch continue;

        const candidate: Attachment = .{
            .fd = fd,
            .index = index,
            .identity = identity,
            .read_only = read_only,
        };
        candidate.verify() catch {
            close(fd);
            continue;
        };
        verifyBlockDevice(io, sys, fd, index) catch {
            close(fd);
            continue;
        };
        return candidate;
    }
    return null;
}

fn verifyBlockDevice(io: std.Io, sys: std.Io.Dir, fd: linux.fd_t, index: u32) !void {
    const stat = try inspect(fd);
    if (stat.mode & linux.S.IFMT != linux.S.IFBLK or stat.rdev_major != 7) {
        return error.LoopUnavailable;
    }
    var path: [name_max + "/dev".len]u8 = undefined;
    const sys_path = std.fmt.bufPrint(&path, "loop{d}/dev", .{index}) catch unreachable;
    var text: [32]u8 = undefined;
    const device = try sys.readFile(io, sys_path, &text);
    var expected: [32]u8 = undefined;
    const canonical = std.fmt.bufPrint(&expected, "{d}:{d}", .{
        stat.rdev_major,
        stat.rdev_minor,
    }) catch unreachable;
    if (!std.mem.eql(u8, std.mem.trimEnd(u8, device, "\n"), canonical)) {
        return error.LoopUnavailable;
    }
}

const Claim = struct {
    io: std.Io,
    sys: std.Io.Dir,
    control: linux.fd_t,
    image: Image,
    read_only: bool,

    fn attempt(self: *const Claim) !Attachment {
        const index: u32 = @intCast(try ioctl(self.control, c.LOOP_CTL_GET_FREE, 0));
        var path: ["/dev/".len + name_max + 1]u8 = undefined;
        const device_path = std.mem.printSentinel(&path, "/dev/loop{d}", .{index}, 0) catch
            unreachable;
        const fd = try openAt(linux.AT.FDCWD, device_path, .{
            .ACCMODE = .RDWR,
            .NOFOLLOW = true,
            .NONBLOCK = true,
        });
        errdefer close(fd);
        try self.verifyDevice(fd, index);

        const config = configuration(self.image.fd, self.read_only);
        _ = try ioctl(fd, c.LOOP_CONFIGURE, @intFromPtr(&config));
        // From here, closing the FD releases this claim, possibly after other openers close.
        const attachment: Attachment = .{
            .fd = fd,
            .index = index,
            .identity = self.image.identity,
            .read_only = self.read_only,
        };
        attachment.verify() catch |err| switch (err) {
            error.LoopConflict, error.FileNotFound => return error.LoopIdentityChanged,
            else => return err,
        };
        return attachment;
    }

    fn verifyDevice(self: *const Claim, fd: linux.fd_t, index: u32) !void {
        return verifyBlockDevice(self.io, self.sys, fd, index);
    }
};

fn configuration(fd: linux.fd_t, read_only: bool) c.struct_loop_config {
    var config = std.mem.zeroes(c.struct_loop_config);
    config.fd = @intCast(fd);
    config.info.lo_flags = c.LO_FLAGS_AUTOCLEAR;
    if (read_only) config.info.lo_flags |= c.LO_FLAGS_READ_ONLY;
    return config;
}

fn verifyStatus(attachment: Attachment, status: *const c.struct_loop_info64) !void {
    const identity: Identity = .{ .device = status.lo_device, .inode = status.lo_inode };
    const read_only = status.lo_flags & c.LO_FLAGS_READ_ONLY != 0;
    if (status.lo_number != attachment.index or !attachment.identity.eql(identity) or
        read_only != attachment.read_only or status.lo_flags & c.LO_FLAGS_AUTOCLEAR == 0)
    {
        return error.LoopIdentityChanged;
    }
}

fn claimWithRetry(context: anytype, comptime attempt: anytype) !Attachment {
    var last: error{ LoopConflict, LoopUnavailable } = error.LoopUnavailable;
    for (0..claim_attempts) |_| {
        return attempt(context) catch |err| switch (err) {
            error.LoopConflict, error.FileNotFound => {
                last = if (err == error.LoopConflict) error.LoopConflict else error.LoopUnavailable;
                continue;
            },
            else => return err,
        };
    }
    return last;
}

fn openAt(dir: linux.fd_t, path: [:0]const u8, flags: linux.O) !linux.fd_t {
    var options = flags;
    options.CLOEXEC = true;
    return @intCast(try checked(linux.openat(dir, path, options, 0)));
}

fn inspect(fd: linux.fd_t) !linux.Statx {
    var stat: linux.Statx = undefined;
    _ = try checked(linux.statx(fd, "", linux.AT.EMPTY_PATH, .{
        .TYPE = true,
        .INO = true,
    }, &stat));
    if (!stat.mask.TYPE or !stat.mask.INO) return error.LoopUnavailable;
    return stat;
}

fn ioctl(fd: linux.fd_t, request: u32, arg: usize) !usize {
    return checked(linux.ioctl(fd, request, arg));
}

fn checked(result: usize) !usize {
    return switch (linux.errno(result)) {
        .SUCCESS => result,
        .NOENT => error.FileNotFound,
        .ACCES, .PERM, .ROFS => error.LoopPermissionDenied,
        .BUSY, .NXIO => error.LoopConflict,
        .NOTTY, .OPNOTSUPP, .NOSYS => error.LoopUnsupported,
        .NODEV => error.LoopUnavailable,
        .NOMEM, .MFILE, .NFILE, .NOSPC => error.SystemResources,
        else => error.LoopIoFailure,
    };
}

test "loop image names cannot address paths outside the configured directory" {
    for ([_][]const u8{ "", "/etc/passwd", "../disk.img", "sub/disk.img", "..", "a\x00b" }) |filename| {
        try std.testing.expectError(error.InvalidLoopImage, validateImageName(filename));
    }
    try validateImageName("test-disk_01.img");
}

test "loop image open rejects symlinks, directories and missing images" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = tmp.dir;
    const io = std.testing.io;
    try dir.writeFile(io, .{ .sub_path = "disk.img", .data = "disk" });
    try dir.symLink(io, "disk.img", "alias.img", .{});
    try dir.createDir(io, "directory.img", .default_dir);
    try std.testing.expectError(error.InvalidLoopImage, Image.open(dir.handle, "alias.img", true));
    try std.testing.expectError(error.InvalidLoopImage, Image.open(dir.handle, "directory.img", true));
    try std.testing.expectError(error.FileNotFound, Image.open(dir.handle, "missing.img", true));

    const read_only = try Image.open(dir.handle, "disk.img", true);
    defer read_only.deinit();
    const writable = try Image.open(dir.handle, "disk.img", false);
    defer writable.deinit();
    try std.testing.expect(read_only.identity.eql(writable.identity));
    try std.testing.expectEqual(linux.E.BADF, linux.errno(linux.write(read_only.fd, "x", 1)));
    try std.testing.expectEqual(@as(usize, 1), linux.write(writable.fd, "x", 1));
}

test "loop image extension filter and inspectImage" {
    try std.testing.expect(hasSupportedImageExtension("disk.img"));
    try std.testing.expect(hasSupportedImageExtension("ubuntu.ISO"));
    try std.testing.expect(hasSupportedImageExtension("vm.Raw"));
    try std.testing.expect(!hasSupportedImageExtension("notes.txt"));
    try std.testing.expect(!hasSupportedImageExtension("img"));

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    try tmp.dir.writeFile(io, .{ .sub_path = "disk.img", .data = "0123456789" });
    try tmp.dir.symLink(io, "disk.img", "alias.img", .{});
    try tmp.dir.createDir(io, "subdir.img", .default_dir);

    var iterable = try openIterableRoot(tmp.dir.handle);
    defer iterable.close(io);

    const info = try inspectImage(tmp.dir.handle, "disk.img");
    try std.testing.expectEqual(@as(u64, 10), info.size_bytes);
    try std.testing.expectError(error.InvalidLoopImage, inspectImage(tmp.dir.handle, "alias.img"));
    try std.testing.expectError(error.InvalidLoopImage, inspectImage(tmp.dir.handle, "subdir.img"));
}

test "loop status rejects wrong identity and read-only downgrade" {
    const expected: Attachment = .{
        .fd = -1,
        .index = 2,
        .identity = .{ .device = 8, .inode = 10 },
        .read_only = false,
    };
    var status = configuration(3, false).info;
    status.lo_number = expected.index;
    status.lo_device = expected.identity.device;
    status.lo_inode = expected.identity.inode;
    try verifyStatus(expected, &status);

    status.lo_flags = configuration(3, true).info.lo_flags;
    try std.testing.expectError(error.LoopIdentityChanged, verifyStatus(expected, &status));
    status.lo_flags = configuration(3, false).info.lo_flags;
    status.lo_inode += 1;
    try std.testing.expectError(error.LoopIdentityChanged, verifyStatus(expected, &status));
}

test "loop claim contention is bounded and permission errors are not retried" {
    const Attempt = struct {
        calls: usize = 0,
        failure: error{ LoopConflict, LoopPermissionDenied, FileNotFound },

        fn run(self: *@This()) !Attachment {
            self.calls += 1;
            return self.failure;
        }
    };
    var busy: Attempt = .{ .failure = error.LoopConflict };
    try std.testing.expectError(error.LoopConflict, claimWithRetry(&busy, Attempt.run));
    try std.testing.expectEqual(@as(usize, claim_attempts), busy.calls);

    var missing: Attempt = .{ .failure = error.FileNotFound };
    try std.testing.expectError(error.LoopUnavailable, claimWithRetry(&missing, Attempt.run));
    try std.testing.expectEqual(@as(usize, claim_attempts), missing.calls);

    var denied: Attempt = .{ .failure = error.LoopPermissionDenied };
    try std.testing.expectError(error.LoopPermissionDenied, claimWithRetry(&denied, Attempt.run));
    try std.testing.expectEqual(@as(usize, 1), denied.calls);
}
