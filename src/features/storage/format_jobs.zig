const std = @import("std");
const block = @import("../../platform/linux/storage/block_targets.zig");
const ext4 = @import("../../platform/linux/storage/ext4.zig");
const fstab = @import("../../platform/linux/storage/fstab.zig");
const types = @import("types.zig");
const Guard = @import("snapraid/guard.zig").Guard;
const sr = @import("snapraid/state.zig");
const t = @import("snapraid/types.zig");
const connection = @import("snapraid/activation.zig");
const changes = @import("snapraid/changes.zig");
const host = @import("../../platform/linux/storage/snapraid.zig");
const engine = @import("snapraid/config.zig");

const Blake3 = std.crypto.hash.Blake3;
const Id = types.FormatId;
const expiry_ns = 120 * std.time.ns_per_s;
const confirmation_capacity = 32;
const history_capacity = 64;

pub const RecoveryRequest = struct { array_id: []const u8, change_id: []const u8 };
const Recovery = struct { slot: t.Slot, change_id: Id, member: t.Target };

const Selection = struct {
    token: Id,
    deadline_ns: i96,
    target: block.Target,
    recovery: ?Recovery,
};

pub const Preview = struct {
    token: Id,
    target: block.Target,
    preserved_uuid: ?[]const u8 = null,
};

pub const ErrorCode = enum {
    target_changed,
    target_busy,
    target_protected,
    target_read_only,
    target_unavailable,
    target_not_allowed,
    format_persistent_mount,
    unsupported_geometry,
    unsupported_signatures,
    format_failed,
};

pub const Failure = struct {
    code: ErrorCode,
    target_may_have_changed: bool,
};

pub const Job = struct {
    id: Id,
    state: union(enum) {
        queued,
        running,
        succeeded: ext4.Metadata,
        failed: Failure,
    } = .queued,
};

const Work = struct {
    job: Job,
    target: block.Target,
    recovery: ?Recovery,
};

pub const LoopSource = struct {
    context: *anyopaque,
    snapshot: *const fn (*anyopaque, std.mem.Allocator) anyerror![]const block.ManagedLoop,
};

