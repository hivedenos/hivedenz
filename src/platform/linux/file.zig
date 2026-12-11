const std = @import("std");
const linux = std.os.linux;

pub const cwd = linux.AT.FDCWD;

pub fn result(value: usize) !usize {
    const n: isize = @bitCast(value);
    if (n >= 0 or n <= -4095) return value;

    return switch (@as(linux.E, @fromBackingInt(@intCast(-n)))) {
        .NOENT => error.NotFound,
        .EXISTS => error.Conflict,
    };
}
