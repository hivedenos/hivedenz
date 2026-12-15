const std = @import("std");
const sr = @import("snapraid.zig");
const t = @import("snapraid_types.zig");
const engine = @import("snapraid_config.zig");
const host = @import("../../platform/linux/storage/snapraid.zig");
const block = @import("../../platform/linux/storage/block_targets.zig");
const migration = @import("snapraid_migrations.zig");
const activation = @import("snapraid_activation.zig");
const A = std.mem.Allocator;
const Text = []const u8;
const eq = sr.equal;
pub const Proposal = migration.Proposal;

// Serialize the cross-instance collision check with topology commits, not
// with reads, polling, or unrelated storage operations.
pub var topology: std.Io.Mutex = .init;
const Token = struct { id: [32]u8, fingerprint: [32]u8, expires: i96 };
var tokens: [64]?Token = @splat(null);

pub const Change = struct {
    root: [:0]const u8,
    slots: []const t.Slot,
    conn: activation.Connection,
    journal: sr.Journal,
    original: ?Text,
    desired: ?Text,
    before: ?engine.Definition,
    after: ?engine.Definition,
    revision: Text,
    state: sr.State,
    observation: activation.Observation = .{},
    input: Proposal,
    submit_task: bool = false,
    resume_schedule: bool = false,
    activate_replacement: bool = false,
    restored: bool = false,

    pub fn prepare(conn: activation.Connection, root: [:0]const u8, slots: []const t.Slot, input: Proposal) !Change {
        const slot = conn.slot;
        const a = conn.a;
        const journal = try sr.Journal.load(a, root, slot);
        const prior = journal.state;
        const continuation = input.action == .confirm or input.action == .finish_recovery;
        if (!slot.allow_management and !(continuation and prior.recovery and prior.member == null and slot.allow_recovery)) return error.SnapraidForbidden;
        if (input.action == .recover and !slot.allow_recovery) return error.SnapraidForbidden;
        if (input.preserve_uuid and input.action != .recover) return error.InvalidRequest;
        if (continuation and (!eq(input.change_id orelse return error.InvalidRequest, prior.change_id) or prior.stable())) return error.SnapraidConflict;
        if (!continuation and !prior.stable() and input.action != .rollback) return error.SnapraidConflict;
        const original = try host.read(a, slot.config_path);
        const rev = try sr.revision(a, original);
        if (prior.managed and !eq(prior.revision, rev) and input.action != .rollback) return error.SnapraidReconcile;
        const before = if (original) |b| try engine.parse(a, b, conn.targets) else null;
        if (before) |def| if (def.unknown_directives != 0 and input.action != .release) return error.UnsupportedSnapraidConfig;
        var self = Change{ .root = root, .slots = slots, .conn = conn, .journal = journal, .original = original, .desired = original, .before = before, .after = before, .revision = rev, .input = input, .state = if (continuation) prior else .{ .id = slot.id, .action = input.action, .revision = rev, .previous = rev, .managed = true, .stage = .active } };
        if ((input.patch != null and (input.definition != null or input.action != .edit)) or
            (input.definition != null or input.patch != null) != (input.action == .edit or input.action == .create) or
            (input.member != null) != (input.action == .replace or input.action == .retire or input.action == .recover) or
            (input.target_id != null and input.member == null) or (input.change_id != null) != continuation or
            (input.revision != null) != (input.action == .rollback)) return error.InvalidRequest;
        if (input.action == .create or input.action == .restore) {
            if (original != null or prior.managed or (input.action == .restore) != (prior.stage == .archived)) return error.SnapraidConflict;
            try host.requireInactive(slot.unit orelse return error.SnapraidForbidden);
        } else {
            if (before == null) return error.SnapraidNotFound;
            if (!continuation and (input.action == .adopt) == prior.managed) return error.SnapraidConflict;
            if (slot.unit) |unit| try host.requireRunning(unit);
            self.observation = try conn.observe(if (input.action == .rollback) .{ .id = slot.id } else prior);
            if (continuation and self.observation.schedule.len != 0) return error.SnapraidReconcile;
            if (!continuation) self.state.schedule = if (!prior.stable()) prior.schedule else self.observation.schedule;
            if (!continuation and input.action != .adopt and input.action != .release and self.observation.schedule.len != 0 and !slot.allow_settings) return error.SnapraidForbidden;
        }
        try self.plan();
        if (input.action == .recover and !input.preserve_uuid) {
            const def = self.after.?;
            var surviving: usize = 0;
            for (def.content) |id| {
                const info = try host.inspect(try sr.target(conn.targets, id));
                if (info.content_exists) surviving += 1;
            }
            if (surviving == 0) return error.SnapraidTargetMismatch;
        }
        if (self.after) |definition| {
            if (input.action != .release) {
                if (self.state.replacement) |id| {
                    const target = try sr.replacementTarget(conn.a, self.state, conn.targets);
                    const waiting = self.state.stage == .needs_replacement;
                    try block.verifyRecoveryIdentity(conn.io, target, !waiting);
                    try sr.verifyMembers(definition, conn.targets, false, if (waiting) id else null);
                    if (!waiting and !self.activate_replacement)
                        try conn.requireMemberUuid(definition, self.state.member.?, target, true);
                } else try sr.verify(definition, conn.targets, input.action == .create);
                try self.disjoint(definition);
            }
        }
        if (!continuation and self.state.stage != .active and self.state.stage != .external and self.state.stage != .archived and !slot.allow_jobs) return error.SnapraidForbidden;
        self.state.revision = try sr.revision(a, self.desired);
        if ((input.action == .edit or input.action == .rollback) and eq(self.revision, self.state.revision)) return error.SnapraidConflict;
        self.state.warning = self.warning();
        return self;
    }

    fn disjoint(self: Change, def: engine.Definition) !void {
        for (self.slots) |slot| {
            if (eq(slot.id, self.conn.slot.id)) continue;
            const bytes = try host.read(self.conn.a, slot.config_path) orelse continue;
            const other = try engine.parse(self.conn.a, bytes, self.conn.targets);
            for (self.conn.targets) |target| if (sr.uses(def, target.id) and sr.uses(other, target.id)) return error.SnapraidProtected;
        }
    }
    fn setDefinition(self: *Change, def: engine.Definition) !void {
        self.desired = try engine.render(self.conn.a, self.original orelse "", def, self.conn.targets);
        self.after = try engine.parse(self.conn.a, self.desired.?, self.conn.targets);
    }
    fn plan(self: *Change) !void {
        const input = self.input;
        const conn = self.conn;
        const state = &self.state;
        switch (input.action) {
            .create => {
                try self.setDefinition(input.definition orelse return error.InvalidRequest);
                state.stage = .needs_sync;
            },
            .adopt => try conn.verifyTopology(self.before.?),
            .release => {
                state.managed = false;
                state.stage = .external;
            },
            .delete => {
                try host.requireCondition(conn.slot.unit.?, conn.slot.config_path);
                self.desired = null;
                self.after = null;
                state.managed = false;
                state.stage = .archived;
            },
            .edit => {
                const def = if (input.patch) |patch| patch.merge(self.before.?) else input.definition orelse return error.InvalidRequest;
                try self.setDefinition(def);
                try migration.classify(self.before.?, self.after.?, state);
                try migration.checkAdded(self.before.?, self.after.?, conn.targets);
            },
            .rollback, .restore => {
                const hash = if (input.action == .restore) self.journal.state.previous else input.revision orelse return error.InvalidRequest;
                self.desired = try self.journal.archive(conn.a, hash);
                self.after = try engine.parse(conn.a, self.desired.?, conn.targets);
                if (self.after.?.unknown_directives != 0) return error.UnsupportedSnapraidConfig;
                if (input.action == .rollback and !self.journal.state.stable()) {
                    if (!input.writers_quiescent or !eq(hash, self.journal.state.previous) or self.journal.state.recovery or self.journal.state.stage == .verifying) return error.SnapraidReconcile;
                }
                state.stage = .needs_check;
                if (input.action == .restore) state.schedule = self.journal.state.schedule;
            },
            .replace, .retire, .recover => {
                if (input.preserve_uuid) {
                    if (!input.writers_quiescent) return error.SnapraidConflict;
                    const id = input.target_id orelse return error.InvalidRequest;
                    const member = input.member.?;
                    const def = self.before.?;
                    const target = try sr.target(conn.targets, id);
                    if (target.retired_disk_id == null) return error.SnapraidUnsupported;
                    for (def.data) |d| {
                        if (eq(d.name, member) and eq(d.target_id, id)) break;
                    } else for (def.parity) |p| {
                        if (eq(migration.parityName(p.level, p.z_parity), member) and p.targets.len == 1 and eq(p.targets[0], id)) break;
                    } else return error.SnapraidTargetMismatch;
                    try conn.requireMemberUuid(def, member, target, false);
                    state.member = member;
                    state.replacement = id;
                    state.replacement_fingerprint = try sr.replacementFingerprint(conn.a, target);
                    state.recovery = true;
                    state.stage = .needs_replacement;
                    return;
                }
                if (input.action != .recover) try sr.verify(self.before.?, conn.targets, false);
                try self.setDefinition(try migration.remap(conn.a, self.before.?, input, state, conn.targets));
                if (input.target_id) |id| try conn.checkRemap(input.member.?, try sr.target(conn.targets, id));
            },
            .confirm, .finish_recovery => try self.advance(),
        }
    }
    fn advance(self: *Change) !void {
        const state = &self.state;
        const obs = self.observation;
        if (self.input.action == .finish_recovery and state.stage != .needs_acceptance) return error.SnapraidConflict;
        if (state.recovery and (!self.input.writers_quiescent or !self.conn.slot.allow_recovery)) return error.SnapraidForbidden;
        if (!eq(self.revision, state.revision)) return error.SnapraidReconcile;
        switch (state.stage) {
            .needs_mount => {
                const target = try sr.replacementTarget(self.conn.a, state.*, self.conn.targets);
                const info = try host.inspect(target);
                if (info.parity_exists or info.content_exists) return error.SnapraidTargetMismatch;
                const def = self.before.?;
                for (def.data) |d| {
                    if (eq(d.target_id, target.id)) try host.requireEmptyReplacement(target.data.?, target.mountpoint);
                }
                state.stage = .needs_fix;
                self.activate_replacement = true;
            },
            .verifying => {
                if (state.action == .replace and state.next == .needs_check and (obs.added != 0 or obs.removed != 0 or obs.updated != 0)) return error.SnapraidReconcile;
                state.stage = state.next;
                state.task = null;
                if (state.stage == .active) {
                    if (state.retire_data) try self.setDefinition(try migration.removeData(self.conn.a, self.before.?, state.member.?));
                    self.resume_schedule = true;
                }
            },
            .needs_diff, .needs_fix, .needs_check, .needs_sync => {
                if (!self.conn.slot.allow_jobs) return error.SnapraidForbidden;
                if (state.stage == .needs_sync and state.retire_data) {
                    for (self.before.?.data) |d| if (eq(d.name, state.member.?)) {
                        const dest = try sr.target(self.conn.targets, d.target_id);
                        try host.verify(dest);
                        try host.requireEmpty(dest.data.?);
                    };
                }
                if (state.managed) try self.conn.verifyTopology(self.before.?);
                self.submit_task = true;
            },
            .needs_acceptance => {
                if (self.input.action != .finish_recovery) return error.SnapraidConflict;
                if (state.member != null) state.stage = .needs_sync else {
                    state.stage = if (state.managed) .active else .external;
                    self.resume_schedule = true;
                }
            },
            else => return error.SnapraidReconcile,
        }
    }
    fn warning(self: Change) Text {
        if (self.input.action == .delete) return "Stop service and archive configuration. Data, parity and content files will remain on disk.";
        if (self.submit_task) return switch (self.state.stage) {
            .needs_sync => if (self.state.retire_data) "Sync an intentionally empty member. This discards recovery coverage for its old files." else if (self.state.full_sync) "Recompute full parity and replace the recovery baseline." else "Sync changes the recovery baseline. Check the diff and stop all writers first.",
            .needs_check => "Verify checksums before accepting this change.",
            .needs_fix => "Recover the selected member. Existing files on that member can change.",
            else => "Scan the array for changes.",
        };
        if (self.state.stage == .needs_replacement) return "Pause maintenance and hold this member for UUID-preserving ext4 provisioning.";
        if (self.activate_replacement) return "Restart the idle daemon and verify the mounted replacement before recovery.";
        if (self.resume_schedule) return "Resume the previous maintenance schedule after verifying the array.";
        if (self.state.stage == .needs_acceptance) return "Check recovered data before explicitly accepting recovery.";
        if (self.input.action == .adopt or self.input.action == .release) return "Change configuration ownership without altering the file.";
        if (self.input.action == .retire) return "Reduce protection. Retained parity files must not be reused after a sync.";
        return "Configuration is separate from parity. Maintenance stays paused while the change is pending.";
    }
    fn fingerprint(self: Change) ![32]u8 {
        const bytes = try std.json.Stringify.valueAlloc(self.conn.a, .{ .input = self.input, .state = self.state, .revision = self.revision, .observation = self.observation, .old = self.journal.state }, .{});
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
        return digest;
    }
    pub fn issue(self: Change) !Text {
        const io = self.conn.io;
        const now = std.Io.Clock.boot.now(io).nanoseconds;
        for (&tokens) |*entry| {
            if (entry.*) |old| if (old.expires > now) continue;
            const id = try sr.random(self.conn.a, io);
            entry.* = .{ .id = id[0..32].*, .fingerprint = try self.fingerprint(), .expires = now + 120 * std.time.ns_per_s };
            return id;
        }
        return error.SnapraidBusy;
    }
    pub fn commit(self: *Change, token: Text) !sr.State {
        const a = self.conn.a;
        if (token.len != 32) return error.SnapraidConfirmationInvalid;
        const now = std.Io.Clock.boot.now(self.conn.io).nanoseconds;
        for (&tokens) |*entry| {
            const item = entry.* orelse continue;
            if (!std.crypto.timing_safe.eql([32]u8, item.id, token[0..32].*)) continue;
            entry.* = null;
            if (item.expires <= now or !eq(&item.fingerprint, &try self.fingerprint())) return error.SnapraidConfirmationInvalid;
            break;
        } else return error.SnapraidConfirmationInvalid;
        if (self.state.change_id.len == 0) self.state.change_id = try sr.random(a, self.conn.io);
        const j = &self.journal;
        const previous = j.state;
        if (self.original) |b| if (self.input.action != .confirm and self.input.action != .finish_recovery) try j.backup(a, b);
        j.state = self.state;
        j.state.stage = .applying;
        try j.save(a);
        self.apply() catch |err| {
            j.state.stage = .reconciliation_required;
            j.state.warning = "Check daemon state and on-disk revision. Do not retry a write with uncertain results.";
            if (self.restored or (self.submit_task and (err == error.SnapraidConflict or err == error.SnapraidForbidden or err == error.SnapraidUnsupported))) j.state = previous;
            try j.save(a);
            return err;
        };
        j.state = self.state;
        try j.save(a);
        return j.state;
    }
    fn restoreService(self: *Change) !void {
        if (self.before) |old| {
            try self.conn.activate(old, false);
            try self.conn.schedule("", self.observation.schedule);
        }
        self.restored = true;
    }
    fn apply(self: *Change) !void {
        const conn = self.conn;
        const path = conn.slot.config_path;
        if (!eq(try sr.revision(conn.a, try host.read(conn.a, path)), self.revision)) return error.SnapraidReconcile;
        if (self.submit_task) {
            try conn.submit(&self.state, self.observation);
            self.state.warning = "Poll daemon tasks, then preview and confirm the verified transition.";
            return;
        }
        if (self.input.preserve_uuid or (self.input.action == .retire and eq(self.revision, self.state.revision))) {
            try conn.schedule(self.observation.schedule, "");
            try conn.waitIdle();
        }
        if (!eq(self.revision, self.state.revision)) {
            if (self.original != null) try conn.stop(self.observation.schedule);
            host.replace(path, self.original, self.desired) catch |err| {
                if (eq(try sr.revision(conn.a, try host.read(conn.a, path)), self.revision)) try self.restoreService();
                return err;
            };
            if (self.after) |def| {
                conn.activate(def, self.input.action == .create) catch |err| {
                    // No SnapRAID mutation has been dispatched. Restore only our own exact revision.
                    if (self.input.action == .confirm) return err;
                    host.requireInactive(conn.slot.unit.?) catch try host.service(conn.slot.unit.?, false);
                    try host.replace(path, self.desired, self.original);
                    try self.restoreService();
                    return err;
                };
            }
        }
        if (self.activate_replacement) {
            try conn.stop("");
            try conn.activate(self.after.?, false);
            const target = try sr.replacementTarget(conn.a, self.state, conn.targets);
            try conn.requireMemberUuid(self.after.?, self.state.member.?, target, true);
        }
        if (self.resume_schedule) {
            try conn.verifyTopology(self.after.?);
            try conn.schedule("", self.state.schedule);
        }
    }
};
