const std = @import("std");
const dockerz = @import("dockerz");
const Pool = @import("client_pool.zig").ClientPool;
const Config = @import("types.zig").Config;
const Allocator = std.mem.Allocator;

const capacity = 64;
const Epoch = [16]u8;

const Cursor = struct {
    epoch: Epoch,
    sequence: u64,

    pub fn jsonStringify(self: Cursor, json: *std.json.Stringify) !void {
        var buffer: [@sizeOf(Epoch) + 1 + 20]u8 = undefined;
        const text = std.fmt.bufPrint(&buffer, "{s}-{d}", .{ &self.epoch, self.sequence }) catch unreachable;
        try json.write(text);
    }

    fn parse(text: []const u8) !Cursor {
        const epoch_len = @sizeOf(Epoch);
        if (text.len <= epoch_len + 1 or text.len > epoch_len + 1 + 20 or text[epoch_len] != '-') {
            return error.InvalidRequest;
        }
        const epoch = text[0..epoch_len].*;
        const sequence = text[epoch_len + 1 ..];
        for (epoch) |byte| if (!std.ascii.isDigit(byte) and (byte < 'a' or byte > 'f')) {
            return error.InvalidRequest;
        };
        for (sequence) |byte| if (!std.ascii.isDigit(byte)) return error.InvalidRequest;
        return .{ .epoch = epoch, .sequence = std.fmt.parseInt(u64, sequence, 10) catch return error.InvalidRequest };
    }
};

fn Text(comptime bytes: usize) type {
    return struct {
        data: [bytes]u8 = undefined,
        len: usize = 0,

        fn init(input: ?[]const u8) @This() {
            const text = input orelse return .{};
            if (text.len > bytes or !std.unicode.utf8ValidateSlice(text)) return .{};
            var result: @This() = .{ .len = text.len };
            @memcpy(result.data[0..text.len], text);
            return result;
        }

        fn slice(self: *const @This()) ?[]const u8 {
            return if (self.len == 0) null else self.data[0..self.len];
        }
    };
}

const Event = struct {
    kind: Text(32),
    action: Text(128),
    resource_id: Text(256),
    time_ns: ?i64,

    pub fn jsonStringify(self: Event, json: *std.json.Stringify) !void {
        try json.write(.{
            .type = self.kind.slice(),
            .action = self.action.slice(),
            .resource_id = self.resource_id.slice(),
            .time_ns = self.time_ns,
        });
    }
};

const Snapshot = struct {
    cursor: Cursor,
    reset_required: bool,
    items: []const Event,
};

pub const Subscriber = struct {
    allocator: Allocator,
    io: std.Io,
    pool: Pool,
    epoch: Epoch,
    task: std.Io.Future(void),
    stopping: std.atomic.Value(bool) = .init(false),
    mutex: std.Io.Mutex = .init,
    sequence: u64 = 0,
    retained: usize = 0,
    gap: bool = false,
    ring: [capacity]Event = undefined,

    pub fn start(allocator: Allocator, io: std.Io, config: Config) !*Subscriber {
        var random: [8]u8 = undefined;
        try io.randomSecure(&random);
        const self = try allocator.create(Subscriber);
        errdefer allocator.destroy(self);
        var private = config;
        private.pool_size = 1;
        self.* = .{
            .allocator = allocator,
            .io = io,
            .pool = try Pool.init(allocator, io, private),
            .epoch = std.fmt.bytesToHex(random, .lower),
            .task = undefined,
        };
        errdefer self.pool.deinit();
        self.task = try io.concurrent(run, .{self});
        return self;
    }

    pub fn stop(self: *Subscriber) void {
        self.stopping.store(true, .release);
        self.task.cancel(self.io);
        self.pool.deinit();
        self.allocator.destroy(self);
    }

    pub fn snapshot(self: *Subscriber, arena: Allocator, after: ?[]const u8) !Snapshot {
        const cursor = if (after) |text| try Cursor.parse(text) else null;
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const floor = self.sequence - self.retained;
        const reset = if (cursor) |c|
            !std.mem.eql(u8, &c.epoch, &self.epoch) or c.sequence < floor or c.sequence > self.sequence
        else
            false;
        const start_sequence = if (cursor != null and !reset) cursor.?.sequence else floor;
        const items = try arena.alloc(Event, @intCast(self.sequence - start_sequence));
        for (items, 0..) |*item, offset| {
            item.* = self.ring[(start_sequence + offset) % capacity];
        }
        return .{
            .cursor = .{ .epoch = self.epoch, .sequence = self.sequence },
            .reset_required = reset,
            .items = items,
        };
    }

    pub fn onEvent(self: *Subscriber, event: dockerz.engine.models.EventMessage) !bool {
        if (self.stopping.load(.acquire)) return false;
        const item: Event = .{
            .kind = .init(event.Type),
            .action = .init(event.Action),
            .resource_id = .init(if (event.Actor) |actor| actor.ID else null),
            .time_ns = event.timeNano,
        };
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.ring[self.sequence % capacity] = item;
        self.sequence += 1;
        self.retained = @min(self.retained + 1, capacity);
        self.gap = false;
        return true;
    }

    fn loseStream(self: *Subscriber) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.gap) return;
        // Reserve a sequence number so even a client at the previous head sees the gap.
        self.sequence += 1;
        self.retained = 0;
        self.gap = true;
    }

    fn run(self: *Subscriber) void {
        while (!self.stopping.load(.acquire)) {
            self.receive() catch |err| switch (err) {
                error.Canceled => return,
                else => {}, // The gap is surfaced to polling clients below.
            };
            if (self.stopping.load(.acquire)) return;
            self.loseStream();
            std.Io.sleep(self.io, .fromSeconds(1), .awake) catch return;
        }
    }

    fn receive(self: *Subscriber) !void {
        var lease = try self.pool.acquire(null);
        defer lease.release();
        defer lease.invalidate();
        try lease.client.system().events(.{
            .timeout = .{ .duration = .{ .raw = .fromSeconds(3), .clock = .awake } },
        }, self);
    }
};

test "Docker event cursors detect retention overflow, reconnect gaps and instance changes" {
    var subscriber: Subscriber = .{
        .allocator = std.testing.allocator,
        .io = std.testing.io,
        .pool = undefined,
        .task = undefined,
        .epoch = "0123456789abcdef".*,
    };
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const scratch = arena.allocator();

    for (0..capacity + 1) |index| {
        try std.testing.expect(try subscriber.onEvent(.{ .timeNano = @intCast(index) }));
    }
    const overflow = try subscriber.snapshot(scratch, "0123456789abcdef-0");
    try std.testing.expect(overflow.reset_required);
    try std.testing.expectEqual(capacity, overflow.items.len);
    try std.testing.expectEqual(@as(?i64, 1), overflow.items[0].time_ns);
    try std.testing.expectEqual(@as(?i64, capacity), overflow.items[capacity - 1].time_ns);

    const latest = try scratch.print("0123456789abcdef-{d}", .{overflow.cursor.sequence});
    subscriber.loseStream();
    const gap = try subscriber.snapshot(scratch, latest);
    try std.testing.expect(gap.reset_required);
    try std.testing.expectEqual(0, gap.items.len);
    try std.testing.expect((try subscriber.snapshot(scratch, "1111111111111111-0")).reset_required);
    try std.testing.expectError(error.InvalidRequest, subscriber.snapshot(scratch, "0123456789abcdef--1"));
}
