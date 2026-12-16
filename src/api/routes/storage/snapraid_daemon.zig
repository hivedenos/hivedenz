const std = @import("std");
const httpz = @import("httpz");
const App = @import("../../../app.zig").App;
const client = @import("../../../features/storage/snapraid/client.zig");
const lifecycle = @import("../../../features/storage/snapraid/state.zig");
const t = @import("../../../features/storage/snapraid/types.zig");
const types = @import("../../../features/storage/types.zig");
const http = @import("format_http.zig");
const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const Text = []const u8;
const field = client.field;
const same = lifecycle.equal;

fn find(app: *App, req: *httpz.Request) !t.Slot {
    const id = req.param("id") orelse return error.SnapraidNotFound;
    for (app.storage.snapraid_slots) |slot| {
        if (same(slot.id, id)) return slot;
    }
    return error.SnapraidNotFound;
}

fn limit(req: *httpz.Request, key: Text) !u8 {
    const query = req.query() catch return error.InvalidRequest;
    const text = query.get(key) orelse return 20;
    for (text) |ch| if (!std.ascii.isDigit(ch)) return error.InvalidRequest;
    const n = std.fmt.parseInt(u8, text, 10) catch return error.InvalidRequest;
    if (n > 100) return error.InvalidRequest;
    return n;
}

pub fn list(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    const slots = app.storage.snapraid_slots;
    const items = try req.arena.alloc(Value, slots.len);
    for (slots, items) |slot, *item| item.* = try client.capability(req.arena, app.io, slot);
    res.header("Cache-Control", "no-store");
    try res.json(.{ .items = items }, .{});
}

fn stale(first: Value, second: Value, key: Text) bool {
    const p = field(first, "pulse", .object) catch return true;
    const q = field(second, "pulse", .object) catch return true;
    const before = field(p, key, .integer) catch return true;
    const after = field(q, key, .integer) catch return true;
    return before.integer != after.integer;
}

pub fn detail(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    const slot = try find(app, req);
    const a = req.arena;
    const path = try a.print("/v1/array?limit_diffs={d}&limit_fixes={d}", .{
        try limit(req, "limit_diffs"), try limit(req, "limit_fixes"),
    });
    const state = try client.request(a, app.io, slot, .GET, "/v1/state", null);
    var array = try client.request(a, app.io, slot, .GET, path, null);
    const disks = try client.request(a, app.io, slot, .GET, "/v2/disks", null);
    for ([_]Text{ "engine_conf", "daemon_conf", "engine_content" }) |key| {
        _ = array.object.swapRemove(key);
    }
    res.header("Cache-Control", "no-store");
    try res.json(.{
        .id = slot.id,
        .state = state,
        .array = array,
        .disks = disks,
        .observed_at = std.Io.Clock.real.now(app.io).toSeconds(),
        .stale = stale(state, array, "array") or stale(state, disks, "disks") or
            !array.object.contains("block_size_bytes") or same(state.object.get("health").?.string, "pending"),
        .differences_cached = true,
        .differences_available = array.object.contains("last_diff_at"),
    }, .{});
}

fn trimTask(task: *Value, max_messages: usize) void {
    _ = task.object.swapRemove("log_file");
    _ = task.object.swapRemove("report_output");
    // The daemon does not count fatal messages against its limit.
    const messages = &task.object.getPtr("messages").?.array.items;
    messages.len = @min(messages.len, max_messages);
}

pub fn tasks(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    const slot = try find(app, req);
    const a = req.arena;
    const history = try limit(req, "limit_history");
    const messages = try limit(req, "limit_messages");
    const path = try a.print("/v1/tasks?limit_history={d}&limit_messages={d}", .{ history, messages });
    const current = try a.print("/v1/activity?limit_messages={d}", .{messages});
    _ = try client.binding(a, app.io, slot);
    const collection = try client.request(a, app.io, slot, .GET, path, null);
    var activity = try client.request(a, app.io, slot, .GET, current, null);
    for ([_]Text{ "active", "pending", "history" }) |key| {
        for (collection.object.get(key).?.array.items) |*task| trimTask(task, messages);
    }
    if (activity != .null) trimTask(&activity, messages);
    res.header("Cache-Control", "no-store");
    try res.json(.{
        .id = slot.id,
        .tasks = collection,
        .activity = activity,
        .observed_at = std.Io.Clock.real.now(app.io).toSeconds(),
        .stale = if (activity == .null) collection.object.get("active").?.array.items.len > 0 else stale(collection, activity, "tasks"),
    }, .{});
}

