const std = @import("std");
const t = @import("snapraid_types.zig");
const types = @import("types.zig");

const Allocator = std.mem.Allocator;
const Text = []const u8;
const invalid = error.InvalidSnapraidConfig;
const max_bytes = 1024 * 1024;
const max_line = 4095;
const max_rules = 4096;
const max_splits = 8;
const whitespace = " \t";

pub const Data = struct { name: Text, target_id: Text };
pub const Parity = struct { level: u8, targets: []const Text, z_parity: bool = false };
pub const Rule = struct { include: ?Text = null, exclude: ?Text = null };
pub const Options = struct {
    snapshot: bool = false,
    nohidden: bool = false,
    blocksize: ?u32 = null,
    hashsize: ?u8 = null,
    autosave: ?u32 = null,
    temp_limit: ?u8 = null,
    temp_sleep: ?u32 = null,
};

pub const Definition = struct {
    data: []const Data,
    parity: []const Parity,
    content: []const Text,
    rules: []const Rule = &.{},
    options: Options = .{},
    // Never expose the text of private directives, even during read-only import.
    unknown_directives: usize = 0,
};

const Role = enum { data, parity, content };
const option_names = @typeInfo(Options).@"struct".field_names;
const parity_names = [_]Text{ "parity", "2-parity", "3-parity", "4-parity", "5-parity", "6-parity" };

fn same(x: Text, y: Text) bool {
    return std.mem.eql(u8, x, y);
}

fn levelOf(key: Text) ?u8 {
    if (same(key, "1-parity")) return 1;
    if (same(key, "q-parity")) return 2;
    if (same(key, "r-parity") or same(key, "z-parity")) return 3;
    for (parity_names, 1..) |name, level| {
        if (same(key, name)) return @intCast(level);
    }
    return null;
}

fn optionName(key: Text) Text {
    if (same(key, "hash_size")) return "hashsize";
    if (same(key, "block_size")) return "blocksize";
    return key;
}

fn resolve(targets: []const t.Target, id: Text, comptime role: Role) !*const t.Target {
    for (targets) |*target| {
        if (same(target.id, id) and @field(target, @tagName(role)) != null) return target;
    }
    return invalid;
}

fn targetId(targets: []const t.Target, path: Text, comptime role: Role) !Text {
    // SnapRAID accepts both spellings of a directory, but files must match exactly.
    const normalized = if (role == .data and std.mem.endsWith(u8, path, "/"))
        path[0 .. path.len - 1]
    else
        path;
    for (targets) |target| {
        const candidate = @field(target, @tagName(role)) orelse continue;
        if (same(normalized, candidate)) return target.id;
    }
    return invalid;
}

fn validatePattern(pattern: Text) !void {
    if (pattern.len == 0 or pattern.len > max_line - "exclude ".len or
        pattern[0] == ' ' or pattern[pattern.len - 1] == ' ' or
        same(pattern, "/") or same(pattern, "/**/") or
        !std.unicode.utf8ValidateSlice(pattern)) return invalid;

    const start: usize = @intFromBool(pattern[0] == '/');
    const end = pattern.len - @as(usize, @intFromBool(pattern[pattern.len - 1] == '/'));
    var parts = std.mem.splitScalar(u8, pattern[start..end], '/');
    while (parts.next()) |part| {
        if (part.len == 0 or same(part, ".") or same(part, "..")) return invalid;
    }
    var in_class = false;
    var escaped = false;
    for (pattern) |c| {
        if (std.ascii.isControl(c)) return invalid;
        if (in_class) {
            if (c == ']') in_class = false;
        } else if (escaped) {
            escaped = false;
        } else if (c == '\\') {
            escaped = true;
        } else if (c == '[') {
            in_class = true;
        }
    }
    if (in_class) return invalid;
}

