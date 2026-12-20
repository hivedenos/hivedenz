const std = @import("std");
const types = @import("types.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;

const stack_limit = 128;
const entry_limit = 4096;
const failure_limit = 1024;
const header_limit = 12 * failure_limit + 512;
const project_limit = types.project_name_limit;
const suffix = ".stack";
pub const engine_prefix = "hivedenz-";
const EngineProject = [engine_prefix.len + 32]u8;
const ProjectKey = [project_limit]u8;
const DeploymentState = enum { idle, deploying, succeeded, failed, unknown };

pub const Summary = struct {
    project: []const u8,
    engine_project: EngineProject,
    revision: u32,
    deployed_revision: ?u32,
    deployment_state: DeploymentState,
    deployment_error: ?[]const u8,
    deployment_warning: ?[]const u8 = null,
};

pub const Detail = struct { summary: Summary, yaml: []const u8 };

pub const Action = enum { deploy, teardown };

pub const Deployment = struct {
    project: []const u8,
    engine_project: []const u8,
    revision: u32,
    yaml: []const u8,
    migration_complete: bool,
};

pub const Begin = struct { summary: Summary, deployment: Deployment };

// The header gives the length of the applied suffix; older records contain only draft YAML.
const Metadata = struct {
    engine_project: EngineProject,
    revision: u32,
    deployed_revision: ?u32,
    deployment_state: DeploymentState,
    deployment_error: ?[]const u8,
    deployment_warning: ?[]const u8 = null,
    applied_yaml_len: usize = 0,
    migration_complete: bool = false,
};

const Yaml = struct {
    draft: []const u8,
    applied: []const u8 = "",
};

const Record = struct {
    file: Io.File,
    metadata: Metadata,
    draft_offset: usize,
    draft_len: usize,

    fn readDraft(self: Record, io: Io, arena: Allocator) ![]const u8 {
        return self.readYaml(io, arena, self.draft_offset, self.draft_len);
    }

    fn readApplied(self: Record, io: Io, arena: Allocator) ![]const u8 {
        const len = self.metadata.applied_yaml_len;
        if (len == 0) return "";
        return self.readYaml(io, arena, self.draft_offset + self.draft_len, len);
    }

    fn readYaml(self: Record, io: Io, arena: Allocator, offset: usize, len: usize) ![]const u8 {
        const yaml = try arena.alloc(u8, len);
        const count = self.file.readPositionalAll(io, yaml, offset) catch |err|
            return storageError(err);
        if (count != yaml.len) return error.DockerStackStorageUnavailable;
        return yaml;
    }
};

pub const Store = struct {
    allocator: Allocator,
    io: Io,
    root: []const u8,
    dir: Io.Dir,
    owner: Io.File,
    mutex: Io.Mutex = .init,
    active: std.AutoHashMapUnmanaged(ProjectKey, u32) = .empty,

    pub fn init(allocator: Allocator, io: Io, root: []const u8) !*Store {
        const dir = try Io.Dir.cwd().createDirPathOpen(io, root, .{
            .permissions = .fromMode(0o700),
            .open_options = .{ .iterate = true, .follow_symlinks = false },
        });
        errdefer dir.close(io);
        const info = try dir.stat(io);
        if (info.permissions.toMode() & 0o022 != 0) return error.DockerStackStorageUnavailable;

        // Prevent another process from racing CAS or reclassifying this owner's running jobs.
        const lock_name = ".stack-store.lock";
        const owner = dir.createFile(io, lock_name, .{
            .exclusive = true,
            .truncate = false,
            .permissions = .fromMode(0o600),
            .lock = .exclusive,
            .lock_nonblocking = true,
        }) catch |err| switch (err) {
            error.PathAlreadyExists => existing: {
                const stat = try dir.statFile(io, lock_name, .{ .follow_symlinks = false });
                if (stat.kind != .file) return error.DockerStackStorageUnavailable;
                break :existing try dir.openFile(io, lock_name, .{
                    .mode = .read_write,
                    .allow_directory = false,
                    .follow_symlinks = false,
                    .lock = .exclusive,
                    .lock_nonblocking = true,
                });
            },
            else => return err,
        };
        errdefer owner.close(io);

        const self = try allocator.create(Store);
        errdefer allocator.destroy(self);
        self.* = .{
            .allocator = allocator,
            .io = io,
            .root = try allocator.dupe(u8, root),
            .dir = dir,
            .owner = owner,
        };
        return self;
    }

    pub fn deinit(self: *Store) void {
        self.active.deinit(self.allocator);
        self.owner.close(self.io);
        self.dir.close(self.io);
        self.allocator.free(self.root);
        self.allocator.destroy(self);
    }

    /// Allocations made by read operations belong to the supplied request or job arena.
    pub fn list(self: *Store, arena: Allocator) ![]Summary {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        var iter: StackIterator = .{ .inner = self.dir.iterate() };
        var items: std.ArrayList(Summary) = .empty;
        while (try iter.next(self.io)) |project| {
            if (items.items.len == stack_limit) return error.DockerStackLimit;
            const record = self.openRecord(arena, project) catch |err| switch (err) {
                error.DockerStackNotFound => return error.DockerStackStorageUnavailable,
                else => return err,
            };
            defer record.file.close(self.io);
            try items.append(arena, self.summary(try arena.dupe(u8, project), record.metadata));
        }
        std.mem.sort(Summary, items.items, {}, struct {
            fn lessThan(_: void, a: Summary, b: Summary) bool {
                return std.mem.lessThan(u8, a.project, b.project);
            }
        }.lessThan);
        return items.items;
    }

    pub fn get(self: *Store, arena: Allocator, project: []const u8) !Detail {
        try validateProject(project);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const record = try self.openRecord(arena, project);
        defer record.file.close(self.io);
        return .{
            .summary = self.summary(project, record.metadata),
            .yaml = try record.readDraft(self.io, arena),
        };
    }

    pub fn save(
        self: *Store,
        arena: Allocator,
        project: []const u8,
        expected_revision: u32,
        yaml: []const u8,
    ) !Detail {
        try validateProject(project);
        const key = projectKey(project);
        if (yaml.len > types.yaml_limit) return error.DockerStackFileTooLarge;
        if (std.mem.trim(u8, yaml, " \t\r\n").len == 0) return error.DockerStackInvalid;
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        const existing: ?Record = self.openRecord(arena, project) catch |err| switch (err) {
            error.DockerStackNotFound => null,
            else => return err,
        };
        defer if (existing) |record| record.file.close(self.io);
        var metadata: Metadata = undefined;
        if (existing) |record| {
            if (record.metadata.revision != expected_revision) return error.DockerStackRevisionConflict;
            if (self.active.contains(key)) return error.DockerStackDeploying;
            if (expected_revision == std.math.maxInt(u32)) return error.DockerStackLimit;
            metadata = record.metadata;
            metadata.revision += 1;
            if (metadata.deployment_state == .deploying) metadata.deployment_state = .unknown;
        } else {
            if (expected_revision != 0) return error.DockerStackRevisionConflict;
            try self.checkCapacity();
            metadata = .{
                .engine_project = try self.newEngineProject(),
                .revision = 1,
                .deployed_revision = null,
                .deployment_state = .idle,
                .deployment_error = null,
            };
        }
        try self.commit(project, metadata, .{
            .draft = yaml,
            .applied = if (existing) |record| try record.readApplied(self.io, arena) else "",
        }, existing != null);
        return .{ .summary = self.summary(project, metadata), .yaml = yaml };
    }

    pub fn preview(self: *Store, arena: Allocator, project: []const u8, revision: u32) !Deployment {
        try validateProject(project);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        const record = try self.openReadyRecord(arena, project, revision);
        defer record.file.close(self.io);
        return deploymentFor(
            arena,
            project,
            record.metadata,
            try record.readDraft(self.io, arena),
        );
    }

    /// Before publishing the claim, prepare everything the worker needs to outlive the request.
    pub fn begin(self: *Store, arena: Allocator, project: []const u8, revision: u32, action: Action) !Begin {
        try validateProject(project);
        const key = projectKey(project);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        const record = try self.openReadyRecord(arena, project, revision);
        defer record.file.close(self.io);
        const yaml: Yaml = .{
            .draft = try record.readDraft(self.io, arena),
            .applied = try record.readApplied(self.io, arena),
        };
        const deployment = try deploymentFor(
            arena,
            project,
            record.metadata,
            switch (action) {
                .deploy => yaml.draft,
                .teardown => yaml.applied,
            },
        );
        try self.active.ensureUnusedCapacity(self.allocator, 1);
        var metadata = record.metadata;
        metadata.deployment_state = .deploying;
        metadata.deployment_error = null;
        metadata.deployment_warning = null;
        try self.commit(project, metadata, yaml, true);
        self.active.putAssumeCapacityNoClobber(key, revision);
        return .{ .summary = self.summary(project, metadata), .deployment = deployment };
    }

    pub fn finish(
        self: *Store,
        project: []const u8,
        revision: u32,
        action: Action,
        failure: ?[]const u8,
        warning: ?[]const u8,
    ) !void {
        try validateProject(project);
        const key = projectKey(project);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.active.get(key) != revision) return error.DockerStackRevisionConflict;
        // If the outcome cannot be persisted, the durable claim must show as unknown, not busy.
        defer {
            const removed = self.active.remove(key);
            std.debug.assert(removed);
        }

        var scratch = std.heap.ArenaAllocator.init(self.allocator);
        defer scratch.deinit();
        const arena = scratch.allocator();
        const record = try self.openRecord(arena, project);
        defer record.file.close(self.io);
        if (record.metadata.revision != revision or record.metadata.deployment_state != .deploying) {
            return error.DockerStackRevisionConflict;
        }
        var metadata = record.metadata;
        metadata.deployment_warning = if (warning) |message|
            boundedMessage(message, "Deployment completed with cleanup warnings.")
        else
            null;
        if (failure) |message| {
            metadata.deployment_state = .failed;
            metadata.deployment_error = boundedMessage(message, "Deployment failed.");
        } else switch (action) {
            .deploy => {
                metadata.deployment_state = .succeeded;
                metadata.deployed_revision = revision;
                metadata.migration_complete = true;
            },
            .teardown => {
                metadata.deployment_state = .idle;
                metadata.deployed_revision = null;
            },
        }
        const draft = try record.readDraft(self.io, arena);
        try self.commit(project, metadata, .{
            .draft = draft,
            .applied = if (failure != null) try record.readApplied(self.io, arena) else switch (action) {
                .deploy => draft,
                .teardown => "",
            },
        }, true);
    }

    fn summary(self: *const Store, project: []const u8, metadata: Metadata) Summary {
        var state = metadata.deployment_state;
        if (state == .deploying and !self.active.contains(projectKey(project))) state = .unknown;
        return .{
            .project = project,
            .engine_project = metadata.engine_project,
            .revision = metadata.revision,
            .deployed_revision = metadata.deployed_revision,
            .deployment_state = state,
            .deployment_error = metadata.deployment_error,
            .deployment_warning = metadata.deployment_warning,
        };
    }

    fn newEngineProject(self: *Store) !EngineProject {
        var random: [16]u8 = undefined;
        self.io.randomSecure(&random) catch |err| return storageError(err);
        const suffix_hex = std.fmt.bytesToHex(random, .lower);
        var name: EngineProject = undefined;
        @memcpy(name[0..engine_prefix.len], engine_prefix);
        @memcpy(name[engine_prefix.len..], &suffix_hex);
        return name;
    }

    fn checkCapacity(self: *Store) !void {
        var iter: StackIterator = .{ .inner = self.dir.iterate() };
        var count: usize = 0;
        while (try iter.next(self.io)) |_| {
            count += 1;
            if (count == stack_limit) return error.DockerStackLimit;
        }
    }

    fn openReadyRecord(self: *Store, arena: Allocator, project: []const u8, revision: u32) !Record {
        const record = try self.openRecord(arena, project);
        errdefer record.file.close(self.io);
        if (record.metadata.revision != revision) return error.DockerStackRevisionConflict;
        if (self.active.contains(projectKey(project))) return error.DockerStackDeploying;
        return record;
    }

    fn openRecord(self: *Store, arena: Allocator, project: []const u8) !Record {
        var path_buf: [project_limit + suffix.len]u8 = undefined;
        const path = recordPath(project, &path_buf);
        const stat = self.dir.statFile(self.io, path, .{ .follow_symlinks = false }) catch |err|
            return switch (err) {
                error.FileNotFound => error.DockerStackNotFound,
                else => storageError(err),
            };
        if (stat.kind != .file or stat.size > header_limit + 2 * types.yaml_limit) {
            return error.DockerStackStorageUnavailable;
        }
        const file = self.dir.openFile(self.io, path, .{
            .follow_symlinks = false,
            .allow_directory = false,
        }) catch |err| return storageError(err);
        errdefer file.close(self.io);

        var header: [header_limit]u8 = undefined;
        const count = file.readPositionalAll(self.io, &header, 0) catch |err|
            return storageError(err);
        const end = std.mem.findScalar(u8, header[0..count], '\n') orelse
            return error.DockerStackStorageUnavailable;
        const draft_offset = end + 1;
        var metadata = std.json.parseFromSliceLeaky(Metadata, arena, header[0..end], .{
            .allocate = .alloc_always,
        }) catch |err| return storageError(err);
        if (!validMetadata(metadata)) return error.DockerStackStorageUnavailable;
        // Only Dockerz records can have an applied snapshot, even before the flag was added.
        if (metadata.applied_yaml_len != 0) metadata.migration_complete = true;
        const draft_len = stat.size -| (draft_offset + metadata.applied_yaml_len);
        if (draft_len == 0 or draft_len > types.yaml_limit) return error.DockerStackStorageUnavailable;
        return .{
            .file = file,
            .metadata = metadata,
            .draft_offset = draft_offset,
            .draft_len = @intCast(draft_len),
        };
    }

    fn commit(
        self: *Store,
        project: []const u8,
        metadata: Metadata,
        yaml: Yaml,
        replace: bool,
    ) !void {
        var header = metadata;
        header.applied_yaml_len = yaml.applied.len;
        std.debug.assert(validMetadata(header));
        var path_buf: [project_limit + suffix.len]u8 = undefined;
        const path = recordPath(project, &path_buf);
        var target = self.dir.createFileAtomic(self.io, path, .{
            .permissions = .fromMode(0o600),
            .replace = replace,
        }) catch |err| return storageError(err);
        defer target.deinit(self.io);
        target.file.setPermissions(self.io, .fromMode(0o600)) catch |err| return storageError(err);
        var buffer: [header_limit]u8 = undefined;
        var writer = target.file.writer(self.io, &buffer);
        std.json.Stringify.value(header, .{}, &writer.interface) catch |err|
            return storageError(err);
        writer.interface.writeByte('\n') catch |err| return storageError(err);
        writer.interface.writeAll(yaml.draft) catch |err| return storageError(err);
        writer.interface.writeAll(yaml.applied) catch |err| return storageError(err);
        writer.interface.flush() catch |err| return storageError(err);
        target.file.sync(self.io) catch |err| return storageError(err);
        if (replace) {
            target.replace(self.io) catch |err| return storageError(err);
        } else {
            target.link(self.io) catch |err| return switch (err) {
                error.PathAlreadyExists => error.DockerStackRevisionConflict,
                else => storageError(err),
            };
        }
        // On Linux the filesystem sync uses the native descriptor for either a file or directory.
        const directory: Io.File = .{ .handle = self.dir.handle, .flags = .{ .nonblocking = false } };
        directory.sync(self.io) catch |err| return storageError(err);
    }
};

