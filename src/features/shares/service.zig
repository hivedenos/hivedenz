const std = @import("std");
const paths = @import("../../platform/linux/storage/external_mounts.zig");
const within = @import("../storage/types.zig").pathWithin;
const Allocator = std.mem.Allocator;
const CString = [*:0]const u8;

extern fn hv_samba_status(conf: CString, unit: CString, running: *c_int) c_int;
extern fn hv_samba_setup(conf: CString, unit: CString) c_int;
extern fn hv_samba_shares(conf: CString, emit: ShareCallback, context: *anyopaque) c_int;
extern fn hv_samba_share(conf: CString, unit: CString, action: c_int, name: CString, path: ?CString, mount: ?CString, readers: ?CString, writers: ?CString, guard: ?CString) c_int;
extern fn hv_samba_users(conf: CString, emit: UserCallback, context: *anyopaque) c_int;
extern fn hv_samba_user(conf: CString, action: c_int, name: CString, password: ?CString, create_linux: c_int) c_int;
extern fn hv_share_mount(mount: CString, path: CString, uuid: *[65:0]u8, root: *[241:0]u8) c_int;

const ShareCallback = *const fn (*anyopaque, CString, ?CString, ?CString, ?CString, ?CString) callconv(.c) c_int;
const UserCallback = *const fn (*anyopaque, CString, c_int) callconv(.c) c_int;
const max_grants = 64;
const max_name = 32;
const max_path = 240;
const max_inventory = 4096;

pub const Config = struct {
    mounts: []const [:0]const u8 = &.{},
    config_path: [:0]const u8 = "/etc/samba/smb.conf",
    unit: [:0]const u8 = "smbd.service",
};

pub fn validate(config: Config) !void {
    try paths.validatePath(config.config_path);
    if (config.unit.len > 128 or !std.mem.endsWith(u8, config.unit, ".service")) {
        return error.InvalidConfiguration;
    }
    for (config.unit) |byte| {
        if (!std.ascii.isAlphanumeric(byte) and byte != '-' and byte != '_' and byte != '.') {
            return error.InvalidConfiguration;
        }
    }
    if (config.mounts.len > 32) return error.InvalidConfiguration;
    for (config.mounts, 0..) |mount, index| {
        if (!validPath(mount) or paths.isSystemPath(mount)) return error.InvalidConfiguration;
        for (config.mounts[0..index]) |previous| {
            if (std.mem.eql(u8, previous, mount)) return error.InvalidConfiguration;
        }
    }
}

pub const Grant = struct { username: []const u8, mode: enum { read, write } };
pub const Share = struct { name: []const u8, path: []const u8, mount: ?[]const u8, access: []const Grant };
pub const ShareInput = struct { name: []const u8, path: []const u8, mount: []const u8, access: []const Grant };
pub const User = struct { username: []const u8, enabled: bool };
pub const Enroll = struct { username: []const u8, password: []const u8, create_linux: bool };
pub const AccountChange = struct { password: ?[]const u8 = null, enabled: ?bool = null };
pub const Overview = struct {
    state: enum { disabled, unavailable, setup_required, ready },
    running: bool = false,
    mounts: []const []const u8 = &.{},
    shares: []const Share = &.{},
    users: []const User = &.{},
};
const ShareAction = enum(c_int) { create, update, remove };
const UserAction = enum(c_int) { enroll, password, disable, enable, remove };

pub fn overview(config: ?Config, arena: Allocator) !Overview {
    const cfg = config orelse return .{ .state = .disabled };
    var running: c_int = 0;
    check(hv_samba_status(cfg.config_path, cfg.unit, &running)) catch |err| switch (err) {
        error.SambaSetupRequired => return .{ .state = .setup_required, .running = running != 0 },
        error.SambaUnavailable, error.SambaUnsupported, error.SambaFailure => return .{ .state = .unavailable, .running = running != 0 },
        else => return err,
    };
    var mounted: std.ArrayList([]const u8) = .empty;
    for (cfg.mounts) |mount| {
        if (mountIdentity(mount, mount)) |_| {
            try mounted.append(arena, mount);
        } else |_| {}
    }
    return .{
        .state = .ready,
        .running = running != 0,
        .mounts = mounted.items,
        .shares = try listShares(cfg, arena),
        .users = try listUsers(cfg, arena),
    };
}

