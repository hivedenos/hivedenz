const std = @import("std");

pub const Entry = extern struct {
    name: [65]u8 = @splat(0),
    source: [128]u8 = @splat(0),
    target: [4096]u8 = @splat(0),
    fs_type: [65]u8 = @splat(0),
    read_only: c_int = 0,
    subvolume_id: u64 = 0,
};

const Operation = enum(c_int) { lookup, add, remove, has_source };

extern fn hv_fstab_edit(
    path: [*:0]const u8,
    operation: Operation,
    expected: *const Entry,
    result: ?*Entry,
) c_int;

pub fn text(bytes: []const u8) []const u8 {
    return std.mem.sliceTo(bytes, 0);
}

fn copy(destination: []u8, source: []const u8) !void {
    if (source.len >= destination.len) return error.NoSpaceLeft;
    if (std.mem.indexOfScalar(u8, source, 0) != null) return error.InvalidName;
    @memset(destination, 0);
    @memcpy(destination[0..source.len], source);
}

fn check(result: c_int) !void {
    if (result == 0) return;
    if (result == 1) return error.FstabDurabilityUnknown;
    const exists: c_int = @intCast(@backingInt(std.os.linux.E.EXIST));
    const again: c_int = @intCast(@backingInt(std.os.linux.E.AGAIN));
    if (result == -exists or result == -again) return error.Conflict;
    std.log.err("fstab edit failed: errno={d}", .{-result});
    return error.FstabIoFailure;
}

pub const Table = struct {
    path: [:0]const u8 = "/etc/fstab",

    pub fn find(self: Table, name: []const u8, target: []const u8) !?Entry {
        var key: Entry = .{};
        try copy(&key.name, name);
        try copy(&key.target, target);
        var result: Entry = .{};
        try check(hv_fstab_edit(self.path, .lookup, &key, &result));
        return if (result.source[0] == 0) null else result;
    }

    pub fn hasManagedSource(self: Table, source: []const u8) !bool {
        var key: Entry = .{};
        try copy(&key.source, source);
        var result: Entry = .{};
        try check(hv_fstab_edit(self.path, .has_source, &key, &result));
        return result.source[0] != 0;
    }

    pub fn add(self: Table, entry: *const Entry) !void {
        try check(hv_fstab_edit(self.path, .add, entry, null));
    }

    pub fn remove(self: Table, entry: *const Entry) !void {
        try check(hv_fstab_edit(self.path, .remove, entry, null));
    }
};

pub const system: Table = .{};

pub fn createEntry(options: struct {
    name: []const u8,
    source: []const u8,
    target: []const u8,
    fs_type: []const u8,
    read_only: bool,
    subvolume_id: ?u64 = null,
}) !Entry {
    var entry: Entry = .{
        .read_only = @intFromBool(options.read_only),
        .subvolume_id = options.subvolume_id orelse 0,
    };
    try copy(&entry.name, options.name);
    try copy(&entry.source, options.source);
    try copy(&entry.target, options.target);
    try copy(&entry.fs_type, options.fs_type);
    return entry;
}

const TestTable = struct {
    path: [26:0]u8 = "/tmp/hivedenz-fstab-XXXXXX".*,

    extern fn mkstemp([*:0]u8) c_int;
    extern fn close(c_int) c_int;
    extern fn unlink([*:0]const u8) c_int;
    extern fn symlink([*:0]const u8, [*:0]const u8) c_int;

    fn init() !TestTable {
        var fixture: TestTable = .{};
        const fd = mkstemp(&fixture.path);
        if (fd < 0) return error.CreateTestTableFailed;
        errdefer _ = unlink(&fixture.path);
        if (close(fd) != 0) return error.CloseTestTableFailed;
        return fixture;
    }

    fn deinit(self: *TestTable) void {
        var buffer: [128]u8 = undefined;
        const lock = std.fmt.bufPrintSentinel(
            &buffer,
            "{s}.hivedenz.lock",
            .{self.path},
            0,
        ) catch unreachable;
        _ = unlink(lock);
        _ = unlink(&self.path);
    }

    fn replace(self: *TestTable, content: []const u8) !void {
        const file = try std.Io.Dir.createFileAbsolute(std.testing.io, &self.path, .{});
        defer file.close(std.testing.io);
        try file.writeStreamingAll(std.testing.io, content);
    }

    fn read(self: *TestTable) ![]u8 {
        return std.Io.Dir.cwd().readFileAlloc(
            std.testing.io,
            &self.path,
            std.testing.allocator,
            .limited(64 * 1024),
        );
    }

    fn table(self: *TestTable) Table {
        return .{ .path = &self.path };
    }

    fn entry() !Entry {
        return createEntry(.{
            .name = "media",
            .source = "/dev/sdb",
            .target = "/mnt/My Disk\\archive/media",
            .fs_type = "ext4",
            .read_only = true,
        });
    }
};

