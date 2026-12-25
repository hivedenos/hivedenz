const std = @import("std");
const storage = @import("../service.zig");
const paths = @import("../types.zig");
const host = @import("../../../platform/linux/storage/snapraid.zig");
const mounts = @import("../../../platform/linux/storage/mounts.zig");
const linux_mounts = @import("../../../platform/linux/mounts.zig");
const catalog = @import("setup_catalog.zig");
const engine = @import("config.zig");
const sr = @import("state.zig");
const t = @import("types.zig");
const A = std.mem.Allocator;
const Text = []const u8;

pub const Request = struct {
    id: Text,
    targets: []const Selection,
};

const Selection = struct {
    id: Text,
    mount_path: Text,
    mount_ref: Text,
    data: ?Text = null,
    parity: ?struct { level: u8, path: Text } = null,
    content: ?Text = null,
};

pub const Candidate = struct {
    pub const Status = enum {
        eligible,
        loop_backed,
        unsupported_filesystem,
        protected_path,
        already_reserved,
        unverified,
        read_only,
    };
    mount_path: Text,
    fs_type: Text,
    status: Status = .unverified,
    mount_ref: ?Text = null,
    disk_id: ?Text = null,
    uuid: ?Text = null,
    total_bytes: ?u64 = null,
    available_bytes: ?u64 = null,
};

fn supported(fs: Text) bool {
    return mounts.isMergerfsBackingType(fs) or sr.equal(fs, "btrfs");
}

pub fn candidate(service: *storage.Service, a: A, item: mounts.Mount) !Candidate {
    var result: Candidate = .{ .mount_path = item.mount_point, .fs_type = item.fs_type };
    if (!supported(item.fs_type)) {
        result.status = .unsupported_filesystem;
        return result;
    }
    const id = item.mount_id orelse return result;
    if (!service.enable_loop_format and std.mem.startsWith(u8, item.device, "/dev/loop")) {
        result.status = .loop_backed;
        return result;
    }
    const stat = linux_mounts.inspect(item.mount_point) catch return result;
    if (stat.mnt_id != id) return result;
    if (!service.enable_loop_format and stat.dev_major == 7) { // LOOP_MAJOR, including partitions on a loop device.
        result.status = .loop_backed;
        return result;
    }
    paths.validateMergerfsPath(item.mount_point) catch {
        result.status = .protected_path;
        return result;
    };
    service.checkSnapraidSetupMount(item.mount_point, id) catch |err| {
        result.status = switch (err) {
            error.SnapraidProtected => .already_reserved,
            else => .protected_path,
        };
        return result;
    };
    if (!item.filesystem_root) return result;
    const identity = host.discover(service.io, a, item.mount_point, id) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return result,
    };
    if (identity.read_only) {
        result.status = .read_only;
        return result;
    }
    if (!(service.canIdentifySnapraidSetupDisk(identity.disk_id) catch return result)) {
        result.status = .already_reserved;
        return result;
    }
    var buffer: [storage.MergerfsCandidate.ref_size]u8 = undefined;
    result.status = .eligible;
    result.mount_ref = try a.dupe(u8, service.mountRef(&buffer, identity.unique_mount_id));
    result.disk_id = identity.disk_id;
    result.uuid = identity.uuid;
    if (item.capacity == .available) {
        result.total_bytes = item.capacity.available.total_bytes;
        result.available_bytes = item.capacity.available.available_bytes;
    }
    return result;
}

pub fn list(service: *storage.Service, a: A) ![]Candidate {
    const listing = try mounts.list(a, service.io, .{ .include_mount_ids = true });
    var items: std.ArrayList(Candidate) = .empty;
    for (listing.items) |item| {
        if (!supported(item.fs_type) and !sr.equal(item.fs_type, "fuse.mergerfs")) continue;
        try items.append(a, try candidate(service, a, item));
    }
    return items.items;
}

const TargetReview = struct {
    id: Text,
    mount_path: Text,
    disk_id: Text,
    uuid: Text,
    data: ?Text,
    parity: ?Text,
    parity_level: ?u8,
    content: ?Text,
    total_bytes: u64,
    available_bytes: u64,
    used_bytes: u64,
};

pub const Plan = struct {
    definition: engine.Definition,
    targets: []const t.Target,
    review: []const TargetReview,
    digest: [32]u8,
    snapshot: ?catalog.Snapshot,

    pub fn deinit(self: *Plan) void {
        if (self.snapshot) |*snapshot| snapshot.deinit();
    }
};

