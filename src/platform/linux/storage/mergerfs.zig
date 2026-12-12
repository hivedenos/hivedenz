const std = @import("std");
const c = @import("linux_libc");
const linux = std.os.linux;
const Allocator = std.mem.Allocator;

pub const Mode = enum { RW, RO, NC };

pub const Branch = struct {
    path: []const u8,
    mode: Mode,
    min_free_space: ?[]const u8 = null,
};

pub const Info = struct {
    branches: []Branch,
    create_policy: []const u8,
    branch_storage: []u8,
    policy_storage: []u8,

    pub fn deinit(self: Info, allocator: Allocator) void {
        allocator.free(self.branches);
        allocator.free(self.policy_storage);
        allocator.free(self.branch_storage);
    }

    pub fn jsonStringify(self: Info, json: *std.json.Stringify) !void {
        try json.write(.{ .branches = self.branches, .create_policy = self.create_policy });
    }
};

pub const ProbeError = error{
    mount_changed,
    access_denied,
    unsupported,
    invalid_data,
    value_too_large,
    io_failed,
};
const WriteError = ProbeError || error{read_only};
const ReadError = ProbeError || Allocator.Error;

const branches_key = "user.mergerfs.branches";
const policy_key = "user.mergerfs.category.create";
const attribute_max_bytes = 64 * 1024;
const resize_attempts = 3;

pub const Control = struct {
    fd: linux.fd_t,

    /// The caller identifies and pins the root of a `fuse.mergerfs` mount first.
    pub fn open(root: linux.fd_t, mount_id: u64) ProbeError!Control {
        const flags: linux.O = .{ .PATH = true, .CLOEXEC = true };
        const how: c.struct_open_how = .{
            .flags = @as(u32, @bitCast(flags)),
            .mode = 0,
            .resolve = c.RESOLVE_BENEATH | c.RESOLVE_NO_SYMLINKS | c.RESOLVE_NO_XDEV,
        };
        const result = linux.syscall4(
            .openat2,
            @as(u32, @bitCast(root)),
            @intFromPtr(@as([*:0]const u8, ".mergerfs")),
            @intFromPtr(&how),
            @sizeOf(c.struct_open_how),
        );
        switch (linux.errno(result)) {
            .SUCCESS => {},
            .NOENT, .NOTDIR, .LOOP, .XDEV, .NOSYS => return error.unsupported,
            .ACCES, .PERM => return error.access_denied,
            .STALE => return error.mount_changed,
            else => return error.io_failed,
        }
        const fd: linux.fd_t = @intCast(result);
        errdefer _ = linux.close(fd);

        var stat: linux.Statx = undefined;
        const status = linux.statx(fd, "", linux.AT.EMPTY_PATH | linux.AT.STATX_DONT_SYNC, .{
            .TYPE = true,
            .MNT_ID = true,
        }, &stat);
        switch (linux.errno(status)) {
            .SUCCESS => {},
            .NOSYS => return error.unsupported,
            .ACCES, .PERM => return error.access_denied,
            .STALE => return error.mount_changed,
            else => return error.io_failed,
        }
        if (!stat.mask.MNT_ID or !stat.mask.TYPE) return error.unsupported;
        if (stat.mnt_id != mount_id) return error.mount_changed;
        if (stat.mode & linux.S.IFMT != linux.S.IFREG) return error.unsupported;

        return .{ .fd = fd };
    }

    pub fn close(self: Control) void {
        _ = linux.close(self.fd);
    }

    pub fn read(self: Control, allocator: Allocator) ReadError!Info {
        var path: [32]u8 = undefined;
        const attributes: Xattrs = .{ .path = self.procPath(&path) };
        const branches = try readAttribute(allocator, attributes, branches_key);
        errdefer allocator.free(branches.storage);
        const policy = try readAttribute(allocator, attributes, policy_key);
        errdefer allocator.free(policy.storage);
        if (!validRuntimePolicy(policy.bytes())) return error.invalid_data;
        return .{
            .branches = try parseBranches(allocator, branches.bytes()),
            .create_policy = policy.bytes(),
            .branch_storage = branches.storage,
            .policy_storage = policy.storage,
        };
    }

    pub fn setBranches(self: Control, value: []const u8) WriteError!void {
        // A managed replacement starts with an absolute path, never a mergerfs command.
        if (value.len == 0 or value[0] != '/') return error.invalid_data;
        return self.set(branches_key, value);
    }

    pub fn setPolicy(self: Control, value: []const u8) WriteError!void {
        if (!validPolicy(value)) return error.invalid_data;
        return self.set(policy_key, value);
    }

    fn set(self: Control, key: [:0]const u8, value: []const u8) WriteError!void {
        if (value.len > attribute_max_bytes) return error.value_too_large;
        var buffer: [32]u8 = undefined;
        const path = self.procPath(&buffer);
        if (c.setxattr(path.ptr, key.ptr, value.ptr, value.len, 0) == 0) return;
        const errno = libcErrno();
        if (errno == .ROFS) return error.read_only;
        if (errno == .INVAL) return error.invalid_data;
        return attributeError(errno);
    }

    fn procPath(self: Control, buffer: []u8) [:0]u8 {
        // Ordinary open fails on mergerfs 2.33.5 and 2.42.0; fd xattrs reject O_PATH.
        // The procfs magic link resolves the held inode, not the current mountpoint pathname.
        return std.fmt.bufPrintSentinel(buffer, "/proc/self/fd/{d}", .{self.fd}, 0) catch unreachable;
    }
};