pub const State = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    disk_ids: []const []const u8,
    loop_source: ?LoopSource = null,
    guard: Guard = .{},
    protected_paths: [4][:0]const u8,
    key: [Blake3.key_length]u8,
    mutex: std.Io.Mutex = .init,
    condition: std.Io.Condition = .init,
    stopping: bool = false,
    thread: std.Thread,
    confirmations: [confirmation_capacity]?Selection = @splat(null),
    active: ?Work = null,
    history: [history_capacity]?Job = @splat(null),
    next_history: usize = 0,

    pub fn start(
        allocator: std.mem.Allocator,
        io: std.Io,
        disk_ids: []const []const u8,
        loop_source: ?LoopSource,
        config_path: []const u8,
        other_paths: [3][:0]const u8,
        guard: Guard,
    ) !*State {
        const path = std.Io.Dir.cwd().realPathFileAlloc(io, config_path, allocator) catch |err| switch (err) {
            error.FileNotFound => try allocator.dupeSentinel(u8, config_path, 0),
            else => return err,
        };
        errdefer allocator.free(path);
        var key: [Blake3.key_length]u8 = undefined;
        try io.randomSecure(&key);
        const self = try allocator.create(State);
        errdefer allocator.destroy(self);
        self.* = .{
            .allocator = allocator,
            .io = io,
            .disk_ids = disk_ids,
            .loop_source = loop_source,
            .guard = guard,
            .protected_paths = .{ path, other_paths[0], other_paths[1], other_paths[2] },
            .key = key,
            .thread = undefined,
        };
        self.thread = try std.Thread.spawn(.{}, run, .{self});
        return self;
    }

    pub fn stop(self: *State) void {
        self.mutex.lockUncancelable(self.io);
        self.stopping = true;
        self.condition.signal(self.io);
        self.mutex.unlock(self.io);
        self.thread.join();
        self.allocator.free(self.protected_paths[0]);
        self.allocator.destroy(self);
    }

    fn policy(self: *const State) block.Policy {
        return .{
            .disk_ids = self.disk_ids,
            .protected_paths = &self.protected_paths,
            .reservations = self.guard.reservations(),
        };
    }

    pub fn candidates(self: *const State, scratch: std.mem.Allocator) ![]block.Candidate {
        return self.listCandidates(scratch, self.policy());
    }

    fn listCandidates(self: *const State, scratch: std.mem.Allocator, rules: block.Policy) ![]block.Candidate {
        var effective = rules;
        const managed_loops = if (self.loop_source) |src|
            try src.snapshot(src.context, scratch)
        else
            &.{};
        defer freeManagedLoops(scratch, managed_loops);
        effective.managed_loops = managed_loops;
        const items = try block.list(self.io, scratch, effective);
        for (items) |*item| {
            if (item.reason != null) continue;
            ext4.validateGeometry(item.target.size_bytes, item.target.sector_bytes) catch {
                item.reason = .unsupported_geometry;
            };
        }
        return items;
    }

    fn freeManagedLoops(allocator: std.mem.Allocator, loops: []const block.ManagedLoop) void {
        if (loops.len == 0) return;
        for (loops) |entry| allocator.free(entry.image);
        allocator.free(loops);
    }

    pub fn targetId(self: *const State, target: *const block.Target) Id {
        var hash = Blake3.init(.{ .key = self.key });
        target.fingerprint(&hash);
        var bytes: [16]u8 = undefined;
        hash.final(&bytes);
        return std.fmt.bytesToHex(bytes, .lower);
    }

    fn randomId(self: *const State) !Id {
        var bytes: [16]u8 = undefined;
        try self.io.randomSecure(&bytes);
        return std.fmt.bytesToHex(bytes, .lower);
    }

    fn now(self: *const State) i96 {
        return std.Io.Clock.boot.now(self.io).nanoseconds;
    }

    pub fn preview(self: *State, scratch: std.mem.Allocator, id: Id, request: ?RecoveryRequest) !Preview {
        var recovery: ?Recovery = null;
        var rules = self.policy();
        if (request) |input| {
            const change_id = try types.parseFormatId(input.change_id);
            const slot = for (self.guard.slots) |slot| {
                if (sr.equal(slot.id, input.array_id)) break slot;
            } else return error.SnapraidNotFound;
            sr.lock(self.io, slot);
            defer sr.unlock(self.io, slot);
            const journal = try sr.Journal.load(scratch, self.guard.root, slot);
            const member = try sr.replacementTarget(scratch, journal.state, self.guard.targets);
            recovery = .{ .slot = slot, .change_id = change_id, .member = member };
            _ = try self.recoveryState(scratch, recovery.?);
            try block.verifyRecoveryIdentity(self.io, member, false);
            rules.reservations.recovery_target_id = member.id;
        }
        const items = try self.listCandidates(scratch, rules);
        defer scratch.free(items);
        for (items) |*item| {
            if (!sameId(self.targetId(&item.target), id)) continue;
            if (recovery) |value| try verifyDestination(&item.target, value.member);
            if (item.reason) |reason| return switch (reason) {
                .metadata_unavailable => error.TargetMetadataUnavailable,
                .unsupported_target, .has_partitions => error.UnsupportedFormatTarget,
                .missing_disk_id, .ambiguous_disk_id, .disk_not_allowed => error.TargetNotAllowed,
                .protected_device => error.ProtectedTarget,
                .read_only => error.FormatReadOnly,
                .busy => error.FormatTargetBusy,
                .unsupported_geometry => error.UnsupportedGeometry,
            };
            try rejectPersistent(&item.target);
            const token = try self.randomId();
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            if (self.stopping) return error.FormatDisabled;
            try self.remember(token, item.target, self.now(), recovery);
            return .{ .token = token, .target = item.target, .preserved_uuid = if (recovery) |value| value.member.uuid else null };
        }
        return error.FormatTargetChanged;
    }

    fn remember(self: *State, token: Id, target: block.Target, now_ns: i96, recovery: ?Recovery) !void {
        for (&self.confirmations) |*slot| {
            if (slot.*) |entry| if (entry.deadline_ns > now_ns) continue;
            slot.* = .{ .token = token, .target = target, .deadline_ns = now_ns + expiry_ns, .recovery = recovery };
            return;
        }
        return error.FormatPreviewCapacity;
    }

    // Called with Service's mount mutex held to serialize reservation with mount.
    pub fn enqueue(self: *State, token: Id, reservations: block.Reservations) !Id {
        const id = try self.randomId();
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.stopping) return error.FormatDisabled;
        try self.reserve(token, id, self.now(), reservations);
        self.condition.signal(self.io);
        return id;
    }

    fn reserve(self: *State, token: Id, id: Id, now_ns: i96, reservations: block.Reservations) !void {
        for (&self.confirmations) |*slot| {
            const entry = slot.* orelse continue;
            if (!sameId(entry.token, token)) continue;
            if (entry.deadline_ns <= now_ns) {
                slot.* = null;
                return error.FormatConfirmationInvalid;
            }
            var rules = reservations;
            if (entry.recovery) |recovery| rules.recovery_target_id = recovery.member.id;
            if (rules.protects(&entry.target)) {
                slot.* = null;
                return error.ProtectedTarget;
            }
            if (self.active != null) return error.FormatJobBusy;
            self.active = .{ .job = .{ .id = id }, .target = entry.target, .recovery = entry.recovery };
            slot.* = null;
            return;
        }
        return error.FormatConfirmationInvalid;
    }

    pub fn overlapsMount(self: *State, device_name: []const u8, parent: ?[]const u8) bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return if (self.active) |*work| work.target.overlapsMount(device_name, parent) else false;
    }

    pub fn refreshReservations(self: *State, guard: Guard) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        std.debug.assert(self.active == null);
        self.confirmations = @splat(null);
        self.guard = guard;
    }

    pub fn hasActiveJob(self: *State) bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.active != null;
    }

    pub fn status(self: *State, id: Id) !Job {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.active) |work| if (sameId(work.job.id, id)) return work.job;
        for (self.history) |slot| {
            if (slot) |job| if (sameId(job.id, id)) return job;
        }
        return error.FileNotFound;
    }

    fn run(self: *State) void {
        self.mutex.lockUncancelable(self.io);
        while (true) {
            while (self.active == null and !self.stopping) {
                self.condition.waitUncancelable(self.io, &self.mutex);
            }
            const work = self.active orelse break;
            self.active.?.job.state = .running;
            self.mutex.unlock(self.io);
            const job = self.execute(work);
            self.mutex.lockUncancelable(self.io);
            self.history[self.next_history] = job;
            self.next_history = (self.next_history + 1) % history_capacity;
            self.active = null;
        }
        self.mutex.unlock(self.io);
    }

    fn execute(self: *State, work: Work) Job {
        var job = work.job;
        var may_have_changed = false;
        const device = std.mem.sliceTo(&work.target.name, 0);
        std.log.info("format job {s}: preparing {s} ({s})", .{
            &job.id, device, std.mem.sliceTo(&work.target.disk_id, 0),
        });
        const metadata = self.format(&work, &may_have_changed) catch |err| {
            std.log.err("format job {s}: {s}: {s}; target_may_have_changed={}", .{
                &job.id, device, @errorName(err), may_have_changed,
            });
            job.state = .{ .failed = .{
                .code = errorCode(err),
                .target_may_have_changed = may_have_changed,
            } };
            return job;
        };
        std.log.info("format job {s}: completed {s} UUID={s}", .{ &job.id, device, &metadata.uuid });
        job.state = .{ .succeeded = metadata };
        return job;
    }

    fn recoveryState(self: *State, a: std.mem.Allocator, recovery: Recovery) !sr.Journal {
        if (!recovery.slot.allow_management or !recovery.slot.allow_jobs or !recovery.slot.allow_recovery)
            return error.SnapraidForbidden;
        const j = try sr.Journal.load(a, self.guard.root, recovery.slot);
        if (!j.state.managed or j.state.stage != .needs_replacement or
            !sr.equal(j.state.change_id, &recovery.change_id) or !sr.equal(j.state.replacement orelse "", recovery.member.id))
            return error.SnapraidReconcile;
        _ = try sr.replacementTarget(a, j.state, self.guard.targets);
        const bytes = try host.read(a, recovery.slot.config_path) orelse return error.SnapraidReconcile;
        if (!sr.equal(j.state.revision, try sr.revision(a, bytes))) return error.SnapraidReconcile;
        const conn: connection.Connection = .{ .a = a, .io = self.io, .slot = recovery.slot, .targets = self.guard.targets };
        try host.requireRunning(recovery.slot.unit.?);
        const observed = try conn.observe(j.state);
        if (observed.schedule.len != 0) return error.SnapraidReconcile;
        const def = try engine.parse(a, bytes, self.guard.targets);
        try conn.requireMemberUuid(def, j.state.member.?, recovery.member, false);
        try sr.verifyMembers(def, self.guard.targets, false, recovery.member.id);
        return j;
    }

    fn format(self: *State, work: *const Work, may_have_changed: *bool) !ext4.Metadata {
        var uuid: [16]u8 = undefined;
        if (work.recovery) |recovery| {
            changes.topology.lockUncancelable(self.io);
            defer changes.topology.unlock(self.io);
            sr.lock(self.io, recovery.slot);
            defer sr.unlock(self.io, recovery.slot);
            var arena = std.heap.ArenaAllocator.init(self.allocator);
            defer arena.deinit();
            const a = arena.allocator();
            var journal = try self.recoveryState(a, recovery);
            try verifyDestination(&work.target, recovery.member);
            var rules = self.policy();
            rules.reservations.recovery_target_id = recovery.member.id;
            uuid = try t.replacementUuid(recovery.member.uuid);
            const claim = try block.claim(self.io, self.allocator, work.target, rules);
            defer claim.deinit();
            try rejectPersistent(&work.target);
            var prepared = try ext4.prepare(claim.fd, work.target.size_bytes, work.target.sector_bytes, uuid);
            defer prepared.deinit();
            try block.verifyRecoveryIdentity(self.io, recovery.member, false);
            journal.state.stage = .applying;
            try journal.save(a);
            may_have_changed.* = true;
            const metadata = prepared.run() catch |err| {
                journal.state.stage = .reconciliation_required;
                journal.state.warning = "Replacement format may have changed the disk. Inspect it before continuing.";
                journal.save(a) catch |save_err| std.log.err("replacement journal: {s}", .{@errorName(save_err)});
                return err;
            };
            journal.state.stage = .needs_mount;
            journal.state.warning = "Mount the replacement at the original path, prepare empty member directories and confirm activation.";
            try journal.save(a);
            return metadata;
        }
        var rules = self.policy();
        const managed_loops = if (self.loop_source) |src|
            try src.snapshot(src.context, self.allocator)
        else
            &.{};
        defer freeManagedLoops(self.allocator, managed_loops);
        rules.managed_loops = managed_loops;
        const claim = try block.claim(self.io, self.allocator, work.target, rules);
        defer claim.deinit();
        try rejectPersistent(&work.target);
        try self.io.randomSecure(&uuid);
        uuid[6] = uuid[6] & 0x0f | 0x40;
        uuid[8] = uuid[8] & 0x3f | 0x80;
        var prepared = try ext4.prepare(
            claim.fd,
            work.target.size_bytes,
            work.target.sector_bytes,
            uuid,
        );
        defer prepared.deinit();
        std.log.info("format job {s}: entering write phase", .{&work.job.id});
        may_have_changed.* = true;
        return prepared.run();
    }
};