fn rolePath(a: A, mountpoint: Text, relative: ?Text) !?[:0]const u8 {
    const name = relative orelse return null;
    if (name.len == 0 or name[0] == '/' or
        mountpoint.len + 1 + name.len > paths.mergerfs_path_limit)
        return error.InvalidRequest;
    const path = try a.printSentinel("{s}/{s}", .{ mountpoint, name }, 0);
    paths.validateMergerfsPath(path) catch return error.InvalidRequest;
    return path;
}

fn dataRolePath(a: A, mountpoint: Text, relative: ?Text) !?[:0]const u8 {
    const name = relative orelse return null;
    if (sr.equal(name, ".")) return try a.dupeSentinel(u8, mountpoint, 0);
    return rolePath(a, mountpoint, name);
}

fn overlaps(a: Text, b: Text) bool {
    return paths.pathWithin(a, b) or paths.pathWithin(b, a);
}

fn liveBranchPaths(service: *storage.Service, a: A, listing: []const mounts.Mount) ![]const Text {
    var branches: std.ArrayList(Text) = .empty;
    for (listing) |pool| {
        if (!sr.equal(pool.fs_type, "fuse.mergerfs")) continue;
        const info = pool.mergerfs_info orelse return error.SnapraidProtected;
        if (info != .available) return error.SnapraidProtected;
        for (info.available.branches) |branch| {
            if (!std.fs.path.isAbsolute(branch.path)) return error.SnapraidProtected;
            const path = std.Io.Dir.cwd().realPathFileAlloc(service.io, branch.path, a) catch |err|
                switch (err) {
                    error.OutOfMemory => return err,
                    else => return error.SnapraidProtected,
                };
            try branches.append(a, path);
        }
    }
    return branches.items;
}

fn checkPools(a: A, branches: []const Text, target: t.Target) !void {
    if (branches.len == 0) return;
    for ([_]?Text{ target.parity, target.content }) |maybe| {
        const path = maybe orelse continue;
        for ([_]Text{ "", ".lock", ".tmp" }) |suffix| {
            const file = if (suffix.len == 0) path else try a.print("{s}{s}", .{ path, suffix });
            for (branches) |branch| {
                if (overlaps(file, branch)) return error.SnapraidProtected;
            }
        }
    }
}

