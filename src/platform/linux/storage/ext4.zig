const std = @import("std");
const native = @import("ext4_native");
const linux = std.os.linux;

const block_size_bytes = 4096;
const inode_size_bytes = 256;
const bytes_per_inode = 16 * 1024;
const size_bytes_min = 8 * 1024 * 1024;
const size_bytes_max = 32 * 1024 * 1024 * 1024 * 1024;
const journal_blocks_max = 32768;
const journal_fit_margin_blocks = 64;
const fs_flags = native.EXT2_FLAG_64BITS | native.EXT2_FLAG_SKIP_MMP;
const compat = native.EXT3_FEATURE_COMPAT_HAS_JOURNAL |
    native.EXT2_FEATURE_COMPAT_EXT_ATTR | native.EXT2_FEATURE_COMPAT_DIR_INDEX;
const incompat = native.EXT2_FEATURE_INCOMPAT_FILETYPE |
    native.EXT3_FEATURE_INCOMPAT_EXTENTS | native.EXT4_FEATURE_INCOMPAT_64BIT;
const ro_compat = native.EXT2_FEATURE_RO_COMPAT_SPARSE_SUPER |
    native.EXT2_FEATURE_RO_COMPAT_LARGE_FILE | native.EXT4_FEATURE_RO_COMPAT_HUGE_FILE |
    native.EXT4_FEATURE_RO_COMPAT_DIR_NLINK | native.EXT4_FEATURE_RO_COMPAT_EXTRA_ISIZE |
    native.EXT4_FEATURE_RO_COMPAT_METADATA_CSUM;

comptime {
    std.debug.assert(size_bytes_max / bytes_per_inode <= std.math.maxInt(u32));
    std.debug.assert(size_bytes_max <= std.math.maxInt(linux.off_t));
}

pub const Metadata = struct { uuid: [36]u8, size_bytes: u64 };

pub fn validateGeometry(size_bytes: u64, sector_bytes: u32) !void {
    if (sector_bytes < 512 or sector_bytes > block_size_bytes or
        !std.math.isPowerOfTwo(sector_bytes)) return error.UnsupportedGeometry;
    if (size_bytes < size_bytes_min or size_bytes > size_bytes_max or
        size_bytes % sector_bytes != 0) return error.UnsupportedGeometry;
}

/// The caller owns the exclusive Linux claim and keeps fd open through run and deinit.
/// Initialization and table allocation only prepare in-memory metadata.
pub fn prepare(fd: linux.fd_t, size_bytes: u64, sector_bytes: u32, uuid: [16]u8) !Prepared {
    try validateGeometry(size_bytes, sector_bytes);
    if (std.mem.allEqual(u8, &uuid, 0)) return error.FormatFailed;
    try checkLibrary();

    const result = linux.fcntl(fd, linux.F.GETFL, 0);
    if (linux.errno(result) != .SUCCESS) return error.FormatFailed;
    const flags: linux.O = @bitCast(@as(u32, @intCast(result)));
    if (flags.ACCMODE != .RDWR or flags.APPEND or flags.DIRECT) return error.FormatFailed;

    const signatures = try probeSignatures(fd, size_bytes, sector_bytes);
    const dev_blocks = size_bytes / block_size_bytes;
    var params: native.struct_ext2_super_block = std.mem.zeroes(native.struct_ext2_super_block);
    params.s_log_block_size = 2;
    params.s_rev_level = native.EXT2_DYNAMIC_REV;
    params.s_inode_size = inode_size_bytes;
    params.s_inodes_count = @intCast(size_bytes / bytes_per_inode);
    params.s_feature_compat = compat;
    params.s_feature_incompat = incompat;
    params.s_feature_ro_compat = ro_compat;
    native.ext2fs_blocks_count_set(&params, dev_blocks);

    var name_buffer: [12]u8 = undefined;
    const name = fdName(fd, &name_buffer);
    var fs: native.ext2_filsys = null;
    try checkNative(native.ext2fs_initialize(name, fs_flags, &params, native.unixfd_io_manager, &fs));
    errdefer native.ext2fs_free(fs);

    // Freeing the handle must not flush pending writes after a failed format.
    fs.*.io.*.flags |= native.CHANNEL_FLAGS_WRITETHROUGH;
    const super = &fs.*.super[0];
    super.s_uuid = uuid;
    super.s_hash_seed = @bitCast(uuid);
    super.s_def_hash_version = native.EXT2_HASH_HALF_MD4;
    super.s_checksum_type = native.EXT2_CRC32C_CHKSUM;
    super.s_max_mnt_count = -1;
    super.s_kbytes_written = 1;
    native.ext2fs_init_csum_seed(fs);

    try checkNative(native.ext2fs_allocate_tables(fs));
    const fs_blocks = native.ext2fs_blocks_count(super);
    const journal_default = native.ext2fs_default_journal_size(fs_blocks);
    if (journal_default <= 0 or fs_blocks > dev_blocks) return error.UnsupportedGeometry;
    const journal_blocks: u32 = @min(@as(u32, @intCast(journal_default)), journal_blocks_max);
    const free_blocks = native.ext2fs_free_blocks_count(super);
    if (free_blocks < journal_blocks + journal_fit_margin_blocks) return error.UnsupportedGeometry;
    // With no flex_bg or bigalloc, initialize accounts for every allocated group table.
    super.s_overhead_clusters = @intCast(fs_blocks - free_blocks + journal_blocks);

    return .{
        .fd = fd,
        .dev_size_bytes = size_bytes,
        .sector_bytes = sector_bytes,
        .size_bytes = fs_blocks * block_size_bytes,
        .fs = fs,
        .uuid = uuid,
        .journal_blocks = journal_blocks,
        .signatures = signatures,
    };
}

