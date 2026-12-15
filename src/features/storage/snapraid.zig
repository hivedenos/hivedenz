const std = @import("std");
const t = @import("snapraid_types.zig");
const engine = @import("snapraid_config.zig");
const platform = @import("../../platform/linux/storage/snapraid.zig");
const block = @import("../../platform/linux/storage/block_targets.zig");
const A = std.mem.Allocator;
const Text = []const u8;

// A stripe is held across preflight and submission, never the storage mutex.
var locks: [32]std.Io.Mutex = @splat(.init);
fn stripe(slot: t.Slot) *std.Io.Mutex {
    return &locks[std.hash.Wyhash.hash(0, slot.id) % locks.len];
}
pub fn lock(io: std.Io, slot: t.Slot) void {
    stripe(slot).lockUncancelable(io);
}
pub fn unlock(io: std.Io, slot: t.Slot) void {
    stripe(slot).unlock(io);
}

pub const Action = enum { create, adopt, edit, replace, retire, recover, release, delete, restore, rollback, confirm, finish_recovery };
pub const Stage = enum { active, external, archived, applying, needs_replacement, needs_mount, needs_sync, needs_diff, needs_check, needs_fix, needs_acceptance, verifying, reconciliation_required };
pub const State = struct {
    id: Text,
    change_id: Text = "",
    managed: bool = false,
    revision: Text = "absent",
    previous: Text = "absent",
    stage: Stage = .external,
    action: Action = .adopt,
    schedule: Text = "",
    member: ?Text = null,
    replacement: ?Text = null,
    replacement_fingerprint: ?Text = null,
    full_sync: bool = false,
    retire_data: bool = false,
    recovery: bool = false,
    task: ?Text = null,
    baseline: i64 = 0,
    next: Stage = .active,
    warning: Text = "",
    pub fn stable(self: State) bool {
        return self.stage == .active or self.stage == .external or self.stage == .archived;
    }
};

pub fn equal(x: Text, y: Text) bool {
    return std.mem.eql(u8, x, y);
}
pub fn revision(a: A, bytes: ?Text) !Text {
    const content = bytes orelse return "absent";
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(content, &digest, .{});
    return a.dupe(u8, &std.fmt.bytesToHex(digest, .lower));
}
pub fn random(a: A, io: std.Io) !Text {
    var bytes: [16]u8 = undefined;
    try io.randomSecure(&bytes);
    return a.dupe(u8, &std.fmt.bytesToHex(bytes, .lower));
}

pub const Journal = struct {
    path: [:0]const u8,
    bytes: ?Text,
    state: State,

    pub fn load(a: A, root: [:0]const u8, slot: t.Slot) !Journal {
        const path = try a.printSentinel("{s}/{s}.json", .{ root, slot.id }, 0);
        const bytes = if (slot.allow_management or slot.allow_recovery or slot.allow_jobs or slot.allow_settings) try platform.read(a, path) else null;
        const state = if (bytes) |b| std.json.parseFromSliceLeaky(State, a, b, .{}) catch return error.SnapraidReconcile else State{ .id = slot.id };
        if (!equal(state.id, slot.id)) return error.SnapraidReconcile;
        return .{ .path = path, .bytes = bytes, .state = state };
    }
    pub fn save(self: *Journal, a: A) !void {
        const bytes = try std.json.Stringify.valueAlloc(a, self.state, .{});
        try platform.replace(self.path, self.bytes, bytes);
        self.bytes = bytes;
    }
    pub fn backup(self: Journal, a: A, bytes: Text) !void {
        const hash = try revision(a, bytes);
        const path = try self.archivePath(a, hash);
        if (try platform.read(a, path)) |saved| {
            if (!equal(saved, bytes)) return error.SnapraidReconcile;
        } else try platform.replace(path, null, bytes);
    }
    fn archivePath(self: Journal, a: A, hash: Text) ![:0]const u8 {
        if (hash.len != 64) return error.InvalidRequest;
        for (hash) |c| if (!std.ascii.isHex(c)) return error.InvalidRequest;
        return a.printSentinel("{s}.{s}.conf", .{ self.path, hash }, 0);
    }
    pub fn archive(self: Journal, a: A, hash: Text) !Text {
        const bytes = try platform.read(a, try self.archivePath(a, hash)) orelse return error.SnapraidNotFound;
        if (!equal(try revision(a, bytes), hash)) return error.SnapraidReconcile;
        return bytes;
    }
};

pub fn startup(gpa: A, io: std.Io, config: @import("../../config.zig").Config) !void {
    _ = io;
    for (config.snapraid_slots) |slot| {
        if (!slot.allow_management and !slot.allow_recovery and !slot.allow_jobs and !slot.allow_settings) continue;
        try platform.initRoot(config.snapraid_root);
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        const a = arena.allocator();
        var j = try Journal.load(a, config.snapraid_root, slot);
        // Never repeat a request that could have reached the daemon before a crash.
        if (j.state.stage == .applying) {
            j.state.stage = .reconciliation_required;
            j.state.warning = "Interrupted commit. Verify files, service binding and history before rollback.";
            try j.save(a);
        }
    }
}

pub fn target(targets: []const t.Target, id: Text) !t.Target {
    for (targets) |v| if (equal(v.id, id)) return v;
    return error.InvalidSnapraidConfig;
}
pub fn replacementFingerprint(a: A, member: t.Target) !Text {
    return revision(a, try std.json.Stringify.valueAlloc(a, member, .{}));
}

