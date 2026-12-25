const std = @import("std");
const Config = @import("config.zig").Config;
const MergerfsBranch = @import("config.zig").MergerfsBranch;
const docker = @import("features/docker/types.zig");
const storage_types = @import("features/storage/types.zig");
const snapraid = @import("features/storage/snapraid/types.zig");
const filesystems = @import("platform/linux/storage/filesystem.zig");

pub const default_compose_root: [:0]const u8 = "/var/lib/hivedenz/compose";

pub const DiscoveredConfig = struct {
    arena: std.heap.ArenaAllocator,
    config: Config,

    pub fn deinit(self: *DiscoveredConfig) void {
        self.arena.deinit();
    }
};

pub fn discover(allocator: std.mem.Allocator, io: std.Io, base: Config) !DiscoveredConfig {
    var arena = std.heap.ArenaAllocator.init(allocator);
    errdefer arena.deinit();
    const a = arena.allocator();

    var cfg = base;

    // 1. Auto-discover Docker socket if not explicitly configured.
    if (cfg.docker == null) {
        if (findDockerSocket(io)) |sock| {
            std.log.info("Auto-discovered Docker socket at {s}", .{sock});
            cfg.docker = .{
                .socket_path = sock,
                .compose_root = default_compose_root,
            };
        }
    } else if (cfg.docker) |*d| {
        if (d.compose_root == null) {
            d.compose_root = default_compose_root;
        }
    }

    // 2. Auto-discover mergerfs executable if not explicitly configured.
    if (cfg.mergerfs_executable == null) {
        if (findMergerfsExecutable(io)) |exe| {
            std.log.info("Auto-discovered mergerfs at {s}", .{exe});
            cfg.mergerfs_executable = exe;
        }
    }

    // 3. Auto-discover allowed filesystems if not explicitly configured.
    if (cfg.allowed_filesystems.len == 0) {
        cfg.allowed_filesystems = try discoverAllowedFilesystems(a, io, cfg.mergerfs_executable != null);
    }

    // 4. Auto-discover mergerfs branches from mounted physical filesystems if none configured.
    if (cfg.mergerfs_branches.len == 0 and cfg.mergerfs_executable != null) {
        cfg.mergerfs_branches = discoverMergerfsBranches(a, io, cfg.mount_root) catch &.{};
    }

    // 5. Auto-discover SnapRAID slots from /etc/snapraid/*.conf if none configured,
    //    or auto-provision a default slot when snapraidd is installed.
    if (cfg.snapraid_slots.len == 0) {
        cfg.snapraid_slots = discoverSnapraidSlots(a, io) catch &.{};
    }

    // 6. Auto-discover SnapRAID targets from configured/discovered slot config files.
    if (cfg.snapraid_targets.len == 0 and cfg.snapraid_slots.len > 0) {
        cfg.snapraid_targets = discoverSnapraidTargets(a, io, cfg.snapraid_slots) catch &.{};
    }

    return .{
        .arena = arena,
        .config = cfg,
    };
}

fn findDockerSocket(io: std.Io) ?[:0]const u8 {
    const candidates = [_][:0]const u8{
        "/var/run/docker.sock",
        "/run/docker.sock",
    };
    for (candidates) |path| {
        if (std.Io.Dir.cwd().access(io, path, .{})) |_| {
            return path;
        } else |_| {}
    }
    return null;
}

fn findMergerfsExecutable(io: std.Io) ?[:0]const u8 {
    const candidates = [_][:0]const u8{
        "/usr/bin/mergerfs",
        "/bin/mergerfs",
        "/usr/local/bin/mergerfs",
    };
    for (candidates) |path| {
        if (std.Io.Dir.cwd().access(io, path, .{})) |_| {
            return path;
        } else |_| {}
    }
    return null;
}

