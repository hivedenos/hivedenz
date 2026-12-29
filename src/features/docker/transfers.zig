const std = @import("std");
const dockerz = @import("dockerz");
const ClientPool = @import("client_pool.zig").ClientPool;
const Diagnostic = @import("types.zig").Diagnostic;
const Download = @import("files.zig").Download;

pub const chunk_bytes_max = 128 * 1024;
pub const container_bytes_max = 32 * 1024 * 1024;
pub const image_bytes_max = 256 * 1024 * 1024;
pub const export_bytes_max = 256 * 1024 * 1024;
pub const expiry_seconds = 600;
const expire_check_seconds = 5;
const session_count = 2;
const container_id_bytes_max = 255;
const path_bytes_max = 2048;
const buffer_bytes = 16 * 1024;
const block_bytes = 512;
const id_bytes = 32;

pub const Kind = enum { container_archive, image_archive };
pub const Create = struct {
    kind: Kind,
    size_bytes: u64,
    container_id: ?[]const u8 = null,
    path: ?[]const u8 = null,
};
pub const Id = [id_bytes]u8;

const Upload = struct {
    id: Id,
    kind: Kind,
    download: Download,
    received_bytes: u64 = 0,
    expires_at: std.Io.Timestamp,
    active: bool = false,
    canceled: std.atomic.Value(u32) = .init(0),
    container_id_len: usize,
    path_len: usize,
    container_id: [container_id_bytes_max]u8 = undefined,
    path: [path_bytes_max]u8 = undefined,
};

