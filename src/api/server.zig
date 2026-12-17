const std = @import("std");
const build_options = @import("build_options");
const httpz = @import("httpz");
const App = @import("../app.zig").App;
const routes = @import("routes.zig");

pub fn run(allocator: std.mem.Allocator, app: *App) !void {
    var server = try httpz.Server(*App).init(
        app.io,
        allocator,
        .{
            .address = .localhost(app.port),
            .workers = .{
                .count = 1,
                .max_conn = 128,
                .min_conn = 8,
            },
            .thread_pool = .{
                .count = 4,
                .backlog = 32,
                .buffer_size = 8192,
            },
            .request = .{
                .max_body_size = 256 * 1024,
                .buffer_size = 4096,
                .max_header_count = 32,
            },
            .timeout = .{
                .request = 10,
                .keepalive = 15,
                .request_count = 100,
            },
        },
        app,
    );
    defer server.deinit();
    defer server.stop();

    const router = try server.router(.{});

    try routes.register(router);
    if (build_options.web) {
        try @import("web.zig").register(router);
        std.log.info("Web UI available at http://localhost:{d}/", .{app.port});
    }

    std.log.info("Listening on http://localhost:{d}/api/v1", .{app.port});

    try server.listen();
}
