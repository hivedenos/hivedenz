const std = @import("std");
const ClientPool = @import("client_pool.zig").ClientPool;
const types = @import("types.zig");

pub const tail_default: u32 = 100;
pub const tail_max: u32 = 500;
pub const snapshot_channel_max_bytes: usize = 32 * 1024;
pub const job_channel_max_bytes: usize = 16 * 1024;

pub const Snapshot = struct {
    stdout: []const u8,
    stderr: []const u8,
    truncated: bool,
};

pub fn capturePool(
    arena: std.mem.Allocator,
    pool: *ClientPool,
    id: []const u8,
    tail: u32,
    channel_max_bytes: usize,
    timeout: std.Io.Timeout,
    diag: ?*types.Diagnostic,
) !Snapshot {
    std.debug.assert(tail >= 1 and tail <= tail_max);
    std.debug.assert(channel_max_bytes > 0);

    const buffer = try arena.alloc(u8, 2 * channel_max_bytes);
    var stdout: std.Io.Writer = .fixed(buffer[0..channel_max_bytes]);
    var stderr: std.Io.Writer = .fixed(buffer[channel_max_bytes..]);

    const Result = union(enum) { logs: anyerror!bool, deadline: std.Io.Cancelable!void };
    var results: [2]Result = undefined;
    var select: std.Io.Select(Result) = .init(pool.io, &results);
    defer select.cancelDiscard();
    try select.concurrent(.logs, readFromPool, .{ pool, id, tail, &stdout, &stderr, diag });
    try select.concurrent(.deadline, std.Io.Timeout.sleep, .{ timeout, pool.io });

    const truncated = switch (try select.await()) {
        .deadline => |timer| {
            try timer;
            return error.DockerTimeout;
        },
        .logs => |result| try result,
    };

    return .{
        .stdout = try sanitizeUtf8(arena, stdout.buffered()),
        .stderr = try sanitizeUtf8(arena, stderr.buffered()),
        .truncated = truncated,
    };
}

pub fn captureLease(
    arena: std.mem.Allocator,
    io: std.Io,
    lease: *ClientPool.Lease,
    id: []const u8,
    tail: u32,
    channel_max_bytes: usize,
    timeout: std.Io.Timeout,
    diag: ?*types.Diagnostic,
) !Snapshot {
    std.debug.assert(tail >= 1 and tail <= tail_max);
    std.debug.assert(channel_max_bytes > 0);

    const buffer = try arena.alloc(u8, 2 * channel_max_bytes);
    var stdout: std.Io.Writer = .fixed(buffer[0..channel_max_bytes]);
    var stderr: std.Io.Writer = .fixed(buffer[channel_max_bytes..]);

    const Result = union(enum) { logs: anyerror!bool, deadline: std.Io.Cancelable!void };
    var results: [2]Result = undefined;
    var select: std.Io.Select(Result) = .init(io, &results);
    defer select.cancelDiscard();
    try select.concurrent(.logs, readFromLease, .{ lease, id, tail, &stdout, &stderr, diag });
    try select.concurrent(.deadline, std.Io.Timeout.sleep, .{ timeout, io });

    const truncated = switch (try select.await()) {
        .deadline => |timer| {
            try timer;
            lease.invalidate();
            return error.DockerTimeout;
        },
        .logs => |result| try result,
    };

    return .{
        .stdout = try sanitizeUtf8(arena, stdout.buffered()),
        .stderr = try sanitizeUtf8(arena, stderr.buffered()),
        .truncated = truncated,
    };
}

fn readFromPool(
    pool: *ClientPool,
    id: []const u8,
    tail: u32,
    stdout: *std.Io.Writer,
    stderr: *std.Io.Writer,
    diag: ?*types.Diagnostic,
) !bool {
    var lease = try pool.acquire(diag);
    defer lease.release();
    return readFromLease(&lease, id, tail, stdout, stderr, diag);
}

fn readFromLease(
    lease: *ClientPool.Lease,
    id: []const u8,
    tail: u32,
    stdout: *std.Io.Writer,
    stderr: *std.Io.Writer,
    diag: ?*types.Diagnostic,
) !bool {
    var diagnostic: @import("dockerz").engine.RequestDiagnostic = .{};
    defer diagnostic.deinit();
    lease.client.requestScope(&diagnostic).containers().logs(id, .{
        .tail = tail,
        .timestamps = true,
    }, .{ .stdout = stdout, .stderr = stderr }) catch |err| switch (err) {
        // Both destinations are fixed writers; this error is their byte limit.
        error.WriteFailed => return true,
        else => return lease.captureScopedError(err, &diagnostic, diag),
    };
    return false;
}

pub fn sanitizeUtf8(allocator: std.mem.Allocator, bytes: []const u8) ![]const u8 {
    if (std.unicode.utf8ValidateSlice(bytes)) return bytes;

    var text = try std.Io.Writer.Allocating.initCapacity(allocator, bytes.len);
    defer text.deinit();
    var pos: usize = 0;
    while (pos < bytes.len) {
        const len = std.unicode.utf8ByteSequenceLength(bytes[pos]) catch 0;
        if (len != 0 and len <= bytes.len - pos and
            std.unicode.utf8ValidateSlice(bytes[pos..][0..len]))
        {
            try text.writer.writeAll(bytes[pos..][0..len]);
            pos += len;
        } else {
            try text.writer.writeAll("\u{fffd}");
            pos += 1;
        }
    }
    return text.toOwnedSlice();
}