pub const Registry = struct {
    mutex: std.Io.Mutex = .init,
    sweeper: ?std.Io.Future(std.Io.Cancelable!void) = null,
    uploads: [session_count]?Upload = @splat(null),

    pub fn deinit(self: *Registry, io: std.Io) void {
        if (self.sweeper) |*sweeper| sweeper.cancel(io) catch {};
        for (&self.uploads) |*slot| {
            if (slot.*) |*upload| {
                // The HTTP server has joined its request handlers before deinitializing App.
                std.debug.assert(!upload.active);
                upload.download.close(io);
            }
        }
        self.* = undefined;
    }

    pub fn create(self: *Registry, io: std.Io, input: Create) !Id {
        const limit: u64 = switch (input.kind) {
            .container_archive => container_bytes_max,
            .image_archive => image_bytes_max,
        };
        if (input.size_bytes > limit) return error.TransferTooLarge;
        if (input.size_bytes < 2 * block_bytes or input.size_bytes % block_bytes != 0) {
            return error.TransferInvalidTar;
        }
        const container_id = input.container_id orelse "";
        const path = input.path orelse "";
        switch (input.kind) {
            .container_archive => {
                try validateContainerId(container_id);
                try validateDestination(path);
            },
            .image_archive => {
                if (input.container_id != null or input.path != null) return error.InvalidRequest;
            },
        }

        try self.mutex.lock(io);
        defer self.mutex.unlock(io);
        self.expireLocked(io, std.Io.Clock.awake.now(io));
        const slot = for (&self.uploads) |*slot| {
            if (slot.* == null) break slot;
        } else return error.TransferBusy;

        var token: [id_bytes / 2]u8 = undefined;
        try randomBytes(io, &token);
        const id = std.fmt.bytesToHex(token, .lower);
        if (self.findLocked(&id) != null) return error.TransferBusy;
        const file = try openTemporaryFile(io);
        errdefer file.close(io);
        if (self.sweeper == null) {
            self.sweeper = io.concurrent(sweep, .{ self, io }) catch return error.TransferBusy;
        }
        slot.* = .{
            .id = id,
            .kind = input.kind,
            .download = .{ .file = file, .size_bytes = input.size_bytes },
            .expires_at = std.Io.Clock.awake.now(io).addDuration(.fromSeconds(expiry_seconds)),
            .container_id_len = container_id.len,
            .path_len = path.len,
        };
        const upload = &slot.*.?;
        @memcpy(upload.container_id[0..container_id.len], container_id);
        @memcpy(upload.path[0..path.len], path);
        return id;
    }

    pub fn append(self: *Registry, io: std.Io, id: []const u8, offset: u64, bytes: []const u8) !u64 {
        if (bytes.len == 0) return error.InvalidRequest;
        if (bytes.len > chunk_bytes_max) return error.TransferTooLarge;
        try self.mutex.lock(io);
        defer self.mutex.unlock(io);
        self.expireLocked(io, std.Io.Clock.awake.now(io));
        const slot = self.findLocked(id) orelse return error.TransferNotFound;
        const upload = &slot.*.?;
        if (upload.active or offset != upload.received_bytes) return error.TransferConflict;
        if (bytes.len > upload.download.size_bytes - upload.received_bytes) {
            return error.TransferTooLarge;
        }
        // If a write is interrupted, the same offset can be retried without advancing the prefix.
        upload.download.file.writePositionalAll(io, bytes, offset) catch |err| return stagingError(err);
        upload.received_bytes += bytes.len;
        return upload.received_bytes;
    }

    pub fn complete(
        self: *Registry,
        pool: *ClientPool,
        id: []const u8,
        timeout: std.Io.Timeout,
        diag: *Diagnostic,
    ) !void {
        const io = pool.io;
        const slot = try self.start(io, id);
        defer {
            self.mutex.lockUncancelable(io);
            self.removeLocked(io, slot);
            self.mutex.unlock(io);
        }
        const upload = &slot.*.?;
        try runBounded(io, timeout, &upload.canceled, applyUpload, .{ pool, upload, timeout, diag });
    }

    fn start(self: *Registry, io: std.Io, id: []const u8) !*?Upload {
        try self.mutex.lock(io);
        defer self.mutex.unlock(io);
        self.expireLocked(io, std.Io.Clock.awake.now(io));
        const slot = self.findLocked(id) orelse return error.TransferNotFound;
        const upload = &slot.*.?;
        if (upload.active) return error.TransferConflict;
        if (upload.received_bytes != upload.download.size_bytes) return error.TransferIncomplete;
        upload.active = true;
        return slot;
    }

    pub fn cancel(self: *Registry, io: std.Io, id: []const u8) !void {
        try self.mutex.lock(io);
        defer self.mutex.unlock(io);
        self.expireLocked(io, std.Io.Clock.awake.now(io));
        const slot = self.findLocked(id) orelse return error.TransferNotFound;
        const upload = &slot.*.?;
        if (upload.active) {
            upload.canceled.store(1, .release);
            io.futexWake(u32, &upload.canceled.raw, 1);
        } else {
            self.removeLocked(io, slot);
        }
    }

    fn sweep(self: *Registry, io: std.Io) std.Io.Cancelable!void {
        while (true) {
            try io.sleep(.fromSeconds(expire_check_seconds), .awake);
            try self.mutex.lock(io);
            self.expireLocked(io, std.Io.Clock.awake.now(io));
            self.mutex.unlock(io);
        }
    }

    fn expireLocked(self: *Registry, io: std.Io, now: std.Io.Timestamp) void {
        for (&self.uploads) |*slot| {
            const upload = if (slot.*) |*upload| upload else continue;
            if (!upload.active and upload.expires_at.nanoseconds <= now.nanoseconds) {
                self.removeLocked(io, slot);
            }
        }
    }

    fn findLocked(self: *Registry, id: []const u8) ?*?Upload {
        for (&self.uploads) |*slot| {
            const upload = if (slot.*) |*upload| upload else continue;
            if (std.mem.eql(u8, &upload.id, id)) return slot;
        }
        return null;
    }

    fn removeLocked(_: *Registry, io: std.Io, slot: *?Upload) void {
        slot.*.?.download.close(io);
        slot.* = null;
    }
};

