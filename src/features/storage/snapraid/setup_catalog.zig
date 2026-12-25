const std = @import("std");
const t = @import("types.zig");
const host = @import("../../../platform/linux/storage/snapraid.zig");
const paths = @import("../types.zig");
const A = std.mem.Allocator;

const Document = struct { version: u8, targets: []const t.Target };

pub const Confirmations = struct {
    const Entry = struct { token: paths.FormatId, digest: [32]u8, deadline: i96 };
    pub const ttl_seconds = 120;

    mutex: std.Io.Mutex = .init,
    pending: [16]?Entry = @splat(null),

    pub fn issue(self: *Confirmations, io: std.Io, digest: [32]u8) !paths.FormatId {
        var random: [16]u8 = undefined;
        try io.randomSecure(&random);
        const token = std.fmt.bytesToHex(random, .lower);
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const now = std.Io.Clock.boot.now(io).nanoseconds;
        for (&self.pending) |*entry| {
            if (entry.*) |stored| if (stored.deadline > now) continue;
            entry.* = .{ .token = token, .digest = digest, .deadline = now + ttl_seconds * std.time.ns_per_s };
            return token;
        }
        return error.SnapraidBusy;
    }

    pub fn consume(self: *Confirmations, io: std.Io, token: paths.FormatId, digest: [32]u8) !void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const now = std.Io.Clock.boot.now(io).nanoseconds;
        for (&self.pending) |*entry| {
            const stored = entry.* orelse continue;
            if (!std.mem.eql(u8, &stored.token, &token)) continue;
            entry.* = null;
            if (now < stored.deadline and std.mem.eql(u8, &stored.digest, &digest)) return;
            break;
        }
        return error.SnapraidConfirmationInvalid;
    }
};

pub const Snapshot = struct {
    arena: std.heap.ArenaAllocator,
    bytes: []const u8,
    own: []const t.Target,
    effective: []const t.Target,

    pub fn parse(gpa: A, base: []const t.Target, raw: []const u8, root: [:0]const u8, slots: []const t.Slot, discovered: bool) !Snapshot {
        var arena = std.heap.ArenaAllocator.init(gpa);
        errdefer arena.deinit();
        const a = arena.allocator();
        const bytes = try a.dupe(u8, raw);
        const doc = std.json.parseFromSliceLeaky(Document, a, bytes, .{}) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => return error.SnapraidReconcile,
        };
        if (doc.version != 1 or doc.targets.len > 128) return error.SnapraidReconcile;
        const combined = try a.alloc(t.Target, base.len + doc.targets.len);
        var count: usize = 0;
        for (base) |target| {
            // Discovery can see the engine config written after UI registration.
            // Explicit host reservations are never silently overridden.
            if (discovered and rediscovered(target, doc.targets)) continue;
            combined[count] = target;
            count += 1;
        }
        for (doc.targets) |target| {
            for (combined[0..count]) |prior| {
                if (std.mem.eql(u8, prior.disk_id, target.disk_id)) return error.SnapraidConflict;
                if (prior.retired_disk_id) |retired| {
                    if (std.mem.eql(u8, retired, target.disk_id)) return error.SnapraidConflict;
                }
            }
            for (slots) |slot| {
                if (slot.credentials_file) |file| {
                    if (paths.pathWithin(file, target.mountpoint)) return error.SnapraidConflict;
                }
            }
            combined[count] = target;
            count += 1;
        }
        try t.validate(root, slots, combined[0..count]);
        return .{ .arena = arena, .bytes = bytes, .own = doc.targets, .effective = combined[0..count] };
    }

    pub fn deinit(self: *Snapshot) void {
        self.arena.deinit();
    }
};

fn rediscovered(target: t.Target, saved: []const t.Target) bool {
    for (saved) |entry| {
        if (std.mem.eql(u8, target.mountpoint, entry.mountpoint) and
            std.mem.eql(u8, target.disk_id, entry.disk_id) and
            std.ascii.eqlIgnoreCase(target.uuid, entry.uuid)) return true;
    }
    return false;
}