fn validateOptions(o: Options, disks: usize) !void {
    const block = o.blocksize orelse 256;
    if (block == 0 or block > 16384 or !std.math.isPowerOfTwo(block)) return invalid;
    // The engine caps the combined data and parity block buffers at 256 MiB.
    if (disks > (256 * 1024) / block) return invalid;
    if (o.hashsize) |n| if (n != 4 and n != 8 and n != 16) return invalid;
    if (o.temp_limit) |n| if (n < 40 or n > 70) return invalid;
    if (o.temp_sleep) |n| if (n < 3 or n > 120) return invalid;
}

fn validateMetadata(target: *const t.Target, member: Role) !void {
    const path = target.content.?;
    // Content may live inside a data root. A file or its sidecar must never be
    // the root itself, an ancestor of it, or collide with a parity file.
    var buf: [types.mergerfs_path_limit + ".lock".len]u8 = undefined;
    for ([_]Text{ "", ".tmp", ".lock" }) |suffix| {
        const file = std.fmt.bufPrint(&buf, "{s}{s}", .{ path, suffix }) catch unreachable;
        if (member == .data) {
            if (types.pathWithin(target.data.?, file)) return invalid;
        } else {
            const parity = target.parity.?;
            if (types.pathWithin(parity, file) or types.pathWithin(file, parity)) return invalid;
        }
    }
}

fn validate(a: Allocator, def: Definition, targets: []const t.Target) !void {
    if (def.data.len == 0 or def.data.len > targets.len or
        def.parity.len == 0 or def.parity.len > parity_names.len or
        def.content.len < def.parity.len + 1 or def.content.len > targets.len or
        def.rules.len > max_rules) return invalid;
    try validateOptions(def.options, def.data.len + def.parity.len);
    const Claim = struct { target: *const t.Target, role: Role };
    var disks: std.StringHashMapUnmanaged(Claim) = .empty;
    defer disks.deinit(a);
    for (def.data, 0..) |member, i| {
        types.validateName(member.name) catch return invalid;
        if (levelOf(member.name) != null or member.name[0] == '-') return invalid;
        for (def.data[0..i]) |earlier| if (same(earlier.name, member.name)) return invalid;
        const target = try resolve(targets, member.target_id, .data);
        const claim: Claim = .{ .target = target, .role = .data };
        if (try disks.fetchPut(a, target.disk_id, claim) != null) return invalid;
    }
    for (def.parity, 1..) |parity, level| {
        if (parity.level != level or parity.targets.len == 0 or
            parity.targets.len > max_splits) return invalid;
        if (parity.z_parity and (level != 3 or def.parity.len != 3)) return invalid;
        for (parity.targets) |id| {
            const target = try resolve(targets, id, .parity);
            const claim: Claim = .{ .target = target, .role = .parity };
            if (try disks.fetchPut(a, target.disk_id, claim) != null) return invalid;
        }
    }
    for (def.content) |id| {
        const target = try resolve(targets, id, .content);
        const claim: Claim = .{ .target = target, .role = .content };
        if (try disks.fetchPut(a, target.disk_id, claim)) |prior| {
            if (prior.value.role == .content) return invalid;
            if (prior.value.target == target) try validateMetadata(target, prior.value.role);
        }
    }
    for (def.rules) |rule| {
        if ((rule.include == null) == (rule.exclude == null)) return invalid;
        try validatePattern(rule.include orelse rule.exclude.?);
    }
}

const Token = struct {
    word: Text,
    gap: Text,
    rest: Text,

    fn split(text: Text) Token {
        const end = std.mem.findAny(u8, text, whitespace) orelse text.len;
        const rest = std.mem.trimStart(u8, text[end..], whitespace);
        return .{ .word = text[0..end], .gap = text[end .. text.len - rest.len], .rest = rest };
    }
};

