const std = @import("std");
const t = @import("snapraid_types.zig");
const sr = @import("snapraid.zig");
const engine = @import("snapraid_config.zig");
const migration = @import("snapraid_migrations.zig");
const client = @import("snapraid_client.zig");
const host = @import("../../platform/linux/storage/snapraid.zig");
const Text = []const u8;
const Value = std.json.Value;
const eq = sr.equal;
const A = std.mem.Allocator;

fn field(v: Value, key: Text) !Value {
    if (v != .object) return error.SnapraidIncompatible;
    return v.object.get(key) orelse error.SnapraidIncompatible;
}
fn text(v: Value, key: Text) !Text {
    const x = try field(v, key);
    if (x != .string) return error.SnapraidIncompatible;
    return x.string;
}
fn int(v: Value, key: Text) !i64 {
    const x = try field(v, key);
    if (x != .integer) return error.SnapraidIncompatible;
    return x.integer;
}
fn list(v: Value, key: Text) ![]const Value {
    const x = try field(v, key);
    if (x != .array) return error.SnapraidIncompatible;
    return x.array.items;
}

pub const Observation = struct {
    schedule: Text = "",
    health: Text = "offline",
    last: i64 = 0,
    deletes: i64 = 0,
    updates: i64 = 0,
    removed: i64 = 0,
    added: i64 = 0,
    updated: i64 = 0,
};

fn taskResult(tasks: Value, state: sr.State) !i64 {
    if ((try list(tasks, "active")).len != 0 or (try list(tasks, "pending")).len != 0) return error.SnapraidBusy;
    var last: i64 = 0;
    var matched = false;
    for (try list(tasks, "history")) |task| {
        const number = try int(task, "number");
        last = @max(number, last);
        if (state.stage != .verifying or number <= state.baseline) continue;
        const command = try text(task, "command");
        if (!eq(command, state.task orelse return error.SnapraidReconcile)) {
            if (eq(command, "smart") or eq(command, "probe") or eq(command, "report")) continue;
            return error.SnapraidReconcile;
        }
        if (matched or !eq(try text(task, "status"), "terminated")) return error.SnapraidReconcile;
        const code = try int(task, "exit_code");
        if (code != 0 and !(eq(command, "diff") and code == 2)) return error.SnapraidReconcile;
        matched = true;
    }
    if (state.stage == .verifying and !matched) return error.SnapraidReconcile;
    return last;
}

