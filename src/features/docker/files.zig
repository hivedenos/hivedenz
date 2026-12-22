const std = @import("std");
const dockerz = @import("dockerz");
const ClientPool = @import("client_pool.zig").ClientPool;
const Diagnostic = @import("types.zig").Diagnostic;

const containers = dockerz.engine.containers;
const directory_entries_max = 512;
const archive_bytes_max = 32 * 1024 * 1024;
const file_bytes_max = 8 * 1024 * 1024;
const buffer_bytes = 16 * 1024;
const tar_block_bytes = 512;

pub const Entry = struct {
    pub const Kind = enum { file, directory, symlink, hardlink, special, unknown };

    name: []const u8,
    kind: Kind,
    size_bytes: ?u64 = null,
};

pub const Directory = struct {
    entries: []const Entry,
    arena: std.heap.ArenaAllocator,

    pub fn deinit(self: *Directory) void {
        self.arena.deinit();
        self.* = undefined;
    }
};

pub const DownloadKind = enum { file, archive };

pub fn list(
    pool: *ClientPool,
    id: []const u8,
    path: []const u8,
    timeout: std.Io.Timeout,
    diag: *Diagnostic,
) !Directory {
    return listWithLimits(pool, id, path, archive_bytes_max, directory_entries_max, timeout, diag);
}

fn listWithLimits(
    pool: *ClientPool,
    id: []const u8,
    path: []const u8,
    max_archive_bytes: usize,
    max_entries: usize,
    timeout: std.Io.Timeout,
    diag: *Diagnostic,
) !Directory {
    var result: ?Directory = null;
    errdefer if (result) |*listing| listing.deinit();
    try beforeDeadline(pool.io, timeout, .list, .{
        pool,
        id,
        path,
        max_archive_bytes,
        max_entries,
        diag,
        &result,
    });
    return result.?;
}

fn listFromEngine(
    pool: *ClientPool,
    id: []const u8,
    path: []const u8,
    max_archive_bytes: usize,
    max_entries: usize,
    diag: *Diagnostic,
    result: *?Directory,
) !void {
    var lease = try pool.acquire(diag);
    defer lease.release();
    const api = lease.client.containers();
    if (api.listDirectory(id, path, .{
        .max_archive_bytes = max_archive_bytes,
        .max_entries = max_entries,
    })) |raw_listing| {
        var listing = raw_listing;
        defer listing.deinit();
        result.* = try buildArchiveDirectory(pool.allocator, listing.entries);
    } else |err| switch (err) {
        error.ResponseTooLarge => {
            var walk_listing = api.walkDirectory(id, path, .{
                .max_entries = max_entries,
            }) catch |walk_err| return walkFallbackError(&lease, diag, walk_err);
            defer walk_listing.deinit();
            result.* = try buildWalkDirectory(pool.allocator, walk_listing.paths);
        },
        else => return engineError(&lease, diag, err),
    }
}

fn buildArchiveDirectory(
    gpa: std.mem.Allocator,
    raw_entries: []const containers.DirectoryEntry,
) !Directory {
    var directory: Directory = .{ .entries = &.{}, .arena = .init(gpa) };
    errdefer directory.deinit();
    const arena = directory.arena.allocator();
    const entries = try arena.alloc(Entry, raw_entries.len);
    for (raw_entries, entries) |raw, *dest| {
        if (!std.unicode.utf8ValidateSlice(raw.name)) return error.DockerFilesystemInvalidName;
        dest.* = .{
            .name = try arena.dupe(u8, raw.name),
            .kind = switch (raw.kind) {
                .file => .file,
                .directory => .directory,
                .symlink => .symlink,
                .hardlink => .hardlink,
                .special => .special,
            },
            .size_bytes = raw.size_bytes,
        };
    }
    std.mem.sort(Entry, entries, {}, entryLessThan);
    directory.entries = entries;
    return directory;
}

fn buildWalkDirectory(
    gpa: std.mem.Allocator,
    paths: []const []const u8,
) !Directory {
    var directory: Directory = .{ .entries = &.{}, .arena = .init(gpa) };
    errdefer directory.deinit();
    const arena = directory.arena.allocator();
    const entries = try arena.alloc(Entry, paths.len);
    for (paths, entries) |full_path, *dest| {
        const trimmed = std.mem.trimEnd(u8, full_path, "/");
        const name = std.fs.path.basename(trimmed);
        if (name.len == 0 or !std.unicode.utf8ValidateSlice(name)) {
            return error.DockerFilesystemInvalidName;
        }
        dest.* = .{
            .name = try arena.dupe(u8, name),
            .kind = .unknown,
            .size_bytes = null,
        };
    }
    std.mem.sort(Entry, entries, {}, entryLessThan);
    directory.entries = entries;
    return directory;
}