const StackIterator = struct {
    inner: Io.Dir.Iterator,
    scanned: usize = 0,

    fn next(self: *StackIterator, io: Io) !?[]const u8 {
        while (self.inner.next(io) catch |err| return storageError(err)) |entry| {
            self.scanned += 1;
            if (self.scanned > entry_limit) return error.DockerStackLimit;
            if (!std.mem.endsWith(u8, entry.name, suffix)) continue;
            const project = entry.name[0 .. entry.name.len - suffix.len];
            types.validateProject(project) catch continue;
            return project;
        }
        return null;
    }
};

fn storageError(err: anyerror) anyerror {
    return switch (err) {
        error.OutOfMemory, error.Canceled => err,
        else => error.DockerStackStorageUnavailable,
    };
}

fn recordPath(project: []const u8, buffer: *[project_limit + suffix.len]u8) []const u8 {
    return std.fmt.bufPrint(buffer, "{s}" ++ suffix, .{project}) catch unreachable;
}

fn validateProject(project: []const u8) !void {
    types.validateProject(project) catch return error.DockerStackInvalid;
}

fn projectKey(project: []const u8) ProjectKey {
    var key: ProjectKey = @splat(0);
    @memcpy(key[0..project.len], project);
    return key;
}

fn deploymentFor(
    arena: Allocator,
    project: []const u8,
    metadata: Metadata,
    yaml: []const u8,
) !Deployment {
    return .{
        .project = try arena.dupe(u8, project),
        .engine_project = try arena.dupe(u8, &metadata.engine_project),
        .revision = metadata.revision,
        .yaml = yaml,
        .migration_complete = metadata.migration_complete,
    };
}

