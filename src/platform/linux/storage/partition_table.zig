const std = @import("std");
const native = @import("partition_native");
const linux = std.os.linux;
const Sha256 = std.crypto.hash.sha2.Sha256;
const Crc32 = std.hash.Crc32;
const scratch_allocator = std.heap.page_allocator;

const sector_bytes_max = 4096;
const header_bytes = 92;
const entry_bytes = 128;
const blank_entries_bytes = 16 * 1024;
const entries_max = 4096;
const gpt_signature = "EFI PART";
const linux_filesystem_type = "0FC63DAF-8483-4772-8E79-3D69D8477DE4";
const linux_filesystem_guid = [16]u8{
    0xaf, 0x3d, 0xc6, 0x0f, 0x83, 0x84, 0x72, 0x47,
    0x8e, 0x79, 0x3d, 0x69, 0xd8, 0x47, 0x7d, 0xe4,
};

pub const Action = union(enum) {
    create: struct { start_bytes: u64, size_bytes: u64 },
    delete: u32,
};

pub const Preview = struct {
    fingerprint: [32]u8,
    partition_number: u32,
    start_bytes: u64,
    size_bytes: u64,
};

pub const Prepared = struct {
    preview: Preview,
    geometry: Geometry,
    action: Action,
    original: [32]u8,
    unaffected: ?[32]u8,
    context: ?*native.struct_fdisk_context,

    pub fn deinit(self: *Prepared) void {
        // Unref neither syncs nor closes a descriptor assigned via assign_device_by_fd.
        native.fdisk_unref_context(self.context);
        self.context = null;
    }

    /// Only call after accepting this preview while still holding the original claim.
    pub fn run(self: *Prepared) !void {
        const context = self.context orelse return error.PartitionWriteFailed;
        defer self.deinit();
        {
            var current = readSnapshot(self.geometry) catch return error.PartitionTableChanged;
            defer current.deinit();
            if (!std.mem.eql(u8, &current.fingerprint, &self.original))
                return error.PartitionTableChanged;
            probeSignatures(self.geometry, current.table != null) catch
                return error.PartitionTableChanged;
        }

        if (native.fdisk_write_disklabel(context) != 0) return error.PartitionWriteFailed;
        while (true) switch (linux.errno(linux.fsync(self.geometry.fd))) {
            .SUCCESS => break,
            .INTR => continue,
            else => return error.PartitionWriteFailed,
        };
        self.verifyWrite() catch return error.PartitionWriteFailed;

        if (self.geometry.is_block) {
            const blkrrpart = linux.IOCTL.IO(0x12, 95);
            while (true) switch (linux.errno(linux.ioctl(self.geometry.fd, blkrrpart, 0))) {
                .SUCCESS => break,
                .INTR => continue,
                else => return error.PartitionRereadFailed,
            };
        }
    }

    fn verifyWrite(self: *const Prepared) !void {
        var result = try readSnapshot(self.geometry);
        defer result.deinit();
        const table = result.table orelse return error.PartitionWriteFailed;
        const index = self.preview.partition_number - 1;
        if (index >= table.entries.len) return error.PartitionWriteFailed;
        if (self.unaffected) |expected| {
            const actual = table.unaffectedFingerprint(index);
            if (!std.mem.eql(u8, &actual, &expected)) return error.PartitionWriteFailed;
        } else {
            for (table.entries, 0..) |*entry, other| {
                if (other != index and !allZero(entry)) return error.PartitionWriteFailed;
            }
        }
        const entry = &table.entries[index];
        switch (self.action) {
            .create => {
                if (!std.mem.eql(u8, entry[0..16], &linux_filesystem_guid) or
                    allZero(entry[16..32]) or !allZero(entry[48..]) or
                    !entryRange(entry).eql(self.geometry.toLbas(self.preview)))
                    return error.PartitionWriteFailed;
                for (table.entries, 0..) |*other, other_index| {
                    if (index != other_index and std.mem.eql(u8, entry[16..32], other[16..32]))
                        return error.PartitionWriteFailed;
                }
            },
            .delete => if (!allZero(entry)) return error.PartitionWriteFailed,
        }
    }
};