fn verifyDestination(target: *const block.Target, member: t.Target) !void {
    if (!sr.equal(std.mem.sliceTo(&target.disk_id, 0), member.disk_id) or
        target.size_bytes < (member.replacement_min_bytes orelse return error.SnapraidReconcile))
        return error.SnapraidTargetMismatch;
}

fn rejectPersistent(target: *const block.Target) !void {
    var path: ["/dev/".len + 64]u8 = undefined;
    const source = try std.fmt.bufPrint(&path, "/dev/{s}", .{std.mem.sliceTo(&target.name, 0)});
    if (try fstab.system.hasManagedSource(source)) return error.FormatPersistentMount;
    if (target.kind == .partition) {
        const parent = try std.fmt.bufPrint(&path, "/dev/{s}", .{
            std.mem.sliceTo(&target.parent_name, 0),
        });
        if (try fstab.system.hasManagedSource(parent)) return error.FormatPersistentMount;
    }
}

fn sameId(a: Id, b: Id) bool {
    return std.crypto.timing_safe.eql(Id, a, b);
}

fn errorCode(err: anyerror) ErrorCode {
    return switch (err) {
        error.TargetChanged, error.FileNotFound => .target_changed,
        error.Busy, error.FormatTargetBusy => .target_busy,
        error.ProtectedTarget, error.SnapraidProtected => .target_protected,
        error.SnapraidReconcile, error.SnapraidTargetMismatch => .target_changed,
        error.ReadOnly, error.FormatReadOnly => .target_read_only,
        error.AccessDenied, error.TargetMetadataUnavailable => .target_unavailable,
        error.UnsupportedTarget, error.TargetNotAllowed => .target_not_allowed,
        error.FormatPersistentMount => .format_persistent_mount,
        error.UnsupportedGeometry => .unsupported_geometry,
        error.UnsupportedSignature, error.AmbiguousSignature => .unsupported_signatures,
        error.FormatterUnavailable, error.SignatureProbeFailed => .target_unavailable,
        else => .format_failed,
    };
}