// Only whole lines beginning with '#' are comments. In a pattern a '#' is literal.
const Line = struct {
    raw: Text = "",
    indent: Text = "",
    key: Text = "",
    gap: Text = " ",
    value: Text = "",
    tail: Text = "",
    eol: Text,

    fn next(remaining: *Text) !?Line {
        if (remaining.len == 0) return null;
        const end = std.mem.findScalar(u8, remaining.*, '\n') orelse remaining.len;
        const raw = remaining.*[0 .. end + @as(usize, @intFromBool(end < remaining.len))];
        remaining.* = remaining.*[raw.len..];
        const crlf = std.mem.endsWith(u8, raw, "\r\n");
        const body = raw[0 .. end - @as(usize, @intFromBool(crlf))];
        if (body.len > max_line) return invalid;
        for (body) |c| if (std.ascii.isControl(c) and c != '\t') return invalid;
        const left = std.mem.trimStart(u8, body, whitespace);
        const text = std.mem.trimEnd(u8, left, whitespace);
        const token = Token.split(text);
        return .{
            .raw = raw,
            .indent = body[0 .. body.len - left.len],
            .key = token.word,
            .gap = token.gap,
            .value = token.rest,
            .tail = left[text.len..],
            .eol = raw[body.len..],
        };
    }

    fn trivia(line: Line) bool {
        return line.key.len == 0 or line.key[0] == '#';
    }
};

fn parseOption(o: *Options, line: Line) !bool {
    const key = optionName(line.key);
    inline for (option_names) |name| {
        if (same(key, name)) {
            const field = &@field(o, name);
            if (@TypeOf(field.*) == bool) {
                if (field.* or line.value.len != 0) return invalid;
                field.* = true;
            } else {
                if (field.* != null or line.value.len == 0) return invalid;
                if (line.value.len > 1 and line.value[0] == '0') return invalid;
                for (line.value) |c| if (!std.ascii.isDigit(c)) return invalid;
                const Int = @typeInfo(@TypeOf(field.*)).optional.child;
                field.* = std.fmt.parseInt(Int, line.value, 10) catch return invalid;
            }
            return true;
        }
    }
    return false;
}

/// Strings borrow from bytes and targets. Lists use the request arena.
pub fn parse(a: Allocator, bytes: Text, targets: []const t.Target) !Definition {
    if (bytes.len > max_bytes) return invalid;
    t.validateTargets(targets) catch return invalid;
    var data: std.ArrayList(Data) = .empty;
    var levels: [parity_names.len]Parity = @splat(.{ .level = 0, .targets = &.{} });
    var level_count: usize = 0;
    var content: std.ArrayList(Text) = .empty;
    var rules: std.ArrayList(Rule) = .empty;
    var options: Options = .{};
    var unknown: usize = 0;
    var remaining = bytes;
    while (try Line.next(&remaining)) |line| {
        if (line.trivia()) continue;
        if (same(line.key, "data") or same(line.key, "disk")) {
            if (data.items.len >= targets.len) return invalid;
            const member = Token.split(line.value);
            try data.append(a, .{
                .name = member.word,
                .target_id = try targetId(targets, member.rest, .data),
            });
        } else if (levelOf(line.key)) |level| {
            if (levels[level - 1].level != 0) return invalid;
            var ids: [max_splits]Text = undefined;
            var count: usize = 0;
            var files = std.mem.splitScalar(u8, line.value, ',');
            while (files.next()) |file| {
                if (count == max_splits) return invalid;
                ids[count] = try targetId(targets, std.mem.trim(u8, file, whitespace), .parity);
                count += 1;
            }
            levels[level - 1] = .{
                .level = level,
                .targets = try a.dupe(Text, ids[0..count]),
                .z_parity = same(line.key, "z-parity"),
            };
            level_count += 1;
        } else if (same(line.key, "content")) {
            if (content.items.len >= targets.len) return invalid;
            try content.append(a, try targetId(targets, line.value, .content));
        } else if (same(line.key, "include") or same(line.key, "exclude")) {
            if (rules.items.len >= max_rules) return invalid;
            try rules.append(a, if (same(line.key, "include"))
                .{ .include = line.value }
            else
                .{ .exclude = line.value });
        } else if (std.mem.endsWith(u8, line.key, "-parity")) {
            return invalid;
        } else if (!try parseOption(&options, line)) {
            unknown += 1;
        }
    }
    const def: Definition = .{
        .data = data.items,
        .parity = try a.dupe(Parity, levels[0..level_count]),
        .content = content.items,
        .rules = rules.items,
        .options = options,
        .unknown_directives = unknown,
    };
    try validate(a, def, targets);
    return def;
}

