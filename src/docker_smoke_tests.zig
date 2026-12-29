const std = @import("std");
const httpz = @import("httpz");
const Service = @import("features/docker/service.zig").Service;
const routes = struct {
    const containers = @import("api/routes/docker/containers.zig");
    const images = @import("api/routes/docker/images.zig");
    const networks = @import("api/routes/docker/networks.zig");
    const system = @import("api/routes/docker/system.zig");
    const volumes = @import("api/routes/docker/volumes.zig");
};

const fixture_image = "hivedenz-teardown-fixture:local";
const name = "hivedenz-resource-smoke";
const tagged_image = name ++ ":smoke";

fn serve(handler: anytype, service: *Service, wt: *httpz.testing.Testing, status: u16) !void {
    try handler(service, wt.req, wt.res);
    if (wt.res.status != status) std.debug.print("Docker smoke response: {s}\n", .{try wt.getBody()});
    try wt.expectStatus(status);
}

fn body(wt: *httpz.testing.Testing, value: anytype) void {
    wt.header("content-type", "application/json");
    wt.json(value);
}

fn expectNamed(items: std.json.Value, key: []const u8, value: []const u8) !void {
    for (items.array.items) |item| {
        const field = item.object.get(key) orelse continue;
        if (field == .string and std.mem.eql(u8, field.string, value)) return;
    }
    return error.DockerFixtureNotListed;
}

fn checkSystem(service: *Service) !void {
    var ping = httpz.testing.init(.{});
    defer ping.deinit();
    try serve(routes.system.pingService, service, &ping, 200);
    try ping.expectJson(.{ .ok = true });

    var version = httpz.testing.init(.{});
    defer version.deinit();
    try serve(routes.system.versionService, service, &version, 200);
    try std.testing.expect((try version.getJson()).object.get("ApiVersion").?.string.len != 0);

    var info = httpz.testing.init(.{});
    defer info.deinit();
    try serve(routes.system.infoService, service, &info, 200);
    try std.testing.expect((try info.getJson()).object.get("ServerVersion").?.string.len != 0);
}

fn checkImages(service: *Service) !void {
    var image = httpz.testing.init(.{});
    defer image.deinit();
    image.param("id", fixture_image);
    try serve(routes.images.getService, service, &image, 200);
    const id = (try image.getJson()).object.get("Id").?.string;

    var tag = httpz.testing.init(.{});
    defer tag.deinit();
    tag.param("id", id);
    body(&tag, .{ .repo = name, .tag = "smoke" });
    try serve(routes.images.tagService, service, &tag, 201);

    var list = httpz.testing.init(.{});
    defer list.deinit();
    list.query("filters", "{\"reference\":[\"" ++ tagged_image ++ "\"]}");
    try serve(routes.images.listService, service, &list, 200);
    try expectNamed((try list.getJson()).object.get("items").?, "Id", id);

    var history = httpz.testing.init(.{});
    defer history.deinit();
    history.param("id", id);
    try serve(routes.images.historyService, service, &history, 200);
    try std.testing.expect((try history.getJson()).object.get("items").?.array.items.len > 0);

    var remove = httpz.testing.init(.{});
    defer remove.deinit();
    remove.param("id", tagged_image);
    try serve(routes.images.removeService, service, &remove, 200);
    try expectNamed((try remove.getJson()).object.get("items").?, "Untagged", tagged_image);

    var missing = httpz.testing.init(.{});
    defer missing.deinit();
    missing.param("id", tagged_image);
    try serve(routes.images.getService, service, &missing, 404);
}