fn discoverAllowedFilesystems(
    a: std.mem.Allocator,
    io: std.Io,
    has_mergerfs_exe: bool,
) ![]const []const u8 {
    var list: std.ArrayList([]const u8) = .empty;
    const supported = [_][]const u8{ "ext4", "xfs", "btrfs" };

    if (filesystems.list(a, io)) |*fs_list_val| {
        var fs_list = fs_list_val.*;
        defer fs_list.deinit(a);
        for (fs_list.items) |item| {
            for (supported) |name| {
                if (std.mem.eql(u8, item.name, name)) {
                    try list.append(a, try a.dupe(u8, name));
                    break;
                }
            }
        }
    } else |_| {}

    if (list.items.len == 0) {
        try list.append(a, "ext4");
    }

    if (has_mergerfs_exe) {
        if (std.Io.Dir.cwd().access(io, "/dev/fuse", .{})) |_| {
            try list.append(a, "mergerfs");
        } else |_| {}
    }

    return list.toOwnedSlice(a);
}

fn discoverMergerfsBranches(
    a: std.mem.Allocator,
    io: std.Io,
    mount_root: []const u8,
) ![]const MergerfsBranch {
    const mountinfo = std.Io.Dir.cwd().readFileAlloc(io, "/proc/self/mountinfo", a, .limited(1024 * 1024)) catch return &.{};
    const fstab_bytes = std.Io.Dir.cwd().readFileAlloc(io, "/etc/fstab", a, .limited(256 * 1024)) catch "";

    return parseMergerfsBranches(a, mountinfo, fstab_bytes, mount_root);
}

pub fn parseMergerfsBranches(
    a: std.mem.Allocator,
    mountinfo: []const u8,
    fstab_bytes: []const u8,
    mount_root: []const u8,
) ![]const MergerfsBranch {
    var branches: std.ArrayList(MergerfsBranch) = .empty;
    var lines = std.mem.tokenizeScalar(u8, mountinfo, '\n');

    while (lines.next()) |line| {
        if (branches.items.len >= 64) break;
        // Format: id parent major:minor root mountpoint opts ... - fstype source superopts
        const sep = std.mem.indexOf(u8, line, " - ") orelse continue;
        const left = line[0..sep];
        const right = line[sep + 3 ..];

        var left_fields = std.mem.tokenizeScalar(u8, left, ' ');
        _ = left_fields.next() orelse continue; // id
        _ = left_fields.next() orelse continue; // parent
        _ = left_fields.next() orelse continue; // major:minor
        _ = left_fields.next() orelse continue; // root
        const raw_mp = left_fields.next() orelse continue; // mountpoint

        var right_fields = std.mem.tokenizeScalar(u8, right, ' ');
        const fstype = right_fields.next() orelse continue;

        if (!std.mem.eql(u8, fstype, "ext4") and
            !std.mem.eql(u8, fstype, "xfs") and
            !std.mem.eql(u8, fstype, "btrfs"))
        {
            continue;
        }

        if (!isCandidateBranchPath(raw_mp, mount_root)) continue;
        storage_types.validateMergerfsPath(raw_mp) catch continue;

        var duplicate = false;
        for (branches.items) |existing| {
            if (std.mem.eql(u8, existing.path, raw_mp)) {
                duplicate = true;
                break;
            }
        }
        if (duplicate) continue;

        const mp_z = try a.dupeSentinel(u8, raw_mp, 0);
        const id = try makeBranchId(a, raw_mp, branches.items);
        const boot_stable = fstabHasMountpoint(fstab_bytes, raw_mp);

        try branches.append(a, .{
            .id = id,
            .path = mp_z,
            .mountpoint = mp_z,
            .boot_stable = boot_stable,
        });
    }

    return branches.toOwnedSlice(a);
}

fn isCandidateBranchPath(path: []const u8, mount_root: []const u8) bool {
    if (path.len <= 1 or path[0] != '/') return false;
    if (std.mem.eql(u8, path, mount_root) or storage_types.pathWithin(path, mount_root)) return false;
    const excluded_prefixes = [_][]const u8{
        "/boot",
        "/proc",
        "/sys",
        "/dev",
        "/run",
        "/tmp",
        "/var",
        "/usr",
        "/etc",
        "/home",
        "/root",
        "/snap",
    };
    for (excluded_prefixes) |prefix| {
        if (std.mem.eql(u8, path, prefix) or storage_types.pathWithin(path, prefix)) return false;
    }
    return true;
}