pub const Prepared = struct {
    fd: linux.fd_t,
    dev_size_bytes: u64,
    sector_bytes: u32,
    size_bytes: u64,
    fs: native.ext2_filsys,
    uuid: [16]u8,
    journal_blocks: u32,
    signatures: SignaturePlan,

    pub fn deinit(self: *Prepared) void {
        if (self.fs != null) native.ext2fs_free(self.fs);
        self.fs = null;
    }

    /// The caller records the destructive boundary before this consuming operation.
    pub fn run(self: *Prepared) !Metadata {
        var fs = self.fs;
        std.debug.assert(fs != null);
        self.fs = null;
        defer if (fs != null) native.ext2fs_free(fs);

        for (self.signatures.ranges[0..self.signatures.count]) |range| {
            try wipeSignature(self.fd, range);
        }
        try initializeInodes(fs);
        try checkNative(native.ext2fs_add_journal_inode2(
            fs,
            self.journal_blocks,
            std.math.maxInt(native.blk64_t),
            native.EXT2_MKJOURNAL_NO_MNT_CHECK,
        ));
        try checkNative(native.ext2fs_close_free(&fs));

        try self.verify();
        while (true) switch (linux.errno(linux.fsync(self.fd))) {
            .SUCCESS => break,
            .INTR => continue,
            else => return error.FormatSyncFailed,
        };
        return .{ .uuid = uuidText(self.uuid), .size_bytes = self.size_bytes };
    }

    fn verify(self: *const Prepared) !void {
        var fs: native.ext2_filsys = null;
        defer if (fs != null) native.ext2fs_free(fs);
        var name_buffer: [12]u8 = undefined;
        const name = fdName(self.fd, &name_buffer);
        if (native.ext2fs_open(name, fs_flags, 0, 0, native.unixfd_io_manager, &fs) != 0)
            return error.FormatVerificationFailed;
        const super = &fs.*.super[0];
        if (fs.*.blocksize != block_size_bytes or super.s_inode_size != inode_size_bytes or
            native.ext2fs_blocks_count(super) != self.size_bytes / block_size_bytes or
            !std.mem.eql(u8, &super.s_uuid, &self.uuid) or super.s_state != native.EXT2_VALID_FS or
            super.s_feature_compat != compat or super.s_feature_incompat != incompat or
            super.s_feature_ro_compat != ro_compat or super.s_journal_inum != native.EXT2_JOURNAL_INO or
            super.s_journal_dev != 0 or native.ext2fs_check_desc(fs) != 0)
            return error.FormatVerificationFailed;
        for (0..fs.*.group_desc_count) |index| {
            if (native.ext2fs_group_desc_csum_verify(fs, @intCast(index)) == 0)
                return error.FormatVerificationFailed;
        }
        if (native.ext2fs_close_free(&fs) != 0) return error.FormatVerificationFailed;

        const signatures = probeSignatures(self.fd, self.dev_size_bytes, self.sector_bytes) catch
            return error.FormatVerificationFailed;
        if (signatures.count != 1 or signatures.kind != .ext4 or
            !std.mem.eql(u8, signatures.uuid[0..signatures.uuid_len], &uuidText(self.uuid)))
            return error.FormatVerificationFailed;
    }
};

