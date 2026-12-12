const std = @import("std");
const httpz = @import("httpz");
const App = @import("../../../app.zig").App;
const types = @import("../../../features/storage/types.zig");

const Request = struct {
    device_name: Present([]const u8) = .{},
    name: JsonString,
    fs_type: JsonString,
    read_only: bool = true,
    persistent: bool = false,
    subvolume_id: SubvolumeId = .{},
    branches: Present([]const BranchInput) = .{},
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
        var buffer: BranchBuffer = undefined;
        const branches = try parseBranches(&buffer, input.branches.value orelse
            return error.InvalidRequest);
        const result = try app.storage.mountMergerfs(req.arena, .{
            .name = input.name.value,
            .branches = branches,
            .create_policy = input.create_policy.value,
            .read_only = input.read_only,
            .persistent = input.persistent,
        });
        defer result.mergerfs_info.deinit(req.arena);
        try res.json(result, .{});
        res.status = 201;
        return;
    }
    if (input.branches.value != null or input.create_policy.value != null) {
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
