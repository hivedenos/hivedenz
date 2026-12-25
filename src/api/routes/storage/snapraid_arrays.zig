const std = @import("std");
const httpz = @import("httpz");
const App = @import("../../../app.zig").App;
const t = @import("../../../features/storage/snapraid/types.zig");
const sr = @import("../../../features/storage/snapraid/state.zig");
const changes = @import("../../../features/storage/snapraid/changes.zig");
const engine = @import("../../../features/storage/snapraid/config.zig");
const host = @import("../../../platform/linux/storage/snapraid.zig");
const format = @import("format_http.zig");
const Text = []const u8;

fn find(app: *App, id: Text) !t.Slot {
    for (app.storage.snapraid_slots) |slot| if (sr.equal(id, slot.id)) return slot;
    return error.SnapraidNotFound;
}

pub fn slots(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    const Item = struct {
        id: Text,
        configured: bool,
        managed: bool,
        allow_management: bool,
        allow_jobs: bool,
    };
    const items = try req.arena.alloc(Item, app.storage.snapraid_slots.len);
    for (app.storage.snapraid_slots, items) |slot, *item| {
        sr.lock(app.io, slot);
        defer sr.unlock(app.io, slot);
        const j = try sr.Journal.load(req.arena, app.storage.snapraid_root, slot);
        item.* = .{
            .id = slot.id,
            .configured = (try host.read(req.arena, slot.config_path)) != null,
            .managed = j.state.managed,
            .allow_management = slot.allow_management,
            .allow_jobs = slot.allow_jobs,
        };
    }
    try res.json(.{ .items = items }, .{});
}
pub fn targets(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    const Item = struct {
        id: Text,
        disk_id: Text,
        uuid: Text,
        mountpoint: Text,
        mounted: bool,
        total_bytes: ?u64,
        available_bytes: ?u64,
        data: bool,
        parity: bool,
        content: bool,
        data_path: ?Text,
        parity_path: ?Text,
        content_path: ?Text,
        editable: bool,
        arrays: []const Text,
    };
    const items = try req.arena.alloc(Item, app.storage.snapraid_targets.len);
    const memberships = try req.arena.alloc(std.ArrayList(Text), items.len);
    @memset(memberships, .empty);
    for (app.storage.snapraid_slots) |slot| {
        const bytes = try host.read(req.arena, slot.config_path) orelse continue;
        const def = try engine.parse(req.arena, bytes, app.storage.snapraid_targets);
        for (app.storage.snapraid_targets, memberships) |target, *ids| if (sr.uses(def, target.id)) {
            try ids.append(req.arena, slot.id);
        };
    }
    for (app.storage.snapraid_targets, items, memberships) |target, *item, ids| {
        const info = host.inspect(target) catch null;
        item.* = .{
            .id = target.id,
            .disk_id = target.disk_id,
            .uuid = target.uuid,
            .mountpoint = target.mountpoint,
            .mounted = info != null,
            .total_bytes = if (info) |v| v.total_bytes else null,
            .available_bytes = if (info) |v| v.available_bytes else null,
            .data = target.data != null,
            .parity = target.parity != null,
            .content = target.content != null,
            .data_path = target.data,
            .parity_path = target.parity,
            .content_path = target.content,
            .editable = app.storage.snapraid_catalog.containsOwn(target.id),
            .arrays = ids.items,
        };
    }
    try res.json(.{ .items = items }, .{});
}
pub fn config(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    const slot = try find(app, req.param("id") orelse return error.InvalidRequest);
    sr.lock(app.io, slot);
    defer sr.unlock(app.io, slot);
    const j = try sr.Journal.load(req.arena, app.storage.snapraid_root, slot);
    const bytes = try host.read(req.arena, slot.config_path);
    if (bytes == null and j.state.stage != .archived and j.state.stage != .reconciliation_required) return error.SnapraidNotFound;
    const rev = try sr.revision(req.arena, bytes);
    const definition = if (bytes) |b| engine.parse(req.arena, b, app.storage.snapraid_targets) catch null else null;
    res.header("ETag", try req.arena.print("\"{s}\"", .{rev}));
    res.header("Cache-Control", "no-store");
    try res.json(.{ .id = slot.id, .revision = rev, .previous_revision = j.state.previous, .managed = j.state.managed, .definition = definition, .compatible = if (definition) |d| d.unknown_directives == 0 else false, .stage = j.state.stage, .change_id = j.state.change_id, .drift = j.state.managed and !sr.equal(j.state.revision, rev) }, .{});
}