const Settings = struct {
    maintenance_schedule: Text,
    sync_threshold_deletes: u16,
    sync_threshold_updates: u16,
    scrub_percentage: f64,
    scrub_older_than: u16,

    fn read(a: Allocator, io: std.Io, slot: t.Slot) !Settings {
        return from(a, try client.request(a, io, slot, .GET, "/v2/config", null));
    }

    fn from(a: Allocator, conf: Value) !Settings {
        const result = std.json.parseFromValueLeaky(Settings, a, conf, .{
            .ignore_unknown_fields = true,
        }) catch return error.SnapraidIncompatible;
        if (result.sync_threshold_deletes > 10000 or result.sync_threshold_updates > 10000 or
            result.scrub_older_than > 1000 or result.scrub_percentage < 0 or
            result.scrub_percentage > 100) return error.SnapraidIncompatible;
        return result;
    }

    fn protected(self: Settings) bool {
        return self.sync_threshold_deletes > 0 and self.sync_threshold_updates > 0;
    }
};

const Patch = struct {
    maintenance_schedule: ?Text = null,
    sync_threshold_deletes: ?u16 = null,
    sync_threshold_updates: ?u16 = null,
    scrub_percentage: ?f64 = null,
    scrub_older_than: ?u16 = null,

    fn validate(self: Patch) !void {
        if (self.maintenance_schedule) |schedule| {
            if (schedule.len != 0) {
                if (schedule.len != 5 or schedule[2] != ':') return error.InvalidRequest;
                for (schedule, 0..) |ch, i| {
                    if (i != 2 and !std.ascii.isDigit(ch)) return error.InvalidRequest;
                }
                if (std.mem.order(u8, schedule[0..2], "23") == .gt or
                    std.mem.order(u8, schedule[3..], "59") == .gt) return error.InvalidRequest;
            }
        }
        for ([_]?u16{ self.sync_threshold_deletes, self.sync_threshold_updates }) |value| {
            if (value) |n| if (n == 0 or n > 10000) return error.InvalidRequest;
        }
        if (self.scrub_older_than) |days| if (days > 1000) return error.InvalidRequest;
        if (self.scrub_percentage) |percent| {
            // v2.2 persists percentages to two decimal places. Reject silent rounding.
            if (percent < 0 or percent > 100 or @round(percent * 100) / 100 != percent)
                return error.InvalidRequest;
        }
    }

    fn apply(self: Patch, before: Settings) Settings {
        var after = before;
        inline for (@typeInfo(Patch).@"struct".field_names) |key| {
            if (@field(self, key)) |value| @field(after, key) = value;
        }
        return after;
    }
};

pub fn settings(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    const slot = try find(app, req);
    _ = try client.binding(req.arena, app.io, slot);
    const conf = try Settings.read(req.arena, app.io, slot);
    res.header("Cache-Control", "no-store");
    try res.json(.{ .id = slot.id, .settings = conf }, .{});
}