fn validMetadata(value: Metadata) bool {
    if (!std.mem.startsWith(u8, &value.engine_project, engine_prefix)) return false;
    for (value.engine_project[engine_prefix.len..]) |byte| {
        if (!std.ascii.isDigit(byte) and (byte < 'a' or byte > 'f')) return false;
    }
    if (value.revision == 0) return false;
    if (value.deployed_revision) |revision| {
        if (revision == 0 or revision > value.revision) return false;
    }
    if (value.applied_yaml_len > types.yaml_limit) return false;
    if (value.applied_yaml_len != 0 and value.deployed_revision == null) return false;
    if (value.deployment_warning) |message| {
        if (!validMessage(message)) return false;
    }
    if (value.deployment_error) |message| {
        if (!validMessage(message)) return false;
        if (value.deployment_state != .failed) return false;
    } else if (value.deployment_state == .failed) return false;
    return switch (value.deployment_state) {
        .idle => value.deployed_revision == null,
        .succeeded => value.deployed_revision != null,
        else => true,
    };
}

fn validMessage(message: []const u8) bool {
    return message.len != 0 and message.len <= failure_limit and
        std.unicode.utf8ValidateSlice(message);
}

fn boundedMessage(message: []const u8, fallback: []const u8) []const u8 {
    var end = @min(message.len, failure_limit);
    if (end < message.len) {
        while (end > 0 and message[end] & 0xc0 == 0x80) end -= 1;
    }
    const bounded = message[0..end];
    if (!validMessage(bounded)) return fallback;
    return bounded;
}