fn initializeInodes(fs: native.ext2_filsys) !void {
    const first_ino = fs.*.super.*.s_first_ino;
    // mke2fs-style lazy initialization: zero the first used inode-table block;
    // the kernel zeros the remaining table blocks. Do not mark any table ZEROED.
    std.debug.assert(first_ino <= block_size_bytes / inode_size_bytes);
    try checkNative(native.ext2fs_zero_blocks2(fs, native.ext2fs_inode_table_loc(fs, 0), 1, null, null));
    var reserved: [inode_size_bytes]u8 align(@alignOf(native.struct_ext2_inode)) = @splat(0);
    for (1..first_ino) |ino| {
        try checkNative(native.ext2fs_write_inode_full(fs, @intCast(ino), @ptrCast(&reserved), inode_size_bytes));
    }

    const root = native.EXT2_ROOT_INO;
    try checkNative(native.ext2fs_mkdir(fs, root, root, null));
    const name = "lost+found";
    fs.*.umask = 0o077;
    try checkNative(native.ext2fs_mkdir(fs, root, 0, name));
    var lost_found: native.ext2_ino_t = undefined;
    try checkNative(native.ext2fs_lookup(fs, root, name, name.len, null, &lost_found));
    for (1..(16 * 1024 / block_size_bytes)) |_| {
        try checkNative(native.ext2fs_expand_dir(fs, lost_found));
    }
    for (root + 1..first_ino) |ino| {
        native.ext2fs_inode_alloc_stats2(fs, @intCast(ino), 1, 0);
    }
    native.ext2fs_inode_alloc_stats2(fs, native.EXT2_BAD_INO, 1, 0);
    try checkNative(native.ext2fs_update_bb_inode(fs, null));
}

fn checkLibrary() !void {
    // Earlier upstream unixfd managers close the caller's descriptor on release.
    var version_string: [*c]const u8 = null;
    if (native.ext2fs_get_library_version(&version_string, null) <= 0 or version_string == null)
        return error.FormatterUnavailable;
    const version = std.SemanticVersion.parse(std.mem.span(version_string)) catch
        return error.FormatterUnavailable;
    if (version.order(.{ .major = 1, .minor = 47, .patch = 4 }) == .lt)
        return error.FormatterUnavailable;
}

fn checkNative(code: native.errcode_t) !void {
    switch (code) {
        0 => {},
        native.EXT2_ET_NO_MEMORY, @backingInt(linux.E.NOMEM) => return error.SystemResources,
        native.EXT2_ET_TOOSMALL => return error.UnsupportedGeometry,
        else => return error.FormatFailed,
    }
}

fn fdName(fd: linux.fd_t, buffer: *[12]u8) [:0]const u8 {
    return std.fmt.bufPrintSentinel(buffer, "{d}", .{fd}, 0) catch unreachable;
}

fn uuidText(uuid: [16]u8) [36]u8 {
    const hex = std.fmt.bytesToHex(uuid, .lower);
    var result: [36]u8 = undefined;
    _ = std.fmt.bufPrint(&result, "{s}-{s}-{s}-{s}-{s}", .{
        hex[0..8], hex[8..12], hex[12..16], hex[16..20], hex[20..32],
    }) catch unreachable;
    return result;
}

// Only the common standalone filesystem signatures in this list can be wiped.
const SignatureKind = enum { ext2, ext3, ext4, xfs, vfat, exfat, ntfs, f2fs };
const SignatureRange = struct { offset: u64, len: usize };
const SignaturePlan = struct {
    kind: ?SignatureKind = null,
    ranges: [16]SignatureRange = undefined,
    count: usize = 0,
    uuid: [64]u8 = undefined,
    uuid_len: usize = 0,
};
const signature_size_max = 64;