pub fn setup(config: ?Config) !void {
    const cfg = config orelse return error.SambaDisabled;
    try check(hv_samba_setup(cfg.config_path, cfg.unit));
}

pub fn eligibleMount(path: [:0]const u8) bool {
    if (!validPath(path) or paths.isSystemPath(path)) return false;
    _ = mountIdentity(path, path) catch return false;
    return true;
}

pub fn validateApprovalChanges(
    current: ?Config,
    proposed: Config,
    arena: Allocator,
) !void {
    for (proposed.mounts) |path| {
        if (current) |cfg| {
            if (includesMount(cfg.mounts, path)) continue;
        }
        if (!eligibleMount(path)) return error.SambaMountUnavailable;
    }
    const cfg = current orelse return;
    for (cfg.mounts) |path| {
        if (!includesMount(proposed.mounts, path)) break;
    } else return;
    const shares = listShares(cfg, arena) catch |err| switch (err) {
        error.SambaSetupRequired => return,
        else => return err,
    };
    for (shares) |share| {
        const path = share.mount orelse continue;
        if (includesMount(cfg.mounts, path) and !includesMount(proposed.mounts, path))
            return error.SambaMountInUse;
    }
}

fn includesMount(mounts: []const [:0]const u8, path: []const u8) bool {
    for (mounts) |mount| {
        if (std.mem.eql(u8, mount, path)) return true;
    }
    return false;
}

fn ready(config: ?Config) !Config {
    const cfg = config orelse return error.SambaDisabled;
    var running: c_int = 0;
    try check(hv_samba_status(cfg.config_path, cfg.unit, &running));
    return cfg;
}

pub fn saveShare(config: ?Config, arena: Allocator, item: ?[]const u8, input: ShareInput) !void {
    if (!validName(input.name, false) or !validPath(input.mount) or !validPath(input.path) or
        !within(input.path, input.mount) or (item != null and !std.mem.eql(u8, item.?, input.name)))
    {
        return error.InvalidRequest;
    }
    const cfg = try ready(config);
    for (cfg.mounts) |mount| {
        if (std.mem.eql(u8, mount, input.mount)) break;
    } else return error.SambaMountNotApproved;
    const mount = try arena.dupeSentinel(u8, input.mount, 0);
    const path = try arena.dupeSentinel(u8, input.path, 0);
    const name = try arena.dupeSentinel(u8, input.name, 0);
    var lists = try AccessLists.init(input.access);
    if (input.access.len != 0) {
        const users = try listUsers(cfg, arena);
        for (input.access) |grant| {
            if (!hasUser(users, grant.username)) return error.SambaUnknownUser;
        }
    }
    const identity = try mountIdentity(mount, path);
    const guard = try arena.printSentinel("/usr/bin/hivedenz shares-check {s} {s} {s} {s}", .{
        mount, path, std.mem.sliceTo(&identity.uuid, 0), std.mem.sliceTo(&identity.root, 0),
    }, 0);
    try check(hv_samba_share(cfg.config_path, cfg.unit, @backingInt(if (item == null) ShareAction.create else ShareAction.update), name, path, mount, &lists.readers, &lists.writers, guard));
}

pub fn removeShare(config: ?Config, arena: Allocator, name: []const u8) !void {
    if (!validName(name, false)) return error.InvalidRequest;
    const cfg = try ready(config);
    try check(hv_samba_share(cfg.config_path, cfg.unit, @backingInt(ShareAction.remove), try arena.dupeSentinel(u8, name, 0), null, null, null, null, null));
}

pub fn enroll(config: ?Config, arena: Allocator, input: Enroll) !void {
    if (!validName(input.username, true)) return error.InvalidRequest;
    const cfg = try ready(config);
    try userAction(cfg, .enroll, try arena.dupeSentinel(u8, input.username, 0), input.password, input.create_linux);
}