/// The caller owns an exclusive claim and keeps fd open through run and deinit.
/// libfdisk uses the borrowed descriptor directly and may change its file offset.
/// Preparation changes libfdisk's in-memory table only.
pub fn prepare(fd: linux.fd_t, disk_size: u64, sector_bytes: u32, action: Action) !Prepared {
    const geometry = try Geometry.init(fd, disk_size, sector_bytes);
    var snapshot = try readSnapshot(geometry);
    defer snapshot.deinit();
    if (snapshot.table) |table| try table.validateEntries();
    try probeSignatures(geometry, snapshot.table != null);

    const context = native.fdisk_new_context() orelse return error.SystemResources;
    errdefer native.fdisk_unref_context(context);
    try checkNative(native.fdisk_disable_dialogs(context, 1));
    try checkNative(native.fdisk_enable_listonly(context, 1));
    try checkNative(native.fdisk_enable_wipe(context, 0));
    const gpt_label = native.fdisk_get_label(context, "gpt") orelse
        return error.PartitionProbeFailed;
    native.fdisk_gpt_disable_relocation(gpt_label, 1);
    if (!geometry.is_block) {
        try checkNative(native.fdisk_save_user_sector_size(context, sector_bytes, sector_bytes));
    }
    try checkNative(native.fdisk_assign_device_by_fd(context, fd, "held disk", 0));
    if (native.fdisk_get_devfd(context) != fd or
        native.fdisk_get_sector_size(context) != sector_bytes or
        native.fdisk_get_nsectors(context) != geometry.sectors()) return error.UnsupportedGeometry;

    var index: usize = undefined;
    var range: Range = undefined;
    if (snapshot.table) |table| {
        if (native.fdisk_get_label(context, null) != gpt_label or
            native.fdisk_label_is_changed(gpt_label) != 0 or
            native.fdisk_gpt_is_hybrid(context) != 0 or
            native.fdisk_get_npartitions(context) != table.entries.len or
            !nativeRange(context).eql(table.usable)) return error.CorruptPartitionTable;
        switch (action) {
            .create => |requested| {
                range = try geometry.requestRange(requested.start_bytes, requested.size_bytes);
                index = try table.freeEntry(range);
            },
            .delete => |number| {
                if (number == 0 or number > table.entries.len) return error.PartitionNotFound;
                index = number - 1;
                const entry = &table.entries[index];
                if (allZero(entry[0..16])) return error.PartitionNotFound;
                range = entryRange(entry);
            },
        }
    } else {
        if (native.fdisk_has_label(context) != 0) return error.UnsupportedPartitionTable;
        const requested = switch (action) {
            .create => |requested| requested,
            .delete => return error.PartitionNotFound,
        };
        range = try geometry.requestRange(requested.start_bytes, requested.size_bytes);
        try checkNative(native.fdisk_create_disklabel(context, "gpt"));
        try verifyBlankLayout(context, geometry);
        if (!nativeRange(context).contains(range)) return error.InvalidPartitionRange;
        index = 0;
    }

    switch (action) {
        .create => try addPartition(context, gpt_label, index, range),
        .delete => try checkNative(native.fdisk_delete_partition(context, index)),
    }

    var preview: Preview = .{
        .fingerprint = undefined,
        .partition_number = @intCast(index + 1),
        .start_bytes = range.first * sector_bytes,
        .size_bytes = range.sectors() * sector_bytes,
    };
    var confirmation = Sha256.init(.{});
    confirmation.update("hivedenz partition mutation v1\x00");
    confirmation.update(&snapshot.fingerprint);
    confirmation.update(switch (action) {
        .create => "create\x00",
        .delete => "delete\x00",
    });
    const usable = nativeRange(context);
    hashInt(&confirmation, u64, usable.first);
    hashInt(&confirmation, u64, usable.last);
    hashInt(&confirmation, u32, preview.partition_number);
    hashInt(&confirmation, u64, preview.start_bytes);
    hashInt(&confirmation, u64, preview.size_bytes);
    confirmation.final(&preview.fingerprint);
    return .{
        .preview = preview,
        .geometry = geometry,
        .action = action,
        .original = snapshot.fingerprint,
        .unaffected = if (snapshot.table) |table| table.unaffectedFingerprint(index) else null,
        .context = context,
    };
}