fn probeSignatures(fd: linux.fd_t, size_bytes: u64, sector_bytes: u32) !SignaturePlan {
    const probe = native.blkid_new_probe() orelse return error.SystemResources;
    defer native.blkid_free_probe(probe);
    if (native.blkid_probe_set_device(probe, fd, 0, 0) != 0) return error.SignatureProbeFailed;
    if (native.blkid_probe_get_size(probe) != @as(i64, @intCast(size_bytes)))
        return error.UnsupportedGeometry;
    if (native.blkid_probe_set_sectorsize(probe, sector_bytes) != 0 or
        native.blkid_probe_enable_partitions(probe, 1) != 0 or
        native.blkid_probe_set_partitions_flags(probe, native.BLKID_PARTS_FORCE_GPT) != 0 or
        native.blkid_probe_set_superblocks_flags(probe, native.BLKID_SUBLKS_MAGIC |
            native.BLKID_SUBLKS_TYPE | native.BLKID_SUBLKS_USAGE | native.BLKID_SUBLKS_UUID |
            native.BLKID_SUBLKS_BADCSUM) != 0) return error.SignatureProbeFailed;

    // Scan the target's own partition table independently, not its parent's metadata.
    if (native.blkid_probe_enable_superblocks(probe, 0) != 0) return error.SignatureProbeFailed;
    if (try nextSignature(probe)) return error.UnsupportedSignature;
    native.blkid_reset_probe(probe);
    if (native.blkid_probe_enable_superblocks(probe, 1) != 0) return error.SignatureProbeFailed;

    var plan: SignaturePlan = .{};
    while (try nextSignature(probe)) {
        if (probeValue(probe, "PTTYPE") != null) return error.UnsupportedSignature;
        const usage = probeValue(probe, "USAGE") orelse return error.UnsupportedSignature;
        if (!std.mem.eql(u8, usage, "filesystem")) return error.UnsupportedSignature;
        const fs_type = probeValue(probe, "TYPE") orelse return error.UnsupportedSignature;
        const kind = std.meta.stringToEnum(SignatureKind, fs_type) orelse
            return error.UnsupportedSignature;
        const uuid = probeValue(probe, "UUID") orelse "";
        if (plan.kind) |first| {
            if (kind != first or uuid.len == 0 or
                !std.mem.eql(u8, plan.uuid[0..plan.uuid_len], uuid)) return error.AmbiguousSignature;
        } else {
            if (uuid.len > plan.uuid.len) return error.SignatureProbeFailed;
            plan.kind = kind;
            @memcpy(plan.uuid[0..uuid.len], uuid);
            plan.uuid_len = uuid.len;
        }

        const range = try probeRange(probe, size_bytes);
        if (plan.count == plan.ranges.len) return error.AmbiguousSignature;
        for (plan.ranges[0..plan.count]) |seen| {
            if (range.offset < seen.offset + seen.len and seen.offset < range.offset + range.len)
                return error.AmbiguousSignature;
        }
        plan.ranges[plan.count] = range;
        plan.count += 1;

        // Hide this magic only in libblkid's read buffers to detect backups or overlaps
        // before any write. Restart the scan so a newly visible earlier type isn't skipped.
        if (native.blkid_probe_hide_range(probe, range.offset, range.len) != 0)
            return error.SignatureProbeFailed;
        native.blkid_reset_probe(probe);
    }
    return plan;
}

fn nextSignature(probe: native.blkid_probe) !bool {
    return switch (native.blkid_do_probe(probe)) {
        0 => true,
        1 => false,
        -2 => error.AmbiguousSignature,
        else => error.SignatureProbeFailed,
    };
}

fn probeValue(probe: native.blkid_probe, key: [:0]const u8) ?[]const u8 {
    var value: [*c]const u8 = null;
    if (native.blkid_probe_lookup_value(probe, key, &value, null) != 0) return null;
    return std.mem.span(value);
}

