const std = @import("std");
const httpz = @import("httpz");
const engine = @import("dockerz").engine;
const App = @import("../../../app.zig").App;
const http = @import("http.zig");

const timeout: std.Io.Timeout = .{ .duration = .{ .raw = .fromSeconds(5), .clock = .awake } };
const Action = enum { processes, changes, stats };

pub fn handle(comptime action: Action) fn (*App, *httpz.Request, *httpz.Response) anyerror!void {
    return struct {
        fn route(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
            const id = try http.pathParam(req, "id");
            const ps_args = if (action == .processes)
                try http.queryString(req.query() catch return error.InvalidRequest, "ps_args")
            else
                null;
            if (ps_args) |args| for (args) |byte| {
                if (byte < 0x20 or byte == 0x7f) return error.InvalidRequest;
            };
            var diag = http.emptyDiagnostic();
            var lease = app.docker.acquire(&diag) catch |err| return http.fail(res, err, &diag);
            defer lease.release();
            var request_diag: engine.RequestDiagnostic = .{};
            defer request_diag.deinit();
            const containers = lease.client.requestScope(&request_diag).containers();
            const parsed = (switch (action) {
                .processes => containers.top(id, .{ .ps_args = ps_args, .timeout = timeout }),
                .changes => containers.changes(id, .{ .timeout = timeout }),
                .stats => containers.stats(id, .{ .one_shot = true, .timeout = timeout }),
            }) catch |err| return http.fail(res, lease.captureScopedError(err, &request_diag, &diag), &diag);
            defer parsed.deinit();
            switch (action) {
                .processes => try http.writeJson(res, 200, .{
                    .columns = parsed.value.Titles orelse &.{},
                    .rows = parsed.value.Processes orelse &.{},
                }),
                .changes => {
                    const Change = struct { path: []const u8, kind: enum { modified, added, deleted, unknown } };
                    const changes = try req.arena.alloc(Change, parsed.value.len);
                    for (changes, parsed.value) |*change, item| change.* = .{
                        .path = item.Path,
                        .kind = switch (item.Kind) {
                            0 => .modified,
                            1 => .added,
                            2 => .deleted,
                            else => .unknown,
                        },
                    };
                    try http.writeJson(res, 200, .{ .items = changes });
                },
                .stats => try http.writeJson(res, 200, sample(parsed.value)),
            }
        }
    }.route;
}

const Sample = struct {
    read: ?[]const u8,
    cpu_total_ns: ?i64 = null,
    system_cpu_total_ns: ?i64 = null,
    online_cpus: ?i64 = null,
    memory_bytes: ?i64 = null,
    memory_limit_bytes: ?i64 = null,
    received_bytes: ?i64 = null,
    sent_bytes: ?i64 = null,
};

fn sample(value: engine.containers.Stats) Sample {
    var result: Sample = .{ .read = value.read };
    if (value.cpu_stats) |cpu| {
        result.online_cpus = positive(cpu.online_cpus);
        result.system_cpu_total_ns = nonnegative(cpu.system_cpu_usage);
        if (cpu.cpu_usage) |usage| {
            result.cpu_total_ns = nonnegative(usage.total_usage);
            if (result.online_cpus == null) {
                if (usage.percpu_usage) |cores| result.online_cpus = positive(@intCast(cores.len));
            }
        }
    }
    if (value.memory_stats) |memory| {
        result.memory_bytes = nonnegative(memory.usage);
        result.memory_limit_bytes = positive(memory.limit);
    }
    if (value.networks) |networks| if (networks == .object) {
        var interfaces = networks.object.iterator();
        while (interfaces.next()) |entry| {
            const counters = entry.value_ptr.*;
            if (counters != .object) continue;
            addCounter(&result.received_bytes, counters.object.get("rx_bytes"));
            addCounter(&result.sent_bytes, counters.object.get("tx_bytes"));
        }
    };
    return result;
}

fn positive(value: ?i64) ?i64 {
    const n = value orelse return null;
    return if (n > 0) n else null;
}

fn nonnegative(value: ?i64) ?i64 {
    const n = value orelse return null;
    return if (n >= 0) n else null;
}

fn addCounter(sum: *?i64, value: ?std.json.Value) void {
    const counter = value orelse return;
    if (counter != .integer or counter.integer < 0) return;
    sum.* = (sum.* orelse 0) +| counter.integer;
}

test "stats projection distinguishes missing counters from a measured zero" {
    const parsed = try std.json.parseFromSlice(engine.containers.Stats, std.testing.allocator,
        \\{"cpu_stats":{"cpu_usage":{"total_usage":0,"percpu_usage":[0,0]}},"memory_stats":{"usage":-1,"limit":0},"networks":{"eth0":{"rx_bytes":0,"tx_bytes":4},"eth1":{"rx_bytes":3,"tx_bytes":6},"eth2":{"rx_bytes":-20}}}
    , .{});
    defer parsed.deinit();
    const projected = sample(parsed.value);
    try std.testing.expectEqual(@as(?i64, 0), projected.cpu_total_ns);
    try std.testing.expectEqual(@as(?i64, 2), projected.online_cpus);
    try std.testing.expectEqual(null, projected.system_cpu_total_ns);
    try std.testing.expectEqual(null, projected.memory_bytes);
    try std.testing.expectEqual(null, projected.memory_limit_bytes);
    try std.testing.expectEqual(@as(?i64, 3), projected.received_bytes);
    try std.testing.expectEqual(@as(?i64, 10), projected.sent_bytes);
}