const testing = std.testing;

test "Compose stack drafts persist exact bytes and reject stale edits" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var request = std.heap.ArenaAllocator.init(testing.allocator);
    defer request.deinit();
    const arena = request.allocator();
    const base = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    const root = try arena.print("{s}/compose", .{base});
    const original = "# incomplete draft\nservices: [\n";
    const engine_project = engine: {
        const store = try Store.init(testing.allocator, testing.io, root);
        defer store.deinit();
        try testing.expectError(error.DockerStackInvalid, store.save(arena, "example", 0, " \t\n"));
        const oversized = try arena.alloc(u8, types.yaml_limit + 1);
        @memset(oversized, 'x');
        try testing.expectError(error.DockerStackFileTooLarge, store.save(arena, "example", 0, oversized));
        const saved = try store.save(arena, "example", 0, original);
        try testing.expectEqual(1, saved.summary.revision);
        try testing.expect(std.mem.startsWith(u8, &saved.summary.engine_project, engine_prefix));
        const permissions = (try store.dir.statFile(testing.io, "example.stack", .{})).permissions;
        try testing.expectEqual(0o600, permissions.toMode() & 0o777);
        try testing.expectEqual(0o700, (try store.dir.stat(testing.io)).permissions.toMode() & 0o777);
        break :engine saved.summary.engine_project;
    };
    const reopened = try Store.init(testing.allocator, testing.io, root);
    defer reopened.deinit();
    try testing.expectError(error.DockerStackRevisionConflict, reopened.save(arena, "example", 0, "stale"));
    const read = try reopened.get(arena, "example");
    try testing.expectEqualStrings(original, read.yaml);
    try testing.expectEqual(engine_project, read.summary.engine_project);
    const edited = try reopened.save(arena, "example", 1, "services: {}\n");
    try testing.expectEqual(2, edited.summary.revision);
    try testing.expectEqual(engine_project, edited.summary.engine_project);
}

