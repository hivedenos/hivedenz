const std = @import("std");

const Allocator = std.mem.Allocator;
const Io = std.Io;

pub const dir_name = ".assets";
pub const applied_name = "applied";
pub const max_files: usize = 64;
pub const max_file_bytes: usize = 256 * 1024;
pub const max_env_file_bytes: usize = 256 * 1024;
pub const max_total_bytes: usize = 4 * 1024 * 1024;
pub const max_path_bytes: usize = 255;

pub const File = struct {
    path: []const u8,
    content: []const u8,
};

pub const FileMeta = struct {
    path: []const u8,
    size_bytes: u64,
};

pub fn snapshotName(buf: *[32]u8, revision: u32) []const u8 {
    return std.fmt.bufPrint(buf, "rev-{d}", .{revision}) catch unreachable;
}

pub fn validateRelativePath(path: []const u8) !void {
    if (path.len == 0 or path.len > max_path_bytes) return error.InvalidRequest;
    if (path[0] == '/' or path[path.len - 1] == '/') return error.InvalidRequest;
    if (path.len >= 2 and path[1] == ':' and std.ascii.isAlphabetic(path[0])) return error.InvalidRequest;
    for (path) |byte| {
        if (byte == 0 or byte == '\\' or byte < 0x20 or byte == 0x7f) return error.InvalidRequest;
    }
    var components = std.mem.splitScalar(u8, path, '/');
    var first = true;
    while (components.next()) |component| {
        if (component.len == 0) return error.InvalidRequest;
        if (std.mem.eql(u8, component, ".") or std.mem.eql(u8, component, "..")) return error.InvalidRequest;
        if (first and (std.mem.startsWith(u8, component, ".hivedenz.") or std.mem.eql(u8, component, dir_name))) {
            return error.InvalidRequest;
        }
        first = false;
    }
}

pub fn validateEnvFilePath(path: []const u8) !void {
    var trimmed = path;
    while (std.mem.startsWith(u8, trimmed, "./")) trimmed = trimmed[2..];
    return validateRelativePath(trimmed);
}

pub fn validateFiles(allocator: Allocator, files: []const File) !void {
    if (files.len > max_files) return error.InvalidRequest;
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    defer seen.deinit(allocator);
    var total: usize = 0;
    for (files) |file| {
        try validateRelativePath(file.path);
        if (file.content.len > max_file_bytes) return error.DockerStackFileTooLarge;
        total = std.math.add(usize, total, file.content.len) catch return error.DockerStackFileTooLarge;
        if (total > max_total_bytes) return error.DockerStackFileTooLarge;
        const gop = try seen.getOrPut(allocator, file.path);
        if (gop.found_existing) return error.InvalidRequest;
    }
}

pub fn writeSnapshot(
    io: Io,
    allocator: Allocator,
    project_dir: Io.Dir,
    name: []const u8,
    files: []const File,
) !void {
    try validateFiles(allocator, files);
    var root = try ensureAssetsRoot(io, project_dir);
    defer root.close(io);

    if (files.len == 0) {
        deleteTreeIfExists(io, root, name);
        return;
    }

    var random: [8]u8 = undefined;
    io.randomSecure(&random) catch return error.DockerStackStorageUnavailable;
    const temp_name = std.fmt.bytesToHex(random, .lower);
    var temp_buf: [24]u8 = undefined;
    const temp_rel = std.fmt.bufPrint(&temp_buf, ".tmp-{s}", .{&temp_name}) catch unreachable;

    var temp_dir = root.createDirPathOpen(io, temp_rel, .{
        .permissions = .fromMode(0o700),
        .open_options = .{ .iterate = true, .follow_symlinks = false },
    }) catch return error.DockerStackStorageUnavailable;
    errdefer {
        temp_dir.close(io);
        root.deleteTree(io, temp_rel) catch {};
    }

    for (files) |file| {
        if (std.fs.path.dirname(file.path)) |parent| {
            temp_dir.createDirPath(io, parent) catch return error.DockerStackStorageUnavailable;
        }
        const created = temp_dir.createFile(io, file.path, .{
            .exclusive = true,
            .permissions = .fromMode(0o600),
        }) catch return error.DockerStackStorageUnavailable;
        defer created.close(io);
        created.writePositionalAll(io, file.content, 0) catch return error.DockerStackStorageUnavailable;
        created.sync(io) catch return error.DockerStackStorageUnavailable;
    }
    temp_dir.close(io);

    deleteTreeIfExists(io, root, name);
    Io.Dir.rename(root, temp_rel, root, name, io) catch return error.DockerStackStorageUnavailable;
}