pub fn validateContainerId(id: []const u8) !void {
    if (id.len == 0 or id.len > container_id_bytes_max or !std.ascii.isAlphanumeric(id[0])) {
        return error.InvalidRequest;
    }
    for (id) |byte| {
        if (!std.ascii.isAlphanumeric(byte) and byte != '_' and byte != '.' and byte != '-') {
            return error.InvalidRequest;
        }
    }
}

fn validateDestination(path: []const u8) !void {
    if (path.len == 0 or path.len > path_bytes_max or path[0] != '/') return error.InvalidRequest;
    if (!std.unicode.utf8ValidateSlice(path)) return error.InvalidRequest;
    for (path) |byte| {
        if (byte < 0x20 or byte == 0x7f or byte == '\\') return error.InvalidRequest;
    }
    var parts = std.mem.splitScalar(u8, path[1..], '/');
    while (parts.next()) |part| {
        if (std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, "..")) return error.InvalidRequest;
        if (part.len == 0 and parts.peek() != null) return error.InvalidRequest;
    }
}

fn applyUpload(
    pool: *ClientPool,
    upload: *const Upload,
    timeout: std.Io.Timeout,
    diag: *Diagnostic,
) !void {
    try verifyTar(pool.io, upload.download, .upload);
    if (upload.canceled.load(.acquire) != 0) return error.TransferCanceled;
    var lease = try pool.acquire(diag);
    defer lease.release();
    var request_diag: dockerz.engine.RequestDiagnostic = .{};
    defer request_diag.deinit();
    const client = lease.client.requestScope(&request_diag);
    var input: [buffer_bytes]u8 = undefined;
    var reader = upload.download.file.reader(pool.io, &input);
    const result = switch (upload.kind) {
        .container_archive => client.containers().uploadArchiveReader(
            upload.container_id[0..upload.container_id_len],
            upload.path[0..upload.path_len],
            &reader.interface,
            .{
                .content_length = upload.download.size_bytes,
                .max_archive_bytes = container_bytes_max,
                .no_overwrite_dir_non_dir = true,
                .copy_uid_gid = false,
                .timeout = timeout,
            },
        ),
        .image_archive => client.images().transfer().loadReader(.{
            .reader = &reader.interface,
            .content_length = upload.download.size_bytes,
            .max_bytes = image_bytes_max,
        }, .{ .quiet = true, .timeout = timeout }, null),
    };
    result catch |err| return engineError(&lease, &request_diag, diag, err);
}

pub fn stageExport(
    pool: *ClientPool,
    id: []const u8,
    timeout: std.Io.Timeout,
    diag: *Diagnostic,
) !Download {
    try validateContainerId(id);
    const io = pool.io;
    const file = try openTemporaryFile(io);
    errdefer file.close(io);
    var download: Download = .{ .file = file };
    try runBounded(io, timeout, null, fetchExport, .{ pool, id, timeout, diag, &download });
    return download;
}

fn fetchExport(
    pool: *ClientPool,
    id: []const u8,
    timeout: std.Io.Timeout,
    diag: *Diagnostic,
    download: *Download,
) !void {
    const io = pool.io;
    {
        var lease = try pool.acquire(diag);
        defer lease.release();
        var request_diag: dockerz.engine.RequestDiagnostic = .{};
        defer request_diag.deinit();
        const client = lease.client.requestScope(&request_diag);
        var buffer: [buffer_bytes]u8 = undefined;
        var destination = download.file.writer(io, &buffer);
        client.containers().exportFilesystem(id, &destination.interface, .{
            .max_archive_bytes = export_bytes_max,
            .timeout = timeout,
        }) catch |err| return engineError(&lease, &request_diag, diag, err);
        destination.interface.flush() catch |err| return stagingError(destination.err orelse err);
    }
    download.size_bytes = download.file.length(io) catch |err| return stagingError(err);
    verifyTar(io, download.*, .exported) catch |err| switch (err) {
        error.TransferInvalidTar => return error.DockerFilesystemInvalidArchive,
        else => return err,
    };
}

