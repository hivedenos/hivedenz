const std = @import("std");
const Config = @import("types.zig").Config;
const Store = @import("stacks.zig").Store;
const Allocator = std.mem.Allocator;

pub const Cli = struct {
    arena: std.heap.ArenaAllocator,
    prefix: []const []const u8,
    store: *Store,

    pub fn init(allocator: Allocator, config: Config, store: *Store) !Cli {
        var arena = std.heap.ArenaAllocator.init(allocator);
        errdefer arena.deinit();
        const a = arena.allocator();
        var args: std.ArrayList([]const u8) = .empty;
        const executable = try a.dupe(u8, config.compose_cli);
        const client_config = try std.fs.path.join(a, &.{ store.root, ".docker" });
        const endpoint = if (config.tcp) |tcp| try formatTcp(a, tcp.host, tcp.port) else try a.print("unix://{s}", .{config.effectiveSocketPath()});
        try args.appendSlice(a, &.{ executable, "--config", client_config, "--host", endpoint });
        if (config.tcp) |tcp| if (tcp.tls) |tls| {
            try args.appendSlice(a, &.{
                if (tls.insecure_skip_verify) "--tls" else "--tlsverify",
                "--tlscacert",
                try a.dupe(u8, tls.ca_cert_path orelse ""),
                "--tlscert",
                try a.dupe(u8, tls.client_cert_path orelse ""),
                "--tlskey",
                try a.dupe(u8, tls.client_key_path orelse ""),
            });
        };
        try args.appendSlice(a, &.{ "compose", "--ansi", "never", "--env-file", "/dev/null", "--project-directory", store.root });
        return .{ .arena = arena, .prefix = args.items, .store = store };
    }

    pub fn deinit(self: *Cli) void {
        self.arena.deinit();
    }

    pub fn teardown(self: *const Cli, allocator: Allocator, io: std.Io, project: []const u8) !void {
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var env = std.process.Environ.Map.init(a);
        try env.put("PATH", "/usr/local/bin:/usr/bin:/bin");

        // Explicit project name without --file uses Compose's label-based discovery.
        // Draft YAML may no longer match the project or even be valid.
        var args: std.ArrayList([]const u8) = .empty;
        try args.appendSlice(a, self.prefix);
        try args.appendSlice(a, &.{ "--project-name", project, "down", "--remove-orphans", "--timeout", "10" });
        if (!try run(allocator, io, args.items, &env, 120)) return error.DockerStackComposeFailed;
    }

    /// The worker owns this snapshot. No live container is changed unless Compose validates it.
    pub fn deploy(self: *const Cli, allocator: Allocator, io: std.Io, project: []const u8, yaml: []const u8) !void {
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var env = std.process.Environ.Map.init(a);
        try env.put("PATH", "/usr/local/bin:/usr/bin:/bin");

        // The server owns this filename and serializes deployments. A restart can leave
        // a staged file, so replace it atomically rather than reusing its contents.
        const path = try a.print("{s}/{s}.deploy.yaml", .{ self.store.root, project });
        var staged = try std.Io.Dir.cwd().createFileAtomic(io, path, .{
            .permissions = .fromMode(0o600),
            .replace = true,
        });
        defer staged.deinit(io);
        try staged.file.writeStreamingAll(io, yaml);
        try staged.replace(io);
        defer std.Io.Dir.deleteFileAbsolute(io, path) catch |err| {
            std.log.warn("could not remove private Compose staging file: {s}", .{@errorName(err)});
        };

        var args: std.ArrayList([]const u8) = .empty;
        try args.appendSlice(a, self.prefix);
        try args.appendSlice(a, &.{ "--project-name", project, "--file", path });
        const base_len = args.items.len;
        try args.appendSlice(a, &.{ "config", "--quiet" });
        if (!try run(allocator, io, args.items, &env, 30)) {
            args.shrinkRetainingCapacity(self.prefix.len);
            try args.appendSlice(a, &.{ "version", "--short" });
            if (!try run(allocator, io, args.items, &env, 5)) return error.DockerStackComposeUnavailable;
            return error.DockerStackComposeInvalid;
        }
        args.shrinkRetainingCapacity(base_len);
        try args.appendSlice(a, &.{ "up", "--detach", "--remove-orphans" });
        if (!try run(allocator, io, args.items, &env, 600)) return error.DockerStackComposeFailed;
    }
};

fn formatTcp(a: Allocator, host: []const u8, port: u16) ![]const u8 {
    if (std.mem.indexOfScalar(u8, host, ':') != null and !std.mem.startsWith(u8, host, "[")) {
        return a.print("tcp://[{s}]:{d}", .{ host, port });
    }
    return a.print("tcp://{s}:{d}", .{ host, port });
}

fn run(allocator: Allocator, io: std.Io, args: []const []const u8, env: *const std.process.Environ.Map, seconds: i64) !bool {
    const timeout: std.Io.Timeout = .{ .duration = .{ .raw = .fromSeconds(seconds), .clock = .awake } };
    const result = std.process.run(allocator, io, .{
        .argv = args,
        .environ_map = env,
        .stdout_limit = .limited(1024 * 1024),
        .stderr_limit = .limited(1024 * 1024),
        .timeout = timeout.toDeadline(io),
    }) catch |err| switch (err) {
        error.FileNotFound, error.AccessDenied => return error.DockerStackComposeUnavailable,
        else => return err,
    };
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);
    // CLI diagnostics may contain credentials interpolated from the Compose file.
    return result.term == .exited and result.term.exited == 0;
}

test "Compose validates before changing runtime and releases the staged definition" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &root_buffer);
    const store = try Store.init(allocator, io, root_buffer[0..root_len]);
    defer store.deinit();

    const executable = try std.mem.printSentinel(&root_buffer, "{s}/fixture-docker", .{store.root}, 0);
    try tmp.dir.writeFile(io, .{
        .sub_path = "fixture-docker",
        .flags = .{ .permissions = .fromMode(0o700) },
        .data =
        \\#!/bin/sh
        \\root=
        \\file=
        \\while [ "$#" -gt 0 ]; do
        \\  case "$1" in
        \\    --project-directory) root=$2; shift ;;
        \\    --file) file=$2; shift ;;
        \\    version) exit 0 ;;
        \\    config) grep -q '^services:$' "$file"; exit $? ;;
        \\    up) cp "$file" "$root/observed-deployment"; exit $? ;;
        \\    down)
        \\      [ -z "$file" ] || exit 1
        \\      [ "$*" = "down --remove-orphans --timeout 10" ] || exit 1
        \\      exit 0 ;;
        \\  esac
        \\  shift
        \\done
        \\exit 1
        \\
        ,
    });
    var cli = try Cli.init(allocator, .{ .compose_cli = executable }, store);
    defer cli.deinit();

    const project = "hivedenz-media-fixture";
    try std.testing.expectError(error.DockerStackComposeInvalid, cli.deploy(allocator, io, project, "bad YAML"));
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "observed-deployment", .{}));
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, project ++ ".deploy.yaml", .{}));

    const yaml = "services:\n  web:\n    image: nginx:alpine\n";
    try cli.deploy(allocator, io, project, yaml);
    const observed = try tmp.dir.readFileAlloc(io, "observed-deployment", allocator, .limited(1024));
    defer allocator.free(observed);
    try std.testing.expectEqualStrings(yaml, observed);
    try cli.teardown(allocator, io, project);
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, project ++ ".deploy.yaml", .{}));
}