const Operation = enum {
    settings,
    diff,
    check,
    refresh,
    maintenance,
    sync,
    scrub,
    undelete,
    heal,

    fn recovery(op: Operation) bool {
        return op == .undelete or op == .heal;
    }

    fn confirmed(op: Operation) bool {
        return op != .diff and op != .check and op != .refresh;
    }

    fn effects(op: Operation) Text {
        return switch (op) {
            .settings => "Persist only the proposed daemon settings. A schedule can start automatic maintenance.",
            .diff => "Scan all data disks and update the recorded differences. No parity update.",
            .check => "Read and verify the full array without repairing files.",
            .refresh => "Wake disks, reread content and generate a report.",
            .maintenance => "Wake disks, sync with both thresholds, optionally scrub, then run configured finalizers and reporting even on failure.",
            .sync => "Update parity and content with both sync thresholds. No maintenance wrapper or scrub.",
            .scrub => "Read array blocks and update content metadata using the engine’s direct scrub defaults.",
            .undelete => "Restore missing files on the selected disks, rescan, and report. Without file filters all missing files on those disks are in scope.",
            .heal => "Repair all marked silent errors across the array, scrub bad blocks, and report.",
        };
    }

    fn warnings(op: Operation) []const Text {
        return switch (op) {
            .settings => &.{"Changes affect subsequent scheduled and manual maintenance."},
            .sync, .maintenance => &.{"Sync can permanently remove the ability to recover deleted or changed files. Thresholds can abort the sync."},
            .undelete, .heal => &.{"Keep all writers quiescent and scheduled maintenance disabled until recovery is verified and explicitly accepted. Never sync first."},
            .scrub => &.{"Direct scrub does not apply the scheduled maintenance percentage or age policy."},
            else => &.{"This operation can wake disks."},
        };
    }
};

const Proposal = struct {
    operation: Operation,
    settings: ?Patch = null,
    filter_disks: ?[]const Text = null,
    filters: ?[]const Text = null,
    writers_quiescent: ?bool = null,

    fn parse(a: Allocator, raw: Value, patch: bool) !Proposal {
        if (raw != .object) return error.InvalidRequest;
        const changes = if (patch) raw else raw.object.get("settings");
        if (changes) |obj| {
            if (obj != .object or obj.object.count() == 0) return error.InvalidRequest;
            var it = obj.object.iterator();
            while (it.next()) |entry| {
                const key = entry.key_ptr.*;
                const v = entry.value_ptr.*;
                if (same(key, "maintenance_schedule")) {
                    if (v != .string) return error.InvalidRequest;
                } else if (same(key, "scrub_percentage")) {
                    if (v != .integer and v != .float) return error.InvalidRequest;
                } else if (v != .integer) return error.InvalidRequest;
            }
        }
        if (!patch) {
            const op = raw.object.get("operation") orelse return error.InvalidRequest;
            if (op != .string) return error.InvalidRequest;
            if (same(op.string, "fix")) return error.SnapraidUnsupported;
            // Zig JSON also accepts the decimal spelling of an enum ordinal.
            if (std.meta.stringToEnum(Operation, op.string) == null) return error.InvalidRequest;
            if (raw.object.get("writers_quiescent")) |v| if (v != .bool) return error.InvalidRequest;
            for ([_]Text{ "filters", "filter_disks" }) |key| {
                if (raw.object.get(key)) |v| {
                    if (v != .array or v.array.items.len == 0 or v.array.items.len > 16)
                        return error.InvalidRequest;
                    for (v.array.items) |item| if (item != .string) return error.InvalidRequest;
                }
            }
        }
        const input: Proposal = if (patch) .{
            .operation = .settings,
            .settings = std.json.parseFromValueLeaky(Patch, a, raw, .{}) catch return error.InvalidRequest,
        } else std.json.parseFromValueLeaky(Proposal, a, raw, .{}) catch return error.InvalidRequest;
        if ((input.operation == .settings) != (input.settings != null)) return error.InvalidRequest;
        if (input.settings) |update| try update.validate();
        if (input.operation.recovery()) {
            if (input.writers_quiescent != true) return error.InvalidRequest;
        } else if (input.writers_quiescent != null) return error.InvalidRequest;
        if (input.operation == .undelete) {
            try validateNames(input.filter_disks orelse return error.InvalidRequest, false);
            if (input.filters) |filters| try validateNames(filters, true);
        } else if (input.filter_disks != null or input.filters != null) return error.InvalidRequest;
        return input;
    }

    fn authorize(input: Proposal, slot: t.Slot) !void {
        if (input.operation == .settings) {
            if (!slot.allow_settings) return error.SnapraidForbidden;
        } else if (!slot.allow_jobs or (input.operation.recovery() and !slot.allow_recovery)) {
            return error.SnapraidForbidden;
        }
    }
};