fn entryLessThan(_: void, a: Entry, b: Entry) bool {
    switch (std.mem.order(u8, a.name, b.name)) {
        .lt => return true,
        .gt => return false,
        .eq => {},
    }
    if (a.kind != b.kind) return @backingInt(a.kind) < @backingInt(b.kind);
    return (a.size_bytes orelse 0) < (b.size_bytes orelse 0);
}

pub const Download = struct {
    file: std.Io.File,
    size_bytes: u64 = 0,

    pub fn close(self: Download, io: std.Io) void {
        self.file.close(io);
    }
};

pub fn stage(
    pool: *ClientPool,
    id: []const u8,
    path: []const u8,
    kind: DownloadKind,
    timeout: std.Io.Timeout,
    diag: *Diagnostic,
) !Download {
    var result: ?Download = null;
    errdefer if (result) |download| download.close(pool.io);
    try beforeDeadline(pool.io, timeout, .stage, .{ pool, id, path, kind, diag, &result });
    return result.?;
}

fn stageFromEngine(
    pool: *ClientPool,
    id: []const u8,
    path: []const u8,
    kind: DownloadKind,
    diag: *Diagnostic,
    result: *?Download,
) !void {
    const io = pool.io;
    var download: Download = .{ .file = try openTemporaryFile(io) };
    errdefer download.close(io);
    {
        var lease = try pool.acquire(diag);
        defer lease.release();
        var buffer: [buffer_bytes]u8 = undefined;
        var destination = download.file.writer(io, &buffer);
        const api = lease.client.containers();
        const result_file = switch (kind) {
            .file => api.readFile(id, path, &destination.interface, .{
                .max_file_bytes = file_bytes_max,
            }),
            .archive => api.downloadArchive(id, path, &destination.interface, .{
                .max_archive_bytes = archive_bytes_max,
            }),
        };
        result_file catch |err| return engineError(&lease, diag, err);
        destination.interface.flush() catch return error.DockerFilesystemStagingFailed;
    }
    download.size_bytes = download.file.length(io) catch return error.DockerFilesystemStagingFailed;
    if (kind == .archive) try verifyArchive(pool.allocator, io, download);
    result.* = download;
}

fn openTemporaryFile(io: std.Io) !std.Io.File {
    var token: [16]u8 = undefined;
    io.randomSecure(&token) catch return error.DockerFilesystemStagingFailed;
    const prefix = "/tmp/hivedenz-download-";
    var name: [prefix.len + 2 * token.len]u8 = undefined;
    const hex = std.fmt.bytesToHex(token, .lower);
    const path = std.fmt.bufPrint(&name, "{s}{s}", .{ prefix, &hex }) catch unreachable;
    const previous = io.swapCancelProtection(.blocked);
    defer _ = io.swapCancelProtection(previous);
    const file = std.Io.Dir.createFileAbsolute(io, path, .{
        .read = true,
        .exclusive = true,
        .permissions = .fromMode(0o600),
    }) catch return error.DockerFilesystemStagingFailed;
    errdefer file.close(io);
    // Do not write a single container byte until the private file is unlinked.
    std.Io.Dir.deleteFileAbsolute(io, path) catch return error.DockerFilesystemStagingFailed;
    return file;
}

fn verifyArchive(gpa: std.mem.Allocator, io: std.Io, download: Download) !void {
    // A successful HTTP transfer alone cannot distinguish a valid tar from one the daemon cut short.
    if (download.size_bytes < 2 * tar_block_bytes or download.size_bytes % tar_block_bytes != 0) {
        return error.DockerFilesystemInvalidArchive;
    }
    var input: [buffer_bytes]u8 = undefined;
    var source = download.file.reader(io, &input);
    var names: [4096]u8 = undefined;
    var links: [4096]u8 = undefined;
    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    var diagnostics: std.tar.Diagnostics = .{ .allocator = scratch.allocator() };
    var archive: std.tar.Iterator = .init(&source.interface, .{
        .file_name_buffer = &names,
        .link_name_buffer = &links,
        .diagnostics = &diagnostics,
    });
    while (archive.next() catch |err| return archiveError(err)) |_| {
        _ = scratch.reset(.free_all);
        diagnostics.errors = .empty;
    }
    if (download.size_bytes - source.logicalPos() < tar_block_bytes) {
        return error.DockerFilesystemInvalidArchive;
    }
    while (source.logicalPos() < download.size_bytes) {
        const bytes: usize = @intCast(@min(download.size_bytes - source.logicalPos(), input.len));
        const padding = source.interface.take(bytes) catch |err| return archiveError(err);
        if (!std.mem.allEqual(u8, padding, 0)) return error.DockerFilesystemInvalidArchive;
    }
}