test "Compose deployments serialize claims and preserve last success on failure" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var request = std.heap.ArenaAllocator.init(testing.allocator);
    defer request.deinit();
    const arena = request.allocator();
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    const store = try Store.init(testing.allocator, testing.io, root);
    defer store.deinit();
    _ = try store.save(arena, "web", 0, "services: {}\n");
    const first = try store.begin(arena, "web", 1, .deploy);
    try testing.expectEqual(.deploying, first.summary.deployment_state);
    try testing.expectError(error.DockerStackDeploying, store.begin(arena, "web", 1, .deploy));
    try testing.expectError(error.DockerStackDeploying, store.save(arena, "web", 1, "services: {}"));
    try testing.expectError(error.DockerStackDeploying, store.preview(arena, "web", 1));
    try testing.expectError(error.DockerStackRevisionConflict, store.finish("web", 2, .deploy, null, null));
    try store.finish("web", 1, .deploy, null, "Old container cleanup failed.");
    const applied = (try store.get(arena, "web")).summary;
    try testing.expectEqual(.succeeded, applied.deployment_state);
    try testing.expectEqual(@as(?[]const u8, null), applied.deployment_error);
    try testing.expectEqualStrings("Old container cleanup failed.", applied.deployment_warning.?);

    _ = try store.save(arena, "web", 1, "services:\n  web: {}\n");
    try testing.expectError(error.DockerStackRevisionConflict, store.begin(arena, "web", 1, .deploy));
    try testing.expectError(error.DockerStackRevisionConflict, store.preview(arena, "web", 1));
    const preview = try store.preview(arena, "web", 2);
    try testing.expectEqualStrings("services:\n  web: {}\n", preview.yaml);
    try testing.expectEqualStrings(&applied.engine_project, preview.engine_project);
    try testing.expectEqual(@as(u32, 2), preview.revision);
    try testing.expect(preview.migration_complete);
    const second = try store.begin(arena, "web", 2, .deploy);
    try testing.expectEqualStrings(preview.yaml, second.deployment.yaml);
    try testing.expectEqual(@as(?[]const u8, null), second.summary.deployment_warning);
    try store.finish("web", 2, .deploy, "Compose validation failed.", null);
    const failed = try store.get(arena, "web");
    try testing.expectEqual(.failed, failed.summary.deployment_state);
    try testing.expectEqual(@as(?u32, 1), failed.summary.deployed_revision);
    try testing.expectEqualStrings("Compose validation failed.", failed.summary.deployment_error.?);

    const down = try store.begin(arena, "web", 2, .teardown);
    try testing.expectEqualStrings("services: {}\n", down.deployment.yaml);
    try testing.expectError(error.DockerStackDeploying, store.begin(arena, "web", 2, .deploy));
    try store.finish("web", 2, .teardown, "Some resources remain.", null);
    try testing.expectEqual(@as(?u32, 1), (try store.get(arena, "web")).summary.deployed_revision);
    const down_retry = try store.begin(arena, "web", 2, .teardown);
    try testing.expectEqualStrings(down.deployment.yaml, down_retry.deployment.yaml);
    try store.finish("web", 2, .teardown, null, null);
    const removed = try store.get(arena, "web");
    try testing.expectEqual(.idle, removed.summary.deployment_state);
    try testing.expectEqual(@as(?u32, null), removed.summary.deployed_revision);
    try testing.expectEqual(2, removed.summary.revision);
    try testing.expectEqualStrings("services:\n  web: {}\n", removed.yaml);
    const after_down = try store.begin(arena, "web", 2, .teardown);
    try testing.expectEqualStrings("", after_down.deployment.yaml);
    try testing.expect(after_down.deployment.migration_complete);
    try store.finish("web", 2, .teardown, null, null);
}

