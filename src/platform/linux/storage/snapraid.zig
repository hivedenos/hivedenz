const std = @import("std");
const linux = std.os.linux;
const blocks = @import("block_targets.zig");
const t = @import("../../../features/storage/snapraid/types.zig");

// The journal can contain multiple revisions. Always bound reads before allocating.
const max_bytes = 8 * 1024 * 1024;
const Path = [:0]const u8;
const Z = [*:0]const u8;
const UnitAction = enum(c_int) { start, stop, running, inactive, condition };

extern fn hv_snapraid_open(dir: c_int, name: Z, size: *u64) c_int;
extern fn hv_snapraid_read(dir: c_int, name: Z, fd: c_int, out: [*]u8, size: usize) c_int;
extern fn hv_snapraid_replace(
    dir: c_int,
    name: Z,
    expected: ?[*]const u8,
    old_size: usize,
    desired: ?[*]const u8,
    new_size: usize,
) c_int;
extern fn hv_snapraid_unit(name: Z, action: UnitAction, config: ?Z) c_int;
extern fn hv_snapraid_directory(path: Z) c_int;
extern fn hv_snapraid_mount(fd: c_int, path: Z, uuid: Z, data: ?Z, id: *Identity) c_int;
extern fn hv_snapraid_discover(
    fd: c_int,
    path: Z,
    observed_mount_id: u64,
    id: *Identity,
    result: *NativeDiscovered,
) c_int;
extern fn hv_snapraid_same_mount(fd: c_int, path: Z) c_int;
extern fn hv_snapraid_uuid_matches(fd: c_int, uuid: Z) c_int;
extern fn hv_snapraid_capacity(
    fd: c_int,
    data: ?Z,
    parity: ?Z,
    content: ?Z,
    allow_missing_data: c_int,
    result: *NativeCapacity,
) c_int;
extern fn hv_snapraid_ensure_data_dir(fd: c_int, data: Z) c_int;

fn canonical(path: []const u8) bool {
    if (path.len < 2 or path.len >= linux.PATH_MAX or path[0] != '/') return false;
    if (std.mem.indexOfScalar(u8, path, 0) != null) return false;
    var parts = std.mem.splitScalar(u8, path[1..], '/');
    while (parts.next()) |part| {
        if (part.len == 0 or part.len > linux.NAME_MAX or
            std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, "..")) return false;
    }
    return true;
}

fn fileError(err: linux.E) error{ Conflict, SnapraidIoFailure } {
    return switch (err) {
        .AGAIN, .EXIST, .INVAL, .LOOP, .NOTDIR, .NOENT, .STALE => error.Conflict,
        else => error.SnapraidIoFailure,
    };
}

fn checkDirectory(fd: linux.fd_t, final: bool, private: bool) !void {
    var stat: linux.Statx = undefined;
    const rc = linux.statx(fd, "", linux.AT.EMPTY_PATH, .{ .UID = true, .MODE = true }, &stat);
    if (linux.errno(rc) != .SUCCESS or !stat.mask.MODE or !stat.mask.UID)
        return error.SnapraidIoFailure;
    if (stat.uid != 0 and stat.uid != linux.geteuid()) return error.Conflict;
    // A sticky directory such as /tmp may contain a private child. Never place
    // a config, lock or journal file directly in a shared writable directory.
    if (stat.mode & 0o022 != 0 and (final or stat.mode & 0o1000 == 0)) return error.Conflict;
    if (private and (stat.uid != linux.geteuid() or stat.mode & 0o777 != 0o700))
        return error.Conflict;
}

/// Pin every ancestor as we descend. In particular, O_NOFOLLOW on the last
/// component alone does not prevent an ancestor being swapped for a symlink.
fn trustedDirectory(path: []const u8, create: bool) !linux.fd_t {
    const root = linux.openat(linux.AT.FDCWD, "/", .{ .CLOEXEC = true, .DIRECTORY = true }, 0);
    if (linux.errno(root) != .SUCCESS) return error.SnapraidIoFailure;
    var dir: linux.fd_t = @intCast(root);
    errdefer _ = linux.close(dir);
    if (path.len == 1) return dir;
    var parts = std.mem.splitScalar(u8, path[1..], '/');
    while (parts.next()) |part| {
        var buf: [linux.NAME_MAX + 1]u8 = undefined;
        @memcpy(buf[0..part.len], part);
        buf[part.len] = 0;
        const name = buf[0..part.len :0];
        const final = parts.index == null;
        if (create) {
            switch (linux.errno(linux.mkdirat(dir, name, 0o700))) {
                .SUCCESS => if (linux.errno(linux.fsync(dir)) != .SUCCESS)
                    return error.SnapraidDurabilityUnknown,
                .EXIST => {},
                else => |err| return fileError(err),
            }
        }
        const rc = linux.openat(dir, name, .{
            .NOFOLLOW = true,
            .DIRECTORY = true,
            .CLOEXEC = true,
            .PATH = !create and !final,
        }, 0);
        if (linux.errno(rc) != .SUCCESS) return fileError(linux.errno(rc));
        _ = linux.close(dir);
        dir = @intCast(rc);
        try checkDirectory(dir, final, create and final);
    }
    return dir;
}

