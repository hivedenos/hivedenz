const std = @import("std");

// These bounds and the extern layout match fstab.c.
const max_branches = 16;
const max_branch_path = 240;
const dependency_prefix = ",x-systemd.requires-mounts-for=";

pub const Entry = extern struct {
    name: [65]u8 = @splat(0),
    source: [max_branches * (max_branch_path + "=RW:".len)]u8 = @splat(0),
    target: [4096]u8 = @splat(0),
    fs_type: [65]u8 = @splat(0),
    read_only: c_int = 0,
    subvolume_id: u64 = 0,
    create_policy: [32]u8 = @splat(0),
    dependencies: [max_branches * (dependency_prefix.len + max_branch_path) + 1]u8 = @splat(0),

    pub fn equivalent(self: *const Entry, other: *const Entry) bool {
        return hv_fstab_entry_equivalent(self, other) != 0;
    }
};

pub const ExternalMount = extern struct {
    source: [4096]u8,
    fs_type: [65]u8,
    data: [4096]u8,
    flags: u32,

    pub fn revision(self: *const ExternalMount) [64]u8 {
        const Sha256 = std.crypto.hash.sha2.Sha256;
        var hash = Sha256.init(.{});
        hash.update(text(&self.source));
        hash.update("\x00");
        hash.update(text(&self.fs_type));
        hash.update("\x00");
        hash.update(text(&self.data));
        hash.update(std.mem.asBytes(&self.flags));
        return std.fmt.bytesToHex(hash.finalResult(), .lower);
    }
};

extern fn hv_fstab_read_external(path: [*:0]const u8, target: [*:0]const u8, result: *ExternalMount) c_int;

const Operation = enum(c_int) { lookup, add, remove, has_source, has_boot_mount };

