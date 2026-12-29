// Copied into the Dockerz overlay. Both strict loading and inspection use these field sets.
const std = @import("std");
const yaml = @import("yaml");
const Tree = yaml.Tree;
const Node = Tree.Node;
const Token = yaml.Tokenizer.Token;

pub const Scope = enum {
    project,
    service,
    network,
    volume,
    attachment,
    dependency,
    port,
    mount,
    healthcheck,
    deploy,
    resources,
    limits,
    reservations,
    ulimit,
    build,
    env_file,

    pub fn names(scope: Scope) []const []const u8 {
        return switch (scope) {
            .project => &.{ "name", "services", "networks", "volumes", "version" },
            .service => &([_][]const u8{
                "image",        "build",       "command",     "network",      "environment",
                "env_file",     "networks",    "network_mode", "restart",     "ports",
                "volumes",      "depends_on",  "container_name", "healthcheck",
            } ++ @import("runtime.zig").fields),
            .network => &.{ "name", "driver", "internal", "external" },
            .volume => &.{ "external", "name", "driver" },
            .attachment => &.{"aliases"},
            .dependency => &.{ "condition", "required", "restart" },
            .port => &.{ "target", "published", "host_ip", "protocol" },
            .mount => &.{ "type", "source", "target", "read_only" },
            .healthcheck => &.{
                "test", "disable", "interval", "timeout", "retries", "start_period", "start_interval",
            },
            .deploy => &.{"resources"},
            .resources => &.{ "limits", "reservations" },
            .limits => &.{ "cpus", "memory", "pids" },
            .reservations => &.{ "cpus", "memory" },
            .ulimit => &.{ "soft", "hard" },
            .build => &.{ "context", "dockerfile", "args", "target", "no_cache", "pull" },
            .env_file => &.{ "path", "required", "format" },
        };
    }

    fn allows(scope: Scope, field: []const u8) bool {
        if (std.mem.startsWith(u8, field, "x-")) return true;
        for (scope.names()) |key| if (eq(field, key)) return true;
        return false;
    }

    const Children = struct {
        scope: Scope,
        shape: enum { direct, named, list } = .direct,
    };

    fn children(scope: Scope, key: []const u8) ?Children {
        return switch (scope) {
            .project => if (eq(key, "services"))
                .{ .scope = .service, .shape = .named }
            else if (eq(key, "networks"))
                .{ .scope = .network, .shape = .named }
            else if (eq(key, "volumes"))
                .{ .scope = .volume, .shape = .named }
            else null,
            .service => if (eq(key, "networks"))
                .{ .scope = .attachment, .shape = .named }
            else if (eq(key, "depends_on"))
                .{ .scope = .dependency, .shape = .named }
            else if (eq(key, "ports"))
                .{ .scope = .port, .shape = .list }
            else if (eq(key, "volumes"))
                .{ .scope = .mount, .shape = .list }
            else if (eq(key, "healthcheck"))
                .{ .scope = .healthcheck }
            else if (eq(key, "deploy"))
                .{ .scope = .deploy }
            else if (eq(key, "ulimits"))
                .{ .scope = .ulimit, .shape = .named }
            else if (eq(key, "build"))
                .{ .scope = .build }
            else if (eq(key, "env_file"))
                .{ .scope = .env_file, .shape = .list }
            else null,
            .deploy => if (eq(key, "resources")) .{ .scope = .resources } else null,
            .resources => if (eq(key, "limits"))
                .{ .scope = .limits }
            else if (eq(key, "reservations"))
                .{ .scope = .reservations }
            else null,
            else => null,
        };
    }
};

/// Half-open UTF-8 byte range in the exact inspected source.
pub const Removal = struct { start: usize, end: usize };

pub const Reporter = struct {
    context: *anyopaque,
    unsupported: *const fn (*anyopaque, []const u8, ?Removal) anyerror!void,
    include_removals: bool = false,
};

pub fn inspect(allocator: std.mem.Allocator, tree: Tree, reporter: Reporter) !bool {
    const doc = tree.docs[0];
    const data = tree.nodeData(doc);
    const root = switch (tree.nodeTag(doc)) {
        .doc => data.maybe_node.unwrap(),
        .doc_with_directive => data.doc_with_directive.maybe_node.unwrap(),
        else => unreachable,
    } orelse return false;
    var walk: Walk = .{ .allocator = allocator, .tree = tree, .reporter = reporter };
    defer walk.path.deinit(allocator);
    try walk.fields(root, .project);
    return walk.found;
}