pub fn prepare(service: *storage.Service, a: A, input: Request) !Plan {
    if (input.targets.len == 0 or input.targets.len > 128) return error.InvalidRequest;
    const slot = for (service.snapraid_slots) |slot| {
        if (sr.equal(slot.id, input.id)) break slot;
    } else return error.SnapraidNotFound;
    if (!slot.allow_management or !slot.allow_jobs) return error.SnapraidForbidden;
    sr.lock(service.io, slot);
    defer sr.unlock(service.io, slot);
    const journal = try sr.Journal.load(a, service.snapraid_root, slot);
    if (journal.state.stage != .external or journal.state.managed or
        try host.read(a, slot.config_path) != null) return error.SnapraidConflict;

    for (input.targets) |entry| {
        try paths.validateName(entry.id);
        paths.validateMergerfsPath(entry.mount_path) catch return error.InvalidRequest;
        if (entry.parity) |parity| {
            if (parity.level < 1 or parity.level > 6) return error.InvalidRequest;
        }
    }
    const listing = try mounts.list(a, service.io, .{
        .include_mount_ids = true,
        .include_mergerfs_info = true,
    });
    const live_branches = try liveBranchPaths(service, a, listing.items);
    const targets = try a.alloc(t.Target, input.targets.len);
    const review = try a.alloc(TargetReview, targets.len);
    var data: std.ArrayList(engine.Data) = .empty;
    var content: std.ArrayList(Text) = .empty;
    var levels: [6]std.ArrayList(Text) = @splat(.empty);
    for (input.targets, targets, review, 0..) |entry, *target, *row, index| {
        for (input.targets[0..index]) |previous| {
            if (sr.equal(previous.id, entry.id) or overlaps(previous.mount_path, entry.mount_path))
                return error.InvalidRequest;
        }
        const item = for (listing.items) |mount| {
            if (sr.equal(mount.mount_point, entry.mount_path)) break mount;
        } else return error.SnapraidTargetMismatch;
        const observed = try candidate(service, a, item);
        if (observed.status == .already_reserved) return error.SnapraidProtected;
        if (observed.status != .eligible or !sr.equal(observed.mount_ref.?, entry.mount_ref))
            return error.SnapraidTargetMismatch;
        const data_path = try dataRolePath(a, item.mount_point, entry.data);
        const parity_path = try rolePath(a, item.mount_point, if (entry.parity) |p| p.path else null);
        const content_path = try rolePath(a, item.mount_point, entry.content);
        if (data_path != null and parity_path != null) return error.InvalidRequest;
        if (data_path == null and parity_path == null and content_path == null) return error.InvalidRequest;
        if (data_path) |path| if (content_path) |file| {
            if (paths.pathWithin(path, file)) return error.InvalidRequest;
        };
        target.* = .{
            .id = entry.id,
            .mountpoint = item.mount_point,
            .disk_id = observed.disk_id.?,
            .uuid = observed.uuid.?,
            .data = data_path,
            .parity = parity_path,
            .content = content_path,
        };
        try checkPools(a, live_branches, target.*);
        const capacity = try host.inspectSetup(target.*);
        if (capacity.parity_exists or capacity.content_exists) return error.SnapraidConflict;
        row.* = .{
            .id = entry.id,
            .mount_path = item.mount_point,
            .disk_id = target.disk_id,
            .uuid = target.uuid,
            .data = data_path,
            .parity = parity_path,
            .content = content_path,
            .parity_level = if (entry.parity) |p| p.level else null,
            .total_bytes = capacity.total_bytes,
            .available_bytes = capacity.available_bytes,
            .used_bytes = capacity.used_bytes,
        };
        if (entry.data != null) try data.append(a, .{
            .name = try a.print("d{d}", .{data.items.len + 1}),
            .target_id = entry.id,
        });
        if (entry.parity) |p| try levels[p.level - 1].append(a, entry.id);
        if (entry.content != null) try content.append(a, entry.id);
    }
    var parity: std.ArrayList(engine.Parity) = .empty;
    for (levels, 1..) |level, number| {
        if (level.items.len == 0) continue;
        try parity.append(a, .{ .level = @intCast(number), .targets = level.items });
    }
    const definition: engine.Definition = .{ .data = data.items, .parity = parity.items, .content = content.items };
    var snapshot = service.snapraid_catalog.prepare(
        service.allocator,
        a,
        service.snapraid_root,
        service.snapraid_slots,
        targets,
    ) catch |err| switch (err) {
        error.InvalidConfiguration, error.InvalidName => return error.InvalidSnapraidConfig,
        else => return err,
    };
    errdefer snapshot.deinit();
    _ = try engine.render(a, "", definition, snapshot.effective);
    try sr.verify(definition, targets, true);
    try host.requireInactive(slot.unit orelse return error.SnapraidForbidden);

    // Bind the exact reviewed mount identities and intended topology to the
    // byte-for-byte catalog update. Capacity is validated again, not frozen.
    const material = try std.json.Stringify.valueAlloc(a, .{
        .input = input,
        .catalog = snapshot.bytes,
    }, .{});
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(material, &digest, .{});
    return .{ .definition = definition, .targets = targets, .review = review, .digest = digest, .snapshot = snapshot };
}

pub const UpdateTargetRequest = struct {
    id: ?Text = null,
    disk_id: Text,
    uuid: Text,
    mountpoint: [:0]const u8,
    data: ?[:0]const u8 = null,
    parity: ?[:0]const u8 = null,
    content: ?[:0]const u8 = null,
};

fn ensureTargetMutable(service: *storage.Service, a: A, target_id: Text) !t.Target {
    try paths.validateName(target_id);
    const existing = for (service.snapraid_targets) |target| {
        if (sr.equal(target.id, target_id)) break target;
    } else return error.SnapraidNotFound;
    if (!service.snapraid_catalog.containsOwn(target_id)) return error.SnapraidForbidden;

    for (service.snapraid_slots) |slot| {
        sr.lock(service.io, slot);
        defer sr.unlock(service.io, slot);
        const j = try sr.Journal.load(a, service.snapraid_root, slot);
        if (!j.state.stable()) return error.SnapraidConflict;
        if (j.state.member) |member| if (sr.equal(member, target_id)) return error.SnapraidConflict;
        if (j.state.replacement) |rep| if (sr.equal(rep, target_id)) return error.SnapraidConflict;
        if (try host.read(a, slot.config_path)) |bytes| {
            const def = try engine.parse(a, bytes, service.snapraid_targets);
            if (sr.uses(def, target_id)) return error.SnapraidConflict;
        }
    }
    return existing;
}