pub fn validPolicy(value: []const u8) bool {
    // Accepted for category.create on mergerfs 2.33.5 and 2.42.0.
    for ([_][]const u8{ "ff", "mfs", "epmfs", "pfrd", "rand", "lfs" }) |policy| {
        if (std.mem.eql(u8, value, policy)) return true;
    }
    return false;
}

fn validRuntimePolicy(value: []const u8) bool {
    // Different create functions may use different policies, encoded as a comma-separated list.
    var policies = std.mem.splitScalar(u8, value, ',');
    while (policies.next()) |policy| {
        if (policy.len == 0 or !std.ascii.isLower(policy[0])) return false;
        for (policy[1..]) |ch| {
            if (!std.ascii.isLower(ch) and !std.ascii.isDigit(ch) and ch != '_' and ch != '-') {
                return false;
            }
        }
    }
    return true;
}

const Xattrs = struct {
    path: [:0]const u8,

    fn get(self: Xattrs, key: [:0]const u8, buffer: []u8) (ProbeError || error{resize})!usize {
        const ptr = if (buffer.len == 0) null else buffer.ptr;
        const size = c.getxattr(self.path.ptr, key.ptr, ptr, buffer.len);
        if (size >= 0) return @intCast(size);
        const errno = libcErrno();
        if (errno == .RANGE) return error.resize;
        return attributeError(errno);
    }
};

const Attribute = struct {
    storage: []u8,
    len: usize,

    fn bytes(self: Attribute) []const u8 {
        return self.storage[0..self.len];
    }
};

fn readAttribute(allocator: Allocator, attributes: anytype, key: [:0]const u8) ReadError!Attribute {
    for (0..resize_attempts) |_| {
        const size = attributes.get(key, &.{}) catch |err| switch (err) {
            error.resize => continue,
            else => |other| return other,
        };
        if (size > attribute_max_bytes) return error.value_too_large;

        // A zero-size get is only a query. Use a one-byte buffer for an empty attribute.
        const storage = try allocator.alloc(u8, @max(size, 1));
        const read = attributes.get(key, storage) catch |err| {
            allocator.free(storage);
            switch (err) {
                error.resize => continue,
                else => |other| return other,
            }
        };
        if (read > storage.len) {
            allocator.free(storage);
            return error.invalid_data;
        }
        return .{ .storage = storage, .len = read };
    }
    return error.value_too_large;
}

fn libcErrno() linux.E {
    return @fromBackingInt(@as(std.meta.BackingInt(linux.E), @intCast(c.__errno_location().*)));
}

fn attributeError(errno: linux.E) ProbeError {
    return switch (errno) {
        .ACCES, .PERM => error.access_denied,
        .STALE => error.mount_changed,
        .NODATA, .OPNOTSUPP, .NOSYS => error.unsupported,
        .@"2BIG" => error.value_too_large,
        else => error.io_failed,
    };
}

fn parseBranches(allocator: Allocator, wire: []const u8) ReadError![]Branch {
    if (wire.len == 0) return &.{};
    if (!std.unicode.utf8ValidateSlice(wire) or std.mem.indexOfScalar(u8, wire, 0) != null) {
        return error.invalid_data;
    }

    var count: usize = 1;
    for (wire) |ch| {
        if (ch == ':') count += 1;
    }
    const branches = try allocator.alloc(Branch, count);
    errdefer allocator.free(branches);
    var entries = std.mem.splitScalar(u8, wire, ':');
    for (branches) |*branch| {
        branch.* = try parseBranch(entries.next().?);
    }
    return branches;
}

fn parseBranch(entry: []const u8) ProbeError!Branch {
    // Branch::to_string always includes the mode; upstream's parser splits at the last '='.
    const equals = std.mem.lastIndexOfScalar(u8, entry, '=') orelse return error.invalid_data;
    const path = entry[0..equals];
    if (path.len == 0) return error.invalid_data;
    var options = std.mem.splitScalar(u8, entry[equals + 1 ..], ',');
    const mode = std.meta.stringToEnum(Mode, options.next().?) orelse return error.invalid_data;
    const min_free_space = options.next();
    if (min_free_space) |value| {
        if (!validMinFreeSpace(value)) return error.invalid_data;
    }
    if (options.next() != null) return error.invalid_data;
    return .{ .path = path, .mode = mode, .min_free_space = min_free_space };
}