pub fn changeUser(config: ?Config, arena: Allocator, username: []const u8, input: AccountChange) !void {
    if (!validName(username, true) or (input.password == null) == (input.enabled == null)) {
        return error.InvalidRequest;
    }
    const cfg = try ready(config);
    const name = try arena.dupeSentinel(u8, username, 0);
    if (input.password) |password| return userAction(cfg, .password, name, password, false);
    return userAction(cfg, if (input.enabled.?) .enable else .disable, name, null, false);
}

pub fn removeUser(config: ?Config, arena: Allocator, username: []const u8) !void {
    if (!validName(username, true)) return error.InvalidRequest;
    const cfg = try ready(config);
    if (!hasUser(try listUsers(cfg, arena), username)) return error.SambaNotFound;
    const name = try arena.dupeSentinel(u8, username, 0);
    var updated = false;
    const shares = try listShares(cfg, arena);
    for (shares) |share| {
        if (share.mount == null) continue;
        var retained: [max_grants]Grant = undefined;
        var count: usize = 0;
        for (share.access) |grant| {
            if (std.mem.eql(u8, grant.username, username)) continue;
            retained[count] = grant;
            count += 1;
        }
        if (count == share.access.len) continue;
        var lists = try AccessLists.init(retained[0..count]);
        check(hv_samba_share(cfg.config_path, cfg.unit, @backingInt(ShareAction.update), try arena.dupeSentinel(u8, share.name, 0), null, null, &lists.readers, &lists.writers, null)) catch |err| {
            return if (updated) error.SambaUncertain else err;
        };
        updated = true;
    }
    userAction(cfg, .remove, name, null, false) catch |err| {
        return if (updated) error.SambaUncertain else err;
    };
}

fn userAction(cfg: Config, action: UserAction, username: CString, password: ?[]const u8, create_linux: bool) !void {
    var secret: [128:0]u8 = undefined;
    defer std.crypto.secureZero(u8, &secret);
    const value: ?CString = if (password) |text| blk: {
        if (text.len < 1 or text.len > 127 or std.mem.indexOfAny(u8, text, "\x00\r\n") != null) {
            return error.InvalidRequest;
        }
        @memcpy(secret[0..text.len], text);
        secret[text.len] = 0;
        break :blk &secret;
    } else null;
    try check(hv_samba_user(cfg.config_path, @backingInt(action), username, value, @intFromBool(create_linux)));
}

pub fn protectUnmount(config: ?Config, arena: Allocator, target: []const u8) !void {
    const cfg = config orelse return;
    const shares = listShares(cfg, arena) catch |err| switch (err) {
        error.SambaSetupRequired => return,
        else => {
            for (cfg.mounts) |mount| {
                if (within(mount, target) or within(target, mount)) return err;
            }
            return;
        },
    };
    for (shares) |share| {
        const mount = share.mount orelse continue;
        if (within(mount, target) or within(target, share.path)) return error.SambaMountInUse;
    }
}

const MountIdentity = struct { uuid: [65:0]u8 = @splat(0), root: [241:0]u8 = @splat(0) };

fn mountIdentity(mount: [:0]const u8, path: [:0]const u8) !MountIdentity {
    var identity: MountIdentity = .{};
    if (hv_share_mount(mount, path, &identity.uuid, &identity.root) == 0) {
        return error.SambaMountUnavailable;
    }
    const uuid = std.mem.sliceTo(&identity.uuid, 0);
    if (uuid.len == 0 or !validPath(std.mem.sliceTo(&identity.root, 0))) {
        return error.SambaMountUnavailable;
    }
    for (uuid) |byte| {
        if (!std.ascii.isAlphanumeric(byte) and byte != '-') return error.SambaMountUnavailable;
    }
    return identity;
}

