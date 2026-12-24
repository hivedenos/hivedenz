const std = @import("std");
const mounts = @import("../mounts.zig");
const within = @import("../../../features/storage/types.zig").pathWithin;
const linux = std.os.linux;

pub fn validatePath(path: []const u8) !void {
    if (path.len == 0 or path.len > linux.PATH_MAX - 32 or path[0] != '/' or
        !std.unicode.utf8ValidateSlice(path)) return error.InvalidRequest;
    if (path.len == 1) return;
    var parts = std.mem.splitScalar(u8, path[1..], '/');
    while (parts.next()) |part| {
        if (part.len == 0 or part.len > linux.NAME_MAX or
            std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, "..")) return error.InvalidRequest;
        for (part) |byte| if (byte < ' ' or byte == 127) return error.InvalidRequest;
    }
}

pub fn isSystemPath(path: []const u8) bool {
    if (std.mem.eql(u8, path, "/") or std.mem.eql(u8, path, "/home")) return true;
    const reserved = [_][]const u8{
        "/bin",  "/boot", "/dev", "/efi",  "/etc", "/lib", "/lib32", "/lib64", "/opt",
        "/proc", "/root", "/run", "/sbin", "/sys", "/tmp", "/usr",   "/var",
    };
    for (reserved) |root| if (within(path, root)) return true;
    return false;
}

pub fn openDirectory(path: [:0]const u8) !linux.fd_t {
    const How = extern struct { flags: u64, mode: u64 = 0, resolve: u64 };
    const flags: linux.O = .{ .PATH = true, .DIRECTORY = true, .CLOEXEC = true };
    const how: How = .{
        .flags = @as(u32, @bitCast(flags)),
        .resolve = 0x04, // RESOLVE_NO_SYMLINKS, including procfs magic links.
    };
    const rc = linux.syscall4(.openat2, @bitCast(@as(isize, linux.AT.FDCWD)), @intFromPtr(path.ptr), @intFromPtr(&how), @sizeOf(How));
    return switch (linux.errno(rc)) {
        .SUCCESS => @intCast(rc),
        .NOENT => error.FileNotFound,
        .NOTDIR, .LOOP, .XDEV, .STALE => error.Conflict,
        .ACCES, .PERM => error.AccessDenied,
        else => error.IoFailure,
    };
}

pub const Target = struct {
    parent: linux.fd_t,
    path: [:0]const u8,

    pub fn open(path: [:0]const u8, buffer: []u8) !Target {
        const parent_path = std.fs.path.dirname(path) orelse return error.InvalidRequest;
        var parent_buffer: [linux.PATH_MAX]u8 = undefined;
        const parent = try openDirectory(try std.fmt.bufPrintSentinel(&parent_buffer, "{s}", .{parent_path}, 0));
        errdefer _ = linux.close(parent);
        return .{
            .parent = parent,
            .path = try std.fmt.bufPrintSentinel(buffer, "/proc/self/fd/{d}/{s}", .{ parent, std.fs.path.basename(path) }, 0),
        };
    }

    pub fn close(self: Target) void {
        _ = linux.close(self.parent);
    }

    pub fn inspect(self: Target) !linux.Statx {
        const stat = try mounts.inspect(self.path);
        if (stat.mode & linux.S.IFMT != linux.S.IFDIR) return error.Conflict;
        return stat;
    }
};

test "external mounts reject ambiguous paths and distinguish system paths from siblings" {
    for ([_][]const u8{ "", "mnt/data", "/mnt//data", "/mnt/./data", "/mnt/../etc", "/mnt/data/", "/mnt/a\x00b", "/mnt/a\nb" }) |path| {
        try std.testing.expectError(error.InvalidRequest, validatePath(path));
    }
    for ([_][]const u8{ "/", "/home", "/boot/efi", "/var/lib", "/proc/self" }) |path| {
        try validatePath(path);
        try std.testing.expect(isSystemPath(path));
    }
    for ([_][]const u8{ "/mnt/back up", "/srv/archive", "/var-data", "/home/archive" }) |path| {
        try validatePath(path);
        try std.testing.expect(!isSystemPath(path));
    }
}

test "external mounts reject directory symlinks before acting" {
    const root = try openDirectory("/");
    defer _ = linux.close(root);
    try std.testing.expectError(error.Conflict, openDirectory("/proc/self"));
}