pub fn initRoot(path: Path) !void {
    if (!canonical(path)) return error.Conflict;
    _ = linux.close(try trustedDirectory(path, true));
}

const File = struct {
    dir: linux.fd_t,
    name: Path,

    fn locate(path: Path) !File {
        if (!canonical(path)) return error.Conflict;
        const split = std.mem.lastIndexOfScalar(u8, path, '/').?;
        const name = path[split + 1 ..];
        if (std.mem.endsWith(u8, name, ".hivedenz.lock")) return error.Conflict;
        return .{ .dir = try trustedDirectory(path[0..@max(1, split)], false), .name = name };
    }
};

/// A missing leaf is distinct from an empty file. Missing or unsafe parent
/// directories are errors: they cannot establish that a slot is unoccupied.
pub fn read(a: std.mem.Allocator, path: Path) !?[]const u8 {
    const file = try File.locate(path);
    defer _ = linux.close(file.dir);
    var size: u64 = 0;
    const fd = hv_snapraid_open(file.dir, file.name, &size);
    if (fd == -@as(c_int, @backingInt(linux.E.NOENT))) return null;
    if (fd < 0) return fileError(@fromBackingInt(@intCast(-fd)));
    defer _ = linux.close(fd);
    if (size > max_bytes) return error.SnapraidIoFailure;
    const bytes = try a.alloc(u8, @intCast(size));
    errdefer a.free(bytes);
    const rc = hv_snapraid_read(file.dir, file.name, fd, bytes.ptr, bytes.len);
    if (rc < 0) return fileError(@fromBackingInt(@intCast(-rc)));
    return bytes;
}

/// Null expected means create-only. Null desired removes just this file.
pub fn replace(path: Path, expected: ?[]const u8, desired: ?[]const u8) !void {
    const old_size = if (expected) |bytes| bytes.len else 0;
    const new_size = if (desired) |bytes| bytes.len else 0;
    if (@max(old_size, new_size) > max_bytes) return error.SnapraidIoFailure;
    const file = try File.locate(path);
    defer _ = linux.close(file.dir);
    const rc = hv_snapraid_replace(
        file.dir,
        file.name,
        if (expected) |bytes| bytes.ptr else null,
        old_size,
        if (desired) |bytes| bytes.ptr else null,
        new_size,
    );
    if (rc > 0) return error.SnapraidDurabilityUnknown;
    if (rc < 0) return fileError(@fromBackingInt(@intCast(-rc)));
}

fn unitAction(unit: Path, action: UnitAction, config: ?Path) !void {
    if (!std.mem.startsWith(u8, unit, "snapraidd") or !std.mem.endsWith(u8, unit, ".service") or
        unit.len > 128 or std.mem.endsWith(u8, unit, "@.service")) return error.Conflict;
    for (unit) |c| {
        if (!std.ascii.isAlphanumeric(c) and std.mem.indexOfScalar(u8, "@._-", c) == null)
            return error.Conflict;
    }
    if (hv_snapraid_unit(unit, action, if (config) |p| p.ptr else null) != 0)
        return error.SnapraidServiceFailure;
}

/// Only pass the fixed service configured for a local slot. systemd readiness
/// does not replace the caller's subsequent REST engine_conf and state checks.
pub fn service(unit: Path, start: bool) !void {
    try unitAction(unit, if (start) .start else .stop, null);
}

pub fn requireCondition(unit: Path, path: Path) !void {
    if (!canonical(path)) return error.Conflict;
    try unitAction(unit, .condition, path);
}

pub fn requireInactive(unit: Path) !void {
    try unitAction(unit, .inactive, null);
}

pub fn requireRunning(unit: Path) !void {
    try unitAction(unit, .running, null);
}