fn equal(comptime T: type, x: T, y: T) bool {
    if (T == Text) return same(x, y);
    if (T == Data) return same(x.name, y.name) and same(x.target_id, y.target_id);
    if (T == Rule) return (x.include != null) == (y.include != null) and
        same(x.include orelse x.exclude.?, y.include orelse y.exclude.?);
    if (T == Parity) return x.level == y.level and x.z_parity == y.z_parity and
        equalList(Text, x.targets, y.targets);
    unreachable;
}

fn equalList(comptime T: type, x: []const T, y: []const T) bool {
    if (x.len != y.len) return false;
    for (x, y) |left, right| if (!equal(T, left, right)) return false;
    return true;
}

const Output = struct {
    a: Allocator,
    targets: []const t.Target,
    newline: Text,
    bytes: std.ArrayList(u8) = .empty,

    fn put(out: *Output, text: Text) !void {
        if (text.len > max_bytes - out.bytes.items.len) return invalid;
        try out.bytes.appendSlice(out.a, text);
    }

    fn emit(out: *Output, line: Line, item: anytype) !void {
        if (out.bytes.last()) |last| if (last != '\n') try out.put(out.newline);
        const start = out.bytes.items.len;
        try out.put(line.indent);
        switch (@TypeOf(item)) {
            Data => {
                const target = try resolve(out.targets, item.target_id, .data);
                const old = Token.split(line.value);
                try out.put(if (line.key.len == 0) "data" else line.key);
                try out.put(line.gap);
                try out.put(item.name);
                try out.put(if (old.gap.len == 0) " " else old.gap);
                try out.put(target.data.?);
                if (std.mem.endsWith(u8, old.rest, "/")) try out.put("/");
            },
            Text => {
                const target = try resolve(out.targets, item, .content);
                try out.put("content");
                try out.put(line.gap);
                try out.put(target.content.?);
            },
            Rule => {
                try out.put(if (item.include != null) "include" else "exclude");
                try out.put(line.gap);
                try out.put(item.include orelse item.exclude.?);
            },
            Parity => {
                const canonical = if (item.z_parity) "z-parity" else parity_names[item.level - 1];
                const keep_key = line.key.len != 0 and item.z_parity == same(line.key, "z-parity");
                try out.put(if (keep_key) line.key else canonical);
                try out.put(line.gap);
                var old = std.mem.splitScalar(u8, line.value, ',');
                for (item.targets, 0..) |id, i| {
                    const path = (try resolve(out.targets, id, .parity)).parity.?;
                    const part = old.next() orelse "";
                    if (i != 0) try out.put(",");
                    const left = std.mem.trimStart(u8, part, whitespace);
                    try out.put(part[0 .. part.len - left.len]);
                    try out.put(path);
                    if (i + 1 < item.targets.len) {
                        try out.put(left[std.mem.trimEnd(u8, left, whitespace).len..]);
                    }
                }
            },
            Option => {
                try out.put(item.name);
                if (item.number) |value| {
                    var buf: [10]u8 = undefined;
                    try out.put(line.gap);
                    try out.put(std.fmt.bufPrint(&buf, "{d}", .{value}) catch unreachable);
                }
            },
            else => unreachable,
        }
        try out.put(line.tail);
        if (out.bytes.items.len - start > max_line) return invalid;
        try out.put(line.eol);
    }

    const Option = struct { name: Text, number: ?u32 = null };

    fn option(out: *Output, line: Line, value: anytype) !void {
        var item: Option = .{ .name = line.key };
        if (@TypeOf(value) == bool) {
            if (!value) return;
        } else {
            item.number = value orelse return;
        }
        try out.emit(line, item);
    }
};