test "persistent entry lookup survives replacement and removal preserves unrelated lines" {
    var fixture = try TestTable.init();
    defer fixture.deinit();
    const table = fixture.table();
    const original = "# untouched\n/dev/root / ext4 defaults 0 1\n" ++
        "/dev/sdb /srv/My\\040Disk ext4 defaults 0 2\n";
    try fixture.replace(original);
    const wanted = try TestTable.entry();
    try table.add(&wanted);
    const added = try fixture.read();
    defer std.testing.allocator.free(added);
    try std.testing.expect(std.mem.startsWith(u8, added, original));
    try std.testing.expect(std.mem.endsWith(u8, added, " 0 2\n"));
    try table.add(&wanted);
    const repeated = try fixture.read();
    defer std.testing.allocator.free(repeated);
    try std.testing.expectEqualStrings(added, repeated);

    const loaded = (try table.find(text(&wanted.name), text(&wanted.target))) orelse
        return error.EntryNotFound;
    try std.testing.expectEqualStrings(text(&wanted.source), text(&loaded.source));
    try std.testing.expectEqualStrings(text(&wanted.target), text(&loaded.target));
    try std.testing.expectEqualStrings("ext4", text(&loaded.fs_type));
    try std.testing.expectEqual(@as(c_int, 1), loaded.read_only);
    try table.remove(&loaded);
    try table.remove(&loaded);
    const removed = try fixture.read();
    defer std.testing.allocator.free(removed);
    try std.testing.expectEqualStrings(original, removed);
}

test "XFS persistence skips boot fsck and does not rewrite an older managed entry" {
    var fixture = try TestTable.init();
    defer fixture.deinit();
    const table = fixture.table();
    const original = "/dev/old /mnt/old xfs " ++
        "ro,nodev,nosuid,noexec,relatime,nofail,x-hivedenz.name=old 0 2\n";
    try fixture.replace(original);
    const old = (try table.find("old", "/mnt/old")) orelse return error.EntryNotFound;
    try table.add(&old);

    var wanted = try TestTable.entry();
    try copy(&wanted.fs_type, "xfs");
    try table.add(&wanted);
    const added = try fixture.read();
    defer std.testing.allocator.free(added);
    try std.testing.expect(std.mem.startsWith(u8, added, original));
    try std.testing.expect(std.mem.endsWith(u8, added, " 0 0\n"));

    const loaded = (try table.find(text(&wanted.name), text(&wanted.target))) orelse
        return error.EntryNotFound;
    try std.testing.expectEqualStrings("xfs", text(&loaded.fs_type));
    try table.remove(&loaded);
    const removed = try fixture.read();
    defer std.testing.allocator.free(removed);
    try std.testing.expectEqualStrings(original, removed);
}

test "Btrfs persistence round-trips the selector and conflicts on stale identity" {
    var fixture = try TestTable.init();
    defer fixture.deinit();
    const table = fixture.table();
    const original = "# retained\n";
    try fixture.replace(original);

    const wanted = try createEntry(.{
        .name = "media",
        .source = "/dev/sdb",
        .target = "/mnt/media",
        .fs_type = "btrfs",
        .read_only = true,
        .subvolume_id = std.math.maxInt(u64),
    });
    try table.add(&wanted);
    const added = try fixture.read();
    defer std.testing.allocator.free(added);
    try std.testing.expectEqualStrings(original ++ "/dev/sdb /mnt/media btrfs " ++
        "ro,nodev,nosuid,noexec,relatime,nofail,norecovery," ++
        "subvolid=18446744073709551615,x-hivedenz.name=media 0 0\n", added);

    const loaded = (try table.find("media", "/mnt/media")) orelse return error.EntryNotFound;
    try std.testing.expectEqual(wanted.subvolume_id, loaded.subvolume_id);
    try table.add(&loaded);

    var stale = wanted;
    stale.subvolume_id = 0;
    try std.testing.expectError(error.Conflict, table.add(&stale));
    stale.subvolume_id = 5;
    try std.testing.expectError(error.Conflict, table.remove(&stale));
    const retained = try fixture.read();
    defer std.testing.allocator.free(retained);
    try std.testing.expectEqualStrings(added, retained);

    try table.remove(&loaded);
    const removed = try fixture.read();
    defer std.testing.allocator.free(removed);
    try std.testing.expectEqualStrings(original, removed);
}

test "Btrfs persistence reuses legacy default-subvolume entries without rewriting" {
    var fixture = try TestTable.init();
    defer fixture.deinit();
    const table = fixture.table();
    const original = "/dev/old /mnt/old btrfs " ++
        "ro,nodev,nosuid,noexec,relatime,nofail,x-hivedenz.name=old 0 2\n";
    try fixture.replace(original);

    const loaded = (try table.find("old", "/mnt/old")) orelse return error.EntryNotFound;
    try std.testing.expectEqual(@as(u64, 0), loaded.subvolume_id);
    try table.add(&loaded);
    var selected = loaded;
    selected.subvolume_id = 5;
    try std.testing.expectError(error.Conflict, table.add(&selected));
    const retained = try fixture.read();
    defer std.testing.allocator.free(retained);
    try std.testing.expectEqualStrings(original, retained);

    try table.remove(&loaded);
    var writable = loaded;
    writable.read_only = 0;
    try table.add(&writable);
    const replaced = try fixture.read();
    defer std.testing.allocator.free(replaced);
    try std.testing.expectEqualStrings("/dev/old /mnt/old btrfs " ++
        "rw,nodev,nosuid,noexec,relatime,nofail,x-hivedenz.name=old 0 0\n", replaced);
}