pub fn requireEmpty(path: Path) !void {
    try requireEmptyDirectory(path, false);
}

pub fn requireEmptyReplacement(path: Path, mountpoint: Path) !void {
    try requireEmptyDirectory(path, std.mem.eql(u8, path, mountpoint));
}

fn requireEmptyDirectory(path: Path, allow_lost_found: bool) !void {
    if (!canonical(path)) return error.Conflict;
    const fd = hv_snapraid_directory(path);
    if (fd < 0) return error.SnapraidTargetMismatch;
    defer _ = linux.close(fd);
    if (linux.errno(linux.faccessat(fd, ".", linux.W_OK | linux.X_OK, 0)) != .SUCCESS)
        return error.SnapraidTargetMismatch;
    const dir: std.Io.Dir = .{ .handle = fd };
    var it = dir.iterate();
    var threaded: std.Io.Threaded = .init_single_threaded;
    while (it.next(threaded.io()) catch return error.SnapraidIoFailure) |entry| {
        if (!allow_lost_found or !std.mem.eql(u8, entry.name, "lost+found") or entry.kind != .directory)
            return error.Conflict;
        var child_path: [linux.PATH_MAX]u8 = undefined;
        try requireEmptyDirectory(try std.fmt.bufPrintSentinel(&child_path, "{s}/lost+found", .{path}, 0), false);
    }
}

pub const Identity = extern struct { major: u32, minor: u32, mount_id: u64 };

pub const Discovered = struct {
    disk_id: []const u8,
    uuid: []const u8,
    unique_mount_id: u64,
    read_only: bool,
};

const NativeDiscovered = extern struct {
    uuid: [256]u8,
    read_only: c_int,
};

fn uniqueMountStat(fd: linux.fd_t, stat: *linux.Statx) !void {
    const rc = linux.statx(fd, "", linux.AT.EMPTY_PATH, .{
        .MNT_ID_UNIQUE = true,
        .INO = true,
    }, stat);
    if (linux.errno(rc) != .SUCCESS or !stat.mask.MNT_ID_UNIQUE or !stat.mask.INO or
        stat.mnt_id == 0) return error.SnapraidTargetMismatch;
}

/// The caller owns both returned strings. A regular mountinfo ID alone is
/// recyclable; use the pinned mount's unique kernel ID for later comparisons.
pub fn discover(
    io: std.Io,
    allocator: std.mem.Allocator,
    path: [:0]const u8,
    observed_mount_id: u64,
) !Discovered {
    if (!canonical(path) or observed_mount_id == 0) return error.SnapraidTargetMismatch;
    const fd = hv_snapraid_directory(path);
    if (fd < 0) return error.SnapraidTargetMismatch;
    defer _ = linux.close(fd);
    var pinned_stat: linux.Statx = undefined;
    try uniqueMountStat(fd, &pinned_stat);

    var identity: Identity = undefined;
    var native: NativeDiscovered = undefined;
    if (hv_snapraid_discover(fd, path, observed_mount_id, &identity, &native) != 0)
        return error.SnapraidTargetMismatch;
    var disk_id: [256:0]u8 = undefined;
    blocks.discoverParentDiskId(io, identity.major, identity.minor, &disk_id) catch
        return error.SnapraidTargetMismatch;

    const visible = hv_snapraid_directory(path);
    if (visible < 0) return error.SnapraidTargetMismatch;
    defer _ = linux.close(visible);
    var visible_stat: linux.Statx = undefined;
    try uniqueMountStat(visible, &visible_stat);
    if (visible_stat.mnt_id != pinned_stat.mnt_id or visible_stat.ino != pinned_stat.ino)
        return error.SnapraidTargetMismatch;

    const owned_disk_id = try allocator.dupe(u8, std.mem.sliceTo(&disk_id, 0));
    errdefer allocator.free(owned_disk_id);
    return .{
        .disk_id = owned_disk_id,
        .uuid = try allocator.dupe(u8, std.mem.sliceTo(&native.uuid, 0)),
        .unique_mount_id = pinned_stat.mnt_id,
        .read_only = native.read_only != 0,
    };
}

pub const Capacity = struct {
    total_bytes: u64,
    available_bytes: u64,
    used_bytes: u64,
    parity_bytes: u64,
    parity_exists: bool,
    content_exists: bool,
};