fn engineError(
    lease: *ClientPool.Lease,
    request_diag: *const dockerz.engine.RequestDiagnostic,
    diag: *Diagnostic,
    err: anyerror,
) anyerror {
    if (request_diag.docker_error != null) return lease.captureScopedError(err, request_diag, diag);
    return switch (err) {
        error.Canceled => canceled: {
            lease.invalidate();
            break :canceled err;
        },
        error.ResponseTooLarge => error.DockerFilesystemTooLarge,
        error.ArchiveTooLarge, error.RequestBodyTooLarge => error.TransferTooLarge,
        error.WriteFailed => error.TransferStagingFailed,
        error.ImageLoadFailed => err,
        error.EndOfStream, error.UnexpectedEndOfStream, error.IncompleteBody =>
        error.TransferEngineTruncated,
        else => lease.captureScopedError(err, request_diag, diag),
    };
}

fn runBounded(
    io: std.Io,
    timeout: std.Io.Timeout,
    canceled: ?*const std.atomic.Value(u32),
    comptime work: anytype,
    args: anytype,
) !void {
    const Result = union(enum) {
        work: anyerror!void,
        deadline: std.Io.Cancelable!void,
        canceled: std.Io.Cancelable!void,
    };
    var results: [3]Result = undefined;
    var select: std.Io.Select(Result) = .init(io, &results);
    defer select.cancelDiscard();
    if (canceled) |flag| {
        if (flag.load(.acquire) != 0) return error.TransferCanceled;
        try select.concurrent(.canceled, waitForCancel, .{ io, flag });
    }
    try select.concurrent(.deadline, std.Io.Timeout.sleep, .{ timeout, io });
    try select.concurrent(.work, work, args);
    switch (try select.await()) {
        .work => |outcome| try outcome,
        .deadline => |timer| {
            try timer;
            return error.DockerTimeout;
        },
        .canceled => |trigger| {
            try trigger;
            return error.TransferCanceled;
        },
    }
}

fn waitForCancel(io: std.Io, flag: *const std.atomic.Value(u32)) std.Io.Cancelable!void {
    while (flag.load(.acquire) == 0) try io.futexWait(u32, &flag.raw, 0);
}

fn openTemporaryFile(io: std.Io) !std.Io.File {
    var token: [16]u8 = undefined;
    try randomBytes(io, &token);
    const prefix = "/tmp/hivedenz-transfer-";
    const hex = std.fmt.bytesToHex(token, .lower);
    var path: [prefix.len + hex.len]u8 = undefined;
    @memcpy(path[0..prefix.len], prefix);
    @memcpy(path[prefix.len..], &hex);
    const previous = io.swapCancelProtection(.blocked);
    defer _ = io.swapCancelProtection(previous);
    const file = std.Io.Dir.createFileAbsolute(io, &path, .{
        .read = true,
        .exclusive = true,
        .permissions = .fromMode(0o600),
    }) catch |err| return stagingError(err);
    errdefer file.close(io);
    // Never leave staged data visible in the filesystem, including after a process crash.
    std.Io.Dir.deleteFileAbsolute(io, &path) catch |err| return stagingError(err);
    return file;
}

fn randomBytes(io: std.Io, bytes: []u8) !void {
    io.randomSecure(bytes) catch |err| return stagingError(err);
}

fn stagingError(err: anyerror) anyerror {
    return if (err == error.Canceled) err else error.TransferStagingFailed;
}

const TarSource = enum { upload, exported };