pub fn updateTarget(service: *storage.Service, a: A, target_id: Text, input: UpdateTargetRequest) !void {
    const existing = try ensureTargetMutable(service, a, target_id);
    const updated: t.Target = .{
        .id = input.id orelse target_id,
        .disk_id = input.disk_id,
        .uuid = input.uuid,
        .retired_disk_id = existing.retired_disk_id,
        .replacement_min_bytes = existing.replacement_min_bytes,
        .mountpoint = input.mountpoint,
        .data = input.data,
        .parity = input.parity,
        .content = input.content,
    };
    var snapshot: ?catalog.Snapshot = service.snapraid_catalog.prepareUpdate(
        service.allocator,
        a,
        service.snapraid_root,
        service.snapraid_slots,
        target_id,
        updated,
    ) catch |err| switch (err) {
        error.InvalidConfiguration, error.InvalidName => return error.InvalidSnapraidConfig,
        else => return err,
    };
    errdefer if (snapshot) |*s| s.deinit();
    try service.saveSnapraidCatalog(a, &snapshot);
}

pub fn removeTarget(service: *storage.Service, a: A, target_id: Text) !void {
    _ = try ensureTargetMutable(service, a, target_id);
    var snapshot: ?catalog.Snapshot = service.snapraid_catalog.prepareRemove(
        service.allocator,
        a,
        service.snapraid_root,
        service.snapraid_slots,
        target_id,
    ) catch |err| switch (err) {
        error.InvalidConfiguration, error.InvalidName => return error.InvalidSnapraidConfig,
        else => return err,
    };
    errdefer if (snapshot) |*s| s.deinit();
    try service.saveSnapraidCatalog(a, &snapshot);
}

test "snapraid setup confines role paths to the reviewed mount" {
    var scratch = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer scratch.deinit();
    const a = scratch.allocator();
    for ([_]Text{ "", ".", "..", "../metadata", "/tmp/file", "films/../x", "files//music" }) |path| {
        try std.testing.expectError(error.InvalidRequest, rolePath(a, "/mnt/data", path));
    }
    try std.testing.expectEqualStrings("/mnt/data/media/files", (try rolePath(a, "/mnt/data", "media/files")).?);
}

test "snapraid setup rejects parity and content exposure through live pool branches" {
    var scratch = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer scratch.deinit();
    const a = scratch.allocator();
    const target: t.Target = .{
        .id = "d1",
        .mountpoint = "/mnt/d1",
        .disk_id = "physical-id",
        .uuid = "uuid",
        .data = "/mnt/d1/files",
        .content = "/mnt/d1/content",
    };
    try checkPools(a, &.{"/mnt/d1/files"}, target);
    try std.testing.expectError(error.SnapraidProtected, checkPools(a, &.{"/mnt/d1"}, target));
    try std.testing.expectError(error.SnapraidProtected, checkPools(a, &.{"/mnt/d1/content.lock"}, target));
}

test "snapraid setup gates loop_backed status on enable_loop_format" {
    var service: storage.Service = .{
        .allocator = std.testing.allocator,
        .io = std.testing.io,
        .root = "/mnt/hivedenz",
        .allowed_filesystems = &.{"ext4"},
        .mergerfs_executable = null,
        .mergerfs_branches = &.{},
        .snapraid_slots = &.{},
        .snapraid_targets = &.{},
        .snapraid_root = "/var/lib/hivedenz/snapraid",
        .loop_root = null,
    };
    const item: mounts.Mount = .{
        .mount_id = 1,
        .device = "/dev/loop0",
        .mount_point = "/mnt/hivedenz/nonexistent-loop0",
        .fs_type = "ext4",
        .filesystem_root = true,
        .capacity = .unavailable,
    };
    var scratch = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer scratch.deinit();

    service.enable_loop_format = false;
    try std.testing.expectEqual(.loop_backed, (try candidate(&service, scratch.allocator(), item)).status);

    service.enable_loop_format = true;
    try std.testing.expectEqual(.unverified, (try candidate(&service, scratch.allocator(), item)).status);
}