test "Compose store ignores abandoned writes and marks interrupted claims unknown" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var request = std.heap.ArenaAllocator.init(testing.allocator);
    defer request.deinit();
    const arena = request.allocator();
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    {
        const store = try Store.init(testing.allocator, testing.io, root);
        defer store.deinit();
        _ = try store.save(arena, "example", 0, "services: {}\n");
        _ = try store.begin(arena, "example", 1, .deploy);
        try store.finish("example", 1, .deploy, null, "Cleanup incomplete.");
        _ = try store.save(arena, "example", 1, "services:\n  changed: {}\n");
        _ = try store.begin(arena, "example", 2, .deploy);
        // A crash before rename can leave a partial staging file without the record suffix.
        try store.dir.writeFile(testing.io, .{
            .sub_path = "eb8433cdcdd41fb9",
            .data = "{\"partial\"",
        });
    }
    const reopened = try Store.init(testing.allocator, testing.io, root);
    defer reopened.deinit();
    const items = try reopened.list(arena);
    try testing.expectEqual(1, items.len);
    try testing.expectEqualStrings("example", items[0].project);
    try testing.expectEqual(.unknown, items[0].deployment_state);
    try testing.expectEqual(@as(?[]const u8, null), items[0].deployment_warning);
    try testing.expectError(
        error.DockerStackRevisionConflict,
        reopened.finish("example", 2, .deploy, null, null),
    );
    const preview = try reopened.preview(arena, "example", 2);
    try testing.expectEqualStrings("services:\n  changed: {}\n", preview.yaml);
    const retry = try reopened.begin(arena, "example", 2, .teardown);
    try testing.expectEqualStrings("services: {}\n", retry.deployment.yaml);
    try reopened.finish("example", 2, .teardown, null, null);
}