pub fn checkMount(mount: [:0]const u8, path: [:0]const u8, uuid: []const u8, root: []const u8) !void {
    if (!validPath(mount) or !validPath(path) or paths.isSystemPath(mount)) {
        return error.SambaMountUnavailable;
    }
    const identity = try mountIdentity(mount, path);
    if (!std.mem.eql(u8, std.mem.sliceTo(&identity.uuid, 0), uuid) or
        !std.mem.eql(u8, std.mem.sliceTo(&identity.root, 0), root)) return error.SambaMountUnavailable;
}

fn validPath(path: []const u8) bool {
    if (path.len > max_path) return false;
    paths.validatePath(path) catch return false;
    for (path) |byte| {
        if (!std.ascii.isAlphanumeric(byte) and std.mem.indexOfScalar(u8, "/-_.", byte) == null) {
            return false;
        }
    }
    return true;
}

fn validName(name: []const u8, user: bool) bool {
    if (name.len == 0 or name.len > max_name) return false;
    const first = name[0];
    if (!std.ascii.isLower(first) and !(if (user) first == '_' else std.ascii.isDigit(first))) {
        return false;
    }
    for (name[1..]) |byte| {
        if (!std.ascii.isLower(byte) and !std.ascii.isDigit(byte) and byte != '-' and byte != '_') {
            return false;
        }
    }
    return true;
}

const AccessLists = struct {
    const capacity = max_grants * (max_name + 1);
    readers: [capacity:0]u8 = undefined,
    writers: [capacity:0]u8 = undefined,

    fn init(grants: []const Grant) !AccessLists {
        if (grants.len > max_grants) return error.InvalidRequest;
        var result: AccessLists = .{};
        var readers: usize = 0;
        var writers: usize = 0;
        for (grants, 0..) |grant, index| {
            if (!validName(grant.username, true)) return error.InvalidRequest;
            for (grants[0..index]) |prior| {
                if (std.mem.eql(u8, prior.username, grant.username)) return error.InvalidRequest;
            }
            append(&result.readers, &readers, grant.username);
            if (grant.mode == .write) append(&result.writers, &writers, grant.username);
        }
        result.readers[readers] = 0;
        result.writers[writers] = 0;
        return result;
    }

    fn append(buffer: []u8, len: *usize, name: []const u8) void {
        if (len.* != 0) {
            buffer[len.*] = ' ';
            len.* += 1;
        }
        @memcpy(buffer[len.*..][0..name.len], name);
        len.* += name.len;
    }
};

fn check(result: c_int) !void {
    if (result == 0) return;
    const E = std.os.linux.E;
    return switch (-result) {
        @backingInt(E.NOSYS) => error.SambaUnavailable,
        @backingInt(E.NODATA) => error.SambaSetupRequired,
        @backingInt(E.NOENT) => error.SambaNotFound,
        @backingInt(E.EXIST), @backingInt(E.BUSY) => error.SambaConflict,
        @backingInt(E.INVAL), @backingInt(E.OPNOTSUPP) => error.SambaUnsupported,
        @backingInt(E.UCLEAN) => error.SambaUncertain,
        @backingInt(E.ACCES), @backingInt(E.PERM) => error.SambaPermission,
        @backingInt(E.NOMEM) => error.OutOfMemory,
        else => error.SambaFailure,
    };
}

fn Collector(comptime T: type) type {
    return struct { arena: Allocator, items: std.ArrayList(T) = .empty };
}

fn listShares(cfg: Config, arena: Allocator) ![]const Share {
    var collector: Collector(Share) = .{ .arena = arena };
    try check(hv_samba_shares(cfg.config_path, emitShare, &collector));
    return collector.items.items;
}

fn emitShare(context: *anyopaque, name: CString, path: ?CString, mount: ?CString, readers: ?CString, writers: ?CString) callconv(.c) c_int {
    const collector: *Collector(Share) = @ptrCast(@alignCast(context));
    if (collector.items.items.len >= max_inventory) return negativeErrno(.OVERFLOW);
    copyShare(collector, name, path, mount, readers, writers) catch |err| return switch (err) {
        error.OutOfMemory => negativeErrno(.NOMEM),
        else => negativeErrno(.INVAL),
    };
    return 0;
}