fn archiveError(err: anyerror) anyerror {
    return switch (err) {
        error.OutOfMemory, error.Canceled => err,
        error.ReadFailed => error.DockerFilesystemStagingFailed,
        else => error.DockerFilesystemInvalidArchive,
    };
}

fn engineError(lease: *ClientPool.Lease, diag: *Diagnostic, err: anyerror) anyerror {
    if (lease.client.last_error != null) return lease.captureError(err, diag);
    return switch (err) {
        error.OutOfMemory => err,
        error.Canceled => canceled: {
            lease.invalidate();
            break :canceled err;
        },
        error.ResponseTooLarge, error.TooManyDirectoryEntries => error.DockerFilesystemTooLarge,
        error.NotDirectory => error.DockerFilesystemNotDirectory,
        error.ExpectedRegularFile => error.DockerFilesystemNotRegularFile,
        error.WriteFailed => error.DockerFilesystemStagingFailed,
        error.ExpectedSingleFile,
        error.EndOfStream,
        error.UnexpectedEndOfStream,
        error.IncompleteBody,
        error.InvalidChunkSize,
        error.InvalidArchivePath,
        error.InvalidArchiveEnd,
        error.TarHeader,
        error.TarHeaderChksum,
        error.TarHeadersTooBig,
        error.TarInsufficientBuffer,
        error.TarUnsupportedHeader,
        error.TarNumericValueNegative,
        error.TarNumericValueTooBig,
        error.PaxNullInKeyword,
        error.PaxNullInValue,
        error.PaxSizeAttrOverflow,
        error.PaxInvalidAttributeEnd,
        error.Overflow,
        error.InvalidCharacter,
        => error.DockerFilesystemInvalidArchive,
        else => lease.captureError(err, diag),
    };
}

fn walkFallbackError(lease: *ClientPool.Lease, diag: *Diagnostic, err: anyerror) anyerror {
    if (lease.client.last_error != null) {
        const captured = lease.captureError(err, diag);
        if (captured == error.DockerConflict) {
            diag.* = .{ .status = 0, .code = "" };
            return error.DockerFilesystemTooLarge;
        }
        return captured;
    }
    return switch (err) {
        error.OutOfMemory => err,
        error.Canceled => canceled: {
            lease.invalidate();
            break :canceled err;
        },
        error.FindNotInstalled,
        error.TooManyDirectoryEntries,
        error.PathTooLong,
        => error.DockerFilesystemTooLarge,
        error.NotDirectory => error.DockerFilesystemNotDirectory,
        error.PathNotFound => error.DockerNotFound,
        error.PermissionDenied => error.DockerFilesystemPermissionDenied,
        error.DirectoryListingFailed => error.DockerFilesystemListingFailed,
        else => lease.captureError(err, diag),
    };
}

const Operation = enum { list, stage };

fn beforeDeadline(
    io: std.Io,
    timeout: std.Io.Timeout,
    comptime operation: Operation,
    args: anytype,
) !void {
    const Result = union(enum) { work: anyerror!void, deadline: std.Io.Cancelable!void };
    var results: [2]Result = undefined;
    var select: std.Io.Select(Result) = .init(io, &results);
    defer select.cancelDiscard();
    try select.concurrent(.deadline, std.Io.Timeout.sleep, .{ timeout, io });
    switch (operation) {
        .list => try select.concurrent(.work, listFromEngine, args),
        .stage => try select.concurrent(.work, stageFromEngine, args),
    }
    switch (try select.await()) {
        .work => |work| try work,
        .deadline => |timer| {
            try timer;
            return error.DockerTimeout;
        },
    }
}

const FakeResponse = struct {
    method: std.http.Method = .GET,
    target: []const u8,
    body: []const u8,
    status: std.http.Status = .ok,
    stall: bool = false,
};

