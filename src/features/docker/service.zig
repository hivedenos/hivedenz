const std = @import("std");
const types = @import("types.zig");
const ClientPool = @import("client_pool.zig").ClientPool;
const Worker = @import("jobs.zig").Worker;
const Subscriber = @import("events.zig").Subscriber;

const OwnedComposeLabels = struct {
    managed: []u8,
    project: []u8,
    service: []u8,
    network: []u8,
    hash: []u8,

    fn init(allocator: std.mem.Allocator, labels: types.ComposeLabels) !OwnedComposeLabels {
        const managed = try allocator.dupe(u8, labels.managed);
        errdefer allocator.free(managed);
        const project = try allocator.dupe(u8, labels.project);
        errdefer allocator.free(project);
        const service = try allocator.dupe(u8, labels.service);
        errdefer allocator.free(service);
        const network = try allocator.dupe(u8, labels.network);
        errdefer allocator.free(network);
        const hash = try allocator.dupe(u8, labels.hash);
        errdefer allocator.free(hash);

        return .{
            .managed = managed,
            .project = project,
            .service = service,
            .network = network,
            .hash = hash,
        };
    }

    fn deinit(self: *OwnedComposeLabels, allocator: std.mem.Allocator) void {
        allocator.free(self.managed);
        allocator.free(self.project);
        allocator.free(self.service);
        allocator.free(self.network);
        allocator.free(self.hash);
        self.* = undefined;
    }

    fn toDockerz(self: *const OwnedComposeLabels) types.DockerzLabels {
        return .{
            .managed = self.managed,
            .project = self.project,
            .service = self.service,
            .network = self.network,
            .hash = self.hash,
        };
    }
};

pub const Service = struct {
    allocator: std.mem.Allocator,
    pool: ?ClientPool = null,
    jobs: ?*Worker = null,
    events: ?*Subscriber = null,
    compose_root: ?[:0]u8 = null,
    compose_labels: ?OwnedComposeLabels = null,

    pub fn init(
        allocator: std.mem.Allocator,
        io: std.Io,
        config: ?types.Config,
    ) !Service {
        const cfg = config orelse return .{ .allocator = allocator };

        var pool = try ClientPool.init(allocator, io, cfg);
        errdefer pool.deinit();

        const compose_root = if (cfg.compose_root) |root|
            try allocator.dupeSentinel(u8, root, 0)
        else
            null;
        errdefer if (compose_root) |root| allocator.free(root);

        var compose_labels = try OwnedComposeLabels.init(allocator, cfg.compose_labels);
        errdefer compose_labels.deinit(allocator);
        const jobs = try Worker.start(allocator, io, cfg, compose_labels.toDockerz());
        errdefer jobs.stop();
        const events = if (cfg.enable_events) try Subscriber.start(allocator, io, cfg) else null;

        return .{
            .allocator = allocator,
            .pool = pool,
            .jobs = jobs,
            .events = events,
            .compose_root = compose_root,
            .compose_labels = compose_labels,
        };
    }

    pub fn deinit(self: *Service) void {
        if (self.events) |events| events.stop();
        if (self.jobs) |jobs| jobs.stop();
        if (self.pool) |*pool| pool.deinit();
        if (self.compose_root) |root| self.allocator.free(root);
        if (self.compose_labels) |*labels| labels.deinit(self.allocator);
        self.* = undefined;
    }

    pub fn isEnabled(self: *const Service) bool {
        return self.pool != null;
    }

    pub fn composeLabels(self: *const Service) types.DockerzLabels {
        if (self.compose_labels) |*labels| return labels.toDockerz();
        return (types.ComposeLabels{}).toDockerz();
    }

    pub fn acquire(self: *Service, out_diag: ?*types.Diagnostic) !ClientPool.Lease {
        const pool = &(self.pool orelse return error.DockerDisabled);
        return pool.acquire(out_diag);
    }

    pub fn ping(self: *Service, out_diag: ?*types.Diagnostic) !void {
        var lease = try self.acquire(out_diag);
        defer lease.release();

        lease.client.system().ping() catch |err| {
            return lease.captureError(err, out_diag);
        };
    }
};

test {
    _ = types;
    _ = @import("client_pool.zig");
}

test "disabled Service returns DockerDisabled" {
    var service = try Service.init(std.testing.allocator, std.testing.io, null);
    defer service.deinit();

    try std.testing.expect(!service.isEnabled());
    try std.testing.expectError(error.DockerDisabled, service.ping(null));
}
