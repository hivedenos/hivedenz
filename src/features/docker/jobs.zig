const std = @import("std");
const dockerz = @import("dockerz");
const types = @import("types.zig");
const Pool = @import("client_pool.zig").ClientPool;
const Allocator = std.mem.Allocator;
const compose = dockerz.compose;

const queue_capacity = 8;
const history_capacity = 16;
const result_limit = 256 * 1024;
pub const yaml_limit = 192 * 1024;
const pull_timeout = deadline(120);
const disk_timeout = deadline(30);

pub const Id = [32]u8;
pub const Kind = enum { image_pull, disk_usage, compose_up, compose_down };
pub const Input = union(Kind) {
    image_pull: []const u8,
    disk_usage,
    compose_up: compose.LoadedProject,
    compose_down: []const u8,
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
            .disk_usage => {},
        }
    }
};

pub const Worker = struct {
    allocator: Allocator,
    io: std.Io,
    pool: Pool,
    labels: types.DockerzLabels,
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
    pub fn start(allocator: Allocator, io: std.Io, config: types.Config, labels: types.DockerzLabels) !*Worker {
        const self = try allocator.create(Worker);
        errdefer allocator.destroy(self);
        var worker_config = config;
        worker_config.pool_size = 1;
        self.* = .{
            .allocator = allocator,
            .io = io,
            .pool = try Pool.init(allocator, io, worker_config),
            .labels = labels,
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
        var lease = try self.pool.acquire(null);
        defer lease.release();
        switch (input) {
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
        }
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

pub fn validateProject(name: []const u8) !void {
    if (name.len == 0 or name.len > 64) return error.InvalidRequest;
    if (!std.ascii.isLower(name[0]) and !std.ascii.isDigit(name[0])) return error.InvalidRequest;
    for (name) |byte| {
        if (!std.ascii.isLower(byte) and !std.ascii.isDigit(byte) and byte != '-' and byte != '_') {
            return error.InvalidRequest;
        }
    }
}