const version_response: FakeResponse = .{
    .target = "/version",
    .body = "{\"ApiVersion\":\"1.55\",\"MinAPIVersion\":\"1.44\"}",
};
const test_id = "job";
const test_target = "/v1.55/containers/job/archive?path=";
const tar_end: [2 * tar_block_bytes]u8 = @splat(0);

fn fakeEngine(
    io: std.Io,
    listener: *std.Io.net.Server,
    responses: []const FakeResponse,
) !void {
    for (responses) |expected| {
        const stream = try listener.accept(io);
        defer stream.close(io);
        var input: [4096]u8 = undefined;
        var output: [4096]u8 = undefined;
        var reader = stream.reader(io, &input);
        var writer = stream.writer(io, &output);
        var server = std.http.Server.init(&reader.interface, &writer.interface);
        var request = try server.receiveHead();
        try std.testing.expectEqual(expected.method, request.head.method);
        try std.testing.expectEqualStrings(expected.target, request.head.target);
        if (expected.stall) {
            var chunk: [64]u8 = undefined;
            var response = try request.respondStreaming(&chunk, .{
                .respond_options = .{ .keep_alive = false },
            });
            try response.writer.writeAll(expected.body);
            try response.flush();
            try std.testing.expectError(error.EndOfStream, reader.interface.peekByte());
            continue;
        }
        try request.respond(expected.body, .{ .status = expected.status, .keep_alive = false });
    }
}

fn testHeader(name: []const u8, kind: u8, size_bytes: u64) [tar_block_bytes]u8 {
    var header: [tar_block_bytes]u8 = @splat(0);
    @memcpy(header[0..name.len], name);
    header[100] = '0';
    _ = std.fmt.bufPrint(header[124..135], "{o:0>11}", .{size_bytes}) catch unreachable;
    @memset(header[148..156], ' ');
    header[156] = kind;
    var checksum: usize = 0;
    for (header) |byte| checksum += byte;
    _ = std.fmt.bufPrint(header[148..154], "{o:0>6}", .{checksum}) catch unreachable;
    header[154] = 0;
    return header;
}

fn testPool(io: std.Io, listener: *std.Io.net.Server) !ClientPool {
    return ClientPool.init(std.testing.allocator, io, .{
        .tcp = .{ .host = "127.0.0.1", .port = listener.socket.address.getPort() },
        .pool_size = 1,
    });
}

const test_timeout: std.Io.Timeout = .{
    .duration = .{ .raw = .fromSeconds(2), .clock = .awake },
};

test "directory items are shallow, sorted, and preserve names and kinds" {
    const io = std.testing.io;
    var listener = try (std.Io.net.IpAddress{ .ip4 = .loopback(0) }).listen(io, .{});
    defer listener.deinit(io);
    var pool = try testPool(io, &listener);
    defer pool.deinit();

    const root = comptime testHeader("./", '5', 0);
    const tree = root ++ testHeader("z \n+%.txt", '0', 0) ++
        testHeader("folder/", '5', 0) ++ testHeader("folder/hidden", '0', 0) ++
        testHeader("link", '2', 0) ++ testHeader("hard", '1', 0) ++
        testHeader("fifo", '6', 0) ++ tar_end;
    const invalid = root ++ testHeader("bad\xffname", '0', 0) ++ tar_end;
    const regular = testHeader("file", '0', 0) ++ tar_end;
    const responses = [_]FakeResponse{
        version_response,
        .{ .target = test_target ++ "%2F.", .body = &tree },
        .{ .target = test_target ++ "%2Fbad", .body = &invalid },
        .{ .target = test_target ++ "%2Ffile", .body = &regular },
    };
    var engine = try io.concurrent(fakeEngine, .{ io, &listener, &responses });
    defer _ = engine.cancel(io) catch {};

    var diag: Diagnostic = .{ .status = 0, .code = "" };
    var listing = try list(&pool, test_id, "/", test_timeout, &diag);
    defer listing.deinit();
    const expected: []const Entry = &.{
        .{ .name = "fifo", .kind = .special },
        .{ .name = "folder", .kind = .directory },
        .{ .name = "hard", .kind = .hardlink },
        .{ .name = "link", .kind = .symlink },
        .{ .name = "z \n+%.txt", .kind = .file, .size_bytes = 0 },
    };
    try std.testing.expectEqualDeep(expected, listing.entries);
    try std.testing.expectError(
        error.DockerFilesystemInvalidName,
        list(&pool, test_id, "/bad", test_timeout, &diag),
    );
    try std.testing.expectError(
        error.DockerFilesystemNotDirectory,
        list(&pool, test_id, "/file", test_timeout, &diag),
    );
    try engine.await(io);
}

