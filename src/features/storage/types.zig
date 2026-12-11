const std = @import("std");

pub const MountOptions = struct {
    device_name: []const u8,
    name: []const u8,
    fs_type: []const u8,
    read_only: bool = true,
    persistent: bool = false,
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