// Keep a common suffix anchored when inserting/removing rows. This prevents a
// deletion from moving every subsequent directive across its preceding comments.
fn Rows(comptime T: type) type {
    return struct {
        before: []const T,
        after: []const T,
        suffix: usize = 0,
        read: usize = 0,
        written: usize = 0,

        fn init(before: []const T, after: []const T) @This() {
            var rows: @This() = .{ .before = before, .after = after };
            if (before.len != after.len) {
                while (rows.suffix < @min(before.len, after.len)) {
                    const n = rows.suffix + 1;
                    if (!equal(T, before[before.len - n], after[after.len - n])) break;
                    rows.suffix = n;
                }
            }
            return rows;
        }

        fn fill(rows: *@This(), out: *Output, end: usize) !void {
            while (rows.written < end) : (rows.written += 1) {
                try out.emit(.{ .eol = out.newline }, rows.after[rows.written]);
            }
        }

        fn next(rows: *@This(), out: *Output, line: Line) !void {
            const i = rows.read;
            rows.read += 1;
            if (i == rows.before.len - rows.suffix) {
                try rows.fill(out, rows.after.len - rows.suffix);
            } else if (i < rows.before.len - rows.suffix and
                rows.written == rows.after.len - rows.suffix) return;
            const item = rows.after[rows.written];
            rows.written += 1;
            if (equal(T, rows.before[i], item)) {
                try out.put(line.raw);
            } else {
                try out.emit(line, item);
            }
            if (rows.read == rows.before.len) try rows.fill(out, rows.after.len);
        }
    };
}

/// Reconcile known directives in place. Unsupported directives make the source
/// inspectable but read-only. A no-op returns the original slice without copying.
pub fn render(a: Allocator, old: Text, def: Definition, targets: []const t.Target) !Text {
    const before: Definition = if (old.len == 0) blk: {
        t.validateTargets(targets) catch return invalid;
        break :blk .{ .data = &.{}, .parity = &.{}, .content = &.{} };
    } else try parse(a, old, targets);
    try validate(a, def, targets);
    if (before.unknown_directives != def.unknown_directives) return error.UnsupportedSnapraidConfig;
    if (std.meta.eql(before.options, def.options) and equalList(Data, before.data, def.data) and
        equalList(Parity, before.parity, def.parity) and equalList(Text, before.content, def.content) and
        equalList(Rule, before.rules, def.rules)) return old;
    if (before.unknown_directives != 0) return error.UnsupportedSnapraidConfig;

    const first = std.mem.findScalar(u8, old, '\n') orelse 0;
    var out: Output = .{
        .a = a,
        .targets = targets,
        .newline = if (first > 0 and old[first - 1] == '\r') "\r\n" else "\n",
    };
    var data = Rows(Data).init(before.data, def.data);
    var content = Rows(Text).init(before.content, def.content);
    var rules = Rows(Rule).init(before.rules, def.rules);
    var parities_left = before.parity.len;
    var remaining = old;
    while (try Line.next(&remaining)) |line| {
        if (line.trivia()) {
            try out.put(line.raw);
        } else if (same(line.key, "data") or same(line.key, "disk")) {
            try data.next(&out, line);
        } else if (levelOf(line.key)) |level| {
            if (level > def.parity.len) continue;
            const item = def.parity[level - 1];
            if (equal(Parity, before.parity[level - 1], item)) {
                try out.put(line.raw);
            } else {
                try out.emit(line, item);
            }
            parities_left -= 1;
            if (parities_left == 0 and def.parity.len > before.parity.len) {
                for (def.parity[before.parity.len..]) |extra| {
                    try out.emit(.{ .eol = out.newline }, extra);
                }
            }
        } else if (same(line.key, "content")) {
            try content.next(&out, line);
        } else if (same(line.key, "include") or same(line.key, "exclude")) {
            try rules.next(&out, line);
        } else {
            inline for (option_names) |name| {
                if (same(optionName(line.key), name)) try out.option(line, @field(def.options, name));
            }
        }
    }
    if (before.parity.len == 0) {
        for (def.parity) |item| try out.emit(.{ .eol = out.newline }, item);
    }
    try content.fill(&out, def.content.len);
    try data.fill(&out, def.data.len);
    try rules.fill(&out, def.rules.len);
    inline for (option_names) |name| {
        const previous = @field(before.options, name);
        const absent = if (@TypeOf(previous) == bool) !previous else previous == null;
        if (absent) try out.option(.{ .key = name, .eol = out.newline }, @field(def.options, name));
    }
    return out.bytes.items;
}

