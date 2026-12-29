const std = @import("std");
const types = @import("types.zig");
const stack_assets = @import("stack_assets.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Variable = @import("dockerz").compose.Variable;
const variable_bytes_limit = 32 * 1024;

const stack_limit = 128;
const entry_limit = 4096;
const failure_limit = 1024;
const header_limit = 12 * failure_limit + 512;
const project_limit = types.project_name_limit;
const legacy_suffix = ".stack";
const record_name = ".hivedenz.stack";
const source_names = [_][]const u8{ "compose.yaml", "compose.yml" };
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

pub const Detail = struct {
    summary: Summary,
    yaml: []const u8,
    variables: []const Variable,
    files: []const stack_assets.FileMeta = &.{},
};
pub const Source = struct { project: []const u8, filename: []const u8 };
pub const SourceContent = struct {
    yaml: []const u8,
    files: []const stack_assets.File = &.{},
};

pub const Action = enum { deploy, teardown };

pub const Deployment = struct {
    project: []const u8,
    engine_project: []const u8,
    revision: u32,
    yaml: []const u8,
    migration_complete: bool,
    variables: []const Variable = &.{},
};

pub const Begin = struct { summary: Summary, deployment: Deployment };

// Suffix lengths leave legacy records readable without scanning the YAML or loading bindings.
const Metadata = struct {
    engine_project: EngineProject,
    revision: u32,
    deployed_revision: ?u32,
    deployment_state: DeploymentState,
    deployment_error: ?[]const u8,
    deployment_warning: ?[]const u8 = null,
    applied_yaml_len: usize = 0,
    draft_variables_len: usize = 0,
    applied_variables_len: usize = 0,
    migration_complete: bool = false,
};

const Snapshot = struct {
    yaml: []const u8 = "",
    encoded_variables: []const u8 = "",

    fn variables(self: Snapshot, arena: Allocator) ![]const Variable {
        if (self.encoded_variables.len == 0) return &.{};
        return std.json.parseFromSliceLeaky(
            []const Variable,
            arena,
            self.encoded_variables,
            .{},
        ) catch |err| return storageError(err);
    }
};

const Snapshots = struct {
    draft: Snapshot,
    applied: Snapshot = .{},
};

const Record = struct {
    file: Io.File,
    metadata: Metadata,
    draft_offset: usize,
    draft_len: usize,

    fn readDraft(self: Record, io: Io, arena: Allocator) !Snapshot {
        return .{
            .yaml = try self.readBytes(io, arena, self.draft_offset, self.draft_len),
            .encoded_variables = try self.readBytes(
                io,
                arena,
                self.variablesOffset(),
                self.metadata.draft_variables_len,
            ),
        };
    }

    fn readApplied(self: Record, io: Io, arena: Allocator) !Snapshot {
        return .{
            .yaml = try self.readBytes(
                io,
                arena,
                self.draft_offset + self.draft_len,
                self.metadata.applied_yaml_len,
            ),
            .encoded_variables = try self.readBytes(
                io,
                arena,
                self.variablesOffset() + self.metadata.draft_variables_len,
                self.metadata.applied_variables_len,
            ),
        };
    }

    fn variablesOffset(self: Record) usize {
        return self.draft_offset + self.draft_len + self.metadata.applied_yaml_len;
    }

    fn readBytes(self: Record, io: Io, arena: Allocator, offset: usize, len: usize) ![]const u8 {
        if (len == 0) return "";
        const bytes = try arena.alloc(u8, len);
        const count = self.file.readPositionalAll(io, bytes, offset) catch |err|
            return storageError(err);
        if (count != bytes.len) return error.DockerStackStorageUnavailable;
        return bytes;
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
        errdefer allocator.free(self.root);
        try self.migrateLegacy();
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
        var iter: BoundedIterator = .{ .inner = self.dir.iterate() };
        var items: std.ArrayList(Summary) = .empty;
        while (try self.nextManaged(&iter)) |item| {
            defer item.dir.close(self.io);
            if (items.items.len == stack_limit) return error.DockerStackLimit;
            const record = self.openRecordIn(arena, item.dir) catch |err| switch (err) {
                error.DockerStackNotFound => return error.DockerStackStorageUnavailable,
                else => return err,
            };
            defer record.file.close(self.io);
            const project = try arena.dupe(u8, item.project);
            try items.append(arena, self.summary(project, record.metadata));
        }
        std.mem.sort(Summary, items.items, {}, struct {
            fn lessThan(_: void, a: Summary, b: Summary) bool {
                return std.mem.lessThan(u8, a.project, b.project);
            }
        }.lessThan);
        return items.items;
    }

    pub fn listSources(self: *Store, arena: Allocator) ![]Source {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        var iter: BoundedIterator = .{ .inner = self.dir.iterate() };
        var items: std.ArrayList(Source) = .empty;
        while (try iter.nextProject(self.io)) |project| {
            const dir = (try self.openProject(project, .read)) orelse continue;
            defer dir.close(self.io);
            if (try self.hasRecord(dir)) continue;
            for (source_names) |filename| {
                const stat = (try statEntry(self.io, dir, filename)) orelse continue;
                if (stat.kind != .file) continue;
                try items.append(arena, .{
                    .project = try arena.dupe(u8, project),
                    .filename = filename,
                });
                break;
            }
        }
        std.mem.sort(Source, items.items, {}, struct {
            fn lessThan(_: void, a: Source, b: Source) bool {
                return std.mem.lessThan(u8, a.project, b.project);
            }
        }.lessThan);
        return items.items;
    }

    pub fn readSource(self: *Store, arena: Allocator, project: []const u8) !SourceContent {
        try validateProject(project);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        const dir = (try self.openProject(project, .write)) orelse return error.DockerStackNotFound;
        defer dir.close(self.io);
        if (try self.hasRecord(dir)) return error.DockerStackNotFound;
        for (source_names) |filename| {
            const opened = (try openRegular(self.io, dir, filename)) orelse continue;
            defer opened.file.close(self.io);
            if (opened.stat.size > types.yaml_limit) return error.DockerStackFileTooLarge;

            var bytes = try std.ArrayList(u8).initCapacity(arena, @intCast(opened.stat.size + 1));
            defer bytes.deinit(arena);
            var buffer: [4096]u8 = undefined;
            var reader = opened.file.reader(self.io, &buffer);
            reader.interface.appendRemaining(arena, &bytes, .limited(types.yaml_limit + 1)) catch |err| return switch (err) {
                error.StreamTooLong => error.DockerStackFileTooLarge,
                error.ReadFailed => storageError(reader.err.?),
                error.OutOfMemory => error.OutOfMemory,
            };
            try validateYaml(bytes.items);
            const files = try stack_assets.importSourceDir(self.io, arena, dir);
            return .{ .yaml = try bytes.toOwnedSlice(arena), .files = files };
        }
        return error.DockerStackNotFound;
    }

    pub fn get(self: *Store, arena: Allocator, project: []const u8) !Detail {
        try validateProject(project);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const record = try self.openRecord(arena, project);
        defer record.file.close(self.io);
        const draft = try record.readDraft(self.io, arena);
        var files: []const stack_assets.FileMeta = &.{};
        if (try self.openProject(project, .read)) |dir| {
            defer dir.close(self.io);
            var snap_buf: [32]u8 = undefined;
            files = try stack_assets.listSnapshot(self.io, arena, dir, stack_assets.snapshotName(&snap_buf, record.metadata.revision));
        }
        return .{
            .summary = self.summary(project, record.metadata),
            .yaml = draft.yaml,
            .variables = try draft.variables(arena),
            .files = files,
        };
    }

    pub fn openAssets(self: *Store, project: []const u8, revision: u32, action: Action) !?Io.Dir {
        try validateProject(project);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const dir = (try self.openProject(project, .read)) orelse return null;
        defer dir.close(self.io);
        var snap_buf: [32]u8 = undefined;
        const name = switch (action) {
            .deploy => stack_assets.snapshotName(&snap_buf, revision),
            .teardown => stack_assets.applied_name,
        };
        return stack_assets.openSnapshot(self.io, dir, name);
    }

    pub fn save(
        self: *Store,
        arena: Allocator,
        project: []const u8,
        expected_revision: u32,
        yaml: []const u8,
        variables: []const Variable,
    ) !Detail {
        return self.saveWithFiles(arena, project, expected_revision, yaml, variables, null);
    }

    pub fn saveWithFiles(
        self: *Store,
        arena: Allocator,
        project: []const u8,
        expected_revision: u32,
        yaml: []const u8,
        variables: []const Variable,
        files: ?[]const stack_assets.File,
    ) !Detail {
        try validateProject(project);
        const key = projectKey(project);
        try validateYaml(yaml);
        if (files) |asset_files| try stack_assets.validateFiles(arena, asset_files);
        const encoded = try encodeVariables(arena, variables);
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
        var project_dir = try self.ensureProject(project);
        defer project_dir.close(self.io);
        var next_buf: [32]u8 = undefined;
        const next_name = stack_assets.snapshotName(&next_buf, metadata.revision);
        if (files) |asset_files| {
            try stack_assets.writeSnapshot(self.io, self.allocator, project_dir, next_name, asset_files);
        } else if (existing) |record| {
            var old_buf: [32]u8 = undefined;
            try stack_assets.copySnapshot(self.io, self.allocator, project_dir, stack_assets.snapshotName(&old_buf, record.metadata.revision), next_name);
        }
        const saved_files = try stack_assets.listSnapshot(self.io, arena, project_dir, next_name);
        try self.commit(project, metadata, .{
            .draft = .{ .yaml = yaml, .encoded_variables = encoded },
            .applied = if (existing) |record| try record.readApplied(self.io, arena) else .{},
        }, existing != null);
        stack_assets.pruneRevisions(self.io, project_dir, metadata.revision);
        return .{ .summary = self.summary(project, metadata), .yaml = yaml, .variables = variables, .files = saved_files };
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
        const snapshots: Snapshots = .{
            .draft = try record.readDraft(self.io, arena),
            .applied = try record.readApplied(self.io, arena),
        };
        const deployment = try deploymentFor(
            arena,
            project,
            record.metadata,
            switch (action) {
                .deploy => snapshots.draft,
                .teardown => snapshots.applied,
            },
        );
        try self.active.ensureUnusedCapacity(self.allocator, 1);
        var metadata = record.metadata;
        metadata.deployment_state = .deploying;
        metadata.deployment_error = null;
        metadata.deployment_warning = null;
        try self.commit(project, metadata, snapshots, true);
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
        if (failure == null) {
            if (try self.openProject(project, .write)) |dir| {
                defer dir.close(self.io);
                switch (action) {
                    .deploy => {
                        var rev_buf: [32]u8 = undefined;
                        try stack_assets.copySnapshot(
                            self.io,
                            self.allocator,
                            dir,
                            stack_assets.snapshotName(&rev_buf, revision),
                            stack_assets.applied_name,
                        );
                    },
                    .teardown => stack_assets.deleteSnapshot(self.io, dir, stack_assets.applied_name),
                }
            }
        }
        try self.commit(project, metadata, .{
            .draft = draft,
            .applied = if (failure != null) try record.readApplied(self.io, arena) else switch (action) {
                .deploy => draft,
                .teardown => .{},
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
        var iter: BoundedIterator = .{ .inner = self.dir.iterate() };
        var count: usize = 0;
        while (try self.nextManaged(&iter)) |item| {
            item.dir.close(self.io);
            count += 1;
            if (count == stack_limit) return error.DockerStackLimit;
        }
    }

    fn openProject(self: *Store, project: []const u8, access: enum { read, write }) !?Io.Dir {
        // On Linux an O_PATH descriptor can't be used to fsync a published record.
        return self.dir.openDir(self.io, project, .{
            .follow_symlinks = false,
            .iterate = access == .write,
        }) catch |err|
            switch (err) {
                error.FileNotFound, error.NotDir, error.SymLinkLoop => null,
                else => storageError(err),
            };
    }

    fn ensureProject(self: *Store, project: []const u8) !Io.Dir {
        self.dir.createDir(self.io, project, .fromMode(0o700)) catch |err| switch (err) {
            error.PathAlreadyExists => {},
            else => return storageError(err),
        };
        return (try self.openProject(project, .write)) orelse error.DockerStackStorageUnavailable;
    }

    fn hasRecord(self: *Store, dir: Io.Dir) !bool {
        const stat = (try statEntry(self.io, dir, record_name)) orelse return false;
        if (stat.kind != .file) return error.DockerStackStorageUnavailable;
        return true;
    }

    fn nextManaged(
        self: *Store,
        iter: *BoundedIterator,
    ) !?struct { project: []const u8, dir: Io.Dir } {
        while (try iter.nextProject(self.io)) |project| {
            const dir = (try self.openProject(project, .read)) orelse continue;
            errdefer dir.close(self.io);
            if (try self.hasRecord(dir)) return .{ .project = project, .dir = dir };
            dir.close(self.io);
        }
        return null;
    }

    fn migrateLegacy(self: *Store) !void {
        var scratch = std.heap.ArenaAllocator.init(self.allocator);
        defer scratch.deinit();
        const arena = scratch.allocator();

        // Moving entries while iterating could skip legacy files on some filesystems.
        var paths: std.ArrayList([]const u8) = .empty;
        var iter: BoundedIterator = .{ .inner = self.dir.iterate() };
        while (try iter.next(self.io)) |entry| {
            if (!std.mem.endsWith(u8, entry.name, legacy_suffix)) continue;
            const project = entry.name[0 .. entry.name.len - legacy_suffix.len];
            types.validateProject(project) catch continue;
            try paths.append(arena, try arena.dupe(u8, entry.name));
        }
        for (paths.items) |path| try self.moveLegacy(path);
    }

    fn moveLegacy(self: *Store, path: []const u8) !void {
        const old = (try openRegular(self.io, self.dir, path)) orelse
            return error.DockerStackStorageUnavailable;
        defer old.file.close(self.io);

        const dir = try self.ensureProject(path[0 .. path.len - legacy_suffix.len]);
        defer dir.close(self.io);
        self.dir.hardLink(path, dir, record_name, self.io, .{ .follow_symlinks = false }) catch |err| switch (err) {
            error.PathAlreadyExists => {
                // A restart may find both names. Only the same inode proves this move started.
                const target = (try openRegular(self.io, dir, record_name)) orelse
                    return error.DockerStackStorageUnavailable;
                defer target.file.close(self.io);
                if (!(try sameInode(old.file, target.file))) {
                    return error.DockerStackStorageUnavailable;
                }
            },
            else => return storageError(err),
        };
        // Persist the new name and its parent before removing the old name.
        old.file.sync(self.io) catch |err| return storageError(err);
        try syncDir(self.io, dir);
        try syncDir(self.io, self.dir);
        self.dir.deleteFile(self.io, path) catch |err| return storageError(err);
        try syncDir(self.io, self.dir);
    }

    fn openReadyRecord(self: *Store, arena: Allocator, project: []const u8, revision: u32) !Record {
        const record = try self.openRecord(arena, project);
        errdefer record.file.close(self.io);
        if (record.metadata.revision != revision) return error.DockerStackRevisionConflict;
        if (self.active.contains(projectKey(project))) return error.DockerStackDeploying;
        return record;
    }

    fn openRecord(self: *Store, arena: Allocator, project: []const u8) !Record {
        const dir = (try self.openProject(project, .read)) orelse return error.DockerStackNotFound;
        defer dir.close(self.io);
        return self.openRecordIn(arena, dir);
    }

    fn openRecordIn(self: *Store, arena: Allocator, dir: Io.Dir) !Record {
        const opened = (try openRegular(self.io, dir, record_name)) orelse {
            if (try self.hasRecord(dir)) return error.DockerStackStorageUnavailable;
            return error.DockerStackNotFound;
        };
        const file = opened.file;
        errdefer file.close(self.io);
        if (opened.stat.size > header_limit + 2 * (types.yaml_limit + variable_bytes_limit)) {
            return error.DockerStackStorageUnavailable;
        }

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
        const draft_len = opened.stat.size -| (draft_offset + metadata.applied_yaml_len +
            metadata.draft_variables_len + metadata.applied_variables_len);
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
        snapshots: Snapshots,
        replace: bool,
    ) !void {
        var header = metadata;
        header.applied_yaml_len = snapshots.applied.yaml.len;
        header.draft_variables_len = snapshots.draft.encoded_variables.len;
        header.applied_variables_len = snapshots.applied.encoded_variables.len;
        std.debug.assert(validMetadata(header));
        const dir = if (replace)
            (try self.openProject(project, .write)) orelse return error.DockerStackStorageUnavailable
        else
            try self.ensureProject(project);
        defer dir.close(self.io);
        if (!replace) try syncDir(self.io, self.dir);
        var target = dir.createFileAtomic(self.io, record_name, .{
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
        for ([_][]const u8{
            snapshots.draft.yaml,
            snapshots.applied.yaml,
            snapshots.draft.encoded_variables,
            snapshots.applied.encoded_variables,
        }) |part| writer.interface.writeAll(part) catch |err| return storageError(err);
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
        try syncDir(self.io, dir);
    }
};

const BoundedIterator = struct {
    inner: Io.Dir.Iterator,
    scanned: usize = 0,

    fn next(self: *BoundedIterator, io: Io) !?Io.Dir.Entry {
        const entry = (self.inner.next(io) catch |err| return storageError(err)) orelse return null;
        if (self.scanned == entry_limit) return error.DockerStackLimit;
        self.scanned += 1;
        return entry;
    }

    fn nextProject(self: *BoundedIterator, io: Io) !?[]const u8 {
        while (try self.next(io)) |entry| {
            if (entry.kind != .directory and entry.kind != .unknown) continue;
            types.validateProject(entry.name) catch continue;
            return entry.name;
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

fn statEntry(io: Io, dir: Io.Dir, path: []const u8) !?Io.File.Stat {
    return dir.statFile(io, path, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => null,
        else => storageError(err),
    };
}

fn openRegular(io: Io, dir: Io.Dir, path: []const u8) !?struct {
    file: Io.File,
    stat: Io.File.Stat,
} {
    const entry = (try statEntry(io, dir, path)) orelse return null;
    if (entry.kind != .file) return null;
    // O_NONBLOCK prevents waiting on a FIFO swapped in after lstat.
    const descriptor = std.posix.openat(dir.handle, path, .{
        .NOFOLLOW = true,
        .NONBLOCK = true,
        .NOCTTY = true,
        .CLOEXEC = true,
    }, 0) catch |err| switch (err) {
        error.FileNotFound, error.SymLinkLoop, error.IsDir, error.NoDevice => return null,
        else => return storageError(err),
    };
    const file: Io.File = .{ .handle = descriptor, .flags = .{ .nonblocking = true } };
    errdefer file.close(io);
    const stat = file.stat(io) catch |err| return storageError(err);
    if (stat.kind != .file) {
        file.close(io);
        return null;
    }
    return .{ .file = file, .stat = stat };
}

fn sameInode(old_file: Io.File, new_file: Io.File) !bool {
    const linux = std.os.linux;
    var old: linux.Statx = undefined;
    var new: linux.Statx = undefined;
    const flags = linux.AT.EMPTY_PATH;
    const mask: linux.STATX = .{ .INO = true };
    if (linux.errno(linux.statx(old_file.handle, "", flags, mask, &old)) != .SUCCESS or
        linux.errno(linux.statx(new_file.handle, "", flags, mask, &new)) != .SUCCESS or
        !old.mask.INO or !new.mask.INO)
    {
        return error.DockerStackStorageUnavailable;
    }
    return old.ino == new.ino and old.dev_major == new.dev_major and old.dev_minor == new.dev_minor;
}

fn syncDir(io: Io, dir: Io.Dir) !void {
    // Linux fsync accepts an open directory descriptor.
    const directory: Io.File = .{ .handle = dir.handle, .flags = .{ .nonblocking = false } };
    directory.sync(io) catch |err| return storageError(err);
}

fn validateProject(project: []const u8) !void {
    types.validateProject(project) catch return error.DockerStackInvalid;
}

pub fn validateYaml(yaml: []const u8) !void {
    if (yaml.len > types.yaml_limit) return error.DockerStackFileTooLarge;
    if (!std.unicode.utf8ValidateSlice(yaml)) return error.DockerStackInvalid;
    if (std.mem.trim(u8, yaml, " \t\r\n").len == 0) return error.DockerStackInvalid;
}

pub fn validateVariables(arena: Allocator, variables: []const Variable) !void {
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    defer seen.deinit(arena);
    for (variables) |variable| {
        if (variable.name.len == 0 or std.ascii.isDigit(variable.name[0])) {
            return error.DockerStackVariablesInvalid;
        }
        for (variable.name) |char| {
            if (char != '_' and !std.ascii.isAlphanumeric(char)) {
                return error.DockerStackVariablesInvalid;
            }
        }
        if (!std.unicode.utf8ValidateSlice(variable.value) or
            std.mem.indexOfScalar(u8, variable.value, 0) != null)
        {
            return error.DockerStackVariablesInvalid;
        }
        if ((try seen.getOrPut(arena, variable.name)).found_existing) {
            return error.DockerStackVariablesInvalid;
        }
    }
}

fn encodeVariables(arena: Allocator, variables: []const Variable) ![]const u8 {
    if (variables.len == 0) return "";
    try validateVariables(arena, variables);
    const encoded = try std.json.Stringify.valueAlloc(arena, variables, .{});
    if (encoded.len > variable_bytes_limit) return error.DockerStackVariablesTooLarge;
    return encoded;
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
    snapshot: Snapshot,
) !Deployment {
    return .{
        .project = try arena.dupe(u8, project),
        .engine_project = try arena.dupe(u8, &metadata.engine_project),
        .revision = metadata.revision,
        .yaml = snapshot.yaml,
        .migration_complete = metadata.migration_complete,
        .variables = try snapshot.variables(arena),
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
    if (value.draft_variables_len > variable_bytes_limit or
        value.applied_variables_len > variable_bytes_limit) return false;
    if (value.applied_variables_len != 0 and value.applied_yaml_len == 0) return false;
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
        try testing.expectError(error.DockerStackInvalid, store.save(arena, "example", 0, " \t\n", &.{}));
        const oversized = try arena.alloc(u8, types.yaml_limit + 1);
        @memset(oversized, 'x');
        try testing.expectError(error.DockerStackFileTooLarge, store.save(arena, "example", 0, oversized, &.{}));
        try testing.expectError(error.DockerStackVariablesInvalid, store.save(arena, "example", 0, original, &.{
            .{ .name = "TAG", .value = "first" },
            .{ .name = "TAG", .value = "second" },
        }));
        const saved = try store.save(arena, "example", 0, original, &.{.{ .name = "NOTE", .value = "a\nb: $c" }});
        try testing.expectEqual(1, saved.summary.revision);
        try testing.expect(std.mem.startsWith(u8, &saved.summary.engine_project, engine_prefix));
        const permissions = (try store.dir.statFile(
            testing.io,
            "example/" ++ record_name,
            .{},
        )).permissions;
        try testing.expectEqual(0o600, permissions.toMode() & 0o777);
        try testing.expectEqual(0o700, (try store.dir.stat(testing.io)).permissions.toMode() & 0o777);
        break :engine saved.summary.engine_project;
    };
    const reopened = try Store.init(testing.allocator, testing.io, root);
    defer reopened.deinit();
    try testing.expectError(error.DockerStackRevisionConflict, reopened.save(arena, "example", 0, "stale", &.{}));
    const read = try reopened.get(arena, "example");
    try testing.expectEqualStrings(original, read.yaml);
    try testing.expectEqualStrings("a\nb: $c", read.variables[0].value);
    try testing.expectEqual(engine_project, read.summary.engine_project);
    const edited = try reopened.save(arena, "example", 1, "services: {}\n", &.{});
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
    _ = try store.save(arena, "web", 0, "services: {}\n", &.{.{ .name = "TAG", .value = "stable" }});
    const first = try store.begin(arena, "web", 1, .deploy);
    try testing.expectEqualStrings("stable", first.deployment.variables[0].value);
    try testing.expectEqual(.deploying, first.summary.deployment_state);
    try testing.expectError(error.DockerStackDeploying, store.begin(arena, "web", 1, .deploy));
    try testing.expectError(error.DockerStackDeploying, store.save(arena, "web", 1, "services: {}", &.{}));
    try testing.expectError(error.DockerStackDeploying, store.preview(arena, "web", 1));
    try testing.expectError(error.DockerStackRevisionConflict, store.finish("web", 2, .deploy, null, null));
    try store.finish("web", 1, .deploy, null, "Old container cleanup failed.");
    const applied = (try store.get(arena, "web")).summary;
    try testing.expectEqual(.succeeded, applied.deployment_state);
    try testing.expectEqual(@as(?[]const u8, null), applied.deployment_error);
    try testing.expectEqualStrings("Old container cleanup failed.", applied.deployment_warning.?);

    _ = try store.save(arena, "web", 1, "services:\n  web: {}\n", &.{.{ .name = "TAG", .value = "edge" }});
    try testing.expectError(error.DockerStackRevisionConflict, store.begin(arena, "web", 1, .deploy));
    try testing.expectError(error.DockerStackRevisionConflict, store.preview(arena, "web", 1));
    const preview = try store.preview(arena, "web", 2);
    try testing.expectEqualStrings("services:\n  web: {}\n", preview.yaml);
    try testing.expectEqualStrings("edge", preview.variables[0].value);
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
    try testing.expectEqualStrings("stable", down.deployment.variables[0].value);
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
    try testing.expectEqualStrings("edge", removed.variables[0].value);
    const after_down = try store.begin(arena, "web", 2, .teardown);
    try testing.expectEqualStrings("", after_down.deployment.yaml);
    try testing.expectEqual(0, after_down.deployment.variables.len);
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
        _ = try store.save(arena, "example", 0, "services: {}\n", &.{});
        _ = try store.begin(arena, "example", 1, .deploy);
        try store.finish("example", 1, .deploy, null, "Cleanup incomplete.");
        _ = try store.save(arena, "example", 1, "services:\n  changed: {}\n", &.{});
        _ = try store.begin(arena, "example", 2, .deploy);
        // A crash before rename can leave a partial staging file alongside the record.
        try store.dir.writeFile(testing.io, .{
            .sub_path = "example/eb8433cdcdd41fb9",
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

    const legacy_draft = "services:\n  legacy: {}\n";
    try tmp.dir.writeFile(testing.io, .{
        .sub_path = "legacy.stack",
        .data = "{\"engine_project\":\"hivedenz-0123456789abcdef0123456789abcdef\"," ++
            "\"revision\":3,\"deployed_revision\":3,\"deployment_state\":\"succeeded\"," ++
            "\"deployment_error\":null}\n" ++ legacy_draft,
    });
    const store = try Store.init(testing.allocator, testing.io, root);
    defer store.deinit();
    const old = try store.get(arena, "legacy");
    try testing.expectEqualStrings(legacy_draft, old.yaml);
    try testing.expectEqual(@as(?u32, 3), old.summary.deployed_revision);
    try testing.expectEqual(@as(?[]const u8, null), old.summary.deployment_warning);
    const draft = "services:\n  replacement: {}\n";
    _ = try store.save(arena, "legacy", 3, draft, &.{});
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
    const applied = "services: {}\n";
    const draft = "services:\n  web: {}\n";
    const seed = "services:\n  untouched: {}\n";
    const engine_project = "hivedenz-0123456789abcdef0123456789abcdef";
    const legacy = try arena.print(
        "{{\"engine_project\":\"{s}\"," ++
            "\"revision\":2,\"deployed_revision\":1,\"deployment_state\":\"succeeded\"," ++
            "\"deployment_error\":null,\"applied_yaml_len\":{d}}}\n{s}{s}",
        .{ engine_project, applied.len, draft, applied },
    );
    try tmp.dir.createDir(testing.io, "web", .fromMode(0o700));
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "web/compose.yaml", .data = seed });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "web.stack", .data = legacy });
    {
        const store = try Store.init(testing.allocator, testing.io, root);
        defer store.deinit();
        try testing.expectEqualStrings(legacy, try readFixture(tmp.dir, arena, "web/" ++ record_name));
        try testing.expectEqualStrings(seed, try readFixture(tmp.dir, arena, "web/compose.yaml"));
        try testing.expectError(error.FileNotFound, tmp.dir.statFile(testing.io, "web.stack", .{}));
        const items = try store.list(arena);
        try testing.expectEqual(1, items.len);
        try testing.expectEqualStrings(engine_project, &items[0].engine_project);
        try testing.expectEqual(2, items[0].revision);
        try testing.expectEqual(@as(?u32, 1), items[0].deployed_revision);
    }
    const store = try Store.init(testing.allocator, testing.io, root);
    defer store.deinit();
    try testing.expectEqualStrings(draft, (try store.get(arena, "web")).yaml);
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

    _ = try store.save(arena, "web", 0, "services: {}\n", &.{});
    _ = try store.begin(arena, "web", 1, .deploy);
    try store.dir.rename("web/" ++ record_name, store.dir, "offline", testing.io);
    try testing.expectError(error.DockerStackNotFound, store.finish("web", 1, .deploy, null, null));
    try store.dir.rename("offline", store.dir, "web/" ++ record_name, testing.io);
    const detail = try store.get(arena, "web");
    try testing.expectEqual(.unknown, detail.summary.deployment_state);
}

fn readFixture(dir: Io.Dir, arena: Allocator, path: []const u8) ![]const u8 {
    return dir.readFileAlloc(testing.io, path, arena, .limited(4096));
}

test "Compose migration preserves independent collisions and resumes matching hard links" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var request = std.heap.ArenaAllocator.init(testing.allocator);
    defer request.deinit();
    const arena = request.allocator();
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    const legacy = "{\"engine_project\":\"hivedenz-0123456789abcdef0123456789abcdef\"," ++
        "\"revision\":1,\"deployed_revision\":null,\"deployment_state\":\"idle\"," ++
        "\"deployment_error\":null}\nservices: {}\n";
    const seed = "# source untouched\n";
    try tmp.dir.createDir(testing.io, "web", .fromMode(0o700));
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "web/compose.yml", .data = seed });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "web.stack", .data = legacy });
    // Even identical bytes at two names do not prove a move started.
    const target = "web/" ++ record_name;
    try tmp.dir.writeFile(testing.io, .{ .sub_path = target, .data = legacy });
    try testing.expectError(
        error.DockerStackStorageUnavailable,
        Store.init(testing.allocator, testing.io, root),
    );
    try testing.expectEqualStrings(legacy, try readFixture(tmp.dir, arena, "web.stack"));
    try testing.expectEqualStrings(legacy, try readFixture(tmp.dir, arena, target));
    try testing.expectEqualStrings(seed, try readFixture(tmp.dir, arena, "web/compose.yml"));

    try tmp.dir.rename(target, tmp.dir, "backup", testing.io);
    try tmp.dir.hardLink("web.stack", tmp.dir, target, testing.io, .{});
    const store = try Store.init(testing.allocator, testing.io, root);
    defer store.deinit();
    try testing.expectError(error.FileNotFound, tmp.dir.statFile(testing.io, "web.stack", .{}));
    try testing.expectEqualStrings(legacy, try readFixture(tmp.dir, arena, target));
    try testing.expectEqualStrings(legacy, try readFixture(tmp.dir, arena, "backup"));
    try testing.expectEqualStrings("services: {}\n", (try store.get(arena, "web")).yaml);
}

test "Compose sources are immediate regular files and remain untouched when imported" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var request = std.heap.ArenaAllocator.init(testing.allocator);
    defer request.deinit();
    const arena = request.allocator();
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    const store = try Store.init(testing.allocator, testing.io, root);
    defer store.deinit();

    for ([_][]const u8{ "nested/web", "Invalid", "fallback", "preferred", "pipe" }) |path| {
        try tmp.dir.createDirPath(testing.io, path);
    }
    const yaml = "# café\nservices: {}\n";
    const yml = "# fallback\nservices: {}\n";
    const yaml_paths = [_][]const u8{
        "Invalid/compose.yaml",
        "nested/web/compose.yaml",
        "preferred/compose.yaml",
    };
    for (yaml_paths) |path| {
        try tmp.dir.writeFile(testing.io, .{ .sub_path = path, .data = yaml });
    }
    for ([_][]const u8{ "fallback/compose.yml", "preferred/compose.yml" }) |path| {
        try tmp.dir.writeFile(testing.io, .{ .sub_path = path, .data = yml });
    }
    try tmp.dir.symLink(testing.io, "preferred", "linked", .{ .is_directory = true });
    try tmp.dir.symLink(testing.io, "compose.yml", "fallback/compose.yaml", .{});
    const linux = std.os.linux;
    try testing.expectEqual(.SUCCESS, linux.errno(linux.mknodat(
        tmp.dir.handle,
        "pipe/compose.yaml",
        linux.S.IFIFO | 0o600,
        0,
    )));

    const sources = try store.listSources(arena);
    try testing.expectEqual(2, sources.len);
    try testing.expectEqualStrings("fallback", sources[0].project);
    try testing.expectEqualStrings("compose.yml", sources[0].filename);
    try testing.expectEqualStrings("preferred", sources[1].project);
    try testing.expectEqualStrings("compose.yaml", sources[1].filename);
    try testing.expectEqualStrings(yml, (try store.readSource(arena, "fallback")).yaml);
    try testing.expectEqualStrings(yaml, (try store.readSource(arena, "preferred")).yaml);
    for ([_][]const u8{ "linked", "nested", "pipe" }) |project| {
        try testing.expectError(error.DockerStackNotFound, store.readSource(arena, project));
    }
    try testing.expectError(error.DockerStackInvalid, store.readSource(arena, "../preferred"));

    const copied = try store.readSource(arena, "preferred");
    _ = try store.saveWithFiles(arena, "preferred", 0, copied.yaml, &.{}, copied.files);
    try testing.expectError(error.DockerStackNotFound, store.readSource(arena, "preferred"));
    try testing.expectError(error.DockerStackRevisionConflict, store.save(arena, "preferred", 0, yml, &.{}));
    try testing.expectEqualStrings(yaml, (try store.get(arena, "preferred")).yaml);
    const remaining = try store.listSources(arena);
    try testing.expectEqual(1, remaining.len);
    try testing.expectEqualStrings("fallback", remaining[0].project);
    try testing.expectEqualStrings(yaml, try readFixture(tmp.dir, arena, "preferred/compose.yaml"));
    try testing.expectEqualStrings(yml, try readFixture(tmp.dir, arena, "preferred/compose.yml"));
}

test "Compose source reads reject invalid encoding and enforce the YAML byte limit" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var request = std.heap.ArenaAllocator.init(testing.allocator);
    defer request.deinit();
    const arena = request.allocator();
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    const store = try Store.init(testing.allocator, testing.io, root);
    defer store.deinit();

    try tmp.dir.createDir(testing.io, "web", .fromMode(0o700));
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "web/compose.yml", .data = "services: {}\n" });
    const path = "web/compose.yaml";
    try tmp.dir.writeFile(testing.io, .{ .sub_path = path, .data = "bad \xff" });
    try testing.expectError(error.DockerStackInvalid, store.readSource(arena, "web"));
    const bytes = try arena.alloc(u8, types.yaml_limit + 1);
    @memset(bytes, 'x');
    try tmp.dir.writeFile(testing.io, .{ .sub_path = path, .data = bytes[0..types.yaml_limit] });
    try testing.expectEqualStrings(bytes[0..types.yaml_limit], (try store.readSource(arena, "web")).yaml);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = path, .data = bytes });
    try testing.expectError(error.DockerStackFileTooLarge, store.readSource(arena, "web"));
}

test "Compose source discovery bounds scanning even when entries are not projects" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var request = std.heap.ArenaAllocator.init(testing.allocator);
    defer request.deinit();
    const arena = request.allocator();
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    const store = try Store.init(testing.allocator, testing.io, root);
    defer store.deinit();

    for (0..entry_limit) |index| {
        var buffer: [32]u8 = undefined;
        const path = try std.fmt.bufPrint(&buffer, "ignore-{d}.txt", .{index});
        try tmp.dir.writeFile(testing.io, .{ .sub_path = path, .data = "" });
    }
    try testing.expectError(error.DockerStackLimit, store.listSources(arena));
}