const Range = struct {
    first: u64,
    last: u64,

    fn eql(self: Range, other: Range) bool {
        return self.first == other.first and self.last == other.last;
    }

    fn contains(self: Range, other: Range) bool {
        return self.first <= other.first and other.last <= self.last;
    }

    fn overlaps(self: Range, other: Range) bool {
        return self.first <= other.last and other.first <= self.last;
    }

    fn sectors(self: Range) u64 {
        return self.last - self.first + 1;
    }
};

const Geometry = struct {
    fd: linux.fd_t,
    disk_size: u64,
    sector_bytes: u32,
    is_block: bool,

    fn init(fd: linux.fd_t, disk_size: u64, sector_bytes: u32) !Geometry {
        if (sector_bytes < 512 or sector_bytes > sector_bytes_max or
            !std.math.isPowerOfTwo(sector_bytes)) return error.UnsupportedGeometry;
        if (disk_size > std.math.maxInt(linux.off_t) or disk_size % sector_bytes != 0 or
            disk_size < 2 * blank_entries_bytes + 4 * sector_bytes)
            return error.UnsupportedGeometry;

        const flags_result = linux.fcntl(fd, linux.F.GETFL, 0);
        if (linux.errno(flags_result) != .SUCCESS) return error.PartitionProbeFailed;
        const flags: linux.O = @bitCast(@as(u32, @intCast(flags_result)));
        if (flags.ACCMODE != .RDWR or flags.APPEND or flags.DIRECT)
            return error.PartitionProbeFailed;

        var stat: linux.Statx = undefined;
        const result = linux.statx(fd, "", linux.AT.EMPTY_PATH, .{ .TYPE = true, .SIZE = true }, &stat);
        if (linux.errno(result) != .SUCCESS or !stat.mask.TYPE) return error.PartitionProbeFailed;
        const is_block = switch (stat.mode & linux.S.IFMT) {
            linux.S.IFREG => blk: {
                if (!stat.mask.SIZE or stat.size != disk_size) return error.UnsupportedGeometry;
                break :blk false;
            },
            linux.S.IFBLK => blk: {
                const blksszget = linux.IOCTL.IO(0x12, 104);
                var actual_sector_bytes: u32 = undefined;
                const query = linux.ioctl(fd, blksszget, @intFromPtr(&actual_sector_bytes));
                if (linux.errno(query) != .SUCCESS) return error.PartitionProbeFailed;
                if (actual_sector_bytes != sector_bytes) return error.UnsupportedGeometry;
                break :blk true;
            },
            else => return error.UnsupportedGeometry,
        };
        return .{ .fd = fd, .disk_size = disk_size, .sector_bytes = sector_bytes, .is_block = is_block };
    }

    fn sectors(self: Geometry) u64 {
        return @divExact(self.disk_size, self.sector_bytes);
    }

    fn requestRange(self: Geometry, start_bytes: u64, size_bytes: u64) !Range {
        if (size_bytes == 0 or start_bytes % self.sector_bytes != 0 or
            size_bytes % self.sector_bytes != 0 or start_bytes >= self.disk_size or
            size_bytes > self.disk_size - start_bytes) return error.InvalidPartitionRange;
        return .{
            .first = @divExact(start_bytes, self.sector_bytes),
            .last = @divExact(start_bytes + size_bytes, self.sector_bytes) - 1,
        };
    }

    fn toLbas(self: Geometry, preview: Preview) Range {
        return self.requestRange(preview.start_bytes, preview.size_bytes) catch unreachable;
    }
};

const Entry = [entry_bytes]u8;

const Table = struct {
    usable: Range,
    entries: []Entry,
    layout_fingerprint: [32]u8,

    fn validateEntries(self: Table) !void {
        for (self.entries, 0..) |*entry, index| {
            if (allZero(entry[0..16])) {
                if (!allZero(entry)) return error.CorruptPartitionTable;
                continue;
            }
            const range = entryRange(entry);
            if (allZero(entry[16..32]) or range.first > range.last or
                !self.usable.contains(range)) return error.CorruptPartitionTable;
            for (self.entries[0..index]) |*other| {
                if (allZero(other[0..16])) continue;
                if (std.mem.eql(u8, entry[16..32], other[16..32]) or
                    range.overlaps(entryRange(other))) return error.CorruptPartitionTable;
            }
        }
    }

    fn freeEntry(self: Table, range: Range) !usize {
        if (!self.usable.contains(range)) return error.InvalidPartitionRange;
        var free: ?usize = null;
        for (self.entries, 0..) |*entry, index| {
            if (allZero(entry[0..16])) {
                if (free == null) free = index;
            } else if (range.overlaps(entryRange(entry))) return error.PartitionOverlap;
        }
        return free orelse error.PartitionTableFull;
    }

    fn unaffectedFingerprint(self: Table, index: usize) [32]u8 {
        var digest = Sha256.init(.{});
        digest.update(&self.layout_fingerprint);
        digest.update(std.mem.sliceAsBytes(self.entries[0..index]));
        digest.update(std.mem.sliceAsBytes(self.entries[index + 1 ..]));
        return digest.finalResult();
    }
};