fn copyShare(collector: *Collector(Share), name: CString, path: ?CString, mount: ?CString, readers: ?CString, writers: ?CString) !void {
    const arena = collector.arena;
    var grants: std.ArrayList(Grant) = .empty;
    if (mount != null) {
        const write_list = if (writers) |value| std.mem.span(value) else "";
        var names = std.mem.tokenizeAny(u8, if (readers) |value| std.mem.span(value) else "", " \t,");
        while (names.next()) |username| {
            if (grants.items.len == max_grants or !validName(username, true)) return error.InvalidRequest;
            var write_names = std.mem.tokenizeAny(u8, write_list, " \t,");
            const writable = while (write_names.next()) |writer| {
                if (std.mem.eql(u8, writer, username)) break true;
            } else false;
            try grants.append(arena, .{
                .username = try arena.dupe(u8, username),
                .mode = if (writable) .write else .read,
            });
        }
    }
    try collector.items.append(arena, .{
        .name = try arena.dupe(u8, std.mem.span(name)),
        .path = if (path) |value| try arena.dupe(u8, std.mem.span(value)) else "",
        .mount = if (mount) |value| try arena.dupe(u8, std.mem.span(value)) else null,
        .access = grants.items,
    });
}

fn listUsers(cfg: Config, arena: Allocator) ![]const User {
    var collector: Collector(User) = .{ .arena = arena };
    try check(hv_samba_users(cfg.config_path, emitUser, &collector));
    return collector.items.items;
}

fn emitUser(context: *anyopaque, name: CString, enabled: c_int) callconv(.c) c_int {
    const collector: *Collector(User) = @ptrCast(@alignCast(context));
    const username = std.mem.span(name);
    if (!validName(username, true)) return 0;
    if (collector.items.items.len >= max_inventory) return negativeErrno(.OVERFLOW);
    const arena = collector.arena;
    const copy = arena.dupe(u8, username) catch return negativeErrno(.NOMEM);
    collector.items.append(arena, .{ .username = copy, .enabled = enabled != 0 }) catch
        return negativeErrno(.NOMEM);
    return 0;
}

fn negativeErrno(code: std.os.linux.E) c_int {
    return -@as(c_int, @backingInt(code));
}

fn hasUser(users: []const User, username: []const u8) bool {
    for (users) |user| {
        if (std.mem.eql(u8, user.username, username)) return true;
    }
    return false;
}

test "Samba mounts reject protected, duplicate, and command-bearing paths" {
    const testing = std.testing;
    try validate(.{ .mounts = &.{"/srv/Media_1"} });
    for ([_][:0]const u8{ "/", "/etc/exports", "/srv/./a", "/srv/a;id", "/srv/%U", "/srv/a\n" }) |path| {
        try testing.expectError(error.InvalidConfiguration, validate(.{ .mounts = &.{path} }));
    }
    try testing.expectError(error.InvalidConfiguration, validate(.{ .mounts = &.{ "/srv/a", "/srv/a" } }));
}

test "Samba denies a backing mount that is missing or not an approved data filesystem" {
    try std.testing.expectError(error.SambaMountUnavailable, checkMount(
        "/hivedenz-missing-mount",
        "/hivedenz-missing-mount/data",
        "abc",
        "/",
    ));
    try std.testing.expectError(error.SambaMountUnavailable, checkMount("/proc", "/proc", "abc", "/"));
}

test "Samba rejects group expressions and duplicate username grants" {
    const testing = std.testing;
    try testing.expectError(error.InvalidRequest, AccessLists.init(&.{.{ .username = "@admins", .mode = .write }}));
    try testing.expectError(error.InvalidRequest, AccessLists.init(&.{
        .{ .username = "alice", .mode = .read }, .{ .username = "alice", .mode = .write },
    }));
    const lists = try AccessLists.init(&.{
        .{ .username = "alice", .mode = .read }, .{ .username = "bob", .mode = .write },
    });
    try testing.expectEqualStrings("alice bob", std.mem.sliceTo(&lists.readers, 0));
    try testing.expectEqualStrings("bob", std.mem.sliceTo(&lists.writers, 0));
}