fn validateNames(values: []const Text, paths: bool) !void {
    for (values, 0..) |value, i| {
        if (value.len == 0 or value[0] == '-' or value.len > @as(usize, if (paths) 240 else 64))
            return error.InvalidRequest;
        for (values[0..i]) |earlier| if (same(earlier, value)) return error.InvalidRequest;
        var parts = std.mem.splitScalar(u8, value, '/');
        while (parts.next()) |part| {
            if (part.len == 0 or same(part, ".") or same(part, "..")) return error.InvalidRequest;
            for (part) |ch| {
                if (!std.ascii.isAlphanumeric(ch) and ch != '_' and ch != '-' and ch != '.')
                    return error.InvalidRequest;
            }
            if (!paths and part.len != value.len) return error.InvalidRequest;
        }
    }
}

const expiry_seconds = 120;
const Hash = std.crypto.hash.sha2.Sha256;
const Digest = [Hash.digest_length]u8;
const Confirmation = struct { id: types.FormatId, digest: Digest, deadline_ns: i96 };
const Confirmations = struct {
    mutex: std.Io.Mutex = .init,
    entries: [64]?Confirmation = @splat(null),

    fn issue(self: *Confirmations, io: std.Io, digest: Digest) !types.FormatId {
        var random: [16]u8 = undefined;
        try io.randomSecure(&random);
        const id = std.fmt.bytesToHex(random, .lower);
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const now = std.Io.Clock.boot.now(io).nanoseconds;
        for (&self.entries) |*entry| {
            if (entry.*) |old| if (old.deadline_ns > now) continue;
            entry.* = .{ .id = id, .digest = digest, .deadline_ns = now + expiry_seconds * std.time.ns_per_s };
            return id;
        }
        return error.SnapraidBusy;
    }

    fn consume(self: *Confirmations, io: std.Io, id: types.FormatId, digest: Digest) !void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        for (&self.entries) |*entry| {
            const item = entry.* orelse continue;
            if (!std.crypto.timing_safe.eql(types.FormatId, id, item.id)) continue;
            entry.* = null;
            if (item.deadline_ns <= std.Io.Clock.boot.now(io).nanoseconds or
                !std.crypto.timing_safe.eql(Digest, item.digest, digest))
                return error.SnapraidConfirmationInvalid;
            return;
        }
        return error.SnapraidConfirmationInvalid;
    }
};
var confirmations: Confirmations = .{};

// Daemon timestamps have no UTC offset. Compare its two local times, not the server's
// wall clock; reject future times and stale reports including across date boundaries.
fn localSeconds(text: Text) !i64 {
    if (text.len != 19 or text[4] != '-' or text[7] != '-' or text[10] != 'T' or
        text[13] != ':' or text[16] != ':') return error.SnapraidIncompatible;
    var parts: [6]u16 = undefined;
    for ([_]usize{ 0, 5, 8, 11, 14, 17 }, &parts) |start, *p| {
        const digits = text[start..][0..if (start == 0) @as(usize, 4) else 2];
        for (digits) |ch| if (!std.ascii.isDigit(ch)) return error.SnapraidIncompatible;
        p.* = std.fmt.parseInt(u16, digits, 10) catch return error.SnapraidIncompatible;
    }
    const year, const month, const day, const hour, const minute, const second = parts;
    if (year < 1970 or month == 0 or month > 12 or day == 0 or hour > 23 or minute > 59 or second > 59)
        return error.SnapraidIncompatible;
    const epoch = std.time.epoch;
    if (day > epoch.getDaysInMonth(year, @fromBackingInt(@intCast(month))))
        return error.SnapraidIncompatible;
    const y: i64 = year - 1;
    var days = y * 365 + @divFloor(y, 4) - @divFloor(y, 100) + @divFloor(y, 400) + day - 1;
    for (1..month) |m| days += epoch.getDaysInMonth(year, @fromBackingInt(@intCast(m)));
    return ((days * 24 + hour) * 60 + minute) * 60 + second;
}

