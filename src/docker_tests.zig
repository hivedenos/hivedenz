test {
    _ = @import("features/docker/service.zig");
    _ = @import("features/docker/stack_assets.zig");
    _ = @import("api/routes/docker/http.zig");
    _ = @import("api/routes/docker/log_stream.zig");
    _ = @import("api/routes/docker/files.zig");
    _ = @import("api/routes/docker/terminal.zig");
    _ = @import("api/routes/docker/monitoring.zig");
    _ = @import("api/routes/docker/operations.zig");
    _ = @import("api/routes/docker/transfers.zig");
    _ = @import("api/routes/docker/jobs.zig");
    _ = @import("api/routes/docker/stacks.zig");
    _ = @import("docker_smoke_tests.zig");
    _ = @import("api/errors.zig");
}