test "Compose legacy records never use their draft as an applied snapshot" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var request = std.heap.ArenaAllocator.init(testing.allocator);
    defer request.deinit();
    const arena = request.allocator();
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    const store = try Store.init(testing.allocator, testing.io, root);
    defer store.deinit();

    const legacy_draft = "services:\n  legacy: {}\n";
    try store.dir.writeFile(testing.io, .{
        .sub_path = "legacy.stack",
        .data = "{\"engine_project\":\"hivedenz-0123456789abcdef0123456789abcdef\"," ++
            "\"revision\":3,\"deployed_revision\":3,\"deployment_state\":\"succeeded\"," ++
            "\"deployment_error\":null}\n" ++ legacy_draft,
    });
    const old = try store.get(arena, "legacy");
    try testing.expectEqualStrings(legacy_draft, old.yaml);
    try testing.expectEqual(@as(?u32, 3), old.summary.deployed_revision);
    try testing.expectEqual(@as(?[]const u8, null), old.summary.deployment_warning);
    const draft = "services:\n  replacement: {}\n";
    _ = try store.save(arena, "legacy", 3, draft);
    const down = try store.begin(arena, "legacy", 4, .teardown);
    try testing.expectEqualStrings("", down.deployment.yaml);
    try testing.expect(!down.deployment.migration_complete);
    try store.finish("legacy", 4, .teardown, "Could not remove network.", null);

    _ = try store.begin(arena, "legacy", 4, .deploy);
    try store.finish("legacy", 4, .deploy, null, null);
    const applied = try store.begin(arena, "legacy", 4, .teardown);
    try testing.expectEqualStrings(draft, applied.deployment.yaml);
    try store.finish("legacy", 4, .teardown, null, null);
}

test "Compose Dockerz records without a migration flag keep it after teardown" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var request = std.heap.ArenaAllocator.init(testing.allocator);
    defer request.deinit();
    const arena = request.allocator();
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    const store = try Store.init(testing.allocator, testing.io, root);
    defer store.deinit();

    const applied = "services: {}\n";
    try store.dir.writeFile(testing.io, .{
        .sub_path = "web.stack",
        .data = try arena.print(
            "{{\"engine_project\":\"hivedenz-0123456789abcdef0123456789abcdef\"," ++
                "\"revision\":2,\"deployed_revision\":1,\"deployment_state\":\"succeeded\"," ++
                "\"deployment_error\":null,\"applied_yaml_len\":{d}}}\n{s}{s}",
            .{ applied.len, "services:\n  web: {}\n", applied },
        ),
    });
    const down = try store.begin(arena, "web", 2, .teardown);
    try testing.expect(down.deployment.migration_complete);
    try testing.expectEqualStrings(applied, down.deployment.yaml);
    try store.finish("web", 2, .teardown, null, null);

    const next = try store.preview(arena, "web", 2);
    try testing.expect(next.migration_complete);
}

test "Compose deployment outcome storage failure releases the in-memory claim" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var request = std.heap.ArenaAllocator.init(testing.allocator);
    defer request.deinit();
    const arena = request.allocator();
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    const store = try Store.init(testing.allocator, testing.io, root);
    defer store.deinit();

    _ = try store.save(arena, "web", 0, "services: {}\n");
    _ = try store.begin(arena, "web", 1, .deploy);
    try store.dir.rename("web.stack", store.dir, "offline", testing.io);
    try testing.expectError(error.DockerStackNotFound, store.finish("web", 1, .deploy, null, null));
    try store.dir.rename("offline", store.dir, "web.stack", testing.io);
    const detail = try store.get(arena, "web");
    try testing.expectEqual(.unknown, detail.summary.deployment_state);
}
