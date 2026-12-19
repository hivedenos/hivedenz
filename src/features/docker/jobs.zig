const std = @import("std");
const dockerz = @import("dockerz");
const types = @import("types.zig");
const Pool = @import("client_pool.zig").ClientPool;
const Allocator = std.mem.Allocator;
const compose = dockerz.compose;
const stacks = @import("stacks.zig");
const ComposeCli = @import("compose_cli.zig").Cli;
const docker_logs = @import("logs.zig");

const queue_capacity = 8;
const history_capacity = 16;
const result_limit = 256 * 1024;
const pull_timeout = deadline(120);
const disk_timeout = deadline(30);
const wait_logs_timeout = deadline(4);
pub const wait_timeout_default_seconds: u32 = 60;
pub const wait_timeout_max_seconds: u32 = 120;

// Worst-case JSON escaping (\u00xx = 6x) of both log channels must fit inside result_limit.
comptime {
    std.debug.assert(2 * docker_logs.job_channel_max_bytes * 6 + 4096 <= result_limit);
}

pub const Id = [32]u8;
pub const Kind = enum {
    image_pull,
    disk_usage,
    compose_up,
    compose_down,
    stack_deploy,
    stack_teardown,
    container_wait,
};
pub const StackWork = struct { arena: std.heap.ArenaAllocator, deployment: stacks.Deployment };
pub const WaitCondition = dockerz.engine.containers.WaitCondition;
pub const ContainerWaitWork = struct {
    container_id: []const u8,
    condition: WaitCondition = .not_running,
    tail: u32 = docker_logs.tail_default,
    timeout_seconds: u32 = wait_timeout_default_seconds,
};
pub const Input = union(Kind) {
    image_pull: []const u8,
    disk_usage,
    compose_up: compose.LoadedProject,
    compose_down: []const u8,
    stack_deploy: StackWork,
    stack_teardown: StackWork,
    container_wait: ContainerWaitWork,
};

pub const Status = struct {
    id: Id,
    kind: Kind,
    state: enum { queued, running, succeeded, failed } = .queued,
    progress_events: u64 = 0,
    failure: ?[]const u8 = null,
    result_json: ?[]const u8 = null,

    pub fn jsonStringify(self: Status, json: *std.json.Stringify) !void {
        try json.beginObject();
        try json.objectField("id");
        try json.write(@as([]const u8, &self.id));
        try json.objectField("kind");
        try json.write(self.kind);
        try json.objectField("state");
        try json.write(self.state);
        try json.objectField("progress_events");
        try json.write(self.progress_events);
        if (self.failure) |failure| {
            try json.objectField("failure");
            try json.write(failure);
        }
        if (self.result_json) |result| {
            try json.objectField("result");
            try json.print("{s}", .{result});
        }
        try json.endObject();
    }
};

const Work = struct {
    status: Status,
    input: Input,

    fn deinit(self: *Work, allocator: Allocator) void {
        switch (self.input) {
            .image_pull, .compose_down => |text| allocator.free(text),
            .compose_up => |*project| project.deinit(),
            .stack_deploy, .stack_teardown => |*deployment| deployment.arena.deinit(),
            .container_wait => |wait| allocator.free(wait.container_id),
            .disk_usage => {},
        }
    }
};