const fixture_targets = [_]t.Target{
    .{ .id = "a", .disk_id = "sda", .uuid = "A", .mountpoint = "/a", .data = "/a/data", .content = "/a/c" },
    .{ .id = "b", .disk_id = "sdb", .uuid = "B", .mountpoint = "/b", .data = "/b", .content = "/b/c" },
    .{ .id = "p", .disk_id = "sdp", .uuid = "P", .mountpoint = "/p", .parity = "/p/p", .content = "/p/c" },
    .{ .id = "q", .disk_id = "sdq", .uuid = "Q", .mountpoint = "/q", .parity = "/q/p", .content = "/q/c" },
    .{ .id = "r", .disk_id = "sdr", .uuid = "R", .mountpoint = "/r", .parity = "/r/p", .content = "/r/c" },
    .{ .id = "s", .disk_id = "sds", .uuid = "S", .mountpoint = "/s", .parity = "/s/p", .content = "/s/c" },
};

const fixture = "parity /p/p\ncontent /a/c\ncontent /p/c\ndata d1 /a/data\n";

test "snapraid engine creates a typed config and preserves split and z-parity order" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const def: Definition = .{
        .data = &.{.{ .name = "d1", .target_id = "b" }},
        .parity = &.{
            .{ .level = 1, .targets = &.{ "p", "s" } },
            .{ .level = 2, .targets = &.{"q"} },
            .{ .level = 3, .targets = &.{"r"}, .z_parity = true },
        },
        .content = &.{ "b", "p", "q", "r" },
        .rules = &.{ .{ .include = "/TV Shows/**/part[0-9]" }, .{ .exclude = "*.tmp" } },
        .options = .{
            .snapshot = true,
            .nohidden = true,
            .blocksize = 512,
            .hashsize = 8,
            .autosave = 100,
            .temp_limit = 55,
            .temp_sleep = 10,
        },
    };
    const bytes = try render(a, "", def, &fixture_targets);
    try std.testing.expectEqualStrings(
        "parity /p/p,/s/p\n2-parity /q/p\nz-parity /r/p\n" ++
            "content /b/c\ncontent /p/c\ncontent /q/c\ncontent /r/c\ndata d1 /b\n" ++
            "include /TV Shows/**/part[0-9]\nexclude *.tmp\nsnapshot\nnohidden\n" ++
            "blocksize 512\nhashsize 8\nautosave 100\ntemp_limit 55\ntemp_sleep 10\n",
        bytes,
    );
    const readback = try parse(a, bytes, &fixture_targets);
    try std.testing.expectEqualStrings("s", readback.parity[0].targets[1]);
    try std.testing.expect(readback.parity[2].z_parity);
    try std.testing.expectEqualStrings("b", readback.content[0]);
    try std.testing.expectEqualStrings("/TV Shows/**/part[0-9]", readback.rules[0].include.?);
    try std.testing.expectEqualDeep(def.options, readback.options);
}

