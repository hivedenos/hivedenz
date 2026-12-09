const std = @import("std");
const Sha256 = std.crypto.hash.sha2.Sha256;

pub const Service = struct {
    digest: [32]u8,

    pub fn init(
        io: std.Io,
        allocator: std.mem.Allocator,
        path: []const u8,
    ) !Service {
        const bytes = try std.Io.Dir.cwd().readFileAlloc(
            io,
            path,
            allocator,
            .limited(4096),
        );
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