const NativeCapacity = extern struct {
    total: u64 = 0,
    available: u64 = 0,
    used: u64 = 0,
    parity: u64 = 0,
    parity_exists: c_int = 0,
    content_exists: c_int = 0,
};

fn uuidZ(uuid: []const u8, buf: *[256]u8) !Path {
    if (uuid.len == 0 or uuid.len >= buf.len or std.mem.indexOfScalar(u8, uuid, 0) != null)
        return error.SnapraidTargetMismatch;
    @memcpy(buf[0..uuid.len], uuid);
    buf[uuid.len] = 0;
    return buf[0..uuid.len :0];
}

pub fn uuidMatches(fd: linux.fd_t, uuid: []const u8) !bool {
    var buf: [256]u8 = undefined;
    const rc = hv_snapraid_uuid_matches(fd, try uuidZ(uuid, &buf));
    if (rc < 0) return error.SnapraidIoFailure;
    return rc == 1;
}

const Mount = struct {
    fd: linux.fd_t,
    identity: Identity,

    fn open(target: t.Target, check_data: bool) !Mount {
        if (!canonical(target.mountpoint)) return error.SnapraidTargetMismatch;
        const fd = hv_snapraid_directory(target.mountpoint);
        if (fd < 0) return error.SnapraidTargetMismatch;
        errdefer _ = linux.close(fd);
        var id: Identity = undefined;
        var uuid: [256]u8 = undefined;
        const rc = hv_snapraid_mount(
            fd,
            target.mountpoint,
            try uuidZ(target.uuid, &uuid),
            if (check_data and target.data != null) target.data.?.ptr else null,
            &id,
        );
        if (rc != 0) return error.SnapraidTargetMismatch;
        var threaded: std.Io.Threaded = .init_single_threaded;
        blocks.verifyParentDisk(threaded.io(), id.major, id.minor, target.disk_id) catch
            return error.SnapraidTargetMismatch;
        return .{ .fd = fd, .identity = id };
    }
};

pub fn mountIdentity(target: t.Target) !Identity {
    const mount = try Mount.open(target, false);
    defer _ = linux.close(mount.fd);
    if (hv_snapraid_same_mount(mount.fd, target.mountpoint) == 0)
        return error.SnapraidTargetMismatch;
    return mount.identity;
}

fn relative(root: Path, path: ?Path, allow_root: bool) !?Z {
    const p = path orelse return null;
    if (!canonical(p) or !std.mem.startsWith(u8, p, root)) return error.SnapraidTargetMismatch;
    if (allow_root and p.len == root.len) return ".";
    if (p.len == root.len or p[root.len] != '/') return error.SnapraidTargetMismatch;
    return p[root.len + 1 ..].ptr;
}

fn inspectWithOptions(target: t.Target, allow_missing_data: bool) !Capacity {
    const data = try relative(target.mountpoint, target.data, true);
    const parity = try relative(target.mountpoint, target.parity, false);
    const content = try relative(target.mountpoint, target.content, false);
    const mount = try Mount.open(target, true);
    defer _ = linux.close(mount.fd);
    var result: NativeCapacity = .{};
    if (hv_snapraid_capacity(mount.fd, data, parity, content, @intFromBool(allow_missing_data), &result) != 0 or
        hv_snapraid_same_mount(mount.fd, target.mountpoint) == 0)
        return error.SnapraidTargetMismatch;
    return .{
        .total_bytes = result.total,
        .available_bytes = result.available,
        .used_bytes = result.used,
        .parity_bytes = result.parity,
        .parity_exists = result.parity_exists != 0,
        .content_exists = result.content_exists != 0,
    };
}

/// Parity headroom for an existing file includes its allocated blocks, never
/// its apparent size (a sparse parity file need not have backing blocks).
pub fn inspect(target: t.Target) !Capacity {
    return inspectWithOptions(target, false);
}

pub fn inspectSetup(target: t.Target) !Capacity {
    return inspectWithOptions(target, true);
}

pub fn ensureDataDirectory(target: t.Target) !void {
    const data = try relative(target.mountpoint, target.data, true) orelse return;
    if (std.mem.eql(u8, std.mem.span(data), ".")) return;
    const mount = try Mount.open(target, true);
    defer _ = linux.close(mount.fd);
    if (hv_snapraid_ensure_data_dir(mount.fd, data) != 0 or
        hv_snapraid_same_mount(mount.fd, target.mountpoint) == 0)
        return error.SnapraidTargetMismatch;
}

pub fn verify(target: t.Target) !void {
    _ = try inspect(target);
}