fn verifyTar(io: std.Io, archive: Download, source: TarSource) !void {
    if (archive.size_bytes < 2 * block_bytes or archive.size_bytes % block_bytes != 0) {
        return error.TransferInvalidTar;
    }
    var buffer: [buffer_bytes]u8 = undefined;
    var reader = archive.file.reader(io, &buffer);
    var remaining = archive.size_bytes;
    while (remaining >= 2 * block_bytes) {
        try io.checkCancel();
        const block = reader.interface.takeArray(block_bytes) catch |err| return tarError(&reader, err);
        remaining -= block_bytes;
        if (std.mem.allEqual(u8, block, 0)) {
            while (remaining != 0) {
                const count: usize = @intCast(@min(remaining, buffer_bytes));
                const padding = reader.interface.take(count) catch |err| return tarError(&reader, err);
                if (!std.mem.allEqual(u8, padding, 0)) return error.TransferInvalidTar;
                remaining -= count;
            }
            return;
        }

        const size = try parseHeader(block, source);
        if (size > remaining - block_bytes) return error.TransferInvalidTar;
        const padded_size = @divCeil(size, block_bytes) * block_bytes;
        reader.interface.discardAll64(padded_size) catch |err| return tarError(&reader, err);
        remaining -= padded_size;
    }
    return error.TransferInvalidTar;
}

fn tarError(reader: *const std.Io.File.Reader, err: anyerror) anyerror {
    return if (err == error.ReadFailed)
        stagingError(reader.err orelse err)
    else
        error.TransferInvalidTar;
}

fn parseHeader(block: *const [block_bytes]u8, source: TarSource) !u64 {
    var checksum: u64 = 0;
    for (block, 0..) |byte, index| {
        checksum += if (index >= 148 and index < 156) @as(u8, ' ') else byte;
    }
    if (try parseOctal(block[148..156]) != checksum) return error.TransferInvalidTar;

    const kind = block[156];
    const size = if (block[124] == 0x80 and std.mem.allEqual(u8, block[125..128], 0))
        std.mem.readInt(u64, block[128..136], .big)
    else
        try parseOctal(block[124..136]);
    if (source == .exported) {
        // Old GNU sparse entries add uncounted headers; Docker's Go exporter does not emit them.
        if (kind == 'S') return error.TransferInvalidTar;
        return size;
    }

    // Extension records can override paths, modes, and sizes in daemon-specific ways.
    // Permit only ordinary file and directory records, with no links or extraction metadata.
    if (kind != 0 and kind != '0' and kind != '5') return error.TransferInvalidTar;
    const name = try headerString(block[0..100]);
    if (name.len == 0 or block[157] != 0) return error.TransferInvalidTar;
    const is_directory = kind == '5' or std.mem.endsWith(u8, name, "/");
    if (is_directory and size != 0) return error.TransferInvalidTar;
    const magic = block[257..263];
    const prefix = if (std.mem.eql(u8, magic, "ustar\x00"))
        try headerString(block[345..500])
    else if (std.mem.eql(u8, magic, "ustar ") or std.mem.allEqual(u8, magic, 0))
        ""
    else
        return error.TransferInvalidTar;
    if (prefix.len != 0) try validateMemberPath(prefix, false);
    try validateMemberPath(name, is_directory and prefix.len == 0);
    return size;
}

fn headerString(bytes: []const u8) ![]const u8 {
    const end = std.mem.findScalar(u8, bytes, 0) orelse return bytes;
    if (!std.mem.allEqual(u8, bytes[end..], 0)) return error.TransferInvalidTar;
    return bytes[0..end];
}

fn parseOctal(bytes: []const u8) !u64 {
    const digits = std.mem.trim(u8, bytes, " \x00");
    var value: u64 = 0;
    for (digits) |digit| {
        if (digit < '0' or digit > '7') return error.TransferInvalidTar;
        value = value * 8 + digit - '0';
    }
    return value;
}

fn validateMemberPath(path: []const u8, allow_root: bool) !void {
    if (path[0] == '/') return error.TransferInvalidTar;
    for (path) |byte| {
        if (byte < 0x20 or byte == 0x7f or byte == '\\' or byte == ':') {
            return error.TransferInvalidTar;
        }
    }
    var parts = std.mem.splitScalar(u8, path, '/');
    var has_name = false;
    while (parts.next()) |part| {
        if (std.mem.eql(u8, std.mem.trimEnd(u8, part, " "), "..")) {
            return error.TransferInvalidTar;
        }
        if (part.len == 0 and parts.peek() != null) return error.TransferInvalidTar;
        if (part.len != 0 and !std.mem.eql(u8, part, ".")) has_name = true;
    }
    if (!allow_root and !has_name) return error.TransferInvalidTar;
}