const Snapshot = struct {
    fingerprint: [32]u8,
    table: ?Table = null,

    fn deinit(self: *Snapshot) void {
        if (self.table) |table| scratch_allocator.free(table.entries);
    }
};

// libfdisk can silently recover one copy from the other or relocate a backup GPT.
// Validate the bytes ourselves before letting libfdisk interpret any existing table.
fn readSnapshot(geometry: Geometry) !Snapshot {
    const sector_bytes = geometry.sector_bytes;
    const last_lba = geometry.sectors() - 1;
    var mbr_buffer: [sector_bytes_max]u8 = undefined;
    var primary_buffer: [sector_bytes_max]u8 = undefined;
    var backup_buffer: [sector_bytes_max]u8 = undefined;
    const mbr = mbr_buffer[0..sector_bytes];
    const primary = primary_buffer[0..sector_bytes];
    const backup = backup_buffer[0..sector_bytes];
    try readExact(geometry.fd, mbr, 0);
    try readExact(geometry.fd, primary, sector_bytes);
    try readExact(geometry.fd, backup, geometry.disk_size - sector_bytes);

    var fingerprint = Sha256.init(.{});
    hashInt(&fingerprint, u64, geometry.disk_size);
    hashInt(&fingerprint, u32, sector_bytes);
    if (allZero(mbr) and allZero(primary) and allZero(backup)) {
        // An unrecognized signature is not permission to overwrite nonzero metadata sectors.
        try requireZero(geometry.fd, 2 * sector_bytes, blank_entries_bytes);
        try requireZero(geometry.fd, geometry.disk_size - sector_bytes - blank_entries_bytes, blank_entries_bytes);
        fingerprint.update("blank");
        return .{ .fingerprint = fingerprint.finalResult() };
    }

    try validateProtectiveMbr(mbr, last_lba);
    const head = try Header.parse(primary, 1, last_lba);
    const tail = try Header.parse(backup, last_lba, 1);
    // These are the fields meant to match, independent of each header's own location.
    if (!std.mem.eql(u8, primary[40..72], backup[40..72]) or
        !std.mem.eql(u8, primary[80..92], backup[80..92])) return error.CorruptPartitionTable;
    const array_sectors = @divCeil(@as(u64, head.count) * entry_bytes, sector_bytes);
    if (head.usable.first > head.usable.last or head.array_lba < 2 or
        head.array_lba >= head.usable.first or array_sectors > head.usable.first - head.array_lba or
        head.usable.last >= tail.array_lba or tail.array_lba >= last_lba or
        array_sectors > last_lba - tail.array_lba) return error.CorruptPartitionTable;

    const entries = try scratch_allocator.alloc(Entry, head.count);
    errdefer scratch_allocator.free(entries);
    const bytes = std.mem.sliceAsBytes(entries);
    try readExact(geometry.fd, bytes, head.array_lba * sector_bytes);
    if (Crc32.hash(bytes) != head.array_crc) return error.CorruptPartitionTable;

    fingerprint.update("gpt");
    fingerprint.update(mbr);
    fingerprint.update(primary);
    fingerprint.update(backup);
    fingerprint.update(bytes);
    var chunk: [sector_bytes_max]u8 = undefined;
    var offset = tail.array_lba * sector_bytes;
    var remaining = bytes;
    while (remaining.len != 0) {
        const count = @min(remaining.len, chunk.len);
        try readExact(geometry.fd, chunk[0..count], offset);
        // Both stored checksums must be valid and both arrays must agree byte-for-byte.
        if (!std.mem.eql(u8, remaining[0..count], chunk[0..count]))
            return error.CorruptPartitionTable;
        fingerprint.update(chunk[0..count]);
        remaining = remaining[count..];
        offset += count;
    }

    var layout = Sha256.init(.{});
    layout.update(mbr[0..446]);
    layout.update(mbr[512..]);
    for ([_][]const u8{ primary, backup }) |header| {
        layout.update(header[0..16]);
        layout.update(header[20..88]);
        layout.update(header[92..]);
    }
    return .{
        .fingerprint = fingerprint.finalResult(),
        .table = .{
            .usable = head.usable,
            .entries = entries,
            .layout_fingerprint = layout.finalResult(),
        },
    };
}

