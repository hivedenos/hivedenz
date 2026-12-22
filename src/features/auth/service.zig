const std = @import("std");
const Sha256 = std.crypto.hash.sha2.Sha256;

pub const Service = struct {
    digest: [32]u8,

    pub fn init(
        io: std.Io,
        allocator: std.mem.Allocator,
        path: []const u8,
    ) !Service {
        const bytes = std.Io.Dir.cwd().readFileAlloc(
            io,
            path,
            allocator,
            .limited(4096),
        ) catch |err| switch (err) {
            error.FileNotFound => return generateAndSave(io, path),
            else => return err,
        };
        defer allocator.free(bytes);

        const token = std.mem.trim(u8, bytes, "\r\n");
        if (token.len == 0) return error.InvalidTokenFile;

        for (token) |char| {
            if (!std.ascii.isAlphanumeric(char) and
                std.mem.indexOfScalar(u8, "-._~+/=", char) == null)
            {
                return error.InvalidTokenFile;
            }
        }

        return .{ .digest = hash(token) };
    }

    fn generateAndSave(io: std.Io, path: []const u8) !Service {
        if (std.fs.path.dirname(path)) |parent| {
            if (parent.len > 0) {
                try std.Io.Dir.cwd().createDirPath(io, parent);
            }
        }

        var raw: [32]u8 = undefined;
        io.randomSecure(&raw) catch return error.IoFailure;
        const hex = std.fmt.bytesToHex(raw, .lower);

        const file = std.Io.Dir.cwd().createFile(io, path, .{
            .exclusive = true,
            .permissions = .fromMode(0o600),
        }) catch |err| switch (err) {
            error.PathAlreadyExists => {
                // Another process created it concurrently; read it back.
                var buf: [4096]u8 = undefined;
                const existing = try std.Io.Dir.cwd().readFile(io, path, &buf);
                const token = std.mem.trim(u8, existing, "\r\n");
                if (token.len == 0) return error.InvalidTokenFile;
                return .{ .digest = hash(token) };
            },
            else => return err,
        };
        defer file.close(io);
        file.setPermissions(io, .fromMode(0o600)) catch {};

        var write_buf: [128]u8 = undefined;
        var writer = file.writer(io, &write_buf);
        try writer.interface.writeAll(&hex);
        try writer.interface.writeByte('\n');
        try writer.interface.flush();
        try file.sync(io);

        std.log.info("Generated API token at {s}", .{path});
        return .{ .digest = hash(&hex) };
    }

    pub fn verify(self: *const Service, header: []const u8) bool {
        if (header.len <= 7 or
            !std.ascii.eqlIgnoreCase(header[0..6], "Bearer") or
            header[6] != ' ')
        {
            return false;
        }

        return std.crypto.timing_safe.eql(
            [32]u8,
            hash(header[7..]),
            self.digest,
        );
    }

    fn hash(token: []const u8) [32]u8 {
        var digest: [32]u8 = undefined;
        Sha256.hash(token, &digest, .{});

        return digest;
    }
};

test "Auth.init generates token file when missing and verifies it" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const dir_path = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(dir_path);

    const token_path = try std.fs.path.join(std.testing.allocator, &.{ dir_path, "nested", "token" });
    defer std.testing.allocator.free(token_path);

    const auth = try Service.init(std.testing.io, std.testing.allocator, token_path);
    const saved = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, token_path, std.testing.allocator, .limited(256));
    defer std.testing.allocator.free(saved);

    const trimmed = std.mem.trim(u8, saved, "\r\n");
    try std.testing.expectEqual(@as(usize, 64), trimmed.len);

    const header = try std.fmt.allocPrint(std.testing.allocator, "Bearer {s}", .{trimmed});
    defer std.testing.allocator.free(header);
    try std.testing.expect(auth.verify(header));
}