fn makeBranchId(a: std.mem.Allocator, path: []const u8, existing: []const MergerfsBranch) ![]const u8 {
    const base = std.fs.path.basename(path);
    var buf: [64]u8 = undefined;
    var len: usize = 0;
    for (base) |c| {
        if (len >= 48) break;
        if (std.ascii.isAlphanumeric(c) or c == '-' or c == '_') {
            buf[len] = std.ascii.toLower(c);
            len += 1;
        } else {
            buf[len] = '-';
            len += 1;
        }
    }
    if (len == 0) {
        @memcpy(buf[0..6], "branch");
        len = 6;
    }
    // Ensure starts with alphanumeric for validateName
    if (!std.ascii.isAlphanumeric(buf[0])) {
        buf[0] = 'b';
    }
    const stem = buf[0..len];

    var candidate: []const u8 = try a.dupe(u8, stem);
    var suffix: usize = 2;
    while (true) {
        var taken = false;
        for (existing) |b| {
            if (std.mem.eql(u8, b.id, candidate)) {
                taken = true;
                break;
            }
        }
        if (!taken) {
            storage_types.validateName(candidate) catch return try std.fmt.allocPrint(a, "branch-{d}", .{existing.len + 1});
            return candidate;
        }
        candidate = try std.fmt.allocPrint(a, "{s}-{d}", .{ stem, suffix });
        suffix += 1;
    }
}

fn fstabHasMountpoint(fstab_bytes: []const u8, mountpoint: []const u8) bool {
    var lines = std.mem.tokenizeScalar(u8, fstab_bytes, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0 or line[0] == '#') continue;
        var fields = std.mem.tokenizeAny(u8, line, " \t");
        const spec = fields.next() orelse continue;
        const mp = fields.next() orelse continue;
        if (std.mem.startsWith(u8, spec, "/dev/loop")) continue;
        if (std.mem.eql(u8, mp, mountpoint)) return true;
    }
    return false;
}

fn findSnapraiddExecutable(io: std.Io) ?[:0]const u8 {
    const candidates = [_][:0]const u8{
        "/usr/bin/snapraidd",
        "/bin/snapraidd",
        "/usr/local/bin/snapraidd",
    };
    for (candidates) |path| {
        if (std.Io.Dir.cwd().access(io, path, .{})) |_| {
            return path;
        } else |_| {}
    }
    return null;
}

const snapraidd_unit_template = @embedFile("../packaging/snapraidd@.service");

fn extractNetAuthCredential(output: []const u8) ?[]const u8 {
    var lines = std.mem.splitScalar(u8, output, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (std.mem.startsWith(u8, line, "net_auth_credential")) {
            return line;
        }
    }
    return null;
}

fn renderSnapraiddConfig(a: std.mem.Allocator, port: u16, credential_line: []const u8) ![]const u8 {
    return std.fmt.allocPrint(a,
        \\sys_log_retention_days = 120
        \\net_enabled = 1
        \\net_port = 127.0.0.1:{d}
        \\net_security_headers = 1
        \\net_allowed_origin = self
        \\net_config_full_access = 0
        \\{s}
        \\maintenance_schedule =
        \\sync_threshold_deletes = 50
        \\sync_threshold_updates = 100
        \\
    , .{ port, credential_line });
}

fn ensurePrivateFile(io: std.Io, path: [:0]const u8, contents: []const u8) !void {
    const file = std.Io.Dir.cwd().createFile(io, path, .{
        .exclusive = true,
        .permissions = .fromMode(0o600),
    }) catch |err| switch (err) {
        error.PathAlreadyExists => return,
        else => return err,
    };
    defer file.close(io);
    try file.writeStreamingAll(io, contents);
}

fn ensureSnapraiddUnit(a: std.mem.Allocator, io: std.Io) void {
    const unit_paths = [_][:0]const u8{
        "/usr/lib/systemd/system/snapraidd@.service",
        "/etc/systemd/system/snapraidd@.service",
    };
    for (unit_paths) |path| {
        if (std.Io.Dir.cwd().access(io, path, .{})) |_| return else |_| {}
    }
    std.Io.Dir.cwd().createDirPath(io, "/etc/systemd/system") catch return;
    const file = std.Io.Dir.cwd().createFile(io, "/etc/systemd/system/snapraidd@.service", .{
        .exclusive = true,
        .permissions = .fromMode(0o644),
    }) catch return;
    defer file.close(io);
    file.writeStreamingAll(io, snapraidd_unit_template) catch return;
    _ = std.process.run(a, io, .{
        .argv = &.{ "systemctl", "daemon-reload" },
        .stdout_limit = .limited(1024),
        .stderr_limit = .limited(4096),
    }) catch {};
}