fn checkResources(service: *Service) !void {
    var network = httpz.testing.init(.{});
    defer network.deinit();
    body(&network, .{ .Name = name, .Driver = "bridge" });
    try serve(routes.networks.createService, service, &network, 201);
    const network_id = (try network.getJson()).object.get("Id").?.string;

    var networks = httpz.testing.init(.{});
    defer networks.deinit();
    try serve(routes.networks.listService, service, &networks, 200);
    try expectNamed((try networks.getJson()).object.get("items").?, "Id", network_id);

    var network_info = httpz.testing.init(.{});
    defer network_info.deinit();
    network_info.param("id", network_id);
    try serve(routes.networks.getService, service, &network_info, 200);
    try std.testing.expectEqualStrings(name, (try network_info.getJson()).object.get("Name").?.string);

    var volume = httpz.testing.init(.{});
    defer volume.deinit();
    body(&volume, .{ .Name = name });
    try serve(routes.volumes.createService, service, &volume, 201);
    try std.testing.expectEqualStrings(name, (try volume.getJson()).object.get("Name").?.string);

    var volumes = httpz.testing.init(.{});
    defer volumes.deinit();
    try serve(routes.volumes.listService, service, &volumes, 200);
    try expectNamed((try volumes.getJson()).object.get("Volumes").?, "Name", name);

    var container = httpz.testing.init(.{});
    defer container.deinit();
    body(&container, .{
        .name = name,
        .config = .{ .Image = fixture_image },
        .host_config = .{ .NetworkMode = name, .Binds = .{name ++ ":/state"} },
    });
    try serve(routes.containers.createService, service, &container, 201);
    const id = (try container.getJson()).object.get("Id").?.string;

    var inspect = httpz.testing.init(.{});
    defer inspect.deinit();
    inspect.param("id", id);
    try serve(routes.containers.getService, service, &inspect, 200);
    const inspected = try inspect.getJson();
    try std.testing.expectEqualStrings(id, inspected.object.get("Id").?.string);
    try std.testing.expectEqualStrings(
        name,
        inspected.object.get("HostConfig").?.object.get("NetworkMode").?.string,
    );

    var rename = httpz.testing.init(.{});
    defer rename.deinit();
    rename.param("id", id);
    body(&rename, .{ .name = name ++ "-renamed" });
    try serve(routes.containers.renameService, service, &rename, 204);

    var busy = httpz.testing.init(.{});
    defer busy.deinit();
    busy.param("name", name);
    try serve(routes.volumes.removeService, service, &busy, 409);

    try withParam(routes.containers.removeService, service, "id", id, 204);
    try withParam(routes.networks.removeService, service, "id", network_id, 204);
    try withParam(routes.volumes.removeService, service, "name", name, 204);
    try withParam(routes.networks.getService, service, "id", network_id, 404);
    try withParam(routes.volumes.getService, service, "name", name, 404);
}

fn checkFilesAndTerminal(service: *Service) !void {
    var lease = try service.acquire(null);
    defer lease.release();
    const containers = lease.client.containers();
    const allocator = std.testing.allocator;
    var host: std.json.Value = .{ .object = .empty };
    defer host.object.deinit(allocator);
    try host.object.put(allocator, "NetworkMode", .{ .string = "none" });
    const created = try containers.create(.{
        .config = .{ .Image = fixture_image, .Cmd = &.{ "/fixture", "hold" } },
        .host_config = host,
        .networking_config = null,
    }, .{});
    defer created.deinit();
    const id = created.value.Id;
    defer containers.remove(id, .{ .force = true }) catch |err|
        std.log.warn("Docker filesystem/terminal test cleanup failed: {s}", .{@errorName(err)});

    var listing = try containers.listDirectory(id, "/nested", .{
        .max_archive_bytes = 32 * 1024,
        .max_entries = 4,
    });
    defer listing.deinit();
    try std.testing.expectEqual(@as(usize, 1), listing.entries.len);
    try std.testing.expectEqualStrings("sample.bin", listing.entries[0].name);

    var bytes: [3]u8 = undefined;
    var file: std.Io.Writer = .fixed(&bytes);
    try containers.readFile(id, "/nested/sample.bin", &file, .{ .max_file_bytes = bytes.len });
    try std.testing.expectEqualSlices(u8, &.{ 0, 0xff, '\n' }, file.buffered());
    try containers.start(id, .{});

    var session = try containers.execInteractive(id, .{ .command = &.{ "/fixture", "interactive" } });
    defer session.deinit();
    const ready = "fixture ready";
    try std.testing.expectEqualStrings(ready, try session.reader().take(ready.len));
    try session.resize(.{ .rows = 32, .columns = 100 });
    try session.writer().writeAll("fixture input\n");
    try session.writer().flush();

    var output: [512]u8 = undefined;
    var snapshot: std.Io.Writer = .fixed(&output);
    _ = try session.reader().streamRemaining(&snapshot);
    try std.testing.expect(std.mem.find(u8, snapshot.buffered(), "fixture accepted") != null);
    try std.testing.expectEqual(@as(i64, 7), try session.exitCode(null));
}

fn withParam(handler: anytype, service: *Service, key: []const u8, value: []const u8, status: u16) !void {
    var wt = httpz.testing.init(.{});
    defer wt.deinit();
    wt.param(key, value);
    try serve(handler, service, &wt, status);
}

test "live Docker Engine smoke covers system, images, networks, volumes and containers" {
    const socket = std.testing.environ.getPosix("HIVEDENZ_DISPOSABLE_DOCKER_SOCKET") orelse return error.SkipZigTest;
    if (std.mem.eql(u8, socket, "/var/run/docker.sock") or std.mem.eql(u8, socket, "/run/docker.sock")) {
        return error.DisposableDockerRequired;
    }
    var service = try Service.init(std.testing.allocator, std.testing.io, .{ .socket_path = socket });
    defer service.deinit();
    try checkSystem(&service);
    try checkImages(&service);
    try checkResources(&service);
    try checkFilesAndTerminal(&service);
}