test "snapraid platform CAS rejects stale edits and preserves mode across replacement" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(std.testing.io, ".", a);
    defer a.free(base);
    const root = try a.printSentinel("{s}/state/changes", .{base}, 0);
    defer a.free(root);
    try initRoot(root);
    try initRoot(root);
    const path = try a.printSentinel("{s}/snapraid.conf", .{root}, 0);
    defer a.free(path);
    try std.testing.expect((try read(a, path)) == null);
    try replace(path, null, "# old\r\n");
    try std.testing.expectError(error.Conflict, replace(path, null, "clobber"));
    try std.testing.expectError(error.Conflict, replace(path, "# OLD\r\n", "stale"));
    try std.testing.expectError(error.Conflict, replace(path, "# OLD\r\n", null));
    const before = try read(a, path);
    defer a.free(before.?);
    try std.testing.expectEqualStrings("# old\r\n", before.?);
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.fchmodat(
        linux.AT.FDCWD,
        path,
        0o640,
    )));
    const fd = linux.openat(linux.AT.FDCWD, path, .{ .CLOEXEC = true }, 0);
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(fd));
    defer _ = linux.close(@intCast(fd));
    const attr = "user.hivedenz.test";
    const value = "original";
    const set = linux.fsetxattr(@intCast(fd), attr, value, value.len, 0);
    const supports_attrs = linux.errno(set) != .OPNOTSUPP;
    if (supports_attrs) try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(set));
    try replace(path, before, "");
    const empty = try read(a, path);
    defer a.free(empty.?);
    try std.testing.expectEqualStrings("", empty.?);
    var stat: linux.Statx = undefined;
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.statx(
        linux.AT.FDCWD,
        path,
        0,
        .{ .MODE = true },
        &stat,
    )));
    try std.testing.expectEqual(@as(u16, 0o640), stat.mode & 0o777);
    if (supports_attrs) {
        var buf: [32]u8 = undefined;
        const n = linux.getxattr(path, attr, &buf, buf.len);
        try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(n));
        try std.testing.expectEqualStrings(value, buf[0..n]);
    }
    try replace(path, empty, null);
    try std.testing.expect((try read(a, path)) == null);
}

test "snapraid platform refuses symlinks, hardlinks, lock substitution and shared state" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(base);
    const path = try a.printSentinel("{s}/slot", .{base}, 0);
    defer a.free(path);
    const nested = try a.printSentinel("{s}/slot/config", .{base}, 0);
    defer a.free(nested);
    try tmp.dir.symLink(io, ".", "slot", .{});
    try std.testing.expectError(error.Conflict, read(a, path));
    try std.testing.expectError(error.Conflict, replace(nested, null, "new"));
    try std.testing.expectError(error.Conflict, initRoot(nested));
    try tmp.dir.deleteFile(io, "slot");
    try tmp.dir.symLink(io, "other", "slot.hivedenz.lock", .{});
    try std.testing.expectError(error.Conflict, replace(path, null, "new"));
    try tmp.dir.deleteFile(io, "slot.hivedenz.lock");
    try replace(path, null, "safe");
    const dir = tmp.dir.handle;
    {
        const lock = linux.openat(dir, "slot.hivedenz.lock", .{ .CLOEXEC = true }, 0);
        try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(lock));
        defer _ = linux.close(@intCast(lock));
        const locked = linux.flock(@intCast(lock), 2 | 4); // LOCK_EX | LOCK_NB
        try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(locked));
        try std.testing.expectError(error.Conflict, replace(path, "safe", "racing edit"));
    }
    const rc = linux.linkat(dir, "slot", dir, "other", 0);
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(rc));
    try std.testing.expectError(error.Conflict, read(a, path));
    try std.testing.expectError(error.Conflict, replace(path, "safe", null));
    try tmp.dir.deleteFile(io, "other");
    const retained = (try read(a, path)).?;
    defer a.free(retained);
    try std.testing.expectEqualStrings("safe", retained);
    try tmp.dir.deleteFile(io, "slot");
    try tmp.dir.createDir(io, "slot", .default_dir);
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.fchmodat(dir, "slot", 0o755)));
    try std.testing.expectError(error.Conflict, initRoot(path));
}

