const std = @import("std");
const types = @import("../types.zig");

pub const Slot = struct {
    id: []const u8,
    config_path: [:0]const u8,
    origin: []const u8,
    credentials_file: ?[:0]const u8 = null,
    unit: ?[:0]const u8 = null,
    allow_settings: bool = false,
    allow_recovery: bool = false,
    allow_jobs: bool = false,
    allow_management: bool = false,
};

pub const Target = struct {
    id: []const u8,
    disk_id: []const u8,
    uuid: []const u8,
    retired_disk_id: ?[]const u8 = null,
    replacement_min_bytes: ?u64 = null,
    mountpoint: [:0]const u8,
    data: ?[:0]const u8 = null,
    parity: ?[:0]const u8 = null,
    content: ?[:0]const u8 = null,
};

fn same(x: []const u8, y: []const u8) bool {
    return std.mem.eql(u8, x, y);
}

pub fn validate(root: [:0]const u8, slots: []const Slot, targets: []const Target) !void {
    if (slots.len > 16 or targets.len > 128) return error.InvalidConfiguration;
    try types.validateMergerfsPath(root);
    for (slots, 0..) |s, i| {
        try types.validateName(s.id);
        try types.validateMergerfsPath(s.config_path);
        if (types.pathWithin(s.config_path, root)) return error.InvalidConfiguration;
        if (s.credentials_file) |p| try types.validateMergerfsPath(p);
        if (s.allow_management and s.unit == null) return error.InvalidConfiguration;
        if (s.unit) |unit| {
            if (!std.mem.startsWith(u8, unit, "snapraidd") or !std.mem.endsWith(u8, unit, ".service") or unit.len > 128) return error.InvalidConfiguration;
            for (unit) |c| if (!std.ascii.isAlphanumeric(c) and std.mem.indexOfScalar(u8, "@._-", c) == null) return error.InvalidConfiguration;
        }
        const uri = std.Uri.parse(s.origin) catch return error.InvalidConfiguration;
        const host = (uri.host orelse return error.InvalidConfiguration).percent_encoded;
        if ((!same(uri.scheme, "https") and !same(uri.scheme, "http")) or
            (!same(host, "127.0.0.1") and !same(host, "[::1]") and !same(host, "localhost")) or
            uri.user != null or uri.password != null or uri.query != null or uri.fragment != null or
            !uri.path.isEmpty() or uri.port == 0) return error.InvalidConfiguration;
        for (slots[0..i]) |p| {
            if (same(s.id, p.id) or same(s.origin, p.origin) or same(s.config_path, p.config_path) or
                (s.unit != null and p.unit != null and same(s.unit.?, p.unit.?))) return error.InvalidConfiguration;
        }
        for (slots) |other| if (other.credentials_file) |file| {
            if (same(file, s.config_path)) return error.InvalidConfiguration;
        };
    }
    for (targets) |target| {
        if (types.pathWithin(root, target.mountpoint)) return error.InvalidConfiguration;
        for (slots) |s| if (types.pathWithin(s.config_path, target.mountpoint)) return error.InvalidConfiguration;
    }
    try validateTargets(targets);
}

pub fn validateTargets(targets: []const Target) !void {
    for (targets, 0..) |t, i| {
        try types.validateName(t.id);
        try types.validateName(t.uuid);
        if (!validDiskId(t.disk_id) or (t.retired_disk_id == null) != (t.replacement_min_bytes == null)) return error.InvalidConfiguration;
        if (t.retired_disk_id) |retired| {
            if (!validDiskId(retired) or same(retired, t.disk_id) or t.replacement_min_bytes.? < 8 * 1024 * 1024)
                return error.InvalidConfiguration;
            _ = try replacementUuid(t.uuid);
            for (targets, 0..) |other, j| {
                if (i != j and (same(other.disk_id, t.disk_id) or same(other.disk_id, retired) or
                    (other.retired_disk_id != null and same(other.retired_disk_id.?, retired))))
                    return error.InvalidConfiguration;
            }
        }
        try types.validateMergerfsPath(t.mountpoint);
        if (t.data == null and t.parity == null and t.content == null) return error.InvalidConfiguration;
        for ([_]?[:0]const u8{ t.data, t.parity, t.content }) |v| if (v) |p| {
            try types.validateMergerfsPath(p);
            if (!types.pathWithin(p, t.mountpoint)) return error.InvalidConfiguration;
        };
        if (t.parity) |p| if (same(p, t.mountpoint) or (t.content != null and same(p, t.content.?))) return error.InvalidConfiguration;
        if (t.content) |p| {
            if (same(p, t.mountpoint)) return error.InvalidConfiguration;
            if (t.parity) |parity| {
                if (std.mem.startsWith(u8, parity, p)) {
                    const suffix = parity[p.len..];
                    if (same(suffix, ".tmp") or same(suffix, ".lock")) return error.InvalidConfiguration;
                }
            }
        }
        for (targets[0..i]) |p| {
            if (same(t.id, p.id) or std.ascii.eqlIgnoreCase(t.uuid, p.uuid) or types.pathWithin(t.mountpoint, p.mountpoint) or types.pathWithin(p.mountpoint, t.mountpoint)) return error.InvalidConfiguration;
        }
    }
}

fn validDiskId(id: []const u8) bool {
    return id.len != 0 and id.len <= 255 and std.mem.indexOfScalar(u8, id, 0) == null;
}

pub fn replacementUuid(uuid: []const u8) ![16]u8 {
    if (uuid.len != 36) return error.InvalidConfiguration;
    var hex: [32]u8 = undefined;
    var len: usize = 0;
    for (uuid, 0..) |byte, i| {
        switch (i) {
            8, 13, 18, 23 => if (byte != '-') return error.InvalidConfiguration,
            else => {
                if (!std.ascii.isHex(byte)) return error.InvalidConfiguration;
                hex[len] = byte;
                len += 1;
            },
        }
    }
    var result: [16]u8 = undefined;
    _ = std.fmt.hexToBytes(&result, &hex) catch return error.InvalidConfiguration;
    if (std.mem.allEqual(u8, &result, 0)) return error.InvalidConfiguration;
    return result;
}

test "snapraid replacement UUID preserves bytes and rejects nil and malformed UUIDs" {
    const uuid = try replacementUuid("01234567-89ab-CD03-B456-781234567890");
    try std.testing.expectEqualSlices(u8, &.{ 1, 35, 69, 103, 137, 171, 205, 3, 180, 86, 120, 18, 52, 86, 120, 144 }, &uuid);
    try std.testing.expectError(error.InvalidConfiguration, replacementUuid("00000000-0000-0000-0000-000000000000"));
    try std.testing.expectError(error.InvalidConfiguration, replacementUuid("012345678-9ab-cd03-b456-781234567890"));
}
test "snapraid rejects credentials in origins, unit injection and out-of-root targets" {
    var s: Slot = .{ .id = "media", .origin = "http://127.0.0.1:8080", .config_path = "/etc/snapraid.conf" };
    const root = "/var/lib/hivedenz/snapraid";
    try validate(root, &.{s}, &.{});
    s.unit = "snapraidd;rm.service";
    try std.testing.expectError(error.InvalidConfiguration, validate(root, &.{s}, &.{}));
    s.unit = null;
    s.origin = "http://localhost@evil.test";
    try std.testing.expectError(error.InvalidConfiguration, validate(root, &.{s}, &.{}));
    try std.testing.expectError(error.InvalidConfiguration, validate(root, &.{}, &.{.{ .id = "a", .disk_id = "serial", .uuid = "uuid", .mountpoint = "/mnt/a", .data = "/mnt/ab" }}));
}