pub fn copySnapshot(
    io: Io,
    allocator: Allocator,
    project_dir: Io.Dir,
    from_name: []const u8,
    to_name: []const u8,
) !void {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    var source = (try openSnapshot(io, project_dir, from_name)) orelse {
        var root = openAssetsRoot(io, project_dir) orelse return;
        defer root.close(io);
        deleteTreeIfExists(io, root, to_name);
        return;
    };
    defer source.close(io);
    const files = try readAllRegular(io, arena.allocator(), source, false);
    try writeSnapshot(io, allocator, project_dir, to_name, files);
}

pub fn listSnapshot(
    io: Io,
    arena: Allocator,
    project_dir: Io.Dir,
    name: []const u8,
) ![]FileMeta {
    var dir = (try openSnapshot(io, project_dir, name)) orelse return &.{};
    defer dir.close(io);
    var items: std.ArrayList(FileMeta) = .empty;
    var walker = dir.walk(arena) catch return error.DockerStackStorageUnavailable;
    defer walker.deinit();
    var total: usize = 0;
    while (walker.next(io) catch return error.DockerStackStorageUnavailable) |entry| {
        if (entry.kind == .directory) continue;
        if (entry.kind != .file) return error.DockerStackStorageUnavailable;
        if (items.items.len == max_files) return error.DockerStackStorageUnavailable;
        const stat = dir.statFile(io, entry.path, .{ .follow_symlinks = false }) catch return error.DockerStackStorageUnavailable;
        if (stat.kind != .file or stat.size > max_file_bytes) return error.DockerStackStorageUnavailable;
        total = std.math.add(usize, total, @intCast(stat.size)) catch return error.DockerStackStorageUnavailable;
        if (total > max_total_bytes) return error.DockerStackStorageUnavailable;
        try items.append(arena, .{
            .path = try arena.dupe(u8, entry.path),
            .size_bytes = stat.size,
        });
    }
    std.mem.sort(FileMeta, items.items, {}, struct {
        fn lessThan(_: void, a: FileMeta, b: FileMeta) bool {
            return std.mem.lessThan(u8, a.path, b.path);
        }
    }.lessThan);
    return items.items;
}

pub fn openSnapshot(io: Io, project_dir: Io.Dir, name: []const u8) !?Io.Dir {
    var root = openAssetsRoot(io, project_dir) orelse return null;
    defer root.close(io);
    return root.openDir(io, name, .{
        .follow_symlinks = false,
        .iterate = true,
    }) catch |err| switch (err) {
        error.FileNotFound, error.NotDir, error.SymLinkLoop => null,
        else => error.DockerStackStorageUnavailable,
    };
}

pub fn deleteSnapshot(io: Io, project_dir: Io.Dir, name: []const u8) void {
    var root = openAssetsRoot(io, project_dir) orelse return;
    defer root.close(io);
    deleteTreeIfExists(io, root, name);
}

pub fn pruneRevisions(io: Io, project_dir: Io.Dir, keep_revision: u32) void {
    var root = openAssetsRoot(io, project_dir) orelse return;
    defer root.close(io);
    var keep_buf: [32]u8 = undefined;
    const keep_name = snapshotName(&keep_buf, keep_revision);
    var iter = root.iterate();
    while (iter.next(io) catch null) |entry| {
        if (std.mem.eql(u8, entry.name, applied_name) or std.mem.eql(u8, entry.name, keep_name)) continue;
        if (std.mem.startsWith(u8, entry.name, "rev-") or std.mem.startsWith(u8, entry.name, ".tmp-")) {
            root.deleteTree(io, entry.name) catch {};
        }
    }
}

pub fn importSourceDir(io: Io, arena: Allocator, source_dir: Io.Dir) ![]File {
    return readAllRegular(io, arena, source_dir, true);
}