fn validMinFreeSpace(value: []const u8) bool {
    if (value.len == 0) return false;
    const shift: u6 = switch (value[value.len - 1]) {
        'K' => 10,
        'M' => 20,
        'G' => 30,
        'T' => 40,
        else => 0,
    };
    const digits = if (shift == 0) value else value[0 .. value.len - 1];
    if (digits.len == 0) return false;
    for (digits) |digit| if (!std.ascii.isDigit(digit)) return false;
    const number = std.fmt.parseUnsigned(u64, digits, 10) catch return false;
    return number <= @as(u64, std.math.maxInt(u64)) >> shift;
}

test "mergerfs empty attribute represents a pool with no live branches" {
    const Empty = struct {
        fn get(_: @This(), _: [:0]const u8, buffer: []u8) error{resize}!usize {
            // A nonempty output buffer must allow an empty successful result.
            if (buffer.len != 0) buffer[0] = 0xff;
            return 0;
        }
    };
    const allocator = std.testing.allocator;
    const value = try readAttribute(allocator, Empty{}, branches_key);
    defer allocator.free(value.storage);
    const branches = try parseBranches(allocator, value.bytes());
    defer allocator.free(branches);
    try std.testing.expectEqual(@as(usize, 0), branches.len);
}

test "mergerfs control rejects a substitute symlink and a stale mount ID" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const ordinary = try tmp.dir.createFile(io, "ordinary", .{});
    ordinary.close(io);
    const symlink = linux.symlinkat("ordinary", tmp.dir.handle, ".mergerfs");
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(symlink));
    try std.testing.expectError(error.unsupported, Control.open(tmp.dir.handle, 0));

    try tmp.dir.deleteFile(io, ".mergerfs");
    const control = try tmp.dir.createFile(io, ".mergerfs", .{});
    control.close(io);
    try std.testing.expectError(error.mount_changed, Control.open(tmp.dir.handle, 0));
}

test "mergerfs accepts ordered live branches with options and literal path characters" {
    const allocator = std.testing.allocator;
    const branches = try parseBranches(allocator, "/disk B,ä=archive=NC,2G:/disk A=RO:/=RW,0");
    defer allocator.free(branches);
    try std.testing.expectEqualDeep(&[_]Branch{
        .{ .path = "/disk B,ä=archive", .mode = .NC, .min_free_space = "2G" },
        .{ .path = "/disk A", .mode = .RO },
        .{ .path = "/", .mode = .RW, .min_free_space = "0" },
    }, @as([]const Branch, branches));
}

test "mergerfs rejects malformed branch serialization rather than dropping entries" {
    const invalid = [_][]const u8{
        ":/a=RW", "/a=RW:",      "/a=RW::/b=RO", "/a:b=RW",            "/a",          "/a=XX",     "=RO",
        "/a=RW,", "/a=RW,1G,2G", "/a=RW,6GB",    "/a=RW,99999999999T", "/a=RW,1_000", "/a\x00=RW", "/a\xff=RW",
    };
    for (invalid) |wire| {
        try std.testing.expectError(error.invalid_data, parseBranches(std.testing.allocator, wire));
    }
}

test "mergerfs preserves specific external policy names without accepting them for writes" {
    try std.testing.expect(validRuntimePolicy("epff,mfs"));
    try std.testing.expect(!validRuntimePolicy("epff,mfs,"));
    try std.testing.expect(!validRuntimePolicy("mfs\x00"));
    try std.testing.expect(!validPolicy("epff,mfs"));
    try std.testing.expect(validPolicy("ff"));
}

test "mergerfs xattr read retries growth and uses the actual byte count" {
    const Stub = struct {
        calls: usize = 0,

        fn get(self: *@This(), _: [:0]const u8, buffer: []u8) error{resize}!usize {
            if (buffer.len != 0) @memset(buffer, 0xff);
            defer self.calls += 1;
            return switch (self.calls) {
                0 => 2,
                1 => error.resize,
                2 => 8,
                3 => blk: {
                    @memcpy(buffer[0..3], "mfs");
                    break :blk 3;
                },
                else => unreachable,
            };
        }
    };
    var stub: Stub = .{};
    const allocator = std.testing.allocator;
    const value = try readAttribute(allocator, &stub, policy_key);
    defer allocator.free(value.storage);
    try std.testing.expectEqualStrings("mfs", value.bytes());
}

test "mergerfs xattr read bounds allocation and repeated size changes" {
    const Stub = struct {
        size: usize,
        reads: usize = 0,

        fn get(self: *@This(), _: [:0]const u8, buffer: []u8) error{resize}!usize {
            if (buffer.len == 0) return self.size;
            self.reads += 1;
            return error.resize;
        }
    };
    const allocator = std.testing.allocator;
    var oversized: Stub = .{ .size = attribute_max_bytes + 1 };
    try std.testing.expectError(error.value_too_large, readAttribute(allocator, &oversized, branches_key));
    try std.testing.expectEqual(@as(usize, 0), oversized.reads);
    var growing: Stub = .{ .size = 1 };
    try std.testing.expectError(error.value_too_large, readAttribute(allocator, &growing, branches_key));
    try std.testing.expectEqual(@as(usize, resize_attempts), growing.reads);
}