fn writeState(res: *httpz.Response, state: sr.State) !void {
    res.header("Cache-Control", "no-store");
    try res.json(.{ .id = state.id, .change_id = state.change_id, .revision = state.revision, .previous_revision = state.previous, .stage = state.stage, .managed = state.managed, .action = state.action, .warning = state.warning, .task = state.task, .next = state.next, .member = state.member, .replacement_target_id = state.replacement }, .{});
}
pub fn status(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    const id = req.param("change_id") orelse return error.InvalidRequest;
    for (app.storage.snapraid_slots) |slot| {
        sr.lock(app.io, slot);
        defer sr.unlock(app.io, slot);
        const j = try sr.Journal.load(req.arena, app.storage.snapraid_root, slot);
        if (sr.equal(id, j.state.change_id)) return writeState(res, j.state);
    }
    return error.SnapraidNotFound;
}

const Endpoint = enum { preview, create, edit, remove, change, confirm };
fn handle(app: *App, req: *httpz.Request, res: *httpz.Response, endpoint: Endpoint) !void {
    const input = try format.body(req, changes.Proposal);
    const slot = try find(app, input.id);
    if (endpoint != .preview) {
        const expected: Endpoint = switch (input.action) {
            .create => .create,
            .edit => .edit,
            .delete => .remove,
            .confirm => .confirm,
            else => .change,
        };
        if (endpoint != expected) return error.InvalidRequest;
        if (endpoint == .edit and (req.method == .PATCH) != (input.patch != null)) return error.InvalidRequest;
        if (endpoint == .confirm) {
            if (!sr.equal(req.param("change_id") orelse return error.InvalidRequest, input.change_id orelse return error.InvalidRequest)) return error.InvalidRequest;
        } else if (endpoint != .create and !sr.equal(req.param("id") orelse return error.InvalidRequest, input.id)) return error.InvalidRequest;
    }
    changes.topology.lockUncancelable(app.io);
    defer changes.topology.unlock(app.io);
    sr.lock(app.io, slot);
    defer sr.unlock(app.io, slot);
    var plan = try changes.Change.prepare(.{ .a = req.arena, .io = app.io, .slot = slot, .targets = app.storage.snapraid_targets }, app.storage.snapraid_root, app.storage.snapraid_slots, input);
    if (endpoint == .preview) {
        res.header("Cache-Control", "no-store");
        return res.json(.{ .token = try plan.issue(), .revision = plan.revision, .before = plan.before, .after = plan.after, .warning = plan.state.warning, .stage = plan.state.stage, .member = plan.state.member, .observation = plan.observation, .expires_in_seconds = 120 }, .{});
    }
    if (sr.equal(plan.revision, "absent")) {
        if (!sr.equal(req.header("if-none-match") orelse return error.SnapraidPrecondition, "*")) return error.SnapraidPrecondition;
    } else if (!sr.equal(req.header("if-match") orelse return error.SnapraidPrecondition, try req.arena.print("\"{s}\"", .{plan.revision}))) return error.SnapraidPrecondition;
    const result = try plan.commit(req.header("x-confirmation-token") orelse return error.SnapraidConfirmationInvalid);
    res.header("Location", try req.arena.print("/api/v1/storage/snapraid/changes/{s}", .{result.change_id}));
    res.status = 202;
    try writeState(res, result);
}
pub fn preview(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    return handle(app, req, res, .preview);
}
pub fn create(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    return handle(app, req, res, .create);
}
pub fn edit(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    return handle(app, req, res, .edit);
}
pub fn remove(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    return handle(app, req, res, .remove);
}
pub fn change(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    return handle(app, req, res, .change);
}
pub fn confirm(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    return handle(app, req, res, .confirm);
}
