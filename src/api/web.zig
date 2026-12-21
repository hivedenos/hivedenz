const std = @import("std");
const httpz = @import("httpz");
const App = @import("../app.zig").App;
const embedded = @import("web_assets");

const Asset = struct {
    body: []const u8,
    content_length: []const u8,
    content_type: httpz.ContentType,
    cache_control: []const u8,
};

const assets = assets: {
    @setEvalBranchQuota(10000);
    var entries: [embedded.assets.len]struct { []const u8, *const Asset } = undefined;
    for (&entries, embedded.assets) |*entry, file| {
        entry.* = .{ file.path, &.{
            .body = file.body,
            .content_length = std.fmt.comptimePrint("{d}", .{file.body.len}),
            .content_type = if (std.mem.eql(u8, file.path, "/")) .HTML else mime(file.path),
            .cache_control = if (fingerprinted(file.path))
                "public, max-age=31536000, immutable"
            else
                "no-cache",
        } };
    }
    break :assets std.StaticStringMap(*const Asset).initComptime(entries);
};

pub fn register(router: *httpz.Router(*App, httpz.Action(*App))) !void {
    for ([_][]const u8{ "/", "/assets/*" }) |path| {
        try router.tryGet(path, serve, .{ .dispatcher = publicDispatch });
        try router.tryHead(path, serve, .{ .dispatcher = publicDispatch });
    }
}

fn serve(_: *App, req: *httpz.Request, res: *httpz.Response) !void {
    // Match exact embedded URLs. Stale or malformed asset URLs stay public 404s.
    const asset = assets.get(req.url.path) orelse return notFound(req, res);

    res.content_type = asset.content_type;
    res.header("Cache-Control", asset.cache_control);
    res.header("X-Content-Type-Options", "nosniff");
    res.header("Referrer-Policy", "no-referrer");
    res.header("Content-Security-Policy", "default-src 'none'; script-src 'self' 'wasm-unsafe-eval'; " ++
        "style-src 'self' 'unsafe-inline'; img-src 'self' data:; font-src 'self' data:; " ++
        "connect-src 'self'; base-uri 'none'; frame-ancestors 'none'; form-action 'self'");
    if (req.method == .HEAD) {
        res.header("Content-Length", asset.content_length);
    } else {
        res.body = asset.body;
    }
}

fn notFound(req: *httpz.Request, res: *httpz.Response) void {
    const message = "Not Found";
    res.setStatus(.not_found);
    res.content_type = .TEXT;
    res.header("Cache-Control", "no-store");
    if (req.method == .HEAD) {
        res.header("Content-Length", std.fmt.comptimePrint("{d}", .{message.len}));
    } else {
        res.body = message;
    }
}

fn publicDispatch(app: *App, action: httpz.Action(*App), req: *httpz.Request, res: *httpz.Response) !void {
    return action(app, req, res);
}

fn mime(path: []const u8) httpz.ContentType {
    return switch (httpz.ContentType.forFile(path)) {
        .UNKNOWN => .BINARY,
        else => |content_type| content_type,
    };
}

fn fingerprinted(path: []const u8) bool {
    // Vite's default content hash is eight base64url characters after a dash.
    const stem = std.fs.path.stem(path);
    const hash_length = 8;
    if (stem.len <= hash_length) return false;
    const hash_start = stem.len - hash_length;
    if (stem[hash_start - 1] != '-') return false;
    for (stem[hash_start..]) |char| {
        if (!std.ascii.isAlphanumeric(char) and char != '-' and char != '_') return false;
    }
    return true;
}