const Header = struct {
    usable: Range,
    array_lba: u64,
    count: u32,
    array_crc: u32,

    fn parse(sector: []const u8, own_lba: u64, alternate_lba: u64) !Header {
        if (!std.mem.eql(u8, sector[0..8], gpt_signature) or
            readInt(u32, sector[16..20]) != headerCrc(sector) or
            readInt(u64, sector[24..32]) != own_lba or
            readInt(u64, sector[32..40]) != alternate_lba or
            !allZero(sector[20..24]) or !allZero(sector[header_bytes..]) or
            allZero(sector[56..72])) return error.CorruptPartitionTable;
        const count = readInt(u32, sector[80..84]);
        if (count == 0) return error.CorruptPartitionTable;
        if (readInt(u32, sector[8..12]) != 0x0001_0000 or
            readInt(u32, sector[12..16]) != header_bytes or
            readInt(u32, sector[84..88]) != entry_bytes or count > entries_max)
            return error.UnsupportedPartitionTable;
        return .{
            .usable = .{
                .first = readInt(u64, sector[40..48]),
                .last = readInt(u64, sector[48..56]),
            },
            .array_lba = readInt(u64, sector[72..80]),
            .count = count,
            .array_crc = readInt(u32, sector[88..92]),
        };
    }
};

fn validateProtectiveMbr(mbr: []const u8, disk_last_lba: u64) !void {
    if (!std.mem.eql(u8, mbr[510..512], "\x55\xaa")) return error.UnsupportedPartitionTable;
    var protective = false;
    for (0..4) |slot| {
        const record = mbr[446 + 16 * slot ..][0..16];
        if (allZero(record)) continue;
        if (protective or record[4] != 0xee) return error.UnsupportedPartitionTable;
        if (record[0] != 0 or readInt(u32, record[8..12]) != 1 or
            readInt(u32, record[12..16]) != @min(disk_last_lba, std.math.maxInt(u32)))
            return error.CorruptPartitionTable;
        protective = true;
    }
    if (!protective) return error.UnsupportedPartitionTable;
}

fn headerCrc(sector: []const u8) u32 {
    var crc = Crc32.init();
    crc.update(sector[0..16]);
    crc.update("\x00\x00\x00\x00");
    crc.update(sector[20..header_bytes]);
    return crc.final();
}

fn entryRange(entry: *const Entry) Range {
    return .{ .first = readInt(u64, entry[32..40]), .last = readInt(u64, entry[40..48]) };
}

fn readInt(comptime T: type, bytes: *const [@sizeOf(T)]u8) T {
    return std.mem.readInt(T, bytes, .little);
}

fn hashInt(digest: *Sha256, comptime T: type, value: T) void {
    var bytes: [@sizeOf(T)]u8 = undefined;
    std.mem.writeInt(T, &bytes, value, .little);
    digest.update(&bytes);
}

fn allZero(bytes: []const u8) bool {
    return std.mem.allEqual(u8, bytes, 0);
}

fn readExact(fd: linux.fd_t, bytes: []u8, offset_bytes: u64) !void {
    var total: usize = 0;
    while (total < bytes.len) {
        const result = linux.pread(fd, bytes[total..].ptr, bytes.len - total, @intCast(offset_bytes + total));
        switch (linux.errno(result)) {
            .SUCCESS => if (result > 0) {
                total += result;
            } else return error.PartitionProbeFailed,
            .INTR => continue,
            else => return error.PartitionProbeFailed,
        }
    }
}

fn requireZero(fd: linux.fd_t, offset_bytes: u64, size_bytes: usize) !void {
    var buffer: [sector_bytes_max]u8 = undefined;
    var consumed: usize = 0;
    while (consumed < size_bytes) {
        const bytes = buffer[0..@min(size_bytes - consumed, buffer.len)];
        try readExact(fd, bytes, offset_bytes + consumed);
        if (!allZero(bytes)) return error.UnsupportedPartitionTable;
        consumed += bytes.len;
    }
}

