const std = @import("std");
const dockerz = @import("dockerz");
const types = @import("types.zig");
const Pool = @import("client_pool.zig").ClientPool;
const Allocator = std.mem.Allocator;
const compose = dockerz.compose;
const stacks = @import("stacks.zig");
const stack_engine = @import("stack_engine.zig");
const docker_logs = @import("logs.zig");

const queue_capacity = 8;
const history_capacity = 16;
const result_limit = 256 * 1024;
const pull_timeout = deadline(120);
const disk_timeout = deadline(30);
const volume_prune_timeout = deadline(120);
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
    volume_prune,
    compose_up,
    compose_down,
    stack_deploy,
    stack_teardown,
    container_wait,
};
pub const StackWork = struct {
    arena: std.heap.ArenaAllocator,
    deployment: stacks.Deployment,
    project: ?compose.LoadedProject = null,

    pub fn deinit(self: *StackWork) void {
        if (self.project) |*project| project.deinit();
        self.arena.deinit();
    }
};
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
    volume_prune: ?[]const u8,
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
    failure_message: ?[]const u8 = null,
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
        if (self.failure_message) |message| {
            try json.objectField("failure_message");
            try json.write(message);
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
            .stack_deploy, .stack_teardown => |*deployment| deployment.deinit(),
            .container_wait => |wait| allocator.free(wait.container_id),
            .volume_prune => |filters| if (filters) |text| allocator.free(text),
            .disk_usage => {},
        }
    }
};