fn freshDiff(collection: Value, array: Value, conf: Settings) !void {
    const history = collection.object.get("history").?.array.items;
    if (history.len == 0) return error.SnapraidConflict;
    const task = history[0];
    if (!same(task.object.get("command").?.string, "diff") or
        !same(task.object.get("status").?.string, "terminated") or
        !same(task.object.get("health").?.string, "passed")) return error.SnapraidConflict;
    const code = (try field(task, "exit_code", .integer)).integer;
    // EXIT_SYNC_NEEDED is normal for a successful diff with changed files.
    if (code != 0 and code != 2) return error.SnapraidConflict;
    const pulse = try field(collection, "pulse", .object);
    const now = try localSeconds((try field(pulse, "current_at", .string)).string);
    const finished = try localSeconds((try field(task, "finished_at", .string)).string);
    if (finished > now or now - finished > expiry_seconds) return error.SnapraidConflict;
    const removed = (try field(array, "diff_removed", .integer)).integer;
    const updated = (try field(array, "diff_updated", .integer)).integer;
    if (removed < 0 or updated < 0 or removed >= conf.sync_threshold_deletes or
        updated >= conf.sync_threshold_updates) return error.SnapraidConflict;
}

const Snapshot = struct {
    health: Text,
    conf: Settings,
    digest: Digest,
    array: Value,

    fn read(app: *App, a: Allocator, slot: t.Slot, input: Proposal) !Snapshot {
        const io = app.io;
        const op = input.operation;
        const array = try client.binding(a, io, slot);
        const config = try client.request(a, io, slot, .GET, "/v2/config", null);
        const conf = try Settings.from(a, config);
        const disks = try client.request(a, io, slot, .GET, "/v2/disks", null);
        const collection = try client.request(a, io, slot, .GET, "/v1/tasks?limit_history=1&limit_messages=0", null);
        const state = try client.request(a, io, slot, .GET, "/v1/state", null);
        const health = state.object.get("health").?.string;
        if (collection.object.get("active").?.array.items.len != 0 or
            collection.object.get("pending").?.array.items.len != 0 or
            state.object.contains("active_command") or state.object.contains("next_command") or
            !same(health, array.object.get("health").?.string) or stale(state, array, "array") or
            stale(state, config, "config") or stale(state, disks, "disks") or
            stale(state, collection, "tasks")) return error.SnapraidConflict;
        if (op == .sync or op == .maintenance) {
            if (!same(health, "passed") or !conf.protected()) return error.SnapraidConflict;
            if (op == .sync) try freshDiff(collection, array, conf);
        }
        if (input.settings) |patch| {
            if (patch.maintenance_schedule) |value| {
                if (value.len != 0 and (!patch.apply(conf).protected() or !same(health, "passed")))
                    return error.SnapraidConflict;
            }
        }
        if (op.recovery()) {
            if (conf.maintenance_schedule.len != 0) return error.SnapraidConflict;
            if (op == .heal and !same(health, "corrupt")) return error.SnapraidConflict;
            if (op == .undelete and !same(health, "passed")) return error.SnapraidConflict;
            for (input.filter_disks orelse &.{}) |name| {
                var matches: usize = 0;
                for (disks.object.get("data_disks").?.array.items) |disk| {
                    if (same(disk.object.get("name").?.string, name)) matches += 1;
                }
                if (matches != 1) return error.InvalidRequest;
            }
        }
        const files = app.storage.snapraid_targets;
        const root = app.storage.snapraid_root;
        const bytes = try lifecycle.ensureReady(a, io, root, slot, files, @tagName(op), disks);
        const digest = try fingerprint(slot, input, bytes, conf, state, array, disks);
        return .{ .health = health, .conf = conf, .digest = digest, .array = array };
    }
};