fn provisionDefaultSnapraidSlot(a: std.mem.Allocator, io: std.Io) ![]const snapraid.Slot {
    const exe = findSnapraiddExecutable(io) orelse return &.{};
    try std.Io.Dir.cwd().createDirPath(io, "/etc/snapraid");
    try std.Io.Dir.cwd().createDirPath(io, "/etc/snapraidd");
    try std.Io.Dir.cwd().createDirPath(io, "/etc/hivedenz");

    const auth_path: [:0]const u8 = "/etc/hivedenz/default.auth";
    if (std.Io.Dir.cwd().access(io, auth_path, .{})) |_| {} else |_| {
        var raw: [16]u8 = undefined;
        try io.randomSecure(&raw);
        const hex = std.fmt.bytesToHex(raw, .lower);
        const auth_line = try std.fmt.allocPrint(a, "hivedenz:{s}\n", .{hex});
        try ensurePrivateFile(io, auth_path, auth_line);
    }

    const daemon_conf_path: [:0]const u8 = "/etc/snapraidd/default.conf";
    if (std.Io.Dir.cwd().access(io, daemon_conf_path, .{})) |_| {} else |_| {
        var auth_buf: [256]u8 = undefined;
        const auth_raw = try std.Io.Dir.cwd().readFile(io, auth_path, &auth_buf);
        const credentials = std.mem.trim(u8, auth_raw, " \t\r\n");
        const gen = try std.process.run(a, io, .{
            .argv = &.{ exe, "-g", credentials },
            .stdout_limit = .limited(4096),
            .stderr_limit = .limited(4096),
        });
        if (gen.term != .exited or gen.term.exited != 0) return error.SnapraiddProvisionFailed;
        const cred_line = extractNetAuthCredential(gen.stdout) orelse return error.SnapraiddProvisionFailed;
        const conf_body = try renderSnapraiddConfig(a, 7627, cred_line);
        try ensurePrivateFile(io, daemon_conf_path, conf_body);
    }

    ensureSnapraiddUnit(a, io);
    std.log.info("Auto-provisioned default SnapRAID daemon slot 'default' on 127.0.0.1:7627", .{});

    const slots = try a.alloc(snapraid.Slot, 1);
    slots[0] = .{
        .id = "default",
        .config_path = "/etc/snapraid/default.conf",
        .origin = "http://127.0.0.1:7627",
        .credentials_file = auth_path,
        .unit = "snapraidd@default.service",
        .allow_management = true,
        .allow_jobs = true,
        .allow_settings = true,
        .allow_recovery = false,
    };
    return slots;
}

fn discoverSnapraidSlots(a: std.mem.Allocator, io: std.Io) ![]const snapraid.Slot {
    var slots: std.ArrayList(snapraid.Slot) = .empty;
    var maybe_dir: ?std.Io.Dir = std.Io.Dir.openDirAbsolute(io, "/etc/snapraid", .{ .iterate = true }) catch null;
    if (maybe_dir) |*dir| {
        defer dir.close(io);
        var it = dir.iterate();
        while (try it.next(io)) |entry| {
            if (slots.items.len >= 16) break;
            if (entry.kind != .file) continue;
            if (!std.mem.endsWith(u8, entry.name, ".conf")) continue;
            const stem = entry.name[0 .. entry.name.len - ".conf".len];
            if (stem.len == 0) continue;
            storage_types.validateName(stem) catch continue;

            const conf_path = try a.printSentinel("/etc/snapraid/{s}", .{entry.name}, 0);
            const unit_name = try a.printSentinel("snapraidd@{s}.service", .{stem}, 0);
            const auth_path_candidate = try a.printSentinel("/etc/hivedenz/{s}.auth", .{stem}, 0);
            const creds_file: ?[:0]const u8 = if (std.Io.Dir.cwd().access(io, auth_path_candidate, .{})) |_|
                auth_path_candidate
            else |_|
                null;

            const port: u16 = 7627 + @as(u16, @intCast(slots.items.len));
            const origin = try std.fmt.allocPrint(a, "http://127.0.0.1:{d}", .{port});

            try slots.append(a, .{
                .id = try a.dupe(u8, stem),
                .config_path = conf_path,
                .origin = origin,
                .credentials_file = creds_file,
                .unit = unit_name,
                .allow_management = true,
                .allow_jobs = true,
                .allow_settings = true,
                .allow_recovery = false,
            });
        }
    }
    if (slots.items.len > 0) return slots.toOwnedSlice(a);
    return provisionDefaultSnapraidSlot(a, io) catch |err| {
        std.log.warn("Failed to auto-provision default SnapRAID slot: {s}", .{@errorName(err)});
        return &.{};
    };
}