pub const Worker = struct {
    allocator: Allocator,
    io: std.Io,
    pool: Pool,
    labels: types.DockerzLabels,
    stack_store: ?*stacks.Store,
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
        self.* = .{
            .allocator = allocator,
            .io = io,
            .pool = try Pool.init(allocator, io, worker_config),
            .labels = labels,
            .stack_store = store,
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
            if (status.failure_message) |message| status.failure_message = try allocator.dupe(u8, message);
            errdefer if (status.failure_message) |message| allocator.free(message);
            if (status.result_json) |result| status.result_json = try allocator.dupe(u8, result);
            return status;
        }
        return error.DockerJobNotFound;
    }

    fn matches(status: Status, id: []const u8) bool {
        return std.mem.eql(u8, &status.id, id);
    }

    fn freeResult(self: *Worker, status: Status) void {
        if (status.failure_message) |message| self.allocator.free(message);
        if (status.result_json) |result| self.allocator.free(result);
    }

    fn setFailureMessage(self: *Worker, status: *Status, raw_message: []const u8) void {
        const diag = types.Diagnostic.init(0, "", raw_message);
        const message = diag.message();
        if (message.len == 0) return;
        const copy = self.allocator.dupe(u8, message) catch return;
        if (status.failure_message) |previous| self.allocator.free(previous);
        status.failure_message = copy;
    }

    fn captureLeaseError(self: *Worker, lease: *Pool.Lease, err: anyerror, status: *Status) types.Error {
        const mapped = lease.captureError(err, null);
        if (lease.client.last_error) |last| {
            if (last.message) |message| self.setFailureMessage(status, message);
        }
        return mapped;
    }

    fn captureComposeError(self: *Worker, client: *dockerz.engine.Client, err: anyerror, status: *Status) void {
        switch (err) {
            error.UnexpectedHttpStatus, error.NotFound, error.Conflict => {},
            else => return,
        }
        const last = client.last_error orelse return;
        const message = last.message orelse return;
        self.setFailureMessage(status, message);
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
        switch (input) {
            .stack_deploy => |work| return self.executeStack(.deploy, work, status),
            .stack_teardown => |work| return self.executeStack(.teardown, work, status),
            else => {},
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
                    else => return self.captureLeaseError(&lease, err, status),
                };
            },
            .disk_usage => {
                const parsed = lease.client.system().diskUsage(.{ .timeout = disk_timeout }) catch |err| {
                    return self.captureLeaseError(&lease, err, status);
                };
                defer parsed.deinit();
                // Disk inventories can exceed the job buffer even within dockerz's response limit.
                status.result_json = try std.json.Stringify.valueAlloc(
                    self.allocator,
                    parsed.value,
                    .{ .emit_null_optional_fields = false },
                );
            },
            .volume_prune => |filters| {
                const parsed = lease.client.volumes().prune(.{
                    .filters = filters,
                    .timeout = volume_prune_timeout,
                }) catch |err| return self.captureLeaseError(&lease, err, status);
                defer parsed.deinit();
                status.result_json = try std.json.Stringify.valueAlloc(
                    self.allocator,
                    parsed.value,
                    .{ .emit_null_optional_fields = false },
                );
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
                    // Cleanup requests may have replaced last_error; only capture when no cleanup error occurred.
                    if (report.cleanup_errors.items.len == 0) {
                        self.captureComposeError(lease.client, err, status);
                    }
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
                    return self.captureLeaseError(&lease, err, status);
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

    fn executeStack(self: *Worker, action: stacks.Action, work: StackWork, status: *Status) !void {
        const deployment = work.deployment;
        var warning: ?[]const u8 = null;
        const outcome = self.applyStack(action, work, status, &warning);
        var failure: ?[]const u8 = null;
        outcome catch |err| {
            status.failure = @errorName(err);
            failure = switch (err) {
                error.DockerStackMigrationRequired => "Legacy Docker resources still require migration. Review the saved revision before retrying.",
                error.DockerStackVolumeMappingRequired => "Replacement would detach a volume. Declare the existing volume by its exact Docker name and mount it at the same destination before retrying.",
                error.ContainerBackupNameCollision, error.ContainerNotReadyForReplacement => "A container needs inspection before it can be replaced.",
                error.ContainerNameChanged => "A service’s container name changed. Restore the previous name or tear down the stack before deploying with the new name.",
                error.ExternalContainerNotFound => "An external container referenced by network_mode was not found. Start it or update network_mode before retrying.",
                error.ExternalContainerNotRunning => "An external container referenced by network_mode is not running. Start it before retrying.",
                error.Timeout, error.DockerTimeout => "Docker timed out. Inspect the project before retrying.",
                else => status.failure_message orelse "Dockerz did not complete the stack operation. Inspect the job and Docker resources before retrying.",
            };
        };
        try self.stack_store.?.finish(deployment.project, deployment.revision, action, failure, warning);
    }

    fn applyStack(self: *Worker, action: stacks.Action, work: StackWork, status: *Status, warning: *?[]const u8) !void {
        const deployment = work.deployment;
        var lease = try self.pool.acquire(null);
        defer lease.release();
        lease.client.operation_deadline = deadline(if (action == .deploy) 600 else 120).toTimestamp(self.io);
        defer lease.client.operation_deadline = null;
        var scratch = std.heap.ArenaAllocator.init(self.allocator);
        defer scratch.deinit();
        var applied = if (action == .teardown and deployment.yaml.len != 0)
            try stack_engine.load(self.allocator, deployment, null)
        else
            null;
        defer if (applied) |*project| project.deinit();
        const desired = if (work.project) |project| project.value else null;
        const orphans = stack_engine.authorize(
            scratch.allocator(),
            lease.client,
            deployment,
            desired,
            if (applied) |project| project.value else null,
        ) catch |err| switch (err) {
            error.DockerStackMigrationRequired, error.ContainerBackupNameCollision, error.OutOfMemory => return err,
            else => return self.captureLeaseError(&lease, err, status),
        };
        var retiring: stack_engine.RetiringServices = .{
            .client = lease.client,
            .orphans = orphans,
            .stop = .{ .timeout_signal = 10, .timeout = deadline(15) },
        };
        var options = stack_engine.execution_options;
        options.image_pull_timeout = pull_timeout;
        options.stop = retiring.stop;
        if (orphans.len != 0) options.before_apply = .{
            .context = &retiring,
            .run = stack_engine.RetiringServices.stopBeforeApply,
        };
        const executor: compose.Executor = .{ .client = lease.client };
        var report = switch (action) {
            .deploy => executor.up(desired.?, options),
            .teardown => if (applied) |project|
                executor.downProject(project.value, options)
            else
                executor.down(deployment.engine_project, options),
        };
        defer report.deinit();

        if (!report.services_started and report.cleanup_errors.items.len == 0) {
            if (report.failure) |err| self.captureComposeError(lease.client, err, status);
        }

        const cleanup_count = report.cleanup_errors.items.len;
        retiring.finish(&report);
        if (!report.services_started and report.cleanup_errors.items.len != cleanup_count) {
            warning.* = "Some retired containers could not be restarted. Inspect the job before retrying.";
        }
        if (report.failure != null) lease.invalidate();
        if (report.services_started and report.failure != null) {
            warning.* = "Services started, but cleanup did not finish. Inspect the job before retrying.";
        }
        if (report.replacement_recovery.items.len != 0) {
            warning.* = "A replacement backup remains. Inspect the job and both containers before retrying.";
        }
        status.result_json = self.encode(ComposeResult{ .report = &report, .saved_stack = true }) catch blk: {
            if (warning.* == null) warning.* = "Could not retain Docker job details. Inspect the project before retrying.";
            break :blk null;
        };
        if (!report.services_started) if (report.failure) |err| return err;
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
    saved_stack: bool = false,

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
        if (self.saved_stack or self.report.ensured_volumes.items.len != 0) {
            try json.objectField("ensured_volumes");
            try json.write(self.report.ensured_volumes.items);
        }
        if (self.saved_stack or self.report.replacement_recovery.items.len != 0) {
            try json.objectField("replacement_recovery");
            try json.write(self.report.replacement_recovery.items);
        }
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