pub fn replacementTarget(a: A, state: State, targets: []const t.Target) !t.Target {
    const member = try target(targets, state.replacement orelse return error.SnapraidReconcile);
    if (!equal(state.replacement_fingerprint orelse return error.SnapraidReconcile, try replacementFingerprint(a, member)))
        return error.SnapraidReconcile;
    return member;
}

pub fn uses(def: engine.Definition, id: Text) bool {
    for (def.data) |d| if (equal(d.target_id, id)) return true;
    for (def.parity) |p| for (p.targets) |tid| if (equal(tid, id)) return true;
    for (def.content) |tid| if (equal(tid, id)) return true;
    return false;
}

pub fn verify(def: engine.Definition, targets: []const t.Target, fresh: bool) !void {
    try verifyMembers(def, targets, fresh, null);
}

pub fn verifyMembers(def: engine.Definition, targets: []const t.Target, fresh: bool, missing: ?Text) !void {
    var surviving_content = false;
    var largest: u64 = 0;
    for (def.data) |d| {
        if (missing != null and equal(missing.?, d.target_id)) continue;
        const info = try platform.inspect(try target(targets, d.target_id));
        largest = @max(largest, info.used_bytes);
    }
    for (def.parity) |p| {
        var space: u64 = 0;
        if (missing != null and p.targets.len == 1 and equal(missing.?, p.targets[0])) continue;
        for (p.targets) |id| {
            const info = try platform.inspect(try target(targets, id));
            if (fresh and info.parity_exists) return error.SnapraidConflict;
            if (missing != null and !info.parity_exists) return error.SnapraidTargetMismatch;
            space +|= info.available_bytes +| info.parity_bytes;
        }
        if (space < largest) return error.SnapraidTargetMismatch;
    }
    for (def.content) |id| {
        if (missing != null and equal(missing.?, id)) continue;
        const info = try platform.inspect(try target(targets, id));
        if (fresh and info.content_exists) return error.SnapraidConflict;
        surviving_content = surviving_content or info.content_exists;
    }
    if (missing != null and !surviving_content) return error.SnapraidTargetMismatch;
}

pub fn ensureReady(a: A, io: std.Io, root: [:0]const u8, slot: t.Slot, targets: []const t.Target, operation: Text, disks: std.json.Value) !Text {
    const j = try Journal.load(a, root, slot);
    const bytes = try platform.read(a, slot.config_path) orelse return error.SnapraidNotFound;
    if (j.state.managed and !equal(j.state.revision, try revision(a, bytes))) return error.SnapraidReconcile;
    const read_only = equal(operation, "check") or equal(operation, "diff") or equal(operation, "refresh");
    if (!j.state.stable() and !read_only) return error.SnapraidReconcile;
    if (j.state.stage == .archived or j.state.stage == .applying) return error.SnapraidConflict;
    const def = try engine.parse(a, bytes, targets);
    if (def.unknown_directives != 0 and !read_only) return error.UnsupportedSnapraidConfig;
    if (!read_only) {
        for (targets) |member| {
            if (member.retired_disk_id != null and uses(def, member.id))
                try block.verifyRecoveryIdentity(io, member, true);
        }
        try verify(def, targets, false);
        const connection = @import("snapraid_activation.zig").Connection{ .a = a, .io = io, .slot = slot, .targets = targets };
        try connection.verifyObserved(def, disks);
    }
    return bytes;
}

pub fn recoveryHold(a: A, io: std.Io, root: [:0]const u8, slot: t.Slot) !void {
    var j = try Journal.load(a, root, slot);
    if (!j.state.stable()) return error.SnapraidReconcile;
    j.state = .{
        .id = slot.id,
        .managed = j.state.managed,
        .change_id = try random(a, io),
        .revision = try revision(a, try platform.read(a, slot.config_path)),
        .stage = .needs_check,
        .action = .recover,
        .recovery = true,
        .warning = "Verify recovery with check, then explicitly accept before resuming maintenance.",
    };
    try j.save(a);
}

test "snapraid revision binds exact bytes including comments and distinguishes absent" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expect(!equal(try revision(a, null), try revision(a, "")));
    try std.testing.expect(!equal(try revision(a, "data x /mnt/x"), try revision(a, "#changed\ndata x /mnt/x")));
}

test "snapraid restart keeps interrupted writes blocked and preserves the original revision" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);
    const root = try a.printSentinel("{s}/journal", .{base}, 0);
    const slot = t.Slot{ .id = "media", .origin = "http://127.0.0.1:7627", .config_path = try a.printSentinel("{s}/media.conf", .{base}, 0), .allow_jobs = true };
    const config = @import("../../config.zig").Config{ .token_file = "/etc/token", .snapraid_root = root, .snapraid_slots = &.{slot} };
    try startup(a, io, config);
    var first = try Journal.load(a, root, slot);
    var stale = first;
    const bytes = "# administrator's comment\ndata d1 /mnt/d1\n";
    try first.backup(a, bytes);
    first.state.stage = .applying;
    first.state.previous = try revision(a, bytes);
    try first.save(a);
    try std.testing.expectError(error.Conflict, stale.save(a));
    try startup(a, io, config);
    const after = try Journal.load(a, root, slot);
    try std.testing.expectEqual(Stage.reconciliation_required, after.state.stage);
    try std.testing.expectEqualStrings(bytes, try after.archive(a, after.state.previous));
    try std.testing.expectError(error.InvalidRequest, after.archive(a, "../../other"));
    try std.testing.expectError(error.SnapraidReconcile, recoveryHold(a, io, root, slot));
}