const MountEntry = struct {
    major_minor: []const u8,
    mountpoint: []const u8,
    source: []const u8,
};

const RoleKind = enum { data, parity, content };

const DiscoveredRole = struct {
    kind: RoleKind,
    path: []const u8,
};

pub const DeviceIdentity = struct {
    disk_id: []const u8,
    uuid: []const u8,
};

fn discoverSnapraidTargets(
    a: std.mem.Allocator,
    io: std.Io,
    slots: []const snapraid.Slot,
) ![]const snapraid.Target {
    var conf_list: std.ArrayList([]const u8) = .empty;
    for (slots) |slot| {
        const bytes = std.Io.Dir.cwd().readFileAlloc(io, slot.config_path, a, .limited(1024 * 1024)) catch continue;
        try conf_list.append(a, bytes);
    }
    if (conf_list.items.len == 0) return &.{};

    const mountinfo = std.Io.Dir.cwd().readFileAlloc(io, "/proc/self/mountinfo", a, .limited(1024 * 1024)) catch return &.{};

    const HostResolver = struct {
        io: std.Io,
        pub fn resolve(self: @This(), alloc: std.mem.Allocator, entry: MountEntry) ?DeviceIdentity {
            const dev_name = std.fs.path.basename(entry.source);
            const uuid = findUuidByDevName(alloc, self.io, dev_name) orelse return null;
            const disk_id = findDiskIdByMajorMinor(alloc, self.io, entry.major_minor) orelse return null;
            return .{ .disk_id = disk_id, .uuid = uuid };
        }
    };

    return parseSnapraidTargets(a, conf_list.items, mountinfo, HostResolver{ .io = io });
}

