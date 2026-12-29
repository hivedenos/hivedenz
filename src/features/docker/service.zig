const std = @import("std");
const types = @import("types.zig");
const ClientPool = @import("client_pool.zig").ClientPool;
const Worker = @import("jobs.zig").Worker;
const Subscriber = @import("events.zig").Subscriber;
const Store = @import("stacks.zig").Store;
const Terminal = @import("terminal.zig").Registry;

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
    log_pool: ?ClientPool = null,
    log_slot: std.Io.Mutex = .init,
    download_slot: std.Io.Mutex = .init,
    terminal_pool: ?ClientPool = null,
    terminal: Terminal = .{},
    transfers: @import("transfers.zig").Registry = .{},
    detached_execs: @import("detached_execs.zig").Registry = .{},
    jobs: ?*Worker = null,
    events: ?*Subscriber = null,
    stacks: ?*Store = null,
    compose_labels: ?OwnedComposeLabels = null,

    pub fn init(
        allocator: std.mem.Allocator,
        io: std.Io,
        config: ?types.Config,
    ) !Service {
        const cfg = config orelse return .{ .allocator = allocator };

        var pool = try ClientPool.init(allocator, io, cfg);
        errdefer pool.deinit();

        var log_config = cfg;
        log_config.pool_size = 1;
        var log_pool = try ClientPool.init(allocator, io, log_config);
        errdefer log_pool.deinit();

        var terminal_pool = try ClientPool.init(allocator, io, log_config);
        errdefer terminal_pool.deinit();

        const stacks = if (cfg.compose_root) |root| try Store.init(allocator, io, root) else null;
        errdefer if (stacks) |store| store.deinit();

        var compose_labels = try OwnedComposeLabels.init(allocator, cfg.compose_labels);
        errdefer compose_labels.deinit(allocator);
        const jobs = try Worker.start(allocator, io, cfg, compose_labels.toDockerz(), stacks);
        errdefer jobs.stop();
        const events = if (cfg.enable_events) try Subscriber.start(allocator, io, cfg) else null;

        return .{
            .allocator = allocator,
            .pool = pool,
            .log_pool = log_pool,
            .terminal_pool = terminal_pool,
            .jobs = jobs,
            .events = events,
            .stacks = stacks,
            .compose_labels = compose_labels,
        };
    }

    pub fn deinit(self: *Service) void {
        if (self.events) |events| events.stop();
        if (self.jobs) |jobs| jobs.stop();
        if (self.pool) |*pool| {
            self.transfers.deinit(pool.io);
            pool.deinit();
        }
        if (self.log_pool) |*pool| pool.deinit();
        std.debug.assert(self.terminal.active == null);
        if (self.terminal_pool) |*pool| pool.deinit();
        if (self.stacks) |store| store.deinit();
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

        var diagnostic: @import("dockerz").engine.RequestDiagnostic = .{};
        defer diagnostic.deinit();
        lease.client.requestScope(&diagnostic).system().ping() catch |err| {
            return lease.captureScopedError(err, &diagnostic, out_diag);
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