test "directory entry limit refuses the whole listing" {
    const io = std.testing.io;
    var listener = try (std.Io.net.IpAddress{ .ip4 = .loopback(0) }).listen(io, .{});
    defer listener.deinit(io);
    var pool = try testPool(io, &listener);
    defer pool.deinit();

    const entry_count = directory_entries_max + 1;
    const archive = try std.testing.allocator.alloc(
        u8,
        (1 + entry_count) * tar_block_bytes + tar_end.len,
    );
    defer std.testing.allocator.free(archive);
    archive[0..tar_block_bytes].* = testHeader("data/", '5', 0);
    for (0..entry_count) |index| {
        var name: [32]u8 = undefined;
        const path = try std.fmt.bufPrint(&name, "data/f{d}", .{index});
        const start = (index + 1) * tar_block_bytes;
        archive[start..][0..tar_block_bytes].* = testHeader(path, '0', 0);
    }
    @memcpy(archive[archive.len - tar_end.len ..], &tar_end);
    const responses = [_]FakeResponse{
        version_response,
        .{ .target = test_target ++ "%2Fdata", .body = archive },
    };
    var engine = try io.concurrent(fakeEngine, .{ io, &listener, &responses });
    defer _ = engine.cancel(io) catch {};
    var diag: Diagnostic = .{ .status = 0, .code = "" };
    try std.testing.expectError(
        error.DockerFilesystemTooLarge,
        list(&pool, test_id, "/data", test_timeout, &diag),
    );
    try engine.await(io);
}

fn muxFrame(comptime stream: u8, comptime payload: []const u8) [8 + payload.len]u8 {
    var frame: [8 + payload.len]u8 = @splat(0);
    frame[0] = stream;
    std.mem.writeInt(u32, frame[4..8], payload.len, .big);
    @memcpy(frame[8..], payload);
    return frame;
}

test "oversized archive falls back to exec directory walk with unknown kinds" {
    const io = std.testing.io;
    var listener = try (std.Io.net.IpAddress{ .ip4 = .loopback(0) }).listen(io, .{});
    defer listener.deinit(io);
    var pool = try testPool(io, &listener);
    defer pool.deinit();

    const oversized_archive = comptime testHeader("data/", '5', 0) ++ testHeader("data/big", '0', 1024) ++ tar_end;
    const walk_stdout = comptime muxFrame(1, "/data/zeta\x00/data/alpha\x00");
    const responses = [_]FakeResponse{
        version_response,
        .{ .target = test_target ++ "%2Fdata", .body = &oversized_archive },
        .{ .method = .POST, .target = "/v1.55/containers/job/exec", .status = .created, .body = "{\"Id\":\"exec-1\"}" },
        .{ .method = .POST, .target = "/v1.55/exec/exec-1/start", .body = &walk_stdout },
        .{ .target = "/v1.55/exec/exec-1/json", .body = "{\"Running\":false,\"ExitCode\":0}" },
    };
    var engine = try io.concurrent(fakeEngine, .{ io, &listener, &responses });
    defer _ = engine.cancel(io) catch {};

    var diag: Diagnostic = .{ .status = 0, .code = "" };
    var listing = try listWithLimits(&pool, test_id, "/data", tar_block_bytes, 16, test_timeout, &diag);
    defer listing.deinit();
    const expected: []const Entry = &.{
        .{ .name = "alpha", .kind = .unknown },
        .{ .name = "zeta", .kind = .unknown },
    };
    try std.testing.expectEqualDeep(expected, listing.entries);
    try engine.await(io);
}

test "oversized archive on a stopped container still reports DockerFilesystemTooLarge" {
    const io = std.testing.io;
    var listener = try (std.Io.net.IpAddress{ .ip4 = .loopback(0) }).listen(io, .{});
    defer listener.deinit(io);
    var pool = try testPool(io, &listener);
    defer pool.deinit();

    const oversized_archive = comptime testHeader("data/", '5', 0) ++ testHeader("data/big", '0', 1024) ++ tar_end;
    const responses = [_]FakeResponse{
        version_response,
        .{ .target = test_target ++ "%2Fdata", .body = &oversized_archive },
        .{
            .method = .POST,
            .target = "/v1.55/containers/job/exec",
            .status = .conflict,
            .body = "{\"message\":\"Container job is not running\"}",
        },
    };
    var engine = try io.concurrent(fakeEngine, .{ io, &listener, &responses });
    defer _ = engine.cancel(io) catch {};

    var diag: Diagnostic = .{ .status = 0, .code = "" };
    try std.testing.expectError(
        error.DockerFilesystemTooLarge,
        listWithLimits(&pool, test_id, "/data", tar_block_bytes, 16, test_timeout, &diag),
    );
    try std.testing.expectEqual(@as(u16, 0), diag.status);
    try engine.await(io);
}