pub const Worker = struct {
    allocator: Allocator,
    io: std.Io,
    pool: Pool,
    labels: types.DockerzLabels,
    compose_cli: ?ComposeCli,
    mutex: std.Io.Mutex = .init,
    ready: std.Io.Condition = .init,
    stopping: bool = false,
    thread: std.Thread,
    queue: [queue_capacity]Work = undefined,
    head: usize = 0,
    count: usize = 0,
    running: ?Status = null,
    history: [history_capacity]?Status = @splat(null),
    history_next: usize = 0,

    /// Label strings are borrowed until stop returns.
    pub fn start(
        allocator: Allocator,
        io: std.Io,
        config: types.Config,
        labels: types.DockerzLabels,
        store: ?*stacks.Store,
    ) !*Worker {
        const self = try allocator.create(Worker);
        errdefer allocator.destroy(self);
        var worker_config = config;
        worker_config.pool_size = 1;
        var cli = if (store) |value| try ComposeCli.init(allocator, config, value) else null;
        errdefer if (cli) |*value| value.deinit();
        self.* = .{
            .allocator = allocator,
            .io = io,
            .pool = try Pool.init(allocator, io, worker_config),
            .labels = labels,
            .compose_cli = cli,
            .thread = undefined,
        };
        errdefer self.pool.deinit();
        self.thread = try std.Thread.spawn(.{}, run, .{self});
        return self;
    }

    pub fn stop(self: *Worker) void {
        self.mutex.lockUncancelable(self.io);
        self.stopping = true;
        self.ready.signal(self.io);
        self.mutex.unlock(self.io);
        self.thread.join();
        for (0..self.count) |offset| self.queue[(self.head + offset) % queue_capacity].deinit(self.allocator);
        for (self.history) |entry| if (entry) |status| self.freeResult(status);
        if (self.compose_cli) |*cli| cli.deinit();
        self.pool.deinit();
        self.allocator.destroy(self);
    }

    /// Takes ownership of input on success only.
    pub fn submit(self: *Worker, input: Input) !Status {
        var random: [16]u8 = undefined;
        try self.io.randomSecure(&random);
        const status: Status = .{ .id = std.fmt.bytesToHex(random, .lower), .kind = input };
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.stopping or self.count == queue_capacity) return error.DockerJobsBusy;
        self.queue[(self.head + self.count) % queue_capacity] = .{ .status = status, .input = input };
        self.count += 1;
        self.ready.signal(self.io);
        return status;
    }

    pub fn get(self: *Worker, allocator: Allocator, id: []const u8) !Status {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.running) |status| if (matches(status, id)) return status;
        for (0..self.count) |offset| {
            const status = self.queue[(self.head + offset) % queue_capacity].status;
            if (matches(status, id)) return status;
        }
        for (self.history) |entry| {
            var status = entry orelse continue;
            if (!matches(status, id)) continue;
            if (status.result_json) |result| status.result_json = try allocator.dupe(u8, result);
            return status;
        }
        return error.DockerJobNotFound;
    }

    fn matches(status: Status, id: []const u8) bool {
        return std.mem.eql(u8, &status.id, id);
    }

    fn freeResult(self: *Worker, status: Status) void {
        if (status.result_json) |result| self.allocator.free(result);
    }

    fn run(self: *Worker) void {
        while (self.next()) |item| {
            var work = item;
            self.execute(work.input, &work.status) catch |err| {
                if (work.status.failure == null) work.status.failure = @errorName(err);
            };
            work.deinit(self.allocator);
            self.finish(work.status);
        }
    }

    fn next(self: *Worker) ?Work {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        while (!self.stopping and self.count == 0) self.ready.waitUncancelable(self.io, &self.mutex);
        if (self.stopping) return null;
        var work = self.queue[self.head];
        self.head = (self.head + 1) % queue_capacity;
        self.count -= 1;
        work.status.state = .running;
        self.running = work.status;
        return work;
    }

    fn finish(self: *Worker, completed: Status) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        var status = completed;
        status.progress_events = self.running.?.progress_events;
        status.state = if (status.failure == null) .succeeded else .failed;
        self.running = null;
        if (self.history[self.history_next]) |expired| self.freeResult(expired);
        self.history[self.history_next] = status;
        self.history_next = (self.history_next + 1) % history_capacity;
    }

    const Progress = struct {
        worker: *Worker,

        pub fn onProgress(self: Progress, _: dockerz.engine.images.registry_api.ProgressEvent) !void {
            const worker = self.worker;
            worker.mutex.lockUncancelable(worker.io);
            defer worker.mutex.unlock(worker.io);
            if (worker.stopping) return error.Canceled;
            worker.running.?.progress_events +|= 1;
        }
    };

    fn execute(self: *Worker, input: Input, status: *Status) !void {
        if (input == .stack_deploy or input == .stack_teardown) {
            const cli = &(self.compose_cli orelse unreachable);
            const action: stacks.Action = if (input == .stack_deploy) .deploy else .teardown;
            const deployment = (if (input == .stack_deploy) input.stack_deploy else input.stack_teardown).deployment;
            var failure: ?[]const u8 = null;
            const outcome = switch (action) {
                .deploy => cli.deploy(self.allocator, self.io, deployment.engine_project, deployment.yaml),
                .teardown => self.teardownStack(cli, deployment.engine_project),
            };
            outcome catch |err| {
                status.failure = @errorName(err);
                failure = switch (err) {
                    error.DockerStackComposeInvalid => "Compose rejected the definition. Check the YAML, interpolation, and referenced files.",
                    error.DockerStackComposeUnavailable => "Docker Compose could not start. Check the configured Docker CLI and its Compose plugin.",
                    error.DockerStackResourcesRemain => "Compose left project containers or networks behind. Inspect the project before retrying.",
                    error.Timeout => "Compose timed out. Inspect the project before retrying.",
                    else => "Compose did not complete successfully. Check the daemon and inspect the project before retrying.",
                };
            };
            cli.store.finish(deployment.project, deployment.revision, action, failure) catch |err| {
                std.log.err("could not record Compose operation outcome: {s}", .{@errorName(err)});
                return err;
            };
            return;
        }
        var lease = try self.pool.acquire(null);
        defer lease.release();
        switch (input) {
            .stack_deploy, .stack_teardown => unreachable,
            .image_pull => |text| {
                const ref = splitReference(text);
                lease.client.images().registry().pull(ref.repository, .{
                    .tag = ref.tag,
                    .timeout = pull_timeout,
                }, Progress{ .worker = self }) catch |err| switch (err) {
                    error.RegistryOperationFailed, error.Canceled => return err,
                    else => return lease.captureError(err, null),
                };
            },
            .disk_usage => {
                const parsed = lease.client.system().diskUsage(.{ .timeout = disk_timeout }) catch |err| {
                    return lease.captureError(err, null);
                };
                defer parsed.deinit();
                status.result_json = try self.encode(parsed.value);
            },
            .compose_up, .compose_down => {
                const executor: compose.Executor = .{ .client = lease.client };
                const options: compose.ExecutionOptions = .{
                    .labels = self.labels,
                    .image_pull_timeout = pull_timeout,
                    .stop = .{ .timeout_signal = 10, .timeout = deadline(15) },
                };
                var report = switch (input) {
                    .compose_up => |project| executor.up(project.value, options),
                    .compose_down => |project| executor.down(project, options),
                    else => unreachable,
                };
                defer report.deinit();
                if (report.failure) |err| {
                    // Cleanup requests may have replaced last_error; report the original error tag.
                    lease.invalidate();
                    status.failure = @errorName(err);
                }
                status.result_json = try self.encode(ComposeResult{ .report = &report });
            },
            .container_wait => |wait| {
                const waited = lease.client.containers().wait(wait.container_id, .{
                    .condition = wait.condition,
                    .timeout = deadline(@intCast(wait.timeout_seconds)),
                }) catch |err| {
                    return lease.captureError(err, null);
                };
                defer waited.deinit();

                var arena = std.heap.ArenaAllocator.init(self.allocator);
                defer arena.deinit();

                var logs_stdout: []const u8 = "";
                var logs_stderr: []const u8 = "";
                var logs_truncated = false;
                var logs_error: ?[]const u8 = null;

                if (docker_logs.captureLease(
                    arena.allocator(),
                    self.io,
                    &lease,
                    wait.container_id,
                    wait.tail,
                    docker_logs.job_channel_max_bytes,
                    wait_logs_timeout,
                    null,
                )) |snapshot| {
                    logs_stdout = snapshot.stdout;
                    logs_stderr = snapshot.stderr;
                    logs_truncated = snapshot.truncated;
                } else |err| {
                    logs_error = @errorName(err);
                }

                status.result_json = try self.encode(ContainerWaitResult{
                    .container_id = wait.container_id,
                    .condition = conditionWireValue(wait.condition),
                    .exit_code = waited.value.StatusCode,
                    .error_message = if (waited.value.Error) |details| details.Message else null,
                    .stdout = logs_stdout,
                    .stderr = logs_stderr,
                    .logs_truncated = logs_truncated,
                    .logs_error = logs_error,
                });
            },
        }
    }

    fn teardownStack(self: *Worker, cli: *const ComposeCli, project: []const u8) !void {
        // Compose may report an in-use network as a warning rather than a failure.
        var lease = try self.pool.acquire(null);
        defer lease.release();
        try cli.teardown(self.allocator, self.io, project);
        const label = try self.allocator.print("com.docker.compose.project={s}", .{project});
        defer self.allocator.free(label);
        const filters = try std.json.Stringify.valueAlloc(self.allocator, .{
            .label = .{label},
        }, .{});
        defer self.allocator.free(filters);
        const containers = lease.client.containers().list(.{ .all = true, .filters = filters }) catch |err| {
            return lease.captureError(err, null);
        };
        defer containers.deinit();
        if (containers.value.len != 0) return error.DockerStackResourcesRemain;
        const networks = lease.client.networks().list(.{ .filters = filters }) catch |err| {
            return lease.captureError(err, null);
        };
        defer networks.deinit();
        if (networks.value.len != 0) return error.DockerStackResourcesRemain;
    }

    fn encode(self: *Worker, value: anytype) ![]const u8 {
        var buffer: [result_limit]u8 = undefined;
        var writer: std.Io.Writer = .fixed(&buffer);
        std.json.Stringify.value(value, .{ .emit_null_optional_fields = false }, &writer) catch {
            return error.DockerJobResultTooLarge;
        };
        return self.allocator.dupe(u8, writer.buffered());
    }
};

