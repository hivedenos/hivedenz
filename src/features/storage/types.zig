const std = @import("std");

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
    read_only: bool = true,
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
