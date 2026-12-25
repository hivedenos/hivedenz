const std = @import("std");
const httpz = @import("httpz");
const App = @import("../../../app.zig").App;
const types = @import("../../../features/storage/types.zig");

const Request = struct {
    device_name: Present([]const u8) = .{},
    name: JsonString,
    fs_type: JsonString,
    read_only: bool = false,
    persistent: bool = false,
    subvolume_id: SubvolumeId = .{},
    branches: Present([]const BranchInput) = .{},
    mounted_branches: Present([]const MountedBranchInput) = .{},
    create_policy: Present([]const u8) = .{},
};

// An omitted field has no value, but an explicit JSON null must fail parsing.
pub fn Present(comptime T: type) type {
    return struct {
        value: ?T = null,

        pub fn jsonParse(
            allocator: std.mem.Allocator,
            source: anytype,
            options: std.json.ParseOptions,
        ) std.json.ParseError(@TypeOf(source.*))!@This() {
            if (T == []const u8) {
                return .{ .value = (try JsonString.jsonParse(allocator, source, options)).value };
            }
            return .{ .value = try std.json.innerParse(T, allocator, source, options) };
        }
    };
}

const JsonString = struct {
    value: []const u8,

    pub fn jsonParse(
        allocator: std.mem.Allocator,
        source: anytype,
        options: std.json.ParseOptions,
    ) std.json.ParseError(@TypeOf(source.*))!JsonString {
        if (try source.peekNextTokenType() != .string) return error.UnexpectedToken;
        return .{ .value = try std.json.innerParse([]const u8, allocator, source, options) };
    }
};

pub const BranchInput = struct {
    id: JsonString,
    mode: JsonString = .{ .value = "RW" },
};

const MountedBranchInput = struct {
    mount_path: JsonString,
    mount_ref: JsonString,
    mode: JsonString = .{ .value = "RW" },
};

fn parseMountedBranches(
    allocator: std.mem.Allocator,
    buffer: *[types.mergerfs_branch_limit]types.MergerfsMountedBranch,
    input: []const MountedBranchInput,
) ![]const types.MergerfsMountedBranch {
    if (input.len == 0 or input.len > buffer.len) return error.InvalidRequest;
    const branches = buffer[0..input.len];
    for (input, branches, 0..) |branch, *output, index| {
        const path = branch.mount_path.value;
        types.validateMergerfsPath(path) catch return error.InvalidRequest;
        for (branches[0..index]) |previous| {
            if (std.mem.eql(u8, path, previous.mount_path)) return error.InvalidRequest;
        }
        const ref = branch.mount_ref.value;
        if (ref.len < 34 or ref.len > 53 or ref[32] != ':') return error.InvalidRequest;
        for (ref[0..32]) |ch| {
            if (!std.ascii.isDigit(ch) and (ch < 'a' or ch > 'f')) return error.InvalidRequest;
        }
        for (ref[33..]) |ch| if (!std.ascii.isDigit(ch)) return error.InvalidRequest;
        const mode = std.meta.stringToEnum(@TypeOf(output.mode), branch.mode.value) orelse
            return error.InvalidRequest;
        output.* = .{
            .mount_path = try allocator.dupeSentinel(u8, path, 0),
            .mount_ref = ref,
            .mode = mode,
        };
    }
    return branches;
}

pub const BranchBuffer = [types.mergerfs_branch_limit]types.MergerfsBranch;

pub fn parseBranches(
    buffer: *BranchBuffer,
    input: []const BranchInput,
) ![]const types.MergerfsBranch {
    if (input.len == 0 or input.len > buffer.len) return error.InvalidRequest;
    const branches = buffer[0..input.len];
    for (input, branches) |branch, *output| {
        try types.validateName(branch.id.value);
        const mode = std.meta.stringToEnum(@TypeOf(output.mode), branch.mode.value) orelse
            return error.InvalidRequest;
        output.* = .{ .id = branch.id.value, .mode = mode };
    }
    return branches;
}

const SubvolumeId = struct {
    value: ?u64 = null,

    pub fn jsonParse(
        allocator: std.mem.Allocator,
        source: anytype,
        options: std.json.ParseOptions,
    ) std.json.ParseError(@TypeOf(source.*))!SubvolumeId {
        const value = try std.json.innerParse(std.json.Value, allocator, source, .{
            .allocate = options.allocate,
            .max_value_len = options.max_value_len,
            .parse_numbers = false,
        });
        const text = switch (value) {
            .number_string => |text| text,
            else => return error.UnexpectedToken,
        };
        for (text) |byte| if (!std.ascii.isDigit(byte)) return error.InvalidNumber;
        return .{ .value = std.fmt.parseUnsigned(u64, text, 10) catch return error.InvalidNumber };
    }
};

pub fn parseJson(comptime T: type, req: *httpz.Request) !T {
    const content_type = req.header("content-type") orelse return error.UnsupportedMediaType;

    var parts = std.mem.splitScalar(u8, content_type, ';');
    if (!std.ascii.eqlIgnoreCase(
        std.mem.trim(u8, parts.first(), " \t"),
        "application/json",
    )) {
        return error.UnsupportedMediaType;
    }

    return (req.json(T) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return error.InvalidRequest,
    }) orelse return error.InvalidRequest;
}

pub fn handle(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    const input = try parseJson(Request, req);
    if (std.mem.eql(u8, input.fs_type.value, "mergerfs")) {
        if (input.device_name.value != null or input.subvolume_id.value != null) {
            return error.InvalidRequest;
        }
        var configured_buffer: BranchBuffer = undefined;
        var mounted_buffer: [types.mergerfs_branch_limit]types.MergerfsMountedBranch = undefined;
        const result = try app.storage.mountMergerfs(req.arena, .{
            .name = input.name.value,
            .branches = if (input.mounted_branches.value) |mounted| blk: {
                if (input.branches.value != null) return error.InvalidRequest;
                break :blk .{ .mounted = try parseMountedBranches(req.arena, &mounted_buffer, mounted) };
            } else .{ .configured = try parseBranches(
                &configured_buffer,
                input.branches.value orelse return error.InvalidRequest,
            ) },
            .create_policy = input.create_policy.value,
            .read_only = input.read_only,
            .persistent = input.persistent,
        });
        defer result.mergerfs_info.deinit(req.arena);
        try res.json(result, .{});
        res.status = 201;
        return;
    }
    if (input.branches.value != null or input.mounted_branches.value != null or
        input.create_policy.value != null)
    {
        return error.InvalidRequest;
    }
    const result = try app.storage.mount(req.arena, .{
        .device_name = input.device_name.value orelse return error.InvalidRequest,
        .name = input.name.value,
        .fs_type = input.fs_type.value,
        .read_only = input.read_only,
        .persistent = input.persistent,
        .subvolume_id = input.subvolume_id.value,
    });

    try res.json(result, .{});
    res.status = 201;
}