pub const Catalog = struct {
    base: []const t.Target = &.{},
    discovered: bool = false,
    snapshot: ?Snapshot = null,

    fn directory(a: A, root: [:0]const u8) ![:0]const u8 {
        return a.printSentinel("{s}/target-setup", .{root}, 0);
    }

    pub fn load(self: *Catalog, a: A, io: std.Io, root: [:0]const u8, slots: []const t.Slot) !void {
        var scratch = std.heap.ArenaAllocator.init(a);
        defer scratch.deinit();
        const tmp = scratch.allocator();
        const dir = try directory(tmp, root);
        std.Io.Dir.accessAbsolute(io, dir, .{}) catch |err| switch (err) {
            error.FileNotFound => return,
            else => return err,
        };
        const path = try tmp.printSentinel("{s}/targets.json", .{dir}, 0);
        const bytes = (try host.read(tmp, path)) orelse return;
        self.snapshot = try Snapshot.parse(a, self.base, bytes, root, slots, self.discovered);
    }

    pub fn prepare(self: *const Catalog, gpa: A, scratch: A, root: [:0]const u8, slots: []const t.Slot, additions: []const t.Target) !Snapshot {
        const registered = if (self.snapshot) |snapshot| snapshot.own else &.{};
        if (registered.len + additions.len > 128) return error.SnapraidConflict;
        const combined = try scratch.alloc(t.Target, registered.len + additions.len);
        @memcpy(combined[0..registered.len], registered);
        @memcpy(combined[registered.len..], additions);
        const raw = try std.json.Stringify.valueAlloc(scratch, Document{ .version = 1, .targets = combined }, .{});
        return Snapshot.parse(gpa, self.base, raw, root, slots, self.discovered);
    }

    pub fn containsOwn(self: *const Catalog, target_id: []const u8) bool {
        const registered = if (self.snapshot) |snapshot| snapshot.own else return false;
        for (registered) |entry| {
            if (std.mem.eql(u8, entry.id, target_id)) return true;
        }
        return false;
    }

    pub fn prepareUpdate(
        self: *const Catalog,
        gpa: A,
        scratch: A,
        root: [:0]const u8,
        slots: []const t.Slot,
        target_id: []const u8,
        updated: t.Target,
    ) !Snapshot {
        const registered = if (self.snapshot) |snapshot| snapshot.own else return error.SnapraidNotFound;
        const next = try scratch.alloc(t.Target, registered.len);
        var found = false;
        for (registered, next) |entry, *out| {
            if (std.mem.eql(u8, entry.id, target_id)) {
                out.* = updated;
                found = true;
            } else {
                out.* = entry;
            }
        }
        if (!found) return error.SnapraidNotFound;
        const raw = try std.json.Stringify.valueAlloc(scratch, Document{ .version = 1, .targets = next }, .{});
        return Snapshot.parse(gpa, self.base, raw, root, slots, self.discovered);
    }

    pub fn prepareRemove(
        self: *const Catalog,
        gpa: A,
        scratch: A,
        root: [:0]const u8,
        slots: []const t.Slot,
        target_id: []const u8,
    ) !Snapshot {
        const registered = if (self.snapshot) |snapshot| snapshot.own else return error.SnapraidNotFound;
        if (registered.len == 0) return error.SnapraidNotFound;
        const next = try scratch.alloc(t.Target, registered.len - 1);
        var count: usize = 0;
        var found = false;
        for (registered) |entry| {
            if (!found and std.mem.eql(u8, entry.id, target_id)) {
                found = true;
                continue;
            }
            if (count == next.len) return error.SnapraidNotFound;
            next[count] = entry;
            count += 1;
        }
        if (!found) return error.SnapraidNotFound;
        const raw = try std.json.Stringify.valueAlloc(scratch, Document{ .version = 1, .targets = next }, .{});
        return Snapshot.parse(gpa, self.base, raw, root, slots, self.discovered);
    }

    pub fn write(self: *const Catalog, a: A, root: [:0]const u8, pending: *const Snapshot) !void {
        const dir = try directory(a, root);
        try host.initRoot(dir);
        const path = try a.printSentinel("{s}/targets.json", .{dir}, 0);
        try host.replace(path, if (self.snapshot) |snapshot| snapshot.bytes else null, pending.bytes);
    }

    pub fn install(self: *Catalog, snapshot: Snapshot) void {
        self.deinit();
        self.snapshot = snapshot;
    }

    pub fn deinit(self: *Catalog) void {
        if (self.snapshot) |*snapshot| snapshot.deinit();
        self.snapshot = null;
    }
};

