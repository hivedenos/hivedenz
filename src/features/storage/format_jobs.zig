const std = @import("std");
const block = @import("../../platform/linux/storage/block_targets.zig");
const ext4 = @import("../../platform/linux/storage/ext4.zig");
const fstab = @import("../../platform/linux/storage/fstab.zig");
const types = @import("types.zig");

const Blake3 = std.crypto.hash.Blake3;
const Id = types.FormatId;
const expiry_ns = 120 * std.time.ns_per_s;
const confirmation_capacity = 32;
const history_capacity = 64;

const Selection = struct {
    token: Id,
    deadline_ns: i96,
    target: block.Target,
};

pub const Preview = struct {
    token: Id,
    target: block.Target,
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
};

pub const State = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    disk_ids: []const []const u8,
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
        config_path: []const u8,
        other_paths: [3][:0]const u8,
    ) !*State {
        const path = try std.Io.Dir.cwd().realPathFileAlloc(io, config_path, allocator);
        errdefer allocator.free(path);
        var key: [Blake3.key_length]u8 = undefined;
        try io.randomSecure(&key);
        const self = try allocator.create(State);
        errdefer allocator.destroy(self);
        self.* = .{
            .allocator = allocator,
            .io = io,
            .disk_ids = disk_ids,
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
        return .{ .disk_ids = self.disk_ids, .protected_paths = &self.protected_paths };
    }

    pub fn candidates(self: *const State, scratch: std.mem.Allocator) ![]block.Candidate {
        const items = try block.list(self.io, scratch, self.policy());
        for (items) |*item| {
            if (item.reason != null) continue;
            ext4.validateGeometry(item.target.size_bytes, item.target.sector_bytes) catch {
                item.reason = .unsupported_geometry;
            };
        }
        return items;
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

    pub fn preview(self: *State, scratch: std.mem.Allocator, id: Id) !Preview {
        const items = try self.candidates(scratch);
        defer scratch.free(items);
        for (items) |*item| {
            if (!sameId(self.targetId(&item.target), id)) continue;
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
            try self.remember(token, item.target, self.now());
            return .{ .token = token, .target = item.target };
        }
        return error.FormatTargetChanged;
    }

    fn remember(self: *State, token: Id, target: block.Target, now_ns: i96) !void {
        for (&self.confirmations) |*slot| {
            if (slot.*) |entry| if (entry.deadline_ns > now_ns) continue;
            slot.* = .{ .token = token, .target = target, .deadline_ns = now_ns + expiry_ns };
            return;
        }
        return error.FormatPreviewCapacity;
    }

    // Called with Service's mount mutex held to serialize reservation with mount.
    pub fn enqueue(self: *State, token: Id) !Id {
        const id = try self.randomId();
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.stopping) return error.FormatDisabled;
        try self.reserve(token, id, self.now());
        self.condition.signal(self.io);
        return id;
    }

    fn reserve(self: *State, token: Id, id: Id, now_ns: i96) !void {
        for (&self.confirmations) |*slot| {
            const entry = slot.* orelse continue;
            if (!sameId(entry.token, token)) continue;
            if (entry.deadline_ns <= now_ns) {
                slot.* = null;
                return error.FormatConfirmationInvalid;
            }
            if (self.active != null) return error.FormatJobBusy;
            self.active = .{ .job = .{ .id = id }, .target = entry.target };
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

    fn format(self: *State, work: *const Work, may_have_changed: *bool) !ext4.Metadata {
        const claim = try block.claim(self.io, self.allocator, work.target, self.policy());
        defer claim.deinit();
        try rejectPersistent(&work.target);
        var uuid: [16]u8 = undefined;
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
        error.ProtectedTarget => .target_protected,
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
    try state.remember(first, target, 0);
    try state.remember(second, target, 1);
    try std.testing.expectError(error.FormatConfirmationInvalid, state.reserve(first, job_id, expiry_ns));
    try state.remember(first, target, 1);
    try state.reserve(second, job_id, expiry_ns);
    try std.testing.expectError(error.FormatConfirmationInvalid, state.reserve(second, job_id, expiry_ns));
    try std.testing.expectError(error.FormatJobBusy, state.reserve(first, job_id, expiry_ns));
    state.active = null;
    try state.reserve(first, job_id, expiry_ns);
}
