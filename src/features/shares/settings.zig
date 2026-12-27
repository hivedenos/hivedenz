const std = @import("std");
const config = @import("../../config.zig");
const files = @import("../../platform/linux/storage/snapraid.zig");
const mounts = @import("../../platform/linux/storage/mounts.zig");
const samba = @import("service.zig");
const Allocator = std.mem.Allocator;

extern fn hv_samba_unit_detect(name: [*:0]const u8) c_int;

const units = [_][:0]const u8{ "smbd.service", "smb.service" };
const max_config_size = 64 * 1024;
const Revision = [64]u8;

pub const Unit = struct { name: []const u8, installed: bool };
pub const Settings = struct {
    revision: []const u8,
    unit: ?[]const u8,
    service_units: []const Unit,
    approved_mounts: []const [:0]const u8,
    eligible_mounts: []const [:0]const u8,
};
pub const Input = struct {
    revision: []const u8,
    unit: []const u8,
    mounts: []const [:0]const u8,
};

pub fn get(io: std.Io, arena: Allocator, path: []const u8, current: ?samba.Config) !Settings {
    const source = try read(io, arena, path, current);
    const available_units = try arena.alloc(Unit, units.len);
    for (available_units, units) |*output, name| {
        output.* = .{ .name = name, .installed = hv_samba_unit_detect(name) != 0 };
    }
    var listing = try mounts.list(arena, io, .{ .include_capacity = false });
    defer listing.deinit(arena);
    var eligible: std.ArrayList([:0]const u8) = .empty;
    for (listing.items) |item| {
        if (!std.mem.startsWith(u8, item.device, "/dev/") or
            !samba.eligibleMount(item.mount_point)) continue;
        for (eligible.items) |previous| {
            if (same(previous, item.mount_point)) break;
        } else try eligible.append(arena, try arena.dupeSentinel(u8, item.mount_point, 0));
    }
    std.mem.sort([:0]const u8, eligible.items, {}, struct {
        fn less(_: void, a: [:0]const u8, b: [:0]const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.less);
    return .{
        .revision = try arena.dupe(u8, &revision(source.bytes)),
        .unit = if (current) |cfg| cfg.unit else null,
        .service_units = available_units,
        .approved_mounts = if (current) |cfg| cfg.mounts else &.{},
        .eligible_mounts = eligible.items,
    };
}

/// The caller holds the topology write lock and owns `retained` until the next save.
pub fn save(io: std.Io, arena: Allocator, retained: Allocator, path: []const u8, current: ?samba.Config, input: Input) !samba.Config {
    var source = try read(io, arena, path, current);
    if (!same(input.revision, &revision(source.bytes))) return error.SambaSettingsChanged;
    var proposed = current orelse samba.Config{};
    proposed.unit = try selectUnit(current, input.unit);
    proposed.mounts = input.mounts;
    samba.validate(proposed) catch return error.InvalidRequest;
    try samba.validateApprovalChanges(current, proposed, arena);

    const mounts_json, const config_mounts = try encodeMounts(arena, retained, proposed.mounts);
    proposed.mounts = config_mounts;
    var section: std.json.ObjectMap = .empty;
    try section.put(arena, "unit", .{ .string = proposed.unit });
    try section.put(arena, "config_path", .{ .string = proposed.config_path });
    try section.put(arena, "mounts", .{ .array = mounts_json });
    try source.document.object.put(arena, "shares", .{ .object = section });
    const bytes = try std.json.Stringify.valueAlloc(arena, source.document, .{ .whitespace = .indent_2 });
    if (bytes.len >= max_config_size) return error.SambaSettingsUnavailable;
    const desired = try arena.print("{s}\n", .{bytes});
    const parsed = config.parseSlice(arena, desired, source.path) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return error.SambaSettingsUnavailable,
    };
    parsed.deinit();
    proposed.unit = try retained.dupeSentinel(u8, proposed.unit, 0);
    proposed.config_path = try retained.dupeSentinel(u8, proposed.config_path, 0);
    files.replace(source.path, source.bytes, desired) catch |err| switch (err) {
        error.Conflict => return error.SambaSettingsChanged,
        error.SnapraidDurabilityUnknown => return error.SambaSettingsUncertain,
        else => return error.SambaSettingsUnavailable,
    };
    return proposed;
}

fn encodeMounts(arena: Allocator, retained: Allocator, paths: []const [:0]const u8) !struct { std.json.Array, []const [:0]const u8 } {
    var encoded = try std.json.Array.initCapacity(arena, paths.len);
    const copied = try retained.alloc([:0]const u8, paths.len);
    for (paths, copied) |path, *out| {
        encoded.appendAssumeCapacity(.{ .string = path });
        out.* = try retained.dupeSentinel(u8, path, 0);
    }
    return .{ encoded, copied };
}

const Snapshot = struct { path: [:0]const u8, bytes: ?[]const u8, document: std.json.Value };

fn read(io: std.Io, arena: Allocator, path: []const u8, current: ?samba.Config) !Snapshot {
    const absolute = if (std.fs.path.isAbsolute(path)) path else blk: {
        const cwd = try std.process.currentPathAlloc(io, arena);
        break :blk try std.fs.path.resolveAlloc(arena, &.{ cwd, path });
    };
    const zpath = try arena.dupeSentinel(u8, absolute, 0);
    const bytes = files.read(arena, zpath) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return error.SambaSettingsUnavailable,
    };
    if (bytes) |value| {
        if (value.len > max_config_size) return error.SambaSettingsUnavailable;
    }
    const document = std.json.parseFromSliceLeaky(std.json.Value, arena, bytes orelse "{}", .{
        .parse_numbers = false,
    }) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return error.SambaSettingsUnavailable,
    };
    if (document != .object) return error.SambaSettingsUnavailable;
    const disk = std.json.parseFromValueLeaky(?samba.Config, arena, document.object.get("shares") orelse .null, .{}) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return error.SambaSettingsUnavailable,
    };
    if (!equalConfig(disk, current)) return error.SambaSettingsChanged;
    return .{ .path = zpath, .bytes = bytes, .document = document };
}