pub fn parseSnapraidTargets(
    a: std.mem.Allocator,
    configs: []const []const u8,
    mountinfo: []const u8,
    resolver: anytype,
) ![]const snapraid.Target {
    var mounts: std.ArrayList(MountEntry) = .empty;
    var mi_lines = std.mem.tokenizeScalar(u8, mountinfo, '\n');
    while (mi_lines.next()) |line| {
        const sep = std.mem.indexOf(u8, line, " - ") orelse continue;
        const left = line[0..sep];
        const right = line[sep + 3 ..];

        var left_fields = std.mem.tokenizeScalar(u8, left, ' ');
        _ = left_fields.next() orelse continue; // id
        _ = left_fields.next() orelse continue; // parent
        const maj_min = left_fields.next() orelse continue;
        _ = left_fields.next() orelse continue; // root
        const mp = left_fields.next() orelse continue;

        var right_fields = std.mem.tokenizeScalar(u8, right, ' ');
        const fstype = right_fields.next() orelse continue;
        const source = right_fields.next() orelse continue;

        if (!std.mem.eql(u8, fstype, "ext4") and
            !std.mem.eql(u8, fstype, "xfs") and
            !std.mem.eql(u8, fstype, "btrfs")) continue;
        if (mp.len <= 1 or !std.mem.startsWith(u8, source, "/dev/")) continue;

        try mounts.append(a, .{
            .major_minor = maj_min,
            .mountpoint = mp,
            .source = source,
        });
    }

    var roles: std.ArrayList(DiscoveredRole) = .empty;
    for (configs) |conf| {
        var lines = std.mem.tokenizeScalar(u8, conf, '\n');
        while (lines.next()) |raw_line| {
            const line = std.mem.trim(u8, raw_line, " \t\r");
            if (line.len == 0 or line[0] == '#') continue;
            var fields = std.mem.tokenizeAny(u8, line, " \t");
            const key = fields.next() orelse continue;

            if (std.mem.eql(u8, key, "data") or std.mem.eql(u8, key, "disk")) {
                _ = fields.next() orelse continue; // logical disk name
                const rest = std.mem.trim(u8, fields.rest(), " \t");
                if (rest.len == 0) continue;
                const clean = std.mem.trimEnd(u8, rest, "/");
                if (clean.len > 0) try roles.append(a, .{ .kind = .data, .path = clean });
            } else if (std.mem.eql(u8, key, "content")) {
                const rest = std.mem.trim(u8, fields.rest(), " \t");
                if (rest.len > 0) try roles.append(a, .{ .kind = .content, .path = rest });
            } else if (isParityDirective(key)) {
                const rest = std.mem.trim(u8, fields.rest(), " \t");
                var splits = std.mem.tokenizeScalar(u8, rest, ',');
                while (splits.next()) |split_path| {
                    const p = std.mem.trim(u8, split_path, " \t");
                    if (p.len > 0) try roles.append(a, .{ .kind = .parity, .path = p });
                }
            }
        }
    }

    const Group = struct {
        mount: MountEntry,
        data: ?[:0]const u8 = null,
        parity: ?[:0]const u8 = null,
        content: ?[:0]const u8 = null,
    };

    var groups: std.ArrayList(Group) = .empty;
    for (roles.items) |role| {
        // Find longest matching mountpoint containing role.path.
        var best: ?MountEntry = null;
        for (mounts.items) |m| {
            if (!storage_types.pathWithin(role.path, m.mountpoint)) continue;
            if (best == null or m.mountpoint.len > best.?.mountpoint.len) {
                best = m;
            }
        }
        const m = best orelse continue;

        var group_idx: ?usize = null;
        for (groups.items, 0..) |g, idx| {
            if (std.mem.eql(u8, g.mount.mountpoint, m.mountpoint)) {
                group_idx = idx;
                break;
            }
        }
        if (group_idx == null) {
            try groups.append(a, .{ .mount = m });
            group_idx = groups.items.len - 1;
        }
        const g = &groups.items[group_idx.?];
        const path_z = try a.dupeSentinel(u8, role.path, 0);
        switch (role.kind) {
            .data => if (g.data == null) {
                g.data = path_z;
            },
            .parity => if (g.parity == null) {
                g.parity = path_z;
            },
            .content => if (g.content == null) {
                g.content = path_z;
            },
        }
    }

    var targets: std.ArrayList(snapraid.Target) = .empty;
    for (groups.items) |g| {
        if (targets.items.len >= 128) break;
        const ident = resolver.resolve(a, g.mount) orelse continue;
        const mp_z = try a.dupeSentinel(u8, g.mount.mountpoint, 0);
        const id = try makeTargetId(a, g.mount.mountpoint, targets.items);

        const candidate: snapraid.Target = .{
            .id = id,
            .disk_id = ident.disk_id,
            .uuid = ident.uuid,
            .mountpoint = mp_z,
            .data = g.data,
            .parity = g.parity,
            .content = g.content,
        };
        // Skip targets that fail strict SnapRAID validation (e.g. duplicate UUID).
        var trial = try a.alloc(snapraid.Target, targets.items.len + 1);
        @memcpy(trial[0..targets.items.len], targets.items);
        trial[targets.items.len] = candidate;
        snapraid.validateTargets(trial) catch continue;

        try targets.append(a, candidate);
    }

    return targets.toOwnedSlice(a);
}

fn isParityDirective(key: []const u8) bool {
    const names = [_][]const u8{
        "parity",   "1-parity", "2-parity", "3-parity", "4-parity",
        "5-parity", "6-parity", "q-parity", "r-parity", "z-parity",
    };
    for (names) |n| {
        if (std.mem.eql(u8, key, n)) return true;
    }
    return false;
}