fn probeRange(probe: native.blkid_probe, size_bytes: u64) !SignatureRange {
    const offset_text = probeValue(probe, "SBMAGIC_OFFSET") orelse return error.UnsupportedSignature;
    const offset = std.fmt.parseInt(u64, offset_text, 10) catch return error.SignatureProbeFailed;
    var len: usize = undefined;
    if (native.blkid_probe_lookup_value(probe, "SBMAGIC", null, &len) != 0)
        return error.UnsupportedSignature;
    if (len == 0 or len > signature_size_max or offset > size_bytes or len > size_bytes - offset)
        return error.SignatureProbeFailed;
    return .{ .offset = offset, .len = len };
}

fn wipeSignature(fd: linux.fd_t, range: SignatureRange) !void {
    const zero: [signature_size_max]u8 = @splat(0);
    var written: usize = 0;
    while (written < range.len) {
        const result = linux.pwrite(fd, zero[0..].ptr, range.len - written, @intCast(range.offset + written));
        switch (linux.errno(result)) {
            .SUCCESS => if (result > 0) {
                written += result;
            } else return error.FormatFailed,
            .INTR => continue,
            else => return error.FormatFailed,
        }
    }
}

test "ext4 geometry bounds use device sectors and 64-bit block counts" {
    try validateGeometry(size_bytes_min, 4096);
    try validateGeometry(size_bytes_min + 512, 512);
    try validateGeometry(size_bytes_max, 4096);
    try std.testing.expectError(error.UnsupportedGeometry, validateGeometry(size_bytes_min - 512, 512));
    try std.testing.expectError(error.UnsupportedGeometry, validateGeometry(size_bytes_min + 512, 4096));
    try std.testing.expectError(error.UnsupportedGeometry, validateGeometry(size_bytes_max + 512, 512));
    try std.testing.expectError(error.UnsupportedGeometry, validateGeometry(size_bytes_min, 8192));
    try std.testing.expectError(error.UnsupportedGeometry, validateGeometry(size_bytes_min, 0));
}

test "ext4 preflight does not write and formatting preserves its held descriptor and unused tail" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    const file = try tmp.dir.createFile(io, "format.img", .{ .read = true, .exclusive = true });
    defer file.close(io);
    const group_bytes = 128 * 1024 * 1024;
    const device_bytes = group_bytes + block_size_bytes + 512;
    try file.setLength(io, device_bytes);
    const dirty: [64 * 1024]u8 = @splat(0xa5);
    try file.writePositionalAll(io, &dirty, 0);
    try file.writePositionalAll(io, "outside-filesystem", device_bytes - 18);

    const uuid = [16]u8{ 0x10, 0x23, 0x45, 0x67, 0x89, 0xab, 0x4d, 0xef, 0x82, 0x34, 0x56, 0x78, 0x9a, 0xbc, 0xde, 0xf0 };
    var abandoned = try prepare(file.handle, device_bytes, 512, uuid);
    abandoned.deinit();
    var prepared = try prepare(file.handle, device_bytes, 512, uuid);
    defer prepared.deinit();
    var untouched: [dirty.len]u8 = undefined;
    try std.testing.expectEqual(dirty.len, try file.readPositionalAll(io, &untouched, 0));
    try std.testing.expectEqualSlices(u8, &dirty, &untouched);
    const metadata = try prepared.run();
    try std.testing.expectEqualStrings("10234567-89ab-4def-8234-56789abcdef0", &metadata.uuid);
    try std.testing.expectEqual(group_bytes, metadata.size_bytes);
    var tail: [18]u8 = undefined;
    try std.testing.expectEqual(tail.len, try file.readPositionalAll(io, &tail, device_bytes - tail.len));
    try std.testing.expectEqualStrings("outside-filesystem", &tail);

    const next_uuid: [16]u8 = @splat(0x54);
    var second = try prepare(file.handle, device_bytes, 512, next_uuid);
    defer second.deinit();
    try std.testing.expectEqual(@as(?SignatureKind, .ext4), second.signatures.kind);
    try std.testing.expectEqualStrings(&metadata.uuid, second.signatures.uuid[0..second.signatures.uuid_len]);
    const updated = try second.run();
    try std.testing.expectEqualStrings("54545454-5454-5454-5454-545454545454", &updated.uuid);
}