test "format confirmation expires and an accepted confirmation cannot be replayed" {
    var state: State = .{
        .allocator = std.testing.allocator,
        .io = std.testing.io,
        .disk_ids = &.{},
        .protected_paths = .{ "/", "/", "/", "/" },
        .key = @splat(1),
        .thread = undefined,
    };
    const target = std.mem.zeroes(block.Target);
    const first: Id = @splat('1');
    const second: Id = @splat('2');
    const job_id: Id = @splat('3');
    try state.remember(first, target, 0, null);
    try state.remember(second, target, 1, null);
    try std.testing.expectError(error.FormatConfirmationInvalid, state.reserve(first, job_id, expiry_ns, .{}));
    try state.remember(first, target, 1, null);
    try state.reserve(second, job_id, expiry_ns, .{});
    try std.testing.expectError(error.FormatConfirmationInvalid, state.reserve(second, job_id, expiry_ns, .{}));
    try std.testing.expectError(error.FormatJobBusy, state.reserve(first, job_id, expiry_ns, .{}));
    state.active = null;
    try state.reserve(first, job_id, expiry_ns, .{});
}

test "snapraid recovery format requires the approved physical disk and original capacity" {
    const member: t.Target = .{
        .id = "bay",
        .disk_id = "new-wwid",
        .retired_disk_id = "old-wwid",
        .replacement_min_bytes = 16 * 1024 * 1024,
        .uuid = "104dc2b8-2f2c-4c44-9941-b6f55677b1bc",
        .mountpoint = "/mnt/bay",
    };
    var candidate: block.Target = .{ .size_bytes = member.replacement_min_bytes.? };
    @memcpy(candidate.disk_id[0..member.retired_disk_id.?.len], member.retired_disk_id.?);
    try std.testing.expectError(error.SnapraidTargetMismatch, verifyDestination(&candidate, member));
    @memcpy(candidate.disk_id[0..member.disk_id.len], member.disk_id);
    candidate.size_bytes -= 512;
    try std.testing.expectError(error.SnapraidTargetMismatch, verifyDestination(&candidate, member));
    candidate.size_bytes += 512;
    try verifyDestination(&candidate, member);
}

test "snapraid protection invalidates a stale format confirmation before enqueue" {
    var state: State = .{
        .allocator = std.testing.allocator,
        .io = std.testing.io,
        .disk_ids = &.{},
        .protected_paths = undefined,
        .key = @splat(1),
        .thread = undefined,
    };
    var target: block.Target = .{ .kind = .partition };
    target.disk_id[0..3].* = "abc".*;
    const token: Id = @splat('1');
    const job: Id = @splat('2');
    try state.remember(token, target, 0, null);
    const reservations: block.Reservations = .{ .targets = &.{.{
        .id = "bay",
        .disk_id = "abc",
        .uuid = "absent",
        .mountpoint = "/offline",
    }} };
    try std.testing.expectError(error.ProtectedTarget, state.reserve(token, job, 1, reservations));
    try std.testing.expect(state.active == null);
    try std.testing.expectError(error.FormatConfirmationInvalid, state.reserve(token, job, 1, .{}));
}
