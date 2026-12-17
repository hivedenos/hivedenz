test {
    _ = @import("features/docker/service.zig");
    _ = @import("api/routes/docker/http.zig");
    _ = @import("api/routes/docker/jobs.zig");
    _ = @import("api/errors.zig");
}
