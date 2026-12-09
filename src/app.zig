const std = @import("std");
const httpz = @import("httpz");

const Config = @import("config.zig").Config;
const Storage = @import("features/storage/service.zig").Service;
const Auth = @import("features/auth/service.zig").Service;
const middleware = @import("api/middleware.zig");
const errors = @import("api/errors.zig");

pub const App = struct {
    io: std.Io,
    port: u16,
    auth: Auth,
    storage: Storage,

    pub fn init(
        allocator: std.mem.Allocator,
        io: std.Io,
        config: Config,
    ) !App {
        const auth = try Auth.init(io, allocator, config.token_file);

        return .{
            .io = io,
            .port = config.port,
            .auth = auth,
            .storage = try Storage.init(allocator, io, config),
        };
    }

    pub fn deinit(self: *App) void {
        self.storage.deinit();
    }

    pub fn dispatch(
        self: *App,
        action: httpz.Action(*App),
        req: *httpz.Request,
        res: *httpz.Response,
    ) !void {
        if (!middleware.authorize(&self.auth, req, res)) return;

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