fn probeSignatures(geometry: Geometry, gpt: bool) !void {
    const probe = native.blkid_new_probe() orelse return error.SystemResources;
    defer native.blkid_free_probe(probe);
    if (native.blkid_probe_set_device(probe, geometry.fd, 0, 0) != 0)
        return error.PartitionProbeFailed;
    if (native.blkid_probe_get_size(probe) != @as(i64, @intCast(geometry.disk_size)))
        return error.UnsupportedGeometry;
    if (native.blkid_probe_set_sectorsize(probe, geometry.sector_bytes) != 0 or
        native.blkid_probe_enable_partitions(probe, 1) != 0 or
        native.blkid_probe_enable_superblocks(probe, 1) != 0 or
        native.blkid_probe_set_superblocks_flags(probe, native.BLKID_SUBLKS_TYPE |
            native.BLKID_SUBLKS_BADCSUM) != 0) return error.PartitionProbeFailed;

    var seen_gpt = false;
    while (true) switch (native.blkid_do_probe(probe)) {
        native.BLKID_PROBE_OK => {
            var table_type: [*c]const u8 = null;
            if (!gpt or seen_gpt or
                native.blkid_probe_lookup_value(probe, "PTTYPE", &table_type, null) != 0 or
                table_type == null or !std.mem.eql(u8, std.mem.span(table_type), "gpt"))
                return error.UnsupportedPartitionTable;
            seen_gpt = true;
        },
        native.BLKID_PROBE_NONE => {
            if (gpt != seen_gpt) return error.UnsupportedPartitionTable;
            return;
        },
        native.BLKID_PROBE_AMBIGUOUS => return error.UnsupportedPartitionTable,
        else => return error.PartitionProbeFailed,
    };
}

fn verifyBlankLayout(context: *native.struct_fdisk_context, geometry: Geometry) !void {
    const sector_bytes = geometry.sector_bytes;
    const backup_header = geometry.disk_size - sector_bytes;
    const expected = [_]struct { offset: u64, size: usize }{
        .{ .offset = 0, .size = 512 },
        .{ .offset = sector_bytes, .size = 512 },
        .{ .offset = 2 * sector_bytes, .size = blank_entries_bytes },
        .{ .offset = backup_header - blank_entries_bytes, .size = blank_entries_bytes },
        .{ .offset = backup_header, .size = 512 },
    };
    for (expected, 0..) |region, index| {
        var name: [*c]const u8 = null;
        var offset: u64 = undefined;
        var size: usize = undefined;
        if (native.fdisk_locate_disklabel(context, @intCast(index), &name, &offset, &size) != 0 or
            offset != region.offset or size != region.size) return error.UnsupportedGeometry;
    }
}

fn nativeRange(context: *native.struct_fdisk_context) Range {
    return .{ .first = native.fdisk_get_first_lba(context), .last = native.fdisk_get_last_lba(context) };
}

fn addPartition(
    context: *native.struct_fdisk_context,
    label: *native.struct_fdisk_label,
    index: usize,
    range: Range,
) !void {
    const partition = native.fdisk_new_partition() orelse return error.SystemResources;
    defer native.fdisk_unref_partition(partition);
    const partition_type = native.fdisk_label_get_parttype_from_string(label, linux_filesystem_type) orelse
        return error.PartitionProbeFailed;
    try checkNative(native.fdisk_partition_set_type(partition, partition_type));
    try checkNative(native.fdisk_partition_set_partno(partition, index));
    try checkNative(native.fdisk_partition_set_start(partition, range.first));
    try checkNative(native.fdisk_partition_set_size(partition, range.sectors()));
    try checkNative(native.fdisk_partition_size_explicit(partition, 1));
    var actual_index: usize = undefined;
    try checkNative(native.fdisk_add_partition(context, partition, &actual_index));
    if (actual_index != index) return error.PartitionProbeFailed;

    var added: ?*native.struct_fdisk_partition = null;
    try checkNative(native.fdisk_get_partition(context, index, &added));
    defer native.fdisk_unref_partition(added);
    if (native.fdisk_partition_get_start(added) != range.first or
        native.fdisk_partition_get_size(added) != range.sectors()) return error.PartitionProbeFailed;
}