test "formatting detects Hivedenz persistent sources without matching unmanaged mounts" {
    var fixture = try TestTable.init();
    defer fixture.deinit();
    try fixture.replace(
        "/dev/root / ext4 defaults 0 1\n" ++
            "/dev/data /data ext4 defaults,x-hivedenz.name=data 0 2\n" ++
            "/dev/data2 /data2 ext4 defaults,random=x-hivedenz.name=data 0 2\n",
    );
    const table = fixture.table();
    try std.testing.expect(try table.hasManagedSource("/dev/data"));
    try std.testing.expect(!try table.hasManagedSource("/dev/data2"));
    try std.testing.expect(!try table.hasManagedSource("/dev/root"));
    try std.testing.expect(!try table.hasManagedSource("/dev/other"));
}

test "fstab conflicts and stale removals leave existing configuration unchanged" {
    var fixture = try TestTable.init();
    defer fixture.deinit();
    const table = fixture.table();
    try fixture.replace("# retained\n");
    const wanted = try TestTable.entry();
    try table.add(&wanted);
    const original = try fixture.read();
    defer std.testing.allocator.free(original);

    var stale = wanted;
    try copy(&stale.source, "UUID=different");
    try std.testing.expectError(error.Conflict, table.remove(&stale));
    var collision = wanted;
    try copy(&collision.name, "other");
    try std.testing.expectError(error.Conflict, table.add(&collision));
    collision = wanted;
    try copy(&collision.target, "/mnt/other");
    try std.testing.expectError(error.Conflict, table.add(&collision));
    const after = try fixture.read();
    defer std.testing.allocator.free(after);
    try std.testing.expectEqualStrings(original, after);
}

test "fstab parsing accepts blank lines and rejects malformed tables and symlinks" {
    var fixture = try TestTable.init();
    defer fixture.deinit();
    const table = fixture.table();
    const wanted = try TestTable.entry();
    try fixture.replace(" \t");
    try std.testing.expect(try table.find(text(&wanted.name), text(&wanted.target)) == null);
    try fixture.replace("not-a-valid-entry\n");
    const invalid: c_int = @intCast(@backingInt(std.os.linux.E.INVAL));
    try std.testing.expectEqual(-invalid, hv_fstab_edit(&fixture.path, .add, &wanted, null));
    const unchanged = try fixture.read();
    defer std.testing.allocator.free(unchanged);
    try std.testing.expectEqualStrings("not-a-valid-entry\n", unchanged);

    const link = try std.testing.allocator.printSentinel("{s}.link", .{fixture.path}, 0);
    defer std.testing.allocator.free(link);
    const lock = try std.testing.allocator.printSentinel("{s}.hivedenz.lock", .{link}, 0);
    defer std.testing.allocator.free(lock);
    try std.testing.expectEqual(@as(c_int, 0), TestTable.symlink(&fixture.path, link));
    defer _ = TestTable.unlink(link);
    defer _ = TestTable.unlink(lock);
    const loop: c_int = @intCast(@backingInt(std.os.linux.E.LOOP));
    try std.testing.expectEqual(-loop, hv_fstab_edit(link, .add, &wanted, null));

    try fixture.replace("# no final newline");
    try table.add(&wanted);
    const added = try fixture.read();
    defer std.testing.allocator.free(added);
    try std.testing.expect(std.mem.startsWith(u8, added, "# no final newline\n/dev/sdb"));
}

test "malformed rows and NUL bytes cannot be hidden by later valid entries" {
    var fixture = try TestTable.init();
    defer fixture.deinit();
    const wanted = try TestTable.entry();
    const invalid: c_int = @intCast(@backingInt(std.os.linux.E.INVAL));
    const cases = [_][]const u8{
        "invalid\n/dev/root / ext4 defaults 0 1\n",
        "# comment\n\x00/dev/root / ext4 defaults 0 1\n",
    };
    for (cases) |content| {
        try fixture.replace(content);
        try std.testing.expectEqual(-invalid, hv_fstab_edit(&fixture.path, .add, &wanted, null));
        const after = try fixture.read();
        defer std.testing.allocator.free(after);
        try std.testing.expectEqualStrings(content, after);
    }
}

test "duplicate managed entries are rejected without rewriting the file" {
    var fixture = try TestTable.init();
    defer fixture.deinit();
    const table = fixture.table();
    const wanted = try TestTable.entry();
    try fixture.replace("# retained\n");
    try table.add(&wanted);
    const single = try fixture.read();
    defer std.testing.allocator.free(single);
    const duplicate = try std.testing.allocator.print("{s}{s}", .{ single, single });
    defer std.testing.allocator.free(duplicate);
    try fixture.replace(duplicate);
    try std.testing.expectError(error.Conflict, table.add(&wanted));
    const after = try fixture.read();
    defer std.testing.allocator.free(after);
    try std.testing.expectEqualStrings(duplicate, after);
}