fn fingerprint(slot: t.Slot, input: Proposal, bytes: Text, conf: Settings, state: Value, array: Value, disks: Value) !Digest {
    var buf: [1024]u8 = undefined;
    var hash = std.Io.Writer.Hashing(Hash).init(&buf);
    const pulse = state.object.get("pulse").?;
    // Exclude the clock and live device telemetry. Bind monotonic change counters, actual
    // membership (including all split identities), settings and last recorded differences.
    try std.json.Stringify.value(.{
        .method = if (input.operation == .settings) @as(Text, "PATCH") else "POST",
        .slot = slot.id,
        .origin = slot.origin,
        .request = input,
        .health = state.object.get("health").?,
        .settings = conf,
        .array = pulse.object.get("array").?,
        .config = pulse.object.get("config").?,
        .tasks = pulse.object.get("tasks").?,
        .disks = pulse.object.get("disks").?,
        .last_command_at = array.object.get("last_command_at"),
        .last_diff_at = array.object.get("last_diff_at"),
        .removed = array.object.get("diff_removed"),
        .updated = array.object.get("diff_updated"),
    }, .{}, &hash.writer);
    for ([_]Text{ "data_disks", "parity_disks" }) |key| {
        for (disks.object.get(key).?.array.items) |disk| {
            try std.json.Stringify.value(.{
                .role = key,
                .name = disk.object.get("name").?,
                .health = disk.object.get("health").?,
                .splits = disk.object.get("splits").?,
            }, .{}, &hash.writer);
        }
    }
    try hash.writer.flush();
    hash.hasher.update(bytes);
    return hash.hasher.finalResult();
}

pub fn preview(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    const slot = try find(app, req);
    const input = try Proposal.parse(req.arena, try http.body(req, Value), false);
    try input.authorize(slot);
    lifecycle.lock(app.io, slot);
    defer lifecycle.unlock(app.io, slot);
    const observed = try Snapshot.read(app, req.arena, slot, input);
    const token = try confirmations.issue(app.io, observed.digest);
    res.header("Cache-Control", "no-store");
    try res.json(.{
        .id = slot.id,
        .operation = input.operation,
        .scope = input,
        .side_effects = input.operation.effects(),
        .health = observed.health,
        .settings = observed.conf,
        .warnings = input.operation.warnings(),
        .diff_removed = observed.array.object.get("diff_removed"),
        .diff_updated = observed.array.object.get("diff_updated"),
        .confirmation_token = @as(Text, &token),
        .expires_in_seconds = expiry_seconds,
    }, .{ .emit_null_optional_fields = false });
}

fn preflight(app: *App, req: *httpz.Request, slot: t.Slot, input: Proposal) !Snapshot {
    const token = if (req.header("x-confirmation-token")) |v|
        types.parseFormatId(v) catch return error.SnapraidConfirmationInvalid
    else if (input.operation.confirmed()) return error.SnapraidConfirmationInvalid else null;
    const current = try Snapshot.read(app, req.arena, slot, input);
    if (token) |id| try confirmations.consume(app.io, id, current.digest);
    return current;
}

pub fn patchSettings(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    const slot = try find(app, req);
    const a = req.arena;
    const input = try Proposal.parse(a, try http.body(req, Value), true);
    try input.authorize(slot);
    lifecycle.lock(app.io, slot);
    defer lifecycle.unlock(app.io, slot);
    const before = try preflight(app, req, slot, input);
    const patch = input.settings.?;
    const body = try std.json.Stringify.valueAlloc(a, patch, .{ .emit_null_optional_fields = false });
    _ = try client.request(a, app.io, slot, .PATCH, "/v2/config", body);
    const actual = Settings.read(a, app.io, slot) catch return error.SnapraidOutcomeUnknown;
    const expected = patch.apply(before.conf);
    if (!same(actual.maintenance_schedule, expected.maintenance_schedule) or
        actual.sync_threshold_deletes != expected.sync_threshold_deletes or
        actual.sync_threshold_updates != expected.sync_threshold_updates or
        actual.scrub_percentage != expected.scrub_percentage or
        actual.scrub_older_than != expected.scrub_older_than) return error.SnapraidOutcomeUnknown;
    res.header("Cache-Control", "no-store");
    try res.json(.{ .id = slot.id, .settings = actual }, .{});
}

