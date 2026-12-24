const std = @import("std");
const linux = std.os.linux;

pub const Options = struct {
    read_only: bool = false,
};

pub const Error = error{
    AccessDenied,
    Busy,
    FileNotFound,
    NotDirectory,
    NotBlockDevice,
    ReadOnly,
    UnsupportedFilesystem,
    InvalidMount,
    SystemResources,
    IoFailure,
    SymlinkLoop,
    NameTooLong,
    Unexpected,
};

pub fn mount(
    source: [:0]const u8,
    target: [:0]const u8,
    fs_type: [:0]const u8,
    read_only: bool,
    subvolume_id: ?u64,
) !void {
    var flags: u32 = linux.MS.NODEV | linux.MS.NOSUID | linux.MS.NOEXEC | linux.MS.RELATIME;

    if (read_only) flags |= linux.MS.RDONLY;
    var buffer: ["norecovery,subvolid=".len + 20 + 1]u8 = undefined;
    const data = if (std.mem.eql(u8, fs_type, "btrfs"))
        btrfsOptions(&buffer, read_only, subvolume_id)
    else
        null;

    try check(linux.mount(
        source.ptr,
        target.ptr,
        fs_type.ptr,
        flags,
        if (data) |options| @intFromPtr(options.ptr) else 0,
    ));
}

fn btrfsOptions(buffer: []u8, read_only: bool, subvolume_id: ?u64) ?[:0]const u8 {
    if (subvolume_id) |id| {
        const prefix = if (read_only) "norecovery," else "";
        return std.fmt.bufPrintSentinel(buffer, "{s}subvolid={d}", .{ prefix, id }, 0) catch unreachable;
    }
    return if (read_only) "norecovery" else null;
}

test "Btrfs mount options keep recovery and subvolume selection independent" {
    var buffer: ["norecovery,subvolid=".len + 20 + 1]u8 = undefined;
    try std.testing.expectEqualStrings("norecovery", btrfsOptions(&buffer, true, null).?);
    try std.testing.expectEqualStrings("subvolid=5", btrfsOptions(&buffer, false, 5).?);
    try std.testing.expectEqualStrings(
        "norecovery,subvolid=18446744073709551615",
        btrfsOptions(&buffer, true, std.math.maxInt(u64)).?,
    );
}

pub fn mountWithOptions(source: [:0]const u8, target: [:0]const u8, fs_type: [:0]const u8, flags: u32, data: [:0]const u8) !void {
    try check(linux.mount(source.ptr, target.ptr, fs_type.ptr, flags, if (data.len == 0) 0 else @intFromPtr(data.ptr)));
}

pub fn unmount(target: [:0]const u8) !void {
    try check(linux.umount2(target.ptr, linux.UMOUNT_NOFOLLOW));
}

pub fn inspect(path: [:0]const u8) !linux.Statx {
    var stat: linux.Statx = undefined;

    try check(linux.statx(
        linux.AT.FDCWD,
        path.ptr,
        linux.AT.SYMLINK_NOFOLLOW,
        .{ .TYPE = true, .MNT_ID = true },
        &stat,
    ));

    if (!stat.mask.TYPE or !stat.mask.MNT_ID) {
        return error.MountIdentityUnavailable;
    }

    return stat;
}

fn check(result: usize) Error!void {
    // These syscalls return zero on success, or a negated errno.
    if (result == 0) return;

    const errno: linux.E = @as(linux.E, @fromBackingInt(@intCast(0 -% result)));

    return switch (errno) {
        .ACCES, .PERM => error.AccessDenied,
        .BUSY => error.Busy,
        .NOENT => error.FileNotFound,
        .NOTDIR => error.NotDirectory,
        .NOTBLK => error.NotBlockDevice,
        .ROFS => error.ReadOnly,
        .NODEV => error.UnsupportedFilesystem,
        .INVAL => error.InvalidMount,
        .NOMEM => error.SystemResources,
        .IO => error.IoFailure,
        .LOOP => error.SymlinkLoop,
        .NAMETOOLONG => error.NameTooLong,
        else => error.Unexpected,
    };
}