const Walk = struct {
    allocator: std.mem.Allocator,
    tree: Tree,
    reporter: Reporter,
    path: std.ArrayList(u8) = .empty,
    found: bool = false,

    fn key(self: *Walk, name: []const u8) !void {
        if (self.path.items.len != 0) try self.path.append(self.allocator, '.');
        try self.path.appendSlice(self.allocator, name);
    }

    // Only the scopes declared by Scope.children recurse; arbitrary value maps are opaque.
    fn fields(self: *Walk, node: Node.Index, scope: Scope) anyerror!void {
        var entries = Entries.init(self.tree, node);
        while (entries.next(self.tree)) |entry| {
            const name = self.tree.rawString(entry.key, entry.key);
            const length = self.path.items.len;
            defer self.path.shrinkRetainingCapacity(length);
            if (!scope.allows(name)) {
                try self.key(name);
                const span = if (self.reporter.include_removals) self.removal(entry) else null;
                try self.reporter.unsupported(self.reporter.context, self.path.items, span);
                self.found = true;
            } else if (scope.children(name)) |child| {
                const value = entry.maybe_node.unwrap() orelse continue;
                try self.key(name);
                try self.collection(value, child);
            }
        }
    }

    fn collection(self: *Walk, node: Node.Index, children: Scope.Children) !void {
        const scope = children.scope;
        if (children.shape == .direct) return self.fields(node, scope);
        if (children.shape == .list) {
            const data = self.tree.nodeData(node);
            switch (self.tree.nodeTag(node)) {
                .list_one => try self.listItem(data.node, scope, 0),
                .list_two => {
                    try self.listItem(data.list.el1, scope, 0);
                    try self.listItem(data.list.el2, scope, 1);
                },
                .list_many => {
                    const list = self.tree.extraData(Tree.List, data.extra);
                    var next = list.end;
                    for (0..list.data.list_len) |index| {
                        const item = self.tree.extraData(Tree.List.Entry, next);
                        next = item.end;
                        try self.listItem(item.data.node, scope, index);
                    }
                },
                else => {},
            }
        } else {
            var entries = Entries.init(self.tree, node);
            while (entries.next(self.tree)) |entry| {
                const value = entry.maybe_node.unwrap() orelse continue;
                const length = self.path.items.len;
                defer self.path.shrinkRetainingCapacity(length);
                try self.key(self.tree.rawString(entry.key, entry.key));
                try self.fields(value, scope);
            }
        }
    }

    fn listItem(self: *Walk, node: Node.Index, scope: Scope, index: usize) !void {
        const length = self.path.items.len;
        defer self.path.shrinkRetainingCapacity(length);
        var index_buffer: [24]u8 = undefined;
        const segment = std.fmt.bufPrint(&index_buffer, "[{d}]", .{index}) catch unreachable;
        try self.path.appendSlice(self.allocator, segment);
        try self.fields(node, scope);
    }

    fn removal(self: *const Walk, entry: Tree.Map.Entry) Removal {
        const tree = self.tree;
        const source = tree.source;
        const key_token = tree.token(entry.key);
        const line_start = if (std.mem.findScalarLast(u8, source[0..key_token.loc.start], '\n')) |i|
            i + 1
        else
            0;
        // A compact list item starts with "- key:". Keep the dash and line break.
        const has_prefix = std.mem.trim(u8, source[line_start..key_token.loc.start], " \t").len != 0;
        var last = key_token.loc.end;
        if (entry.maybe_node.unwrap()) |value| {
            const scope = tree.nodeScope(value);
            var position = @max(@backingInt(scope.end), @backingInt(entry.key));
            while (position > @backingInt(entry.key)) : (position -= 1) {
                const token = tree.token(@as(Token.Index, @fromBackingInt(position)));
                switch (token.id) {
                    .space, .new_line, .comment => continue,
                    else => {
                        last = token.loc.end;
                        break;
                    },
                }
            }
        }
        var end = source.len;
        if (std.mem.findScalar(u8, source[last..], '\n')) |offset| {
            const newline = last + offset;
            end = if (!has_prefix)
                newline + 1
            else if (newline > 0 and source[newline - 1] == '\r')
                newline - 1
            else
                newline;
        }
        return .{ .start = if (has_prefix) key_token.loc.start else line_start, .end = end };
    }
};

const Entries = struct {
    single: ?Tree.Map.Entry = null,
    extra: Tree.Extra = undefined,
    remaining: u32 = 0,

    fn init(tree: Tree, node: Node.Index) Entries {
        const data = tree.nodeData(node);
        return switch (tree.nodeTag(node)) {
            .map_single => .{ .single = .{ .key = data.map.key, .maybe_node = data.map.maybe_node } },
            .map_many => many: {
                const map = tree.extraData(Tree.Map, data.extra);
                break :many .{ .extra = map.end, .remaining = map.data.map_len };
            },
            else => .{},
        };
    }

    fn next(self: *Entries, tree: Tree) ?Tree.Map.Entry {
        if (self.single) |entry| {
            self.single = null;
            return entry;
        }
        if (self.remaining == 0) return null;
        const entry = tree.extraData(Tree.Map.Entry, self.extra);
        self.extra = entry.end;
        self.remaining -= 1;
        return entry.data;
    }
};

fn eq(left: []const u8, right: []const u8) bool {
    return std.mem.eql(u8, left, right);
}