const Command = struct {
    path: Text,
    body: Text,

    fn translate(a: Allocator, input: Proposal, conf: Settings) !Command {
        return switch (input.operation) {
            .diff, .check, .scrub => .{
                .path = "/v1/schedule",
                .body = try std.json.Stringify.valueAlloc(a, .{
                    .tasks = .{.{ .command = @tagName(input.operation) }},
                }, .{}),
            },
            .sync => .{
                .path = "/v1/schedule",
                .body = try std.json.Stringify.valueAlloc(a, .{
                    .tasks = .{.{ .command = "sync", .args = .{
                        "--gui-threshold-removes", try a.print("{d}", .{conf.sync_threshold_deletes}),
                        "--gui-threshold-updates", try a.print("{d}", .{conf.sync_threshold_updates}),
                    } }},
                }, .{}),
            },
            .maintenance => .{ .path = "/v1/maintenance", .body = "{\"ignore_thresholds\":false}" },
            .refresh => .{ .path = "/v1/refresh", .body = "{}" },
            .heal => .{ .path = "/v1/heal", .body = "{}" },
            .undelete => blk: {
                var filters: std.ArrayList(Text) = .empty;
                for (input.filters orelse &.{}) |file| {
                    // A leading slash anchors SnapRAID's filter at the array root. A bare
                    // filename would match every same-named file in all subdirectories.
                    try filters.append(a, try a.print("/{s}", .{file}));
                }
                break :blk .{
                    .path = "/v1/undelete",
                    .body = try std.json.Stringify.valueAlloc(a, .{
                        .filter_disks = input.filter_disks.?,
                        .filters = filters.items,
                    }, .{}),
                };
            },
            .settings => return error.InvalidRequest,
        };
    }
};

pub fn jobs(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    const slot = try find(app, req);
    const a = req.arena;
    const input = try Proposal.parse(a, try http.body(req, Value), false);
    if (input.operation == .settings) return error.InvalidRequest;
    try input.authorize(slot);
    lifecycle.lock(app.io, slot);
    defer lifecycle.unlock(app.io, slot);
    const observed = try preflight(app, req, slot, input);
    const command = try Command.translate(a, input, observed.conf);
    const location = try a.print("/api/v1/storage/snapraid/arrays/{s}/tasks", .{slot.id});
    if (input.operation.recovery()) {
        try lifecycle.recoveryHold(a, app.io, app.storage.snapraid_root, slot);
    }
    _ = try client.request(a, app.io, slot, .POST, command.path, command.body);
    res.status = 202;
    res.header("Location", location);
    res.header("Cache-Control", "no-store");
    try res.json(.{ .id = slot.id, .operation = input.operation, .tasks_url = location }, .{});
}

fn parseTest(a: Allocator, json: Text, patch: bool) !Proposal {
    return Proposal.parse(a, try std.json.parseFromSliceLeaky(Value, a, json, .{}), patch);
}

test "snapraid daemon rejects command injection, unscoped recovery and unsafe settings" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_]Text{
        \\{"operation":"1"}
        ,
        \\{"operation":"check","args":["-a"]}
        ,
        \\{"operation":"maintenance","ignore_thresholds":true}
        ,
        \\{"operation":"undelete","writers_quiescent":true}
        ,
        \\{"operation":"undelete","filter_disks":[],"writers_quiescent":true}
        ,
        \\{"operation":"undelete","filter_disks":["d1"]}
        ,
        \\{"operation":"undelete","filter_disks":["d*"],"writers_quiescent":true}
        ,
        \\{"operation":"undelete","filter_disks":["d1"],"filters":["../a"],"writers_quiescent":true}
        ,
        \\{"operation":"heal","filter_disks":["d1"],"writers_quiescent":true}
        ,
        \\{"operation":"sync","settings":{"sync_threshold_updates":99}}
        ,
    }) |input| try std.testing.expectError(error.InvalidRequest, parseTest(a, input, false));

    for ([_]Text{
        "{}",
        "{\"hook_script\":\"x\"}",
        "{\"sync_threshold_deletes\":0}",
        "{\"sync_threshold_deletes\":null}",
        "{\"sync_threshold_updates\":\"10\"}",
        "{\"sync_threshold_updates\":10001}",
        "{\"scrub_percentage\":0.001}",
        "{\"maintenance_schedule\":\"24:00\"}",
    }) |input| try std.testing.expectError(error.InvalidRequest, parseTest(a, input, true));
}

const test_settings: Settings = .{
    .maintenance_schedule = "",
    .sync_threshold_deletes = 3,
    .sync_threshold_updates = 9,
    .scrub_percentage = 10.25,
    .scrub_older_than = 1,
};