test "ext4 preflight rejects a partition signature and leaves its bytes intact" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    const file = try tmp.dir.createFile(io, "partitioned.img", .{ .read = true, .exclusive = true });
    defer file.close(io);
    try file.setLength(io, size_bytes_min);
    var mbr: [512]u8 = @splat(0);
    mbr[450] = 0x83;
    std.mem.writeInt(u32, mbr[454..458], 2048, .little);
    std.mem.writeInt(u32, mbr[458..462], 2048, .little);
    mbr[510..512].* = .{ 0x55, 0xaa };
    try file.writePositionalAll(io, &mbr, 0);
    try std.testing.expectError(error.UnsupportedSignature, prepare(file.handle, size_bytes_min, 512, @splat(1)));
    var observed: [mbr.len]u8 = undefined;
    try std.testing.expectEqual(mbr.len, try file.readPositionalAll(io, &observed, 0));
    try std.testing.expectEqualSlices(u8, &mbr, &observed);
}

test "ext4 rejects overlapping eligible signatures before wiping either" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    const file = try tmp.dir.createFile(io, "overlap.img", .{ .read = true, .exclusive = true });
    defer file.close(io);
    const device_bytes = 32 * 1024 * 1024;
    try file.setLength(io, device_bytes);

    var initial = try prepare(file.handle, device_bytes, 512, @splat(1));
    defer initial.deinit();
    _ = try initial.run();

    // A FAT16 BIOS parameter block occupies boot space before the ext superblock.
    var boot: [512]u8 = @splat(0);
    const bpb = "\xeb\x3c\x90mkfs.fat\x00\x02\x04\x04\x00\x02\x00\x02\x00\x00\xf8\x40\x00" ++
        "\x20\x00\x04\x00\x00\x00\x00\x00\x00\x00\x01\x00\x80\x00\x29\xd8\x56\xf6\x55" ++
        "NO NAME    FAT16   ";
    boot[0..bpb.len].* = bpb.*;
    boot[510..512].* = .{ 0x55, 0xaa };
    try file.writePositionalAll(io, &boot, 0);

    try std.testing.expectError(error.AmbiguousSignature, prepare(
        file.handle,
        device_bytes,
        512,
        @splat(2),
    ));
    var observed: [512]u8 = undefined;
    try std.testing.expectEqual(boot.len, try file.readPositionalAll(io, &observed, 0));
    try std.testing.expectEqualSlices(u8, &boot, &observed);
    // Remove only the test's ext magic, then replace the now unambiguous FAT signature.
    const ext_magic_offset = native.SUPERBLOCK_OFFSET +
        @offsetOf(native.struct_ext2_super_block, "s_magic");
    try std.testing.expectEqual(2, try file.readPositionalAll(io, observed[0..2], ext_magic_offset));
    try std.testing.expectEqualSlices(u8, &.{ 0x53, 0xef }, observed[0..2]);
    try file.writePositionalAll(io, &.{ 0, 0 }, ext_magic_offset);
    var replacement = try prepare(file.handle, device_bytes, 512, @splat(2));
    defer replacement.deinit();
    _ = try replacement.run();
    try std.testing.expectEqual(boot.len, try file.readPositionalAll(io, &observed, 0));
    try std.testing.expect(std.mem.allEqual(u8, observed[54..62], 0));
    try std.testing.expectEqualSlices(u8, "mkfs.fat", observed[3..11]);
}

test "ext4 does not finalize or close the descriptor after a write failure" {
    const result = linux.memfd_create("ext4-write-failure", linux.MFD.CLOEXEC | linux.MFD.ALLOW_SEALING);
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(result));
    const fd: linux.fd_t = @intCast(result);
    defer _ = linux.close(fd);
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.ftruncate(fd, size_bytes_min)));

    var prepared = try prepare(fd, size_bytes_min, 4096, @splat(1));
    defer prepared.deinit();
    // Seal a disposable file after preflight to make its first metadata write fail.
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.fcntl(fd, linux.F.ADD_SEALS, linux.F.SEAL_WRITE)));
    try std.testing.expectError(error.FormatFailed, prepared.run());
    var observed: [2]u8 = undefined;
    const magic_offset = native.SUPERBLOCK_OFFSET + @offsetOf(native.struct_ext2_super_block, "s_magic");
    try std.testing.expectEqual(observed.len, linux.pread(fd, &observed, observed.len, magic_offset));
    try std.testing.expectEqualSlices(u8, &.{ 0, 0 }, &observed);
}
