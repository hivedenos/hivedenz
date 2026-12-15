const std = @import("std");
const t = @import("snapraid_types.zig");
const sr = @import("snapraid.zig");
const engine = @import("snapraid_config.zig");
const host = @import("../../platform/linux/storage/snapraid.zig");
const A = std.mem.Allocator;
const Text = []const u8;
const Definition = engine.Definition;
const eq = sr.equal;

pub const Patch = struct {
    data: ?[]const engine.Data = null,
    parity: ?[]const engine.Parity = null,
    content: ?[]const Text = null,
    rules: ?[]const engine.Rule = null,
    options: ?engine.Options = null,

    pub fn merge(self: Patch, old: Definition) Definition {
        var changed = old;
        inline for (@typeInfo(Patch).@"struct".field_names) |key| {
            if (@field(self, key)) |value| @field(changed, key) = value;
        }
        return changed;
    }
};
pub const Proposal = struct {
    action: sr.Action,
    id: Text,
    definition: ?Definition = null,
    patch: ?Patch = null,
    member: ?Text = null,
    target_id: ?Text = null,
    revision: ?Text = null,
    change_id: ?Text = null,
    writers_quiescent: bool = false,
    preserve_uuid: bool = false,
};

pub fn parityName(level: u8, z: bool) Text {
    if (z) return "z-parity";
    return ([_]Text{ "parity", "2-parity", "3-parity", "4-parity", "5-parity", "6-parity" })[level - 1];
}
fn contains(list: []const Text, value: Text) bool {
    for (list) |id| if (eq(id, value)) return true;
    return false;
}
fn sameList(x: []const Text, y: []const Text) bool {
    if (x.len != y.len) return false;
    for (x, y) |a, b| if (!eq(a, b)) return false;
    return true;
}

// A plain edit must not accidentally turn a missing member into a deletion.
pub fn classify(old: Definition, new: Definition, state: *sr.State) !void {
    for (old.data) |d| {
        for (new.data) |n| {
            if (eq(d.name, n.name) and eq(d.target_id, n.target_id)) break;
        } else return error.SnapraidUnsupported;
    }
    if (new.parity.len < old.parity.len) return error.SnapraidUnsupported;
    const rebuild = (old.options.blocksize orelse 256) != (new.options.blocksize orelse 256) or (old.options.hashsize orelse 16) != (new.options.hashsize orelse 16);
    if (rebuild) {
        for (new.parity) |p| for (p.targets) |tid| if (sr.uses(old, tid)) return error.SnapraidUnsupported;
        for (new.content) |tid| if (contains(old.content, tid)) return error.SnapraidUnsupported;
    } else {
        for (old.parity, 0..) |p, i| {
            const other = new.parity[i];
            if (other.level != p.level or other.z_parity != p.z_parity or !sameList(other.targets, p.targets)) return error.SnapraidUnsupported;
        }
        // Move replicas in two commits, adding before removing.
        var retained: usize = 0;
        for (old.content) |id| if (contains(new.content, id)) {
            retained += 1;
        };
        if (retained < old.parity.len + 1) return error.SnapraidUnsupported;
    }
    state.full_sync = rebuild or new.parity.len > old.parity.len;
    state.stage = if (rebuild) .needs_sync else .needs_diff;
}

pub fn checkAdded(old: Definition, new: Definition, targets: []const t.Target) !void {
    for (new.content) |id| {
        if (!contains(old.content, id) and (try host.inspect(try sr.target(targets, id))).content_exists) return error.SnapraidConflict;
    }
    for (new.parity) |p| for (p.targets) |id| {
        if (!sr.uses(old, id) and (try host.inspect(try sr.target(targets, id))).parity_exists) return error.SnapraidConflict;
    };
}

pub fn removeData(a: A, def: Definition, name: Text) !Definition {
    if (def.data.len <= 1) return error.SnapraidUnsupported;
    var result = def;
    var data: std.ArrayList(engine.Data) = .empty;
    for (def.data) |d| if (!eq(d.name, name)) {
        try data.append(a, d);
    };
    if (data.items.len + 1 != def.data.len) return error.InvalidRequest;
    result.data = data.items;
    return result;
}