test "snapraid daemon settings projection strips private fields and patch preserves omissions" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const raw = try std.json.parseFromSliceLeaky(Value, a,
        \\{"maintenance_schedule":"","sync_threshold_deletes":3,"sync_threshold_updates":9,
        \\"scrub_percentage":10.25,"scrub_older_than":1,"hook_script":"private","notify_result":"private"}
    , .{});
    const before = try Settings.from(a, raw);
    const input = try parseTest(a,
        \\{"operation":"settings","settings":{"maintenance_schedule":"23:30","scrub_percentage":50}}
    , false);
    const patch = input.settings.?;
    const body = try std.json.Stringify.valueAlloc(a, patch, .{ .emit_null_optional_fields = false });
    const parsed = try std.json.parseFromSliceLeaky(Value, a, body, .{});
    try std.testing.expectEqual(2, parsed.object.count());
    try std.testing.expectEqualStrings("23:30", parsed.object.get("maintenance_schedule").?.string);
    const after = patch.apply(before);
    try std.testing.expectEqual(9, after.sync_threshold_updates);
    try std.testing.expectEqual(50, after.scrub_percentage);
    const projected = try std.json.Stringify.valueAlloc(a, after, .{});
    try std.testing.expect(std.mem.indexOf(u8, projected, "private") == null);
}

test "snapraid daemon builds anchored undelete and threshold-protected sync requests" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const recovery = try parseTest(a,
        \\{"operation":"undelete","filter_disks":["d1"],"filters":["x/a.txt"],"writers_quiescent":true}
    , false);
    const command = try Command.translate(a, recovery, test_settings);
    try std.testing.expectEqualStrings("/v1/undelete", command.path);
    try std.testing.expectEqualStrings(
        \\{"filter_disks":["d1"],"filters":["/x/a.txt"]}
    , command.body);
    const sync = try Command.translate(a, .{ .operation = .sync }, test_settings);
    try std.testing.expectEqualStrings(
        \\{"tasks":[{"command":"sync","args":["--gui-threshold-removes","3","--gui-threshold-updates","9"]}]}
    , sync.body);
    const check = try Command.translate(a, .{ .operation = .check }, test_settings);
    try std.testing.expectEqualStrings("{\"tasks\":[{\"command\":\"check\"}]}", check.body);
}

test "snapraid daemon sync checks diff recency across midnight and rejects threshold hits" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tasks_value = try std.json.parseFromSliceLeaky(Value, a,
        \\{"pulse":{"current_at":"2026-03-01T00:00:15"},"history":[{
        \\"command":"diff","health":"passed","status":"terminated","exit_code":2,
        \\"finished_at":"2026-02-28T23:59:30"}]}
    , .{});
    const array = try std.json.parseFromSliceLeaky(Value, a, "{\"diff_removed\":2,\"diff_updated\":1}", .{});
    try freshDiff(tasks_value, array, test_settings);
    var conf = test_settings;
    conf.sync_threshold_deletes = 2;
    try std.testing.expectError(error.SnapraidConflict, freshDiff(tasks_value, array, conf));
    try tasks_value.object.getPtr("pulse").?.object.put(a, "current_at", .{ .string = "2026-03-01T00:02:01" });
    try std.testing.expectError(error.SnapraidConflict, freshDiff(tasks_value, array, test_settings));
}

test "snapraid daemon confirmation cannot survive changed identity, expiration or replay" {
    var store: Confirmations = .{};
    const good: Digest = @splat(1);
    const other: Digest = @splat(2);
    const io = std.testing.io;
    const token = try store.issue(io, good);
    try std.testing.expectError(error.SnapraidConfirmationInvalid, store.consume(io, token, other));
    try std.testing.expectError(error.SnapraidConfirmationInvalid, store.consume(io, token, good));
    const valid = try store.issue(io, good);
    try store.consume(io, valid, good);
    try std.testing.expectError(error.SnapraidConfirmationInvalid, store.consume(io, valid, good));
    const expired = try store.issue(io, good);
    store.entries[0].?.deadline_ns = 0;
    try std.testing.expectError(error.SnapraidConfirmationInvalid, store.consume(io, expired, good));
}