test "snapraid engine edits preserve mixed endings, indentation, aliases and comments" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const old = "# devices\r\n  1-parity\t/p/p  , \t/q/p \r\n" ++
        "  disk d1\t/a/data/\ncontent /a/c\r\n\tcontent\t/p/c   \n" ++
        "exclude old\r\n# keep me\n  include\t/Films/  \r\n" ++
        "block_size\t256\nnohidden\r\nhash_size  16";
    var def = try parse(a, old, &fixture_targets);
    try std.testing.expectEqualStrings(old, try render(a, old, def, &fixture_targets));
    def.data = &.{.{ .name = "d1", .target_id = "b" }};
    def.parity = &.{.{ .level = 1, .targets = &.{ "p", "s" } }};
    def.content = &.{ "b", "p" };
    def.rules = def.rules[1..];
    def.options.nohidden = false;
    def.options.hashsize = 8;
    try std.testing.expectEqualStrings(
        "# devices\r\n  1-parity\t/p/p  , \t/s/p \r\n" ++
            "  disk d1\t/b/\ncontent /b/c\r\n\tcontent\t/p/c   \n" ++
            "# keep me\n  include\t/Films/  \r\nblock_size\t256\nhash_size  8",
        try render(a, old, def, &fixture_targets),
    );
}

test "snapraid engine grows member sections without detaching following comments" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const old = "# parity\r\nparity /p/p\r\n# metadata\r\ncontent /a/c\r\ncontent /p/c\r\n" ++
        "# members\r\ndata d1 /a/data\r\n# policy\r\nexclude *.tmp";
    var def = try parse(a, old, &fixture_targets);
    def.parity = &.{ def.parity[0], .{ .level = 2, .targets = &.{"q"} } };
    def.content = &.{ "a", "p", "q" };
    def.data = &.{ def.data[0], .{ .name = "d2", .target_id = "b" } };
    try std.testing.expectEqualStrings(
        "# parity\r\nparity /p/p\r\n2-parity /q/p\r\n" ++
            "# metadata\r\ncontent /a/c\r\ncontent /p/c\r\ncontent /q/c\r\n" ++
            "# members\r\ndata d1 /a/data\r\ndata d2 /b\r\n# policy\r\nexclude *.tmp",
        try render(a, old, def, &fixture_targets),
    );
}

test "snapraid engine inserts rules in order and separates an unterminated last row" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const old = fixture ++ "exclude *.tmp\ninclude /photos/";
    var def = try parse(a, old, &fixture_targets);
    def.rules = &.{
        .{ .exclude = "*.tmp" },
        .{ .exclude = "/photos/private/" },
        .{ .include = "/photos/" },
    };
    def.options.snapshot = true;
    try std.testing.expectEqualStrings(
        fixture ++ "exclude *.tmp\nexclude /photos/private/\ninclude /photos/\nsnapshot\n",
        try render(a, old, def, &fixture_targets),
    );
}

test "snapraid engine keeps unsupported directives private and blocks even forged edits" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const old = fixture ++ "smartctl d1 private-option\nfuture private-value";
    var def = try parse(a, old, &fixture_targets);
    try std.testing.expectEqual(@as(usize, 2), def.unknown_directives);
    const json = try std.json.Stringify.valueAlloc(a, def, .{});
    try std.testing.expect(std.mem.find(u8, json, "private") == null);
    try std.testing.expectEqualStrings(old, try render(a, old, def, &fixture_targets));
    def.options.nohidden = true;
    try std.testing.expectError(error.UnsupportedSnapraidConfig, render(a, old, def, &fixture_targets));
    def.unknown_directives = 0;
    try std.testing.expectError(error.UnsupportedSnapraidConfig, render(a, old, def, &fixture_targets));
}