// Compute a single typed change. The engine renderer validates the resulting
// topology, including independent content copies and physical fault domains.
pub fn remap(a: A, def: Definition, input: Proposal, state: *sr.State, targets: []const t.Target) !Definition {
    const name = input.member orelse return error.InvalidRequest;
    if (!input.writers_quiescent) return error.SnapraidConflict;
    var result = def;
    state.member = name;
    state.recovery = input.action == .recover;
    state.stage = if (state.recovery) .needs_fix else .needs_diff;
    for (def.data, 0..) |d, i| {
        if (!eq(d.name, name)) continue;
        const id = input.target_id orelse return error.InvalidRequest;
        if (sr.uses(def, id) and !(input.action == .retire and eq(id, d.target_id))) return error.SnapraidConflict;
        const dest = try sr.target(targets, id);
        try host.verify(dest);
        if (state.recovery or input.action == .retire) try host.requireEmpty(dest.data orelse return error.InvalidRequest);
        if (input.action == .retire) {
            if (def.data.len <= 1 or contains(def.content, d.target_id)) return error.SnapraidUnsupported;
            state.retire_data = true;
            if (eq(id, d.target_id)) return def;
        }
        const data = try a.dupe(engine.Data, def.data);
        data[i].target_id = id;
        result.data = data;
        result.content = try moveContent(a, def.content, &.{d.target_id}, if (state.retire_data) null else dest);
        return result;
    }
    for (def.parity, 0..) |p, i| {
        if (!eq(name, parityName(p.level, p.z_parity))) continue;
        if (input.action == .retire) {
            if (p.level != def.parity.len or p.level <= 1 or input.target_id != null) return error.SnapraidUnsupported;
            result.parity = def.parity[0..i];
            result.content = if (def.content.len >= def.parity.len + p.targets.len) try without(a, def.content, p.targets) else def.content;
        } else {
            const id = input.target_id orelse return error.InvalidRequest;
            if (sr.uses(def, id) or p.targets.len != 1) return error.SnapraidConflict;
            const dest = try sr.target(targets, id);
            if (dest.parity == null or (try host.inspect(dest)).parity_exists == state.recovery) return error.SnapraidTargetMismatch;
            const parity = try a.dupe(engine.Parity, def.parity);
            const one = try a.alloc(Text, 1);
            one[0] = id;
            parity[i].targets = one;
            result.parity = parity;
            result.content = try moveContent(a, def.content, p.targets, dest);
        }
        return result;
    }
    return error.InvalidRequest;
}
fn moveContent(a: A, ids: []const Text, removed: []const Text, dest: ?t.Target) ![]const Text {
    const kept = try without(a, ids, removed);
    if (kept.len == ids.len) return ids;
    const target = dest orelse return kept;
    if (target.content == null) return kept;
    if ((try host.inspect(target)).content_exists) return error.SnapraidConflict;
    const result = try a.alloc(Text, kept.len + 1);
    @memcpy(result[0..kept.len], kept);
    result[kept.len] = target.id;
    return result;
}
fn without(a: A, ids: []const Text, removed: []const Text) ![]const Text {
    var result: std.ArrayList(Text) = .empty;
    for (ids) |id| if (!contains(removed, id)) {
        try result.append(a, id);
    };
    return result.items;
}

test "snapraid normal edits cannot remove or redirect an existing member or retire parity" {
    const def: Definition = .{ .data = &.{.{ .name = "d1", .target_id = "a" }}, .parity = &.{.{ .level = 1, .targets = &.{"p"} }}, .content = &.{ "a", "p" } };
    var s: sr.State = .{ .id = "media" };
    var changed = def;
    changed.data = &.{.{ .name = "d1", .target_id = "b" }};
    try std.testing.expectError(error.SnapraidUnsupported, classify(def, changed, &s));
    changed = def;
    changed.parity = &.{};
    try std.testing.expectError(error.SnapraidUnsupported, classify(def, changed, &s));
    changed = def;
    changed.parity = &.{ def.parity[0], .{ .level = 2, .targets = &.{"p2"} } };
    try classify(def, changed, &s);
    try std.testing.expect(s.full_sync);
}