test "snapraid platform rejects nonempty replacements, unsafe metadata and stale content temp" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(base);
    try requireEmpty(base);
    try tmp.dir.createDir(io, "lost+found", .default_dir);
    try requireEmptyReplacement(base, base);
    try tmp.dir.writeFile(io, .{ .sub_path = "lost+found/recovered", .data = "retain" });
    try std.testing.expectError(error.Conflict, requireEmptyReplacement(base, base));
    try tmp.dir.deleteFile(io, "lost+found/recovered");
    try tmp.dir.writeFile(io, .{ .sub_path = ".hidden", .data = "bytes" });
    try std.testing.expectError(error.Conflict, requireEmpty(base));
    var cap: NativeCapacity = .{};
    const fd = tmp.dir.handle;
    try std.testing.expectEqual(0, hv_snapraid_capacity(fd, ".", "parity", "content", 0, &cap));
    try std.testing.expect(cap.total != 0 and cap.available <= cap.total and cap.parity_exists == 0);
    try tmp.dir.writeFile(io, .{ .sub_path = "files", .data = "not-a-dir" });
    try std.testing.expect(hv_snapraid_capacity(fd, "files", null, null, 1, &cap) != 0);
    try std.testing.expect(hv_snapraid_ensure_data_dir(fd, "files") != 0);
    try tmp.dir.deleteFile(io, "files");
    try std.testing.expect(hv_snapraid_capacity(fd, "files", null, null, 0, &cap) != 0);
    try std.testing.expectEqual(0, hv_snapraid_capacity(fd, "files", null, null, 1, &cap));
    try std.testing.expectEqual(0, hv_snapraid_ensure_data_dir(fd, "media/files"));
    try tmp.dir.writeFile(io, .{ .sub_path = "media/files/keep.txt", .data = "ok" });
    try std.testing.expectEqual(0, hv_snapraid_ensure_data_dir(fd, "media/files"));
    var buf: [8]u8 = undefined;
    const kept = try tmp.dir.readFile(io, "media/files/keep.txt", &buf);
    try std.testing.expectEqualStrings("ok", kept);
    try tmp.dir.writeFile(io, .{ .sub_path = "content.tmp", .data = "retain" });
    try std.testing.expect(hv_snapraid_capacity(fd, null, null, "content", 0, &cap) != 0);
    try tmp.dir.deleteFile(io, "content.tmp");
    try tmp.dir.symLink(io, ".hidden", "content.lock", .{});
    try std.testing.expect(hv_snapraid_capacity(fd, null, null, "content", 0, &cap) != 0);
    try tmp.dir.symLink(io, ".hidden", "parity", .{});
    try std.testing.expect(hv_snapraid_capacity(fd, null, "parity", null, 0, &cap) != 0);
    const target: t.Target = .{
        .id = "test",
        .mountpoint = base,
        .uuid = "missing",
        .disk_id = "unmounted",
        .data = base,
    };
    try std.testing.expectError(error.SnapraidTargetMismatch, verify(target));
    try std.testing.expectError(error.SnapraidTargetMismatch, mountIdentity(target));
}

test "snapraid discovery rejects an ordinary directory and its symlink" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(base);
    const alias = try a.printSentinel("{s}/alias", .{base}, 0);
    defer a.free(alias);
    try tmp.dir.symLink(io, ".", "alias", .{});

    var stat: linux.Statx = undefined;
    const rc = linux.statx(tmp.dir.handle, "", linux.AT.EMPTY_PATH, .{ .MNT_ID = true }, &stat);
    if (linux.errno(rc) != .SUCCESS or !stat.mask.MNT_ID) return error.SkipZigTest;
    try std.testing.expectError(error.SnapraidTargetMismatch, discover(io, a, base, stat.mnt_id));
    try std.testing.expectError(error.SnapraidTargetMismatch, discover(io, a, alias, stat.mnt_id));
}

test "snapraid platform rejects paths outside the verified mount and arbitrary unit control" {
    try std.testing.expectError(error.SnapraidTargetMismatch, relative("/mnt/a", "/mnt/ab", true));
    try std.testing.expectError(error.SnapraidTargetMismatch, relative("/mnt/a", "/mnt/a", false));
    try std.testing.expectError(error.SnapraidTargetMismatch, relative("/mnt/a", "/mnt/a/../x", true));
    try std.testing.expectError(error.Conflict, service("sshd.service", false));
    try std.testing.expectError(error.Conflict, service("snapraidd@.service", true));
    try std.testing.expectError(error.Conflict, service("snapraidd@a\x00b.service", true));
    try std.testing.expectError(error.Conflict, requireCondition("snapraidd.service", "../bad"));
}