fn makeTargetId(a: std.mem.Allocator, mountpoint: []const u8, existing: []const snapraid.Target) ![]const u8 {
    const base = std.fs.path.basename(mountpoint);
    var buf: [64]u8 = undefined;
    var len: usize = 0;
    for (base) |c| {
        if (len >= 48) break;
        if (std.ascii.isAlphanumeric(c) or c == '-' or c == '_') {
            buf[len] = std.ascii.toLower(c);
            len += 1;
        } else {
            buf[len] = '-';
            len += 1;
        }
    }
    if (len == 0) {
        @memcpy(buf[0..6], "target");
        len = 6;
    }
    if (!std.ascii.isAlphanumeric(buf[0])) buf[0] = 't';
    const stem = buf[0..len];

    var candidate: []const u8 = try a.dupe(u8, stem);
    var suffix: usize = 2;
    while (true) {
        var taken = false;
        for (existing) |t| {
            if (std.mem.eql(u8, t.id, candidate)) {
                taken = true;
                break;
            }
        }
        if (!taken) {
            storage_types.validateName(candidate) catch return try std.fmt.allocPrint(a, "target-{d}", .{existing.len + 1});
            return candidate;
        }
        candidate = try std.fmt.allocPrint(a, "{s}-{d}", .{ stem, suffix });
        suffix += 1;
    }
}

fn findUuidByDevName(a: std.mem.Allocator, io: std.Io, dev_name: []const u8) ?[]const u8 {
    var dir = std.Io.Dir.openDirAbsolute(io, "/dev/disk/by-uuid", .{ .iterate = true }) catch return null;
    defer dir.close(io);

    var it = dir.iterate();
    var link_buf: [std.fs.max_path_bytes]u8 = undefined;
    while (it.next(io) catch null) |entry| {
        const n = dir.readLink(io, entry.name, &link_buf) catch continue;
        const target_base = std.fs.path.basename(link_buf[0..n]);
        if (std.mem.eql(u8, target_base, dev_name)) {
            return a.dupe(u8, entry.name) catch null;
        }
    }
    return null;
}

fn findDiskIdByMajorMinor(a: std.mem.Allocator, io: std.Io, major_minor: []const u8) ?[]const u8 {
    var sys_buf: [128]u8 = undefined;
    const sys_path = std.fmt.bufPrint(&sys_buf, "/sys/dev/block/{s}", .{major_minor}) catch return null;
    var dev_dir = std.Io.Dir.openDirAbsolute(io, sys_path, .{}) catch return null;
    defer dev_dir.close(io);

    // Walk up to parent whole disk if this is a partition.
    var is_part = false;
    if (dev_dir.access(io, "partition", .{})) |_| {
        is_part = true;
    } else |_| {}

    const disk_dir = if (is_part)
        dev_dir.openDir(io, "..", .{}) catch return null
    else
        dev_dir;
    defer if (is_part) disk_dir.close(io);

    const id_files = [_][]const u8{ "wwid", "device/wwid", "serial", "device/serial" };
    var val_buf: [256]u8 = undefined;
    for (id_files) |rel| {
        const raw = disk_dir.readFile(io, rel, &val_buf) catch continue;
        const trimmed = std.mem.trim(u8, raw, " \t\r\n");
        if (trimmed.len > 0) return a.dupe(u8, trimmed) catch null;
    }
    return null;
}

test "parseMergerfsBranches discovers non-system mounts and detects fstab" {
    const mountinfo =
        \\29 1 8:1 / / rw,relatime - ext4 /dev/sda1 rw
        \\30 29 8:17 / /srv/disk1 rw,relatime - ext4 /dev/sdb1 rw
        \\31 29 8:33 / /srv/disk2 rw,relatime - xfs /dev/sdc1 rw
        \\32 29 0:42 / /mnt/hivedenz/pool rw - fuse.mergerfs /srv/disk1:/srv/disk2 rw
    ;
    const fstab =
        \\# /etc/fstab
        \\UUID=1234 /srv/disk1 ext4 defaults 0 2
        \\/dev/loop0 /srv/loop ext4 defaults 0 0
    ;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const branches = try parseMergerfsBranches(arena.allocator(), mountinfo, fstab, "/mnt/hivedenz");

    try std.testing.expectEqual(@as(usize, 2), branches.len);
    try std.testing.expectEqualStrings("disk1", branches[0].id);
    try std.testing.expectEqualStrings("/srv/disk1", branches[0].path);
    try std.testing.expect(branches[0].boot_stable);

    try std.testing.expectEqualStrings("disk2", branches[1].id);
    try std.testing.expectEqualStrings("/srv/disk2", branches[1].path);
    try std.testing.expect(!branches[1].boot_stable);
}