test "snapraid engine rejects invalid or ambiguous external topology and malformed options" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_]Text{
        "",                                                                                                   "parity /p/p\ncontent /p/c\ndata d1 /a/data\n",
        "parity /p/p\ncontent /p/c\ncontent /a/c\n",                                                          "parity /p/p,\ncontent /p/c\ncontent /a/c\ndata d1 /a/data\n",
        fixture ++ "data d1 /b\n",                                                                            fixture ++ "data d2 /a/data\n",
        fixture ++ "data parity /b\n",                                                                        fixture ++ "data d2 /missing\n",
        fixture ++ "content /a/c\n",                                                                          fixture ++ "1-parity /q/p\n",
        fixture ++ "7-parity /s/p\n",                                                                         fixture ++ "z-parity /r/p\ncontent /r/c\n",
        fixture ++ "q-parity /p/p\ncontent /q/c\n",                                                           fixture ++ "q-parity /q/p\nr-parity /r/p\nz-parity /s/p\ncontent /q/c\ncontent /r/c\n",
        fixture ++ "q-parity /q/p\nz-parity /r/p\n4-parity /s/p\ncontent /q/c\ncontent /r/c\ncontent /s/c\n", fixture ++ "hash_size 4\nhashsize 16\n",
        fixture ++ "temp_limit 71\n",                                                                         fixture ++ "temp_sleep 2\n",
        fixture ++ "blocksize 12\n",                                                                          fixture ++ "hashsize 2\n",
        fixture ++ "snapshot on\n",                                                                           fixture ++ "nohidden\nnohidden\n",
        fixture ++ "autosave 1_000\n",                                                                        fixture ++ "autosave 4294967296\n",
        fixture ++ "exclude /\n",                                                                             fixture ++ "include /**/\n",
        fixture ++ "include a//b\n",                                                                          fixture ++ "exclude *.tmp\x00\n",
        fixture ++ "exclude [0-9\n",                                                                          fixture ++ "exclude ../*\n",
    }) |bytes| try std.testing.expectError(invalid, parse(a, bytes, &fixture_targets));

    var targets = fixture_targets;
    targets[2].disk_id = "sda";
    try std.testing.expectError(invalid, parse(a, fixture, &targets));
    targets = fixture_targets;
    targets[1].uuid = "a";
    try std.testing.expectError(invalid, parse(a, fixture, &targets));
    targets = fixture_targets;
    targets[2].parity = "/p/c.tmp";
    try std.testing.expectError(invalid, parse(a, "parity /p/c.tmp\ncontent /a/c\ncontent /p/c\ndata d /a/data\n", &targets));
}

test "snapraid engine rejects unsafe typed proposals before constructing configuration text" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var def = try parse(a, fixture, &fixture_targets);
    for ([_]Rule{
        .{},                                  .{ .include = "a", .exclude = "b" }, .{ .include = "a\nsmartctl d1 option" },
        .{ .exclude = "*.bak\rdata d /tmp" }, .{ .include = " a" },                .{ .exclude = "b " },
    }) |rule| {
        def.rules = &.{rule};
        try std.testing.expectError(invalid, render(a, "", def, &fixture_targets));
    }
    def.rules = &.{};
    def.data = &.{.{ .name = "d\nsnapshot", .target_id = "a" }};
    try std.testing.expectError(invalid, render(a, "", def, &fixture_targets));
    def.data = &.{.{ .name = "d", .target_id = "/a/data" }};
    try std.testing.expectError(invalid, render(a, "", def, &fixture_targets));
    def.data = &.{.{ .name = "d", .target_id = "p" }};
    try std.testing.expectError(invalid, render(a, "", def, &fixture_targets));
    const oversized = try a.alloc(u8, max_bytes + 1);
    @memset(oversized, '\n');
    try std.testing.expectError(invalid, parse(a, oversized, &fixture_targets));
}