fn readAllRegular(io: Io, arena: Allocator, dir: Io.Dir, skip_compose: bool) ![]File {
    var items: std.ArrayList(File) = .empty;
    var walker = dir.walk(arena) catch return error.DockerStackStorageUnavailable;
    defer walker.deinit();
    var total: usize = 0;
    while (walker.next(io) catch return error.DockerStackStorageUnavailable) |entry| {
        if (skip_compose and (std.mem.startsWith(u8, entry.path, dir_name) or
            std.mem.startsWith(u8, entry.path, ".hivedenz.") or
            std.mem.eql(u8, entry.path, "compose.yaml") or
            std.mem.eql(u8, entry.path, "compose.yml")))
        {
            continue;
        }
        if (entry.kind == .directory) continue;
        if (entry.kind != .file) {
            if (skip_compose) continue;
            return error.DockerStackStorageUnavailable;
        }
        validateRelativePath(entry.path) catch return error.DockerStackStorageUnavailable;
        if (items.items.len == max_files) return error.DockerStackFileTooLarge;
        const opened = dir.openFile(io, entry.path, .{
            .mode = .read_only,
            .allow_directory = false,
            .follow_symlinks = false,
        }) catch return error.DockerStackStorageUnavailable;
        defer opened.close(io);
        const stat = opened.stat(io) catch return error.DockerStackStorageUnavailable;
        if (stat.kind != .file or stat.size > max_file_bytes) return error.DockerStackFileTooLarge;
        total = std.math.add(usize, total, @intCast(stat.size)) catch return error.DockerStackFileTooLarge;
        if (total > max_total_bytes) return error.DockerStackFileTooLarge;
        var buf: [4096]u8 = undefined;
        var reader = opened.reader(io, &buf);
        const content = reader.interface.allocRemaining(arena, .limited(max_file_bytes + 1)) catch |err| switch (err) {
            error.StreamTooLong => return error.DockerStackFileTooLarge,
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.DockerStackStorageUnavailable,
        };
        try items.append(arena, .{
            .path = try arena.dupe(u8, entry.path),
            .content = content,
        });
    }
    std.mem.sort(File, items.items, {}, struct {
        fn lessThan(_: void, a: File, b: File) bool {
            return std.mem.lessThan(u8, a.path, b.path);
        }
    }.lessThan);
    return items.items;
}

fn openAssetsRoot(io: Io, project_dir: Io.Dir) ?Io.Dir {
    return project_dir.openDir(io, dir_name, .{
        .follow_symlinks = false,
        .iterate = true,
    }) catch null;
}

fn ensureAssetsRoot(io: Io, project_dir: Io.Dir) !Io.Dir {
    project_dir.createDir(io, dir_name, .fromMode(0o700)) catch |err| switch (err) {
        error.PathAlreadyExists => {},
        else => return error.DockerStackStorageUnavailable,
    };
    return openAssetsRoot(io, project_dir) orelse error.DockerStackStorageUnavailable;
}

fn deleteTreeIfExists(io: Io, root: Io.Dir, name: []const u8) void {
    root.deleteTree(io, name) catch {};
}

test "stack_assets validates paths, enforces quotas, and keeps snapshots isolated" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try std.testing.expectError(error.InvalidRequest, validateEnvFilePath("/etc/passwd"));
    try std.testing.expectError(error.InvalidRequest, validateEnvFilePath("../secret.env"));
    try std.testing.expectError(error.InvalidRequest, validateEnvFilePath("sub\\app.env"));
    try std.testing.expectError(error.InvalidRequest, validateRelativePath(".hivedenz.stack"));
    try validateEnvFilePath("./config/app.env");

    try writeSnapshot(io, std.testing.allocator, tmp.dir, "rev-1", &.{
        .{ .path = "config/app.env", .content = "PORT=8080\n" },
        .{ .path = "Dockerfile", .content = "FROM alpine\n" },
    });
    try copySnapshot(io, std.testing.allocator, tmp.dir, "rev-1", "applied");
    try writeSnapshot(io, std.testing.allocator, tmp.dir, "rev-2", &.{
        .{ .path = "config/app.env", .content = "PORT=9090\n" },
    });

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const metas = try listSnapshot(io, arena.allocator(), tmp.dir, "rev-1");
    try std.testing.expectEqual(@as(usize, 2), metas.len);
    try std.testing.expectEqualStrings("Dockerfile", metas[0].path);
    try std.testing.expectEqualStrings("config/app.env", metas[1].path);

    var applied = (try openSnapshot(io, tmp.dir, "applied")).?;
    defer applied.close(io);
    const bytes = try applied.readFileAlloc(io, "config/app.env", arena.allocator(), .limited(1024));
    try std.testing.expectEqualStrings("PORT=8080\n", bytes);

    pruneRevisions(io, tmp.dir, 2);
    try std.testing.expect((try openSnapshot(io, tmp.dir, "rev-1")) == null);
    var rev2 = (try openSnapshot(io, tmp.dir, "rev-2")).?;
    rev2.close(io);
}