extern fn hv_fstab_entry_equivalent(self: *const Entry, other: *const Entry) c_int;
extern fn hv_fstab_mergerfs_entry_valid(entry: *const Entry) c_int;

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

    /// Recognizes a unique, independently configured boot mount for the live block source.
    /// The caller must obtain the target, source and filesystem from a verified live mount.
    pub fn hasBootMount(
        self: Table,
        target: []const u8,
        source: []const u8,
        fs_type: []const u8,
    ) !bool {
        var key: Entry = .{};
        try copy(&key.target, target);
        try copy(&key.source, source);
        try copy(&key.fs_type, fs_type);
        var result: Entry = .{};
        try check(hv_fstab_edit(self.path, .has_boot_mount, &key, &result));
        return result.source[0] != 0;
    }

    pub fn readExternal(self: Table, target: [:0]const u8, result: *ExternalMount) !void {
        const rc = hv_fstab_read_external(self.path, target, result);
        if (rc == 0) return;
        return switch (@as(std.os.linux.E, @fromBackingInt(@intCast(-rc)))) {
            .NOENT => error.FileNotFound,
            .NODEV => error.DeviceNotFound,
            .EXIST => error.Conflict,
            .OPNOTSUPP, .NAMETOOLONG => error.UnsupportedFilesystem,
            else => error.FstabIoFailure,
        };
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
    create_policy: ?[]const u8 = null,
    branch_mounts: []const []const u8 = &.{},
}) !Entry {
    var entry: Entry = .{
        .read_only = @intFromBool(options.read_only),
        .subvolume_id = options.subvolume_id orelse 0,
    };
    try copy(&entry.name, options.name);
    try copy(&entry.source, options.source);
    try copy(&entry.target, options.target);
    try copy(&entry.fs_type, options.fs_type);
    if (!std.mem.eql(u8, options.fs_type, "mergerfs")) {
        if (options.create_policy != null or options.branch_mounts.len != 0)
            return error.InvalidName;
        return entry;
    }
    if (options.create_policy) |policy| {
        if (policy.len == 0) return error.InvalidName;
        try copy(&entry.create_policy, policy);
    }
    if (options.branch_mounts.len > max_branches) return error.NoSpaceLeft;
    var used: usize = 0;
    for (options.branch_mounts, 0..) |mount, index| {
        if (mount.len > max_branch_path) return error.NoSpaceLeft;
        if (std.mem.indexOfAny(u8, mount, ",\x00") != null) return error.InvalidName;
        for (options.branch_mounts[0..index]) |previous| {
            if (std.mem.eql(u8, mount, previous)) break;
        } else {
            @memcpy(entry.dependencies[used..][0..dependency_prefix.len], dependency_prefix);
            used += dependency_prefix.len;
            @memcpy(entry.dependencies[used..][0..mount.len], mount);
            used += mount.len;
        }
    }
    if (hv_fstab_mergerfs_entry_valid(&entry) == 0) return error.InvalidName;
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

test "external mounts read one exact fstab entry without editing it" {
    var fixture = try TestTable.init();
    defer fixture.deinit();
    const original = "/dev/example /mnt/My\\040Disk ext4 ro,nodev,noauto,nofail,errors=remount-ro 0 2\n";
    try fixture.replace(original);
    var result: ExternalMount = undefined;
    try fixture.table().readExternal("/mnt/My Disk", &result);
    try std.testing.expectEqualStrings("/dev/example", std.mem.sliceTo(&result.source, 0));
    try std.testing.expectEqualStrings("ext4", std.mem.sliceTo(&result.fs_type, 0));
    try std.testing.expectEqualStrings("errors=remount-ro", std.mem.sliceTo(&result.data, 0));
    const ms = std.os.linux.MS;
    try std.testing.expectEqual(@as(u32, ms.RDONLY | ms.NODEV), result.flags);
    try std.testing.expectError(error.FileNotFound, fixture.table().readExternal("/mnt/My", &result));
    const retained = try fixture.read();
    defer std.testing.allocator.free(retained);
    try std.testing.expectEqualStrings(original, retained);

    const revision = result.revision();
    try fixture.replace("/dev/example /mnt/My\\040Disk ext4 rw,nodev,errors=remount-ro 0 2\n");
    try fixture.table().readExternal("/mnt/My Disk", &result);
    try std.testing.expect(!std.mem.eql(u8, &revision, &result.revision()));
    try fixture.replace(original ++ "/dev/other /mnt/My\\040Disk ext4 defaults 0 0\n");
    try std.testing.expectError(error.Conflict, fixture.table().readExternal("/mnt/My Disk", &result));
}

test "external mounts reject fstab operations other than plain block mounts" {
    var fixture = try TestTable.init();
    defer fixture.deinit();
    var result: ExternalMount = undefined;
    for ([_][]const u8{
        "/dev/example /mnt/data ext4 bind 0 0\n",
        "/dev/example /mnt/data ext4 rshared 0 0\n",
        "/dev/example /mnt/data ext4 remount 0 0\n",
        "/dev/example /mnt/data ext4 loop 0 0\n",
        "/dev/example /mnt/data ext4 x-hivedenz.name=data 0 0\n",
        "server:/data /mnt/data nfs defaults 0 0\n",
        "/image /mnt/data ext4 defaults 0 0\n",
    }) |line| {
        try fixture.replace(line);
        try std.testing.expectError(error.UnsupportedFilesystem, fixture.table().readExternal("/mnt/data", &result));
    }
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

test "persistent mergerfs rows round-trip escaped targets and ordered literal branches" {
    var fixture = try TestTable.init();
    defer fixture.deinit();
    const table = fixture.table();
    const original = "# retain this comment\nUUID=keep /mnt/keep ext4 defaults 0 2\n";
    try fixture.replace(original);

    const wanted = try createEntry(.{
        .name = "pool",
        .source = "/srv/disk.one/data=RW:/srv/disk-two/Data=RO:/srv/disk-two/other=NC",
        .target = "/mnt/My Disk\\archive/pool",
        .fs_type = "mergerfs",
        .read_only = false,
        .create_policy = "mfs",
        .branch_mounts = &.{ "/srv/disk.one", "/srv/disk-two", "/srv/disk-two" },
    });
    try table.add(&wanted);
    const added = try fixture.read();
    defer std.testing.allocator.free(added);
    try std.testing.expectEqualStrings(original ++
        "/srv/disk.one/data=RW:/srv/disk-two/Data=RO:/srv/disk-two/other=NC " ++
        "/mnt/My\\040Disk\\134archive/pool mergerfs " ++
        "rw,nodev,nosuid,noexec,nofail,category.create=mfs," ++
        "x-systemd.requires-mounts-for=/srv/disk.one," ++
        "x-systemd.requires-mounts-for=/srv/disk-two,x-hivedenz.name=pool 0 0\n", added);

    const loaded = (try table.find("pool", text(&wanted.target))) orelse return error.EntryNotFound;
    try std.testing.expect(wanted.equivalent(&loaded));
    try table.add(&loaded);
    try std.testing.expect(!try table.hasManagedSource(text(&wanted.source)));

    var stale = wanted;
    try copy(&stale.create_policy, "ff");
    try std.testing.expect(!wanted.equivalent(&stale));
    try std.testing.expectError(error.Conflict, table.add(&stale));
    stale = wanted;
    try copy(&stale.dependencies, dependency_prefix ++ "/srv/disk.one");
    try std.testing.expect(!wanted.equivalent(&stale));
    try std.testing.expectError(error.Conflict, table.remove(&stale));
    const retained = try fixture.read();
    defer std.testing.allocator.free(retained);
    try std.testing.expectEqualStrings(added, retained);

    try table.remove(&loaded);
    const removed = try fixture.read();
    defer std.testing.allocator.free(removed);
    try std.testing.expectEqualStrings(original, removed);
}

test "persistent mergerfs rows handle the full branch and systemd dependency bounds" {
    var fixture = try TestTable.init();
    defer fixture.deinit();
    const table = fixture.table();
    var mounts: [max_branches][]const u8 = undefined;
    var paths: [max_branches][max_branch_path]u8 = undefined;
    var source: [max_branches * (max_branch_path + "=NC:".len) - 1]u8 = undefined;
    var offset: usize = 0;
    for (&paths, &mounts, 0..) |*path, *mount, index| {
        @memset(path, 'a' + @as(u8, @intCast(index)));
        path[0] = '/';
        mount.* = path;
        if (index != 0) {
            source[offset] = ':';
            offset += 1;
        }
        @memcpy(source[offset..][0..path.len], path);
        offset += path.len;
        @memcpy(source[offset..][0..3], "=NC");
        offset += 3;
    }
    const wanted = try createEntry(.{
        .name = "pool",
        .source = source[0..offset],
        .target = "/mnt/pool",
        .fs_type = "mergerfs",
        .read_only = true,
        .branch_mounts = &mounts,
    });
    try table.add(&wanted);
    const loaded = (try table.find("pool", "/mnt/pool")) orelse return error.EntryNotFound;
    try std.testing.expectEqualStrings(&source, text(&loaded.source));
    try std.testing.expect(wanted.equivalent(&loaded));
    const persisted = try fixture.read();
    defer std.testing.allocator.free(persisted);
    try std.testing.expect(std.mem.indexOf(u8, persisted, "category.create=") == null);
    try std.testing.expect(std.mem.endsWith(
        u8,
        persisted,
        dependency_prefix ++ "/" ++ @as([max_branch_path - 1]u8, @splat('p')) ++
            ",x-hivedenz.name=pool 0 0\n",
    ));
    try table.remove(&loaded);
    try std.testing.expect(try table.find("pool", "/mnt/pool") == null);
}

test "persistent mergerfs rejects nonliteral paths and unrecognized branch syntax" {
    const bad_sources = [_][]const u8{
        "/srv/../data=RW",             "/srv//data=RW",           "/srv/data/=RW",    "/=RW",         "srv/data=RW",
        "/srv/data space=RW",          "/srv/data*=RW",           "/srv/data=RW,10G", "/srv/data=rw", "/srv/data=RW:",
        "/srv/data=RW::/srv/other=RO", "/srv/data=RW:/srv/other",
        "/a=RW:/b=RW:/c=RW:/d=RW:/e=RW:/f=RW:/g=RW:/h=RW:/i=RW:" ++
            "/j=RW:/k=RW:/l=RW:/m=RW:/n=RW:/o=RW:/p=RW:/q=RW",
    };
    for (bad_sources) |source| {
        try std.testing.expectError(error.InvalidName, createEntry(.{
            .name = "pool",
            .source = source,
            .target = "/mnt/pool",
            .fs_type = "mergerfs",
            .read_only = true,
        }));
    }
    const bad_mounts = [_][]const u8{
        "/srv/.", "/srv/%n", "/srv/a,b", "/srv/a\\b", "/srv/\x00data",
    };
    for (bad_mounts) |mount| {
        try std.testing.expectError(error.InvalidName, createEntry(.{
            .name = "pool",
            .source = "/srv/data=RW",
            .target = "/mnt/pool",
            .fs_type = "mergerfs",
            .read_only = true,
            .branch_mounts = &.{mount},
        }));
    }
}

test "persistent mergerfs refuses to adopt a row with disk-check fields" {
    var fixture = try TestTable.init();
    defer fixture.deinit();
    try fixture.replace("/srv/branch=RW /mnt/pool mergerfs " ++
        "ro,nodev,nosuid,noexec,relatime,nofail,x-hivedenz.name=pool 0 2\n");
    try std.testing.expectError(error.Conflict, fixture.table().find("pool", "/mnt/pool"));
}

test "persistent mergerfs does not accept a missing or non-block boot source by name alone" {
    var fixture = try TestTable.init();
    defer fixture.deinit();
    try fixture.replace(
        "/dev/null /srv/not-block ext4 defaults 0 2\n" ++
            "/dev/hivedenz-no-such-device /srv/missing ext4 defaults 0 2\n" ++
            "/srv/elsewhere /srv/bind none bind 0 0\n" ++
            "UUID=hivedenz-no-such-device /srv/unresolved ext4 defaults 0 2\n",
    );
    const table = fixture.table();
    try std.testing.expect(!try table.hasBootMount("/srv/not-block", "/dev/null", "ext4"));
    try std.testing.expect(!try table.hasBootMount(
        "/srv/missing",
        "/dev/hivedenz-no-such-device",
        "ext4",
    ));
    try std.testing.expect(!try table.hasBootMount("/srv/bind", "/srv/elsewhere", "ext4"));
    try std.testing.expect(!try table.hasBootMount("/srv/unresolved", "/dev/null", "ext4"));
    try std.testing.expect(!try table.hasBootMount("/srv/unlisted", "/dev/null", "ext4"));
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