fn checkNative(result: c_int) !void {
    if (result == 0) return;
    if (result == -@as(c_int, @backingInt(linux.E.NOMEM))) return error.SystemResources;
    return error.PartitionProbeFailed;
}

const test_disk_bytes = 16 * 1024 * 1024;
const first_action: Action = .{ .create = .{
    .start_bytes = 2 * 1024 * 1024,
    .size_bytes = 1024 * 1024,
} };

test "GPT previews are deterministic and commit exact ranges without closing the held file" {
    try testRoundTrip(512);
    try testRoundTrip(4096);
}

fn testRoundTrip(sector_bytes: u32) !void {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    const file = try tmp.dir.createFile(io, "roundtrip.img", .{ .read = true, .exclusive = true });
    defer file.close(io);
    try file.setLength(io, test_disk_bytes);

    var abandoned = try prepare(file.handle, test_disk_bytes, sector_bytes, first_action);
    const original_preview = abandoned.preview;
    abandoned.deinit();
    var initial = try prepare(file.handle, test_disk_bytes, sector_bytes, first_action);
    defer initial.deinit();
    try std.testing.expectEqual(original_preview, initial.preview);
    try std.testing.expectEqual(1, initial.preview.partition_number);
    try std.testing.expectEqual(first_action.create.start_bytes, initial.preview.start_bytes);
    try std.testing.expectEqual(first_action.create.size_bytes, initial.preview.size_bytes);
    try requireZero(file.handle, 0, blank_entries_bytes + 2 * sector_bytes);
    try requireZero(file.handle, test_disk_bytes - blank_entries_bytes - sector_bytes, blank_entries_bytes + sector_bytes);
    try initial.run();

    const payload = "leave partition content untouched";
    try file.writePositionalAll(io, payload, first_action.create.start_bytes);
    const second_action: Action = .{ .create = .{
        .start_bytes = 4 * 1024 * 1024 + sector_bytes,
        .size_bytes = 2 * 1024 * 1024 + 3 * sector_bytes,
    } };
    var second = try prepare(file.handle, test_disk_bytes, sector_bytes, second_action);
    defer second.deinit();
    const second_preview = second.preview;
    try std.testing.expectEqual(2, second_preview.partition_number);
    try std.testing.expectEqual(second_action.create.start_bytes, second_preview.start_bytes);
    try std.testing.expectEqual(second_action.create.size_bytes, second_preview.size_bytes);
    try second.run();

    try std.testing.expectError(error.PartitionOverlap, prepare(
        file.handle,
        test_disk_bytes,
        sector_bytes,
        first_action,
    ));
    try std.testing.expectError(error.InvalidPartitionRange, prepare(
        file.handle,
        test_disk_bytes,
        sector_bytes,
        .{ .create = .{
            .start_bytes = second_preview.start_bytes + 1,
            .size_bytes = sector_bytes,
        } },
    ));
    var removal = try prepare(file.handle, test_disk_bytes, sector_bytes, .{ .delete = 1 });
    defer removal.deinit();
    try std.testing.expectEqual(original_preview.start_bytes, removal.preview.start_bytes);
    try std.testing.expectEqual(original_preview.size_bytes, removal.preview.size_bytes);
    try removal.run();
    try std.testing.expectError(error.PartitionNotFound, prepare(
        file.handle,
        test_disk_bytes,
        sector_bytes,
        .{ .delete = 1 },
    ));
    var observed_payload: [payload.len]u8 = undefined;
    try readExact(file.handle, &observed_payload, first_action.create.start_bytes);
    try std.testing.expectEqualStrings(payload, &observed_payload);

    var neighbor = try prepare(file.handle, test_disk_bytes, sector_bytes, .{ .delete = 2 });
    defer neighbor.deinit();
    try std.testing.expectEqual(second_preview.start_bytes, neighbor.preview.start_bytes);
    try std.testing.expectEqual(second_preview.size_bytes, neighbor.preview.size_bytes);
    var slot_reuse = try prepare(file.handle, test_disk_bytes, sector_bytes, first_action);
    defer slot_reuse.deinit();
    try std.testing.expectEqual(1, slot_reuse.preview.partition_number);
    try std.testing.expect(!std.mem.eql(u8, &original_preview.fingerprint, &slot_reuse.preview.fingerprint));
}