test "upload staging enforces capacity, exact offsets and expiry without Docker" {
    const io = std.testing.io;
    var registry: Registry = .{};
    defer registry.deinit(io);
    const input: Create = .{ .kind = .image_archive, .size_bytes = 1024 };
    const first = try registry.create(io, input);
    const second = try registry.create(io, input);
    try std.testing.expectError(error.TransferBusy, registry.create(io, input));
    try std.testing.expectError(error.TransferIncomplete, registry.start(io, &first));
    try std.testing.expectError(error.TransferConflict, registry.append(io, &first, 1, "wrong"));
    try std.testing.expectEqual(3, try registry.append(io, &first, 0, "abc"));

    var oversized: [1022]u8 = @splat(0);
    try std.testing.expectError(
        error.TransferTooLarge,
        registry.append(io, &first, 3, &oversized),
    );
    try std.testing.expectEqual(1024, try registry.append(io, &first, 3, oversized[1..]));
    const active = try registry.start(io, &first);
    try std.testing.expectError(error.TransferConflict, registry.start(io, &first));
    try registry.cancel(io, &first);
    try std.testing.expectEqual(1, active.*.?.canceled.load(.acquire));
    registry.mutex.lockUncancelable(io);
    registry.removeLocked(io, active);
    registry.findLocked(&second).?.*.?.expires_at = .zero;
    registry.mutex.unlock(io);
    try std.testing.expectError(error.TransferNotFound, registry.append(io, &second, 0, "a"));
    const replacement = try registry.create(io, input);
    try registry.cancel(io, &replacement);
    try std.testing.expectError(error.TransferNotFound, registry.cancel(io, &replacement));
}

test "upload tar rejects unsafe members and incomplete or concatenated archives" {
    const io = std.testing.io;
    var directory = std.testing.tmpDir(.{});
    defer directory.cleanup();
    const file = try directory.dir.createFile(io, "tar", .{ .read = true });
    defer file.close(io);
    var tar_bytes: [4 * block_bytes]u8 = undefined;

    for ([_][]const u8{ "dir/file.txt", "../escaped", "/absolute", "dir/../escaped", "D:drive" }) |name| {
        var buffer: std.Io.Writer = .fixed(&tar_bytes);
        var tar: std.tar.Writer = .{ .underlying_writer = &buffer };
        try tar.writeFileBytes(name, "data", .{ .mode = 0o644 });
        try tar.finishPedantically();
        const size = buffer.buffered().len;
        try file.writePositionalAll(io, buffer.buffered(), 0);
        const archive: Download = .{ .file = file, .size_bytes = size };
        if (std.mem.eql(u8, name, "dir/file.txt")) {
            try verifyTar(io, archive, .upload);
            try std.testing.expectError(error.TransferInvalidTar, verifyTar(io, .{
                .file = file,
                .size_bytes = size - block_bytes,
            }, .upload));
            try file.writePositionalAll(io, "x", size - 1);
            try std.testing.expectError(error.TransferInvalidTar, verifyTar(io, archive, .upload));
        } else {
            try std.testing.expectError(error.TransferInvalidTar, verifyTar(io, archive, .upload));
        }
    }
}

test "container upload destinations reject traversal and ambiguous separators" {
    try validateDestination("/");
    try validateDestination("/var/log/a space/");
    for ([_][]const u8{ "relative", "/../root", "/var/./log", "/var//log", "/var\\log", "/bad\x00" }) |path| {
        try std.testing.expectError(error.InvalidRequest, validateDestination(path));
    }
}