pub const Connection = struct {
    a: A,
    io: std.Io,
    slot: t.Slot,
    targets: []const t.Target,

    fn get(self: Connection, path: Text) !Value {
        return client.request(self.a, self.io, self.slot, .GET, path, null);
    }
    // v2.2 marks a change from the content UUID as DEGRADED and refuses
    // even diff and scoped fix. Detect that veto before changing the file.
    pub fn checkRemap(self: Connection, member: Text, destination: t.Target) !void {
        const disks = try self.get("/v2/disks");
        for ([_]Text{ "data_disks", "parity_disks" }) |key| {
            for (try list(disks, key)) |disk| {
                if (!eq(try text(disk, "name"), member)) continue;
                const splits = try list(disk, "splits");
                if (splits.len != 1) return error.SnapraidTargetMismatch;
                if (splits[0].object.get("stored_uuid")) |stored| {
                    if (stored != .string) return error.SnapraidIncompatible;
                    if (stored.string.len != 0 and !std.ascii.eqlIgnoreCase(stored.string, destination.uuid))
                        return error.SnapraidUuidChange;
                }
                return;
            }
        }
        return error.SnapraidTargetMismatch;
    }
    pub fn requireMemberUuid(self: Connection, def: engine.Definition, member: Text, target: t.Target, mounted: bool) !void {
        const disks = try self.get("/v2/disks");
        var path: Text = target.data orelse "";
        var key: Text = "data_disks";
        for (def.parity) |p| {
            if (!eq(migration.parityName(p.level, p.z_parity), member)) continue;
            if (p.targets.len != 1) return error.SnapraidUnsupported;
            key = "parity_disks";
            path = target.parity orelse return error.SnapraidTargetMismatch;
            break;
        }
        for (try list(disks, key)) |disk| {
            if (!eq(try text(disk, "name"), member)) continue;
            const splits = try list(disk, "splits");
            if (splits.len != 1 or !eq(std.mem.trimEnd(u8, try text(splits[0], "path"), "/"), path))
                return error.SnapraidTargetMismatch;
            if (!uuidMatches(splits[0], "stored_uuid", target.uuid) or
                (mounted and !uuidMatches(splits[0], "uuid", target.uuid))) return error.SnapraidTargetMismatch;
            return;
        }
        return error.SnapraidTargetMismatch;
    }
    fn uuidMatches(split: Value, field_name: Text, expected: Text) bool {
        const uuid = text(split, field_name) catch return false;
        return std.ascii.eqlIgnoreCase(uuid, expected);
    }
    fn binding(self: Connection) !Value {
        return self.get("/v1/array?limit_diffs=0&limit_fixes=0");
    }
    fn tasks(self: Connection) !Value {
        return self.get("/v1/tasks?limit_history=32&limit_messages=0");
    }
    pub fn observe(self: Connection, state: sr.State) !Observation {
        const array = try self.binding();
        const config = try self.get("/v2/config");
        const history = try self.tasks();
        return .{
            .schedule = try text(config, "maintenance_schedule"),
            .health = try text(try self.get("/v1/state"), "health"),
            .last = try taskResult(history, state),
            .deletes = try int(config, "sync_threshold_deletes"),
            .updates = try int(config, "sync_threshold_updates"),
            .removed = try int(array, "diff_removed"),
            .added = try int(array, "diff_added"),
            .updated = try int(array, "diff_updated"),
        };
    }
    pub fn schedule(self: Connection, expected: Text, desired: Text) !void {
        const current = try text(try self.get("/v2/config"), "maintenance_schedule");
        if (!eq(current, expected)) return error.SnapraidConflict;
        if (eq(current, desired)) return;
        if (!self.slot.allow_settings) return error.SnapraidForbidden;
        const body = try std.json.Stringify.valueAlloc(self.a, .{ .maintenance_schedule = desired }, .{});
        _ = try client.request(self.a, self.io, self.slot, .PATCH, "/v2/config", body);
        if (!eq(try text(try self.get("/v2/config"), "maintenance_schedule"), desired)) return error.SnapraidReconcile;
    }

    fn waitReady(self: Connection) !void {
        for (0..20) |_| {
            _ = self.binding() catch |err| switch (err) {
                error.SnapraidUnreachable, error.SnapraidIncompatible => {
                    try self.io.sleep(.fromMilliseconds(150), .awake);
                    continue;
                },
                else => return err,
            };
            return;
        }
        return error.SnapraidServiceFailure;
    }
    pub fn waitIdle(self: Connection) !void {
        for (0..30) |_| {
            _ = taskResult(try self.tasks(), .{ .id = self.slot.id }) catch |err| switch (err) {
                error.SnapraidBusy => {
                    try self.io.sleep(.fromMilliseconds(200), .awake);
                    continue;
                },
                else => return err,
            };
            return;
        }
        return error.SnapraidBusy;
    }
    pub fn verifyTopology(self: Connection, def: engine.Definition) !void {
        try self.verifyObserved(def, try self.get("/v2/disks"));
    }
    pub fn verifyObserved(self: Connection, def: engine.Definition, disks: Value) !void {
        const data = try list(disks, "data_disks");
        const parity = try list(disks, "parity_disks");
        if (data.len != def.data.len or parity.len != def.parity.len) return error.SnapraidTargetMismatch;
        for (def.data) |d| try self.checkDisk(data, d.name, &.{d.target_id}, false);
        for (def.parity) |p| try self.checkDisk(parity, migration.parityName(p.level, p.z_parity), p.targets, true);
    }
    fn checkDisk(self: Connection, disks: []const Value, name: Text, ids: []const Text, parity: bool) !void {
        for (disks) |disk| {
            if (!eq(try text(disk, "name"), name)) continue;
            const splits = try list(disk, "splits");
            if (splits.len != ids.len) return error.SnapraidTargetMismatch;
            for (ids, splits) |id, split| {
                const target = try sr.target(self.targets, id);
                const path = if (parity) target.parity.? else target.data.?;
                if (!eq(std.mem.trimEnd(u8, try text(split, "path"), "/"), path)) return error.SnapraidTargetMismatch;
                if (split.object.get("uuid")) |uuid| {
                    if (uuid != .string or (uuid.string.len != 0 and !std.ascii.eqlIgnoreCase(uuid.string, target.uuid))) return error.SnapraidTargetMismatch;
                }
            }
            return;
        }
        return error.SnapraidTargetMismatch;
    }
    pub fn activate(self: Connection, def: engine.Definition, fresh: bool) !void {
        try host.service(self.slot.unit.?, true);
        try self.waitReady();
        try self.waitIdle();
        try self.schedule("", "");
        if (!fresh) {
            _ = try client.request(self.a, self.io, self.slot, .POST, "/v1/refresh", "{}");
            try self.waitIdle();
        }
        _ = try self.binding();
        try self.verifyTopology(def);
    }
    pub fn stop(self: Connection, schedule_before: Text) !void {
        try self.schedule(schedule_before, "");
        try self.waitIdle();
        try host.service(self.slot.unit.?, false);
    }

    pub fn submit(self: Connection, state: *sr.State, obs: Observation) !void {
        if (!self.slot.allow_jobs) return error.SnapraidForbidden;
        if (obs.schedule.len != 0) return error.SnapraidConflict;
        if (eq(obs.health, "degraded") or eq(obs.health, "prefail") or eq(obs.health, "failing")) return error.SnapraidConflict;
        var args: std.ArrayList(Text) = .empty;
        const cmd: Text = switch (state.stage) {
            .needs_diff => "diff",
            .needs_sync => "sync",
            .needs_fix => "fix",
            .needs_check => "check",
            else => return error.SnapraidConflict,
        };
        switch (state.stage) {
            .needs_diff => state.next = if (state.action == .replace) .needs_check else .needs_sync,
            .needs_fix => {
                if (!self.slot.allow_recovery) return error.SnapraidForbidden;
                try args.appendSlice(self.a, &.{ "--filter-disk", state.member orelse return error.InvalidRequest });
                state.next = .needs_check;
            },
            .needs_check => {
                if (state.member) |member| {
                    if (!std.mem.endsWith(u8, member, "parity")) try args.appendSlice(self.a, &.{ "--audit-only", "--filter-disk", member });
                }
                state.next = if (state.recovery) .needs_acceptance else .needs_sync;
            },
            .needs_sync => {
                if (!eq(obs.health, "passed") and !eq(obs.health, "pending")) return error.SnapraidConflict;
                if ((obs.deletes <= 0 or obs.updates <= 0) and state.action != .create) return error.SnapraidUnsupported;
                if (state.full_sync) try args.append(self.a, "--force-full");
                if (state.retire_data) try args.append(self.a, "--force-empty");
                if (obs.deletes > 0) try args.appendSlice(self.a, &.{ "--gui-threshold-removes", try self.a.print("{d}", .{obs.deletes}) });
                if (obs.updates > 0) try args.appendSlice(self.a, &.{ "--gui-threshold-updates", try self.a.print("{d}", .{obs.updates}) });
                state.next = .active;
            },
            else => unreachable,
        }
        const batch = [_]struct { command: Text, args: []const Text }{.{ .command = cmd, .args = args.items }};
        const body = try std.json.Stringify.valueAlloc(self.a, .{ .tasks = &batch }, .{});
        _ = try client.request(self.a, self.io, self.slot, .POST, "/v1/schedule", body);
        state.task = cmd;
        state.baseline = obs.last;
        state.stage = .verifying;
    }
};

test "snapraid verification rejects failed or ambiguous history and accepts changed diff" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const tasks = try std.json.parseFromSliceLeaky(Value, arena.allocator(), "{\"pending\":[],\"active\":[],\"history\":[{\"number\":2,\"command\":\"diff\",\"status\":\"terminated\",\"exit_code\":2}]}", .{});
    const state = sr.State{ .id = "media", .stage = .verifying, .baseline = 1, .task = "diff" };
    try std.testing.expectEqual(@as(i64, 2), try taskResult(tasks, state));
    var changed = state;
    changed.task = "sync";
    try std.testing.expectError(error.SnapraidReconcile, taskResult(tasks, changed));
    changed = state;
    changed.baseline = 2;
    try std.testing.expectError(error.SnapraidReconcile, taskResult(tasks, changed));
}