test "parseSnapraidTargets discovers data, parity, and content targets from snapraid.conf" {
    const conf =
        \\# Auto-discovered test config
        \\parity /srv/parity1/snapraid.parity
        \\content /srv/disk1/snapraid.content
        \\content /srv/parity1/snapraid.content
        \\data d1 /srv/disk1/files/
        \\exclude *.tmp
    ;
    const mountinfo =
        \\29 1 8:1 / / rw,relatime - ext4 /dev/sda1 rw
        \\30 29 8:17 / /srv/disk1 rw,relatime - ext4 /dev/sdb1 rw
        \\31 29 8:33 / /srv/parity1 rw,relatime - ext4 /dev/sdc1 rw
    ;

    const MockResolver = struct {
        pub fn resolve(_: @This(), _: std.mem.Allocator, entry: MountEntry) ?DeviceIdentity {
            if (std.mem.eql(u8, entry.mountpoint, "/srv/disk1")) {
                return .{ .disk_id = "wwn-0x50001", .uuid = "11111111-1111-1111-1111-111111111111" };
            }
            if (std.mem.eql(u8, entry.mountpoint, "/srv/parity1")) {
                return .{ .disk_id = "wwn-0x50002", .uuid = "22222222-2222-2222-2222-222222222222" };
            }
            return null;
        }
    };

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const targets = try parseSnapraidTargets(arena.allocator(), &.{conf}, mountinfo, MockResolver{});

    try std.testing.expectEqual(@as(usize, 2), targets.len);

    try std.testing.expectEqualStrings("parity1", targets[0].id);
    try std.testing.expectEqualStrings("wwn-0x50002", targets[0].disk_id);
    try std.testing.expectEqualStrings("/srv/parity1", targets[0].mountpoint);
    try std.testing.expectEqualStrings("/srv/parity1/snapraid.parity", targets[0].parity.?);
    try std.testing.expectEqualStrings("/srv/parity1/snapraid.content", targets[0].content.?);
    try std.testing.expectEqual(@as(?[:0]const u8, null), targets[0].data);

    try std.testing.expectEqualStrings("disk1", targets[1].id);
    try std.testing.expectEqualStrings("wwn-0x50001", targets[1].disk_id);
    try std.testing.expectEqualStrings("/srv/disk1", targets[1].mountpoint);
    try std.testing.expectEqualStrings("/srv/disk1/files", targets[1].data.?);
    try std.testing.expectEqualStrings("/srv/disk1/snapraid.content", targets[1].content.?);
    try std.testing.expectEqual(@as(?[:0]const u8, null), targets[1].parity);
}

test "extractNetAuthCredential and renderSnapraiddConfig format snapraidd.conf" {
    const sample =
        \\Generated credential line for snapraidd.conf:
        \\
        \\net_auth_credential = hivedenz:$argon2id$v=19$m=65536,t=3,p=1$salt$hash
        \\
        \\Copy the 'net_auth_credential' line above.
    ;
    const cred = extractNetAuthCredential(sample).?;
    try std.testing.expectEqualStrings(
        "net_auth_credential = hivedenz:$argon2id$v=19$m=65536,t=3,p=1$salt$hash",
        cred,
    );
    try std.testing.expectEqual(@as(?[]const u8, null), extractNetAuthCredential("no credentials here"));

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const conf = try renderSnapraiddConfig(arena.allocator(), 7627, cred);
    try std.testing.expect(std.mem.indexOf(u8, conf, "net_port = 127.0.0.1:7627\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, conf, cred) != null);
    try std.testing.expect(std.mem.indexOf(u8, conf, "maintenance_schedule =\n") != null);
}
