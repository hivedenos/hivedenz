const std = @import("std");
const linux = std.os.linux;

pub const Options = struct {
    read_only: bool = false,
};

pub const Error = error{
    AccessDenied,
    Busy,
    PathNotFound,
    NotDirectory,
    NotBlockDevice,
    ReadOnly,
    UnsupportedFileSsystem,
    InvalidMount,
    SystemResources,
    IoFailure,
    SymlinkLoop,
    NameTooLong,
    Unexpected,
};

fn check(result: usize) Error!void {
    // These syscalls return zero on success, or a negated errno.
    if (result == 0) return;

    const errno: linux.E = @fromBackingInt(@intCast(0 -% result));

    return switch (errno) {
        .ACCES, .PERM => error.AccessDenied,
        .BUSY => error.Busy,
        .NOENT => error.PathNotFound,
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

pub fn mount(
    source: [:0]const u8,
    target: [:0]const u8,
    fs_type: [:0]const u8,
    options: Options,
) Error!void {
    var flags: u32 = linux.MS.NODEV | linux.MS.NOSUID | linux.MS.NOEXEC | linux.MS.RELATIME;

    if (options.read_only) flags |= linux.MS.RDONLY;

    try check(linux.mount(
        source.ptr,
        target.ptr,
        fs_type.ptr,
        flags,
        0,
    ));
}

pub fn umount(target: [:0]const u8) Error!void {
    try check(linux.umount2(target.ptr, linux.UMOUNT_NOFOLLOW));
}