test "GPT mutation refuses independent valid but disagreeing backups and hybrid MBRs" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    const file = try tmp.dir.createFile(io, "mismatched.img", .{ .read = true, .exclusive = true });
    defer file.close(io);
    try file.setLength(io, test_disk_bytes);

    var initial = try prepare(file.handle, test_disk_bytes, 512, first_action);
    defer initial.deinit();
    try initial.run();
    var stale = try prepare(file.handle, test_disk_bytes, 512, .{ .delete = 1 });
    defer stale.deinit();

    const backup_header_offset = test_disk_bytes - 512;
    const backup_entries_offset = backup_header_offset - blank_entries_bytes;
    var backup_header: [512]u8 = undefined;
    var backup_entries: [blank_entries_bytes]u8 = undefined;
    try readExact(file.handle, &backup_header, backup_header_offset);
    try readExact(file.handle, &backup_entries, backup_entries_offset);
    const original_header = backup_header;
    backup_entries[48] = 1;
    std.mem.writeInt(u32, backup_header[88..92], Crc32.hash(&backup_entries), .little);
    std.mem.writeInt(u32, backup_header[16..20], headerCrc(&backup_header), .little);
    try file.writePositionalAll(io, &backup_entries, backup_entries_offset);
    try file.writePositionalAll(io, &backup_header, backup_header_offset);
    try std.testing.expectError(error.CorruptPartitionTable, prepare(
        file.handle,
        test_disk_bytes,
        512,
        .{ .delete = 1 },
    ));
    try std.testing.expectError(error.PartitionTableChanged, stale.run());
    try readExact(file.handle, &backup_header, backup_header_offset);
    try std.testing.expectEqual(Crc32.hash(&backup_entries), readInt(u32, backup_header[88..92]));

    try file.writePositionalAll(io, "\x00", backup_entries_offset + 48);
    try file.writePositionalAll(io, &original_header, backup_header_offset);
    var mbr_entry: [16]u8 = @splat(0);
    mbr_entry[4] = 0x83;
    std.mem.writeInt(u32, mbr_entry[8..12], 4096, .little);
    std.mem.writeInt(u32, mbr_entry[12..16], 2048, .little);
    try file.writePositionalAll(io, &mbr_entry, 462);
    try std.testing.expectError(error.UnsupportedPartitionTable, prepare(
        file.handle,
        test_disk_bytes,
        512,
        .{ .delete = 1 },
    ));
}

test "GPT creation refuses a legacy table, a nonzero write footprint and a whole-disk signature" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    const file = try tmp.dir.createFile(io, "occupied.img", .{ .read = true, .exclusive = true });
    defer file.close(io);
    try file.setLength(io, test_disk_bytes);

    var mbr: [512]u8 = @splat(0);
    mbr[450] = 0x83;
    std.mem.writeInt(u32, mbr[454..458], 4096, .little);
    std.mem.writeInt(u32, mbr[458..462], 2048, .little);
    mbr[510..512].* = .{ 0x55, 0xaa };
    try file.writePositionalAll(io, &mbr, 0);
    try std.testing.expectError(error.UnsupportedPartitionTable, prepare(
        file.handle,
        test_disk_bytes,
        512,
        first_action,
    ));
    const empty_sector: [512]u8 = @splat(0);
    try file.writePositionalAll(io, &empty_sector, 0);

    const dirty_offset = test_disk_bytes - 4096;
    try file.writePositionalAll(io, "\xa5", dirty_offset);
    try std.testing.expectError(error.UnsupportedPartitionTable, prepare(
        file.handle,
        test_disk_bytes,
        512,
        first_action,
    ));
    try file.writePositionalAll(io, "\x00", dirty_offset);

    // A legacy 64 KiB swap magic lies entirely outside the GPT write footprint.
    const swap_magic = "SWAP-SPACE";
    const swap_offset = 65536 - swap_magic.len;
    try file.writePositionalAll(io, swap_magic, swap_offset);
    try std.testing.expectError(error.UnsupportedPartitionTable, prepare(
        file.handle,
        test_disk_bytes,
        512,
        first_action,
    ));
    var observed: [swap_magic.len]u8 = undefined;
    try readExact(file.handle, &observed, swap_offset);
    try std.testing.expectEqualStrings(swap_magic, &observed);
    try requireZero(file.handle, 0, blank_entries_bytes + 1024);
}