const ContainerWaitResult = struct {
    container_id: []const u8,
    condition: []const u8,
    exit_code: i64,
    error_message: ?[]const u8 = null,
    stdout: []const u8,
    stderr: []const u8,
    logs_truncated: bool,
    logs_error: ?[]const u8 = null,
};

fn conditionWireValue(condition: WaitCondition) []const u8 {
    return switch (condition) {
        .not_running => "not-running",
        .next_exit => "next-exit",
        .removed => "removed",
    };
}

const ComposeResult = struct {
    report: *const compose.Report,

    pub fn jsonStringify(self: ComposeResult, json: *std.json.Stringify) !void {
        try json.beginObject();
        try json.objectField("created_containers");
        try json.write(self.report.created_containers.items.len);
        try json.objectField("created_networks");
        try json.write(self.report.created_networks.items.len);
        try json.objectField("cleanup_errors");
        try json.beginArray();
        for (self.report.cleanup_errors.items) |issue| try json.write(.{
            .kind = issue.kind,
            .id = issue.id,
            .operation = issue.operation,
            .error_code = @errorName(issue.err),
        });
        try json.endArray();
        try json.endObject();
    }
};

fn deadline(seconds: i64) std.Io.Timeout {
    return .{ .duration = .{ .raw = .fromSeconds(seconds), .clock = .awake } };
}

fn splitReference(text: []const u8) struct { repository: []const u8, tag: []const u8 } {
    if (std.mem.findScalarLast(u8, text, '@')) |at| return .{ .repository = text[0..at], .tag = text[at + 1 ..] };
    const slash = std.mem.findScalarLast(u8, text, '/');
    if (std.mem.findScalarLast(u8, text, ':')) |colon| {
        if (slash == null or colon > slash.?) return .{ .repository = text[0..colon], .tag = text[colon + 1 ..] };
    }
    return .{ .repository = text, .tag = "latest" };
}

pub fn validateImage(text: []const u8) !void {
    if (text.len == 0 or text.len > 255) return error.InvalidRequest;
    for (text) |byte| if (byte <= ' ' or byte >= 0x7f) return error.InvalidRequest;
    const ref = splitReference(text);
    if (ref.repository.len == 0 or ref.tag.len == 0) return error.InvalidRequest;
}