fn equalConfig(disk: ?samba.Config, runtime: ?samba.Config) bool {
    const a = disk orelse return runtime == null;
    const b = runtime orelse return false;
    if (!same(a.unit, b.unit) or !same(a.config_path, b.config_path) or a.mounts.len != b.mounts.len)
        return false;
    for (a.mounts, b.mounts) |left, right| {
        if (!same(left, right)) return false;
    }
    return true;
}

fn same(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

fn revision(bytes: ?[]const u8) Revision {
    var digest: [32]u8 = undefined;
    std.crypto.hash.Blake3.hash(bytes orelse "", &digest, .{});
    return std.fmt.bytesToHex(digest, .lower);
}

fn selectUnit(current: ?samba.Config, requested: []const u8) ![:0]const u8 {
    if (current) |cfg| {
        if (same(cfg.unit, requested)) return cfg.unit;
        // Never rebind a live host configuration to a different smbd from the API.
        return error.SambaUnitUnsupported;
    }
    for (units) |unit| {
        if (same(unit, requested)) return unit;
    }
    return error.SambaUnitUnsupported;
}

test "Samba settings can persist a first save without replacing other configuration" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var memory = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const io = std.testing.io;
    var dir_path: [std.os.linux.PATH_MAX]u8 = undefined;
    const len = try tmp.dir.realPath(io, &dir_path);
    const path = try arena.printSentinel("{s}/config.json", .{dir_path[0..len]}, 0);
    const before = "{\"port\":5999,\"docker\":null}";
    try tmp.dir.writeFile(io, .{ .sub_path = "config.json", .data = before });
    const next = try save(io, arena, arena, path, null, .{
        .revision = &revision(before),
        .unit = "smb.service",
        .mounts = &.{},
    });
    const after = try config.load(io, arena, path);
    defer after.deinit();
    try std.testing.expectEqual(@as(u16, 5999), after.value.port);
    try std.testing.expect(equalConfig(next, after.value.shares));
    try std.testing.expectError(error.SambaSettingsChanged, save(io, arena, arena, path, next, .{
        .revision = &revision(before),
        .unit = "smb.service",
        .mounts = &.{},
    }));
}

test "Samba settings reject arbitrary systemd units and preserve a pinned custom unit" {
    try std.testing.expectError(error.SambaUnitUnsupported, selectUnit(null, "docker.service"));
    const custom: samba.Config = .{ .unit = "local-samba.service", .config_path = "/etc/local/smb.conf" };
    try std.testing.expectEqualStrings(custom.unit, try selectUnit(custom, custom.unit));
    try std.testing.expectError(error.SambaUnitUnsupported, selectUnit(custom, "smb.service"));
}