test "snapraid setup confirmation cannot approve changed selections, expire into success, or replay" {
    const io = std.testing.io;
    var state: Confirmations = .{};
    const original: [32]u8 = @splat(1);
    const changed: [32]u8 = @splat(2);
    const wrong = try state.issue(io, original);
    try std.testing.expectError(error.SnapraidConfirmationInvalid, state.consume(io, wrong, changed));
    try std.testing.expectError(error.SnapraidConfirmationInvalid, state.consume(io, wrong, original));
    const expired = try state.issue(io, original);
    state.pending[0].?.deadline = std.Io.Clock.boot.now(io).nanoseconds;
    try std.testing.expectError(error.SnapraidConfirmationInvalid, state.consume(io, expired, original));
    const fresh = try state.issue(io, original);
    try state.consume(io, fresh, original);
    try std.testing.expectError(error.SnapraidConfirmationInvalid, state.consume(io, fresh, original));
}

test "snapraid setup catalog survives restart and never overrides explicit reservations" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(root);
    var scratch = std.heap.ArenaAllocator.init(a);
    defer scratch.deinit();
    const registered: t.Target = .{ .id = "data1", .disk_id = "wwn-a", .uuid = "uuid-a", .mountpoint = "/mnt/data1", .data = "/mnt/data1/files" };
    var initial: Catalog = .{};
    defer initial.deinit();
    const prepared = try initial.prepare(a, scratch.allocator(), root, &.{}, &.{registered});
    initial.install(prepared);
    var empty: Catalog = .{};
    try empty.write(scratch.allocator(), root, &prepared);
    try std.testing.expectError(error.Conflict, empty.write(scratch.allocator(), root, &prepared));
    var restored: Catalog = .{ .base = &.{registered}, .discovered = true };
    defer restored.deinit();
    try restored.load(a, io, root, &.{});
    try std.testing.expectEqual(@as(usize, 1), restored.snapshot.?.effective.len);
    try std.testing.expectEqualStrings(registered.data.?, restored.snapshot.?.effective[0].data.?);
    var explicit: Catalog = .{ .base = &.{registered} };
    try std.testing.expectError(error.SnapraidConflict, explicit.load(a, io, root, &.{}));
}

test "snapraid setup catalog supports updating and removing registered targets" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(root);
    var scratch = std.heap.ArenaAllocator.init(a);
    defer scratch.deinit();

    const first: t.Target = .{ .id = "data1", .disk_id = "wwn-a", .uuid = "uuid-a", .mountpoint = "/mnt/data1", .data = "/mnt/data1/files" };
    const second: t.Target = .{ .id = "parity1", .disk_id = "wwn-b", .uuid = "uuid-b", .mountpoint = "/mnt/parity1", .parity = "/mnt/parity1/snapraid.parity" };
    var cat: Catalog = .{};
    defer cat.deinit();
    const s1 = try cat.prepare(a, scratch.allocator(), root, &.{}, &.{ first, second });
    try cat.write(scratch.allocator(), root, &s1);
    cat.install(s1);

    try std.testing.expect(cat.containsOwn("data1"));
    try std.testing.expect(!cat.containsOwn("missing"));

    const edited: t.Target = .{ .id = "data1", .disk_id = "wwn-a-new", .uuid = "uuid-a", .mountpoint = "/mnt/data1", .data = "/mnt/data1/media", .content = "/mnt/data1/snapraid.content" };
    const s2 = try cat.prepareUpdate(a, scratch.allocator(), root, &.{}, "data1", edited);
    try cat.write(scratch.allocator(), root, &s2);
    cat.install(s2);
    try std.testing.expectEqualStrings("wwn-a-new", cat.snapshot.?.effective[0].disk_id);
    try std.testing.expectEqualStrings("/mnt/data1/snapraid.content", cat.snapshot.?.effective[0].content.?);

    const s3 = try cat.prepareRemove(a, scratch.allocator(), root, &.{}, "data1");
    try cat.write(scratch.allocator(), root, &s3);
    cat.install(s3);
    try std.testing.expectEqual(@as(usize, 1), cat.snapshot.?.effective.len);
    try std.testing.expectEqualStrings("parity1", cat.snapshot.?.effective[0].id);
    try std.testing.expectError(error.SnapraidNotFound, cat.prepareRemove(a, scratch.allocator(), root, &.{}, "data1"));
}