test "downloads privately stage exact bytes and reject oversized or partial data" {
    const io = std.testing.io;
    var listener = try (std.Io.net.IpAddress{ .ip4 = .loopback(0) }).listen(io, .{});
    defer listener.deinit(io);
    var pool = try testPool(io, &listener);
    defer pool.deinit();

    const payload = "\x00\xff\n";
    const member = comptime testHeader("a b+&%", '0', payload.len) ++ payload.* ++
        @as([tar_block_bytes - payload.len]u8, @splat(0));
    const valid_archive = member ++ tar_end;
    const partial_archive = valid_archive[0 .. valid_archive.len - tar_block_bytes];
    const non_file = testHeader("a b+&%", '2', 0) ++ tar_end;
    const oversized = testHeader("a b+&%", '0', file_bytes_max + 1);
    const target = test_target ++ "%2Fa%20b%2B%26%25";
    const responses = [_]FakeResponse{
        version_response,
        .{ .target = target, .body = &valid_archive },
        .{ .target = target, .body = &valid_archive },
        .{ .target = target, .body = &non_file },
        .{ .target = target, .body = &oversized },
        .{ .target = target, .body = partial_archive },
        .{ .target = target, .body = partial_archive },
        .{ .target = target, .body = "{\"message\":\"missing\"}", .status = .not_found },
    };
    var engine = try io.concurrent(fakeEngine, .{ io, &listener, &responses });
    defer _ = engine.cancel(io) catch {};
    var diag: Diagnostic = .{ .status = 0, .code = "" };
    const path = "/a b+&%";
    for ([_]DownloadKind{ .file, .archive }) |kind| {
        const staged = try stage(&pool, test_id, path, kind, test_timeout, &diag);
        defer staged.close(io);
        try std.testing.expectEqual(0, (try staged.file.stat(io)).nlink);
        const expected: []const u8 = if (kind == .file) payload else &valid_archive;
        try std.testing.expectEqual(expected.len, staged.size_bytes);
        var buffer: [valid_archive.len]u8 = undefined;
        const len = try staged.file.readPositionalAll(io, &buffer, 0);
        try std.testing.expectEqualSlices(u8, expected, buffer[0..len]);
    }
    try std.testing.expectError(
        error.DockerFilesystemNotRegularFile,
        stage(&pool, test_id, path, .file, test_timeout, &diag),
    );
    try std.testing.expectError(
        error.DockerFilesystemTooLarge,
        stage(&pool, test_id, path, .file, test_timeout, &diag),
    );
    for ([_]DownloadKind{ .file, .archive }) |kind| {
        try std.testing.expectError(
            error.DockerFilesystemInvalidArchive,
            stage(&pool, test_id, path, kind, test_timeout, &diag),
        );
    }
    try std.testing.expectError(
        error.DockerNotFound,
        stage(&pool, test_id, path, .file, test_timeout, &diag),
    );
    try std.testing.expectEqual(404, diag.status);
    try engine.await(io);
}

test "a stalled Docker body is canceled before any bytes are ready for delivery" {
    const io = std.testing.io;
    var listener = try (std.Io.net.IpAddress{ .ip4 = .loopback(0) }).listen(io, .{});
    defer listener.deinit(io);
    var pool = try testPool(io, &listener);
    defer pool.deinit();

    const header = testHeader("file", '0', 4);
    const responses = [_]FakeResponse{
        version_response,
        .{ .target = test_target ++ "%2Ffile", .body = &header, .stall = true },
    };
    var engine = try io.concurrent(fakeEngine, .{ io, &listener, &responses });
    defer _ = engine.cancel(io) catch {};
    var diag: Diagnostic = .{ .status = 0, .code = "" };
    try std.testing.expectError(
        error.DockerTimeout,
        stage(&pool, test_id, "/file", .file, .{
            .duration = .{ .raw = .fromMilliseconds(500), .clock = .awake },
        }, &diag),
    );
    try engine.await(io);
}
