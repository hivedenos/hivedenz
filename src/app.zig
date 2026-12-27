const std = @import("std");
const httpz = @import("httpz");

const config_mod = @import("config.zig");
const Config = config_mod.Config;
const Storage = @import("features/storage/service.zig").Service;
const Auth = @import("features/auth/service.zig").Service;
const Docker = @import("features/docker/service.zig").Service;
const Samba = @import("features/shares/service.zig");
const middleware = @import("api/middleware.zig");
const errors = @import("api/errors.zig");

pub const App = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    listen_address: std.Io.net.IpAddress,
    auth: Auth,
    storage: Storage,
    docker: Docker,
    shares: ?Samba.Config,
    shares_arena: ?std.heap.ArenaAllocator = null,

    pub fn init(
        allocator: std.mem.Allocator,
        io: std.Io,
        config: Config,
    ) !App {
        const listen_address = try config_mod.parseListenAddress(config.ip, config.port);
        const auth = try Auth.init(io, allocator, config.token_file);

        var storage = try Storage.init(allocator, io, config);
        errdefer storage.deinit();

        const docker = try Docker.init(allocator, io, config.docker);

        return .{
            .allocator = allocator,
            .io = io,
            .listen_address = listen_address,
            .auth = auth,
            .storage = storage,
            .docker = docker,
            .shares = config.shares,
        };
    }

    pub fn deinit(self: *App) void {
        if (self.shares_arena) |*arena| arena.deinit();
        self.docker.deinit();
        self.storage.deinit();
    }

    pub fn dispatch(
        self: *App,
        action: httpz.Action(*App),
        req: *httpz.Request,
        res: *httpz.Response,
    ) !void {
        if (!middleware.authorize(&self.auth, req, res)) return;

        const path = req.url.path;
        const route = if (path.len != 0 and path[0] == '/') path[1..] else path;
        const storage_request = std.mem.startsWith(u8, route, "api/v1/storage/");
        if (storage_request) self.storage.target_topology.lockSharedUncancelable(self.io);
        defer if (storage_request) self.storage.target_topology.unlockShared(self.io);
        action(self, req, res) catch |err| errors.from(res, err);
    }

    pub fn dispatchTopologyExclusive(
        self: *App,
        action: httpz.Action(*App),
        req: *httpz.Request,
        res: *httpz.Response,
    ) !void {
        if (!middleware.authorize(&self.auth, req, res)) return;

        self.storage.target_topology.lockUncancelable(self.io);
        defer self.storage.target_topology.unlock(self.io);
        action(self, req, res) catch |err| errors.from(res, err);
    }

    pub fn notFound(
        self: *App,
        req: *httpz.Request,
        res: *httpz.Response,
    ) !void {
        if (!middleware.authorize(&self.auth, req, res)) return;

        errors.send(res, 404, "not_found", "Route not found.");
    }

    pub fn uncaughtError(
        _: *App,
        _: *httpz.Request,
        res: *httpz.Response,
        err: anyerror,
    ) void {
        errors.from(res, err);
    }
};
