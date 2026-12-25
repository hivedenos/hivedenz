const std = @import("std");
const mergerfs = @import("../../platform/linux/storage/mergerfs.zig");

pub const mergerfs_branch_limit = 16;
pub const mergerfs_path_limit = 240;

pub const MergerfsBranch = struct {
    id: []const u8,
    mode: mergerfs.Mode = .RW,
};

pub const MergerfsMountedBranch = struct {
    mount_path: [:0]const u8,
    mount_ref: []const u8,
    mode: mergerfs.Mode,
};

pub const MergerfsMountOptions = struct {
    name: []const u8,
    branches: union(enum) {
        configured: []const MergerfsBranch,
        mounted: []const MergerfsMountedBranch,
    },
    create_policy: ?[]const u8 = null,
    read_only: bool = false,
    persistent: bool = false,
};

pub const MergerfsUpdate = union(enum) {
    branches: []const MergerfsBranch,
    create_policy: []const u8,
};

pub fn pathWithin(path: []const u8, parent: []const u8) bool {
    if (std.mem.eql(u8, path, parent)) return true;
    if (std.mem.eql(u8, parent, "/")) return std.fs.path.isAbsolute(path);
    return path.len > parent.len and path[parent.len] == '/' and
        std.mem.startsWith(u8, path, parent);
}

pub fn validateMergerfsPath(path: []const u8) !void {
    if (path.len < 2 or path.len > mergerfs_path_limit or path[0] != '/')
        return error.InvalidConfiguration;
    var parts = std.mem.splitScalar(u8, path[1..], '/');
    while (parts.next()) |part| {
        if (part.len == 0 or std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, ".."))
            return error.InvalidConfiguration;
        for (part) |byte| {
            if (!std.ascii.isAlphanumeric(byte) and byte != '.' and byte != '_' and byte != '-')
                return error.InvalidConfiguration;
        }
    }
}

test "mergerfs managed branch paths cannot encode globs or branch directives" {
    for ([_][]const u8{ "/", "/srv//a", "/srv/../a", "/srv/./a", "/a/", "/a:b", "/a=RO", "/a*", "/a,b", "/a b" }) |path| {
        try std.testing.expectError(error.InvalidConfiguration, validateMergerfsPath(path));
    }
    try validateMergerfsPath("/srv/disk-01/media_files");
    try std.testing.expect(pathWithin("/srv/pool/a", "/srv/pool"));
    try std.testing.expect(!pathWithin("/srv/poolish", "/srv/pool"));
}

pub const FormatId = [32]u8;

pub fn parseFormatId(value: []const u8) !FormatId {
    if (value.len != @sizeOf(FormatId)) return error.InvalidRequest;
    for (value) |byte| {
        if (!std.ascii.isDigit(byte) and (byte < 'a' or byte > 'f')) {
            return error.InvalidRequest;
        }
    }
    return value[0..@sizeOf(FormatId)].*;
}

pub const MountOptions = struct {
    device_name: []const u8,
    name: []const u8,
    fs_type: []const u8,
    read_only: bool = false,
    persistent: bool = false,
    subvolume_id: ?u64 = null,
};

pub fn validateName(name: []const u8) !void {
    if (name.len == 0 or name.len > 64) {
        return error.InvalidName;
    }

    for (name) |byte| {
        if (!std.ascii.isAlphanumeric(byte) and
            byte != '-' and
            byte != '_')
        {
            return error.InvalidName;
        }
    }
}
