const std = @import("std");
const fat = @import("fat");
const ata = @import("fat_ata");

const Kind = enum { fat12, fat16, fat32 };

const Fs = struct {
    allocator: std.mem.Allocator,
    image: []u8,
    bpb: fat.BPB,

    fn deinit(self: *Fs) void {
        self.allocator.free(self.image);
        ata.test_image = &.{};
    }
};

// Builds a blank volume: a 1.44 MB FAT12 floppy layout, a 10 MB FAT16 layout
// whose cluster counts land on each side of the FAT12/FAT16 threshold, and a
// small FAT32 layout (the driver keys FAT32 off the 32-bit FAT size field).
fn setup(allocator: std.mem.Allocator, kind: Kind) !Fs {
    const total: u32 = switch (kind) {
        .fat12 => 2880,
        .fat16 => 20000,
        .fat32 => 4096,
    };
    const image = try allocator.alloc(u8, total * 512);
    errdefer allocator.free(image);
    @memset(image, 0);

    const boot = image[0..512];
    boot[0] = 0xEB;
    boot[1] = 0x3C;
    boot[2] = 0x90;
    @memcpy(boot[3..11], "CUBETEST");
    std.mem.writeInt(u16, boot[11..13], 512, .little);
    boot[13] = switch (kind) {
        .fat12 => 1,
        .fat16 => 4,
        .fat32 => 1,
    };
    std.mem.writeInt(u16, boot[14..16], switch (kind) {
        .fat12 => 1,
        .fat16 => 4,
        .fat32 => 32,
    }, .little);
    boot[16] = 2;
    std.mem.writeInt(u16, boot[17..19], switch (kind) {
        .fat12 => 224,
        .fat16 => 512,
        .fat32 => 0,
    }, .little);
    std.mem.writeInt(u16, boot[19..21], if (kind == .fat32) 0 else @intCast(total), .little);
    boot[21] = 0xF8;
    std.mem.writeInt(u16, boot[22..24], switch (kind) {
        .fat12 => 9,
        .fat16 => 20,
        .fat32 => 0,
    }, .little);
    std.mem.writeInt(u16, boot[24..26], 18, .little);
    std.mem.writeInt(u16, boot[26..28], 2, .little);
    switch (kind) {
        .fat12 => @memcpy(boot[0x36..0x3E], "FAT12   "),
        .fat16 => @memcpy(boot[0x36..0x3E], "FAT16   "),
        .fat32 => {
            std.mem.writeInt(u32, boot[32..36], total, .little);
            std.mem.writeInt(u32, boot[36..40], 32, .little);
            std.mem.writeInt(u32, boot[44..48], 2, .little);
            @memcpy(boot[0x52..0x5A], "FAT32   ");
        },
    }
    boot[510] = 0x55;
    boot[511] = 0xAA;

    ata.test_image = image;
    ata.partition_lba = 0;
    fat.invalidate_bpb_cache(.Master);
    const bpb = fat.read_bpb(.Master) orelse return error.NotFormatted;
    if (!fat.format(.Master, bpb, null)) return error.FormatFailed;
    return .{ .allocator = allocator, .image = image, .bpb = bpb };
}

fn patternByte(i: usize) u8 {
    return 'a' + @as(u8, @intCast(i % 26));
}

fn fillPattern(buf: []u8) void {
    for (buf, 0..) |*b, i| b.* = patternByte(i);
}

fn readAll(allocator: std.mem.Allocator, bpb: fat.BPB, path: []const u8) ![]u8 {
    const size = fat.fat_size(.Master, bpb, 0, path);
    const buf = try allocator.alloc(u8, size);
    errdefer allocator.free(buf);
    const n = fat.read_file_bounded(.Master, bpb, 0, path, buf.ptr, size);
    try std.testing.expectEqual(@as(i32, @intCast(size)), n);
    return buf;
}

fn usedClusters(bpb: fat.BPB) u32 {
    const total: u32 = if (bpb.total_sectors_16 == 0) bpb.total_sectors_32 else bpb.total_sectors_16;
    const clusters = (total - bpb.first_data_sector) / bpb.sectors_per_cluster;
    var used: u32 = 0;
    var c: u32 = 2;
    while (c < clusters + 2) : (c += 1) {
        // The FAT32 root directory cluster is metadata, not file data.
        if (bpb.fat_type == .FAT32 and c == bpb.root_cluster) continue;
        if (fat.get_fat_entry(.Master, bpb, c) != 0) used += 1;
    }
    return used;
}

fn clusterBytes(bpb: fat.BPB) u32 {
    return @as(u32, bpb.sectors_per_cluster) * 512;
}

fn testBpbDetection(kind: Kind, expected: fat.FatType) !void {
    var fs = try setup(std.testing.allocator, kind);
    defer fs.deinit();
    try std.testing.expectEqual(expected, fs.bpb.fat_type);
}

test "FAT12 volume is detected" {
    try testBpbDetection(.fat12, .FAT12);
}

test "FAT16 volume is detected" {
    try testBpbDetection(.fat16, .FAT16);
}

test "FAT32 volume is detected" {
    try testBpbDetection(.fat32, .FAT32);
}

fn testMultiClusterRoundTrip(kind: Kind) !void {
    const allocator = std.testing.allocator;
    var fs = try setup(allocator, kind);
    defer fs.deinit();

    const data = try allocator.alloc(u8, 3000);
    defer allocator.free(data);
    fillPattern(data);
    try std.testing.expect(fat.write_file(.Master, fs.bpb, 0, "DATA.BIN", data));

    const back = try readAll(allocator, fs.bpb, "DATA.BIN");
    defer allocator.free(back);
    try std.testing.expectEqualSlices(u8, data, back);
}

test "FAT12 file spanning several clusters round-trips" {
    try testMultiClusterRoundTrip(.fat12);
}

test "FAT16 file spanning several clusters round-trips" {
    try testMultiClusterRoundTrip(.fat16);
}

test "FAT32 file spanning several clusters round-trips" {
    try testMultiClusterRoundTrip(.fat32);
}

fn testLongNameRoundTrip(kind: Kind) !void {
    const allocator = std.testing.allocator;
    var fs = try setup(allocator, kind);
    defer fs.deinit();

    const name = "Long Document Name.txt";
    try std.testing.expect(fat.write_file(.Master, fs.bpb, 0, name, "hello long name"));
    const back = try readAll(allocator, fs.bpb, name);
    defer allocator.free(back);
    try std.testing.expectEqualStrings("hello long name", back);
}

test "FAT12 long file name is stored through LFN entries" {
    try testLongNameRoundTrip(.fat12);
}

test "FAT16 long file name is stored through LFN entries" {
    try testLongNameRoundTrip(.fat16);
}

test "FAT32 long file name is stored through LFN entries" {
    try testLongNameRoundTrip(.fat32);
}

fn testOverwriteFreesClusters(kind: Kind) !void {
    var fs = try setup(std.testing.allocator, kind);
    defer fs.deinit();

    var data: [3000]u8 = undefined;
    fillPattern(&data);
    try std.testing.expect(fat.write_file(.Master, fs.bpb, 0, "DATA.BIN", &data));
    const cluster_size = clusterBytes(fs.bpb);
    try std.testing.expectEqual(@as(u32, (3000 + cluster_size - 1) / cluster_size), usedClusters(fs.bpb));

    try std.testing.expect(fat.write_file(.Master, fs.bpb, 0, "DATA.BIN", "small"));
    try std.testing.expectEqual(@as(u32, 1), usedClusters(fs.bpb));
}

test "FAT12 overwrite with shorter data frees the old chain" {
    try testOverwriteFreesClusters(.fat12);
}

test "FAT16 overwrite with shorter data frees the old chain" {
    try testOverwriteFreesClusters(.fat16);
}

test "FAT32 overwrite with shorter data frees the old chain" {
    try testOverwriteFreesClusters(.fat32);
}

fn testFatCopiesMatch(kind: Kind) !void {
    var fs = try setup(std.testing.allocator, kind);
    defer fs.deinit();

    var data: [3000]u8 = undefined;
    fillPattern(&data);
    try std.testing.expect(fat.write_file(.Master, fs.bpb, 0, "DATA.BIN", &data));

    const first = fs.bpb.first_fat_sector;
    const spf = if (fs.bpb.sectors_per_fat == 0) fs.bpb.sectors_per_fat32 else fs.bpb.sectors_per_fat;
    var i: u32 = 0;
    while (i < spf) : (i += 1) {
        const primary = fs.image[(first + i) * 512 ..][0..512];
        const secondary = fs.image[(first + spf + i) * 512 ..][0..512];
        try std.testing.expectEqualSlices(u8, primary, secondary);
    }
}

test "FAT12 writes keep the second FAT copy identical" {
    try testFatCopiesMatch(.fat12);
}

test "FAT16 writes keep the second FAT copy identical" {
    try testFatCopiesMatch(.fat16);
}

test "FAT32 writes keep the second FAT copy identical" {
    try testFatCopiesMatch(.fat32);
}

fn testLseekFromChainStart(kind: Kind) !void {
    const allocator = std.testing.allocator;
    var fs = try setup(allocator, kind);
    defer fs.deinit();

    var data: [3000]u8 = undefined;
    fillPattern(&data);
    try std.testing.expect(fat.write_file(.Master, fs.bpb, 0, "DATA.BIN", &data));

    var handle = fat.fat_open(.Master, fs.bpb, 0, "DATA.BIN") orelse return error.OpenFailed;
    try std.testing.expectEqual(@as(i64, 2500), fat.fat_lseek(&handle, 2500, 0));
    try std.testing.expectEqual(@as(i64, 1600), fat.fat_lseek(&handle, 1600, 0));

    var out: [10]u8 = undefined;
    try std.testing.expectEqual(@as(i32, 10), fat.fat_gets(&handle, &out, out.len));
    try std.testing.expectEqualSlices(u8, data[1600..1610], &out);
}

test "FAT12 lseek twice positions from the start of the chain" {
    try testLseekFromChainStart(.fat12);
}

test "FAT16 lseek twice positions from the start of the chain" {
    try testLseekFromChainStart(.fat16);
}

test "FAT32 lseek twice positions from the start of the chain" {
    try testLseekFromChainStart(.fat32);
}

fn testGetsCrossesSector(kind: Kind) !void {
    const allocator = std.testing.allocator;
    var fs = try setup(allocator, kind);
    defer fs.deinit();

    var data: [604]u8 = undefined;
    @memset(data[0..599], 'a');
    data[599] = '\n';
    @memcpy(data[600..], "tail");
    try std.testing.expect(fat.write_file(.Master, fs.bpb, 0, "LINES.TXT", &data));

    var handle = fat.fat_open(.Master, fs.bpb, 0, "LINES.TXT") orelse return error.OpenFailed;
    var out: [1000]u8 = undefined;
    const n = fat.fat_gets(&handle, &out, out.len);
    try std.testing.expectEqual(@as(i32, 600), n);
    try std.testing.expectEqualSlices(u8, data[0..600], out[0..600]);
}

test "FAT12 fat_gets returns a full line across a sector boundary" {
    try testGetsCrossesSector(.fat12);
}

test "FAT16 fat_gets returns a full line across a sector boundary" {
    try testGetsCrossesSector(.fat16);
}

test "FAT32 fat_gets returns a full line across a sector boundary" {
    try testGetsCrossesSector(.fat32);
}

fn testPutsKeepsNeighbours(kind: Kind) !void {
    const allocator = std.testing.allocator;
    var fs = try setup(allocator, kind);
    defer fs.deinit();

    var data: [1000]u8 = undefined;
    @memset(&data, 'x');
    try std.testing.expect(fat.write_file(.Master, fs.bpb, 0, "MID.TXT", &data));

    var handle = fat.fat_open(.Master, fs.bpb, 0, "MID.TXT") orelse return error.OpenFailed;
    try std.testing.expectEqual(@as(i64, 100), fat.fat_lseek(&handle, 100, 0));
    try std.testing.expectEqual(@as(i32, 5), fat.fat_puts(&handle, "HELLO", 5));

    @memcpy(data[100..105], "HELLO");
    const back = try readAll(allocator, fs.bpb, "MID.TXT");
    defer allocator.free(back);
    try std.testing.expectEqualSlices(u8, &data, back);
}

test "FAT12 mid-file puts leaves neighbouring bytes intact" {
    try testPutsKeepsNeighbours(.fat12);
}

test "FAT16 mid-file puts leaves neighbouring bytes intact" {
    try testPutsKeepsNeighbours(.fat16);
}

test "FAT32 mid-file puts leaves neighbouring bytes intact" {
    try testPutsKeepsNeighbours(.fat32);
}

fn testCopyDirectorySpansClusters(kind: Kind) !void {
    const allocator = std.testing.allocator;
    var fs = try setup(allocator, kind);
    defer fs.deinit();

    try std.testing.expect(fat.create_directory(.Master, fs.bpb, 0, "SRC"));
    var name_buf: [16]u8 = undefined;
    var i: u32 = 0;
    while (i < 80) : (i += 1) {
        const path = try std.fmt.bufPrint(&name_buf, "SRC/F{d:0>2}.TXT", .{i});
        try std.testing.expect(fat.write_file(.Master, fs.bpb, 0, path, path["SRC/".len..]));
    }

    try std.testing.expect(fat.copy_directory(.Master, fs.bpb, 0, "SRC", "DST"));

    i = 0;
    while (i < 80) : (i += 1) {
        const name = try std.fmt.bufPrint(&name_buf, "DST/F{d:0>2}.TXT", .{i});
        const back = try readAll(allocator, fs.bpb, name);
        defer allocator.free(back);
        try std.testing.expectEqualStrings(name["DST/".len..], back);
    }
}

test "FAT12 copy_directory copies entries from a multi-cluster directory" {
    try testCopyDirectorySpansClusters(.fat12);
}

test "FAT16 copy_directory copies entries from a multi-cluster directory" {
    try testCopyDirectorySpansClusters(.fat16);
}

test "FAT32 copy_directory copies entries from a multi-cluster directory" {
    try testCopyDirectorySpansClusters(.fat32);
}

test "FAT12 entries use the standard packed layout, including a sector-boundary straddle" {
    var fs = try setup(std.testing.allocator, .fat12);
    defer fs.deinit();
    const fat_base = @as(usize, fs.bpb.first_fat_sector) * 512;

    // Cluster 2 is even: its FAT byte offset is 3, and bits 8-11 sit in the low nibble of byte 4.
    fat.set_fat_entry(.Master, fs.bpb, 2, 0x123);
    try std.testing.expectEqual(@as(u8, 0x23), fs.image[fat_base + 3]);
    try std.testing.expectEqual(@as(u8, 0x01), fs.image[fat_base + 4] & 0x0F);
    try std.testing.expectEqual(@as(u32, 0x123), fat.get_fat_entry(.Master, fs.bpb, 2));

    // Cluster 341 is odd and starts at FAT byte 511, so its high byte is the first byte of the next sector.
    fat.set_fat_entry(.Master, fs.bpb, 341, 0xABC);
    try std.testing.expectEqual(@as(u8, 0xC0), fs.image[fat_base + 511] & 0xF0);
    try std.testing.expectEqual(@as(u8, 0xAB), fs.image[fat_base + 512]);
    try std.testing.expectEqual(@as(u32, 0xABC), fat.get_fat_entry(.Master, fs.bpb, 341));
}

const all_kinds = [_]Kind{ .fat12, .fat16, .fat32 };

fn entryCluster(entry: fat.DirEntry) u32 {
    return @as(u32, entry.first_cluster_low) | (@as(u32, entry.first_cluster_high) << 16);
}

fn expectFileText(allocator: std.mem.Allocator, bpb: fat.BPB, path: []const u8, expected: []const u8) !void {
    const back = try readAll(allocator, bpb, path);
    defer allocator.free(back);
    try std.testing.expectEqualSlices(u8, expected, back);
}

fn testAppendGrowsChain(kind: Kind) !void {
    const allocator = std.testing.allocator;
    var fs = try setup(allocator, kind);
    defer fs.deinit();

    try std.testing.expect(fat.write_file(.Master, fs.bpb, 0, "LOG.TXT", "head:"));
    var big: [1400]u8 = undefined;
    fillPattern(&big);
    try std.testing.expect(fat.append_to_file(.Master, fs.bpb, 0, "LOG.TXT", &big));

    const back = try readAll(allocator, fs.bpb, "LOG.TXT");
    defer allocator.free(back);
    try std.testing.expectEqual(@as(usize, 5 + big.len), back.len);
    try std.testing.expectEqualStrings("head:", back[0..5]);
    try std.testing.expectEqualSlices(u8, &big, back[5..]);

    // Appending to a missing file creates it.
    try std.testing.expect(fat.append_to_file(.Master, fs.bpb, 0, "NEW.TXT", "abc"));
    try expectFileText(allocator, fs.bpb, "NEW.TXT", "abc");
}

test "append grows a file across cluster boundaries on every FAT type" {
    for (all_kinds) |kind| try testAppendGrowsChain(kind);
}

fn testTellAndForward(kind: Kind) !void {
    const allocator = std.testing.allocator;
    var fs = try setup(allocator, kind);
    defer fs.deinit();

    var data: [1300]u8 = undefined;
    fillPattern(&data);
    try std.testing.expect(fat.write_file(.Master, fs.bpb, 0, "SEEK.BIN", &data));

    var h = fat.fat_open(.Master, fs.bpb, 0, "SEEK.BIN") orelse return error.OpenFailed;
    try std.testing.expectEqual(@as(u32, 0), fat.fat_tell(&h));
    try std.testing.expectEqual(@as(i32, 100), fat.fat_forward(&h, 100));
    try std.testing.expectEqual(@as(u32, 100), fat.fat_tell(&h));
    try std.testing.expectEqual(@as(i32, -1), fat.fat_forward(&h, 5000));
    try std.testing.expectEqual(@as(u32, 100), fat.fat_tell(&h));

    try std.testing.expectEqual(@as(i64, 1300), fat.fat_lseek(&h, 0, 2));
    try std.testing.expectEqual(@as(i64, 1250), fat.fat_lseek(&h, -50, 2));
    try std.testing.expectEqual(@as(i64, 1200), fat.fat_lseek(&h, -50, 1));
    try std.testing.expectEqual(@as(i64, -1), fat.fat_lseek(&h, 10, 7));
    try std.testing.expectEqual(@as(i64, 1300), fat.fat_lseek(&h, 99999, 0));
}

test "tell, forward and lseek origins work on every FAT type" {
    for (all_kinds) |kind| try testTellAndForward(kind);
}

fn testTruncate(kind: Kind) !void {
    const allocator = std.testing.allocator;
    var fs = try setup(allocator, kind);
    defer fs.deinit();

    var data: [3000]u8 = undefined;
    fillPattern(&data);
    try std.testing.expect(fat.write_file(.Master, fs.bpb, 0, "T.BIN", &data));

    var h = fat.fat_open(.Master, fs.bpb, 0, "T.BIN") orelse return error.OpenFailed;
    try std.testing.expectEqual(@as(i32, 0), fat.fat_truncate(&h, 600));
    try std.testing.expectEqual(@as(u32, 600), h.size);
    try std.testing.expectEqual(@as(u32, 600), fat.fat_size(.Master, fs.bpb, 0, "T.BIN"));
    const trunc_cs = clusterBytes(fs.bpb);
    try std.testing.expectEqual(@as(u32, (600 + trunc_cs - 1) / trunc_cs), usedClusters(fs.bpb));
    try expectFileText(allocator, fs.bpb, "T.BIN", data[0..600]);
    // Growing through truncate is a no-op.
    try std.testing.expectEqual(@as(i32, 0), fat.fat_truncate(&h, 1000));
    try std.testing.expectEqual(@as(u32, 600), h.size);
}

test "truncate shrinks the file and frees clusters on every FAT type" {
    for (all_kinds) |kind| try testTruncate(kind);
}

fn testExpand(kind: Kind) !void {
    const allocator = std.testing.allocator;
    var fs = try setup(allocator, kind);
    defer fs.deinit();

    try std.testing.expect(fat.write_file(.Master, fs.bpb, 0, "E.BIN", "abc"));
    var h = fat.fat_open(.Master, fs.bpb, 0, "E.BIN") orelse return error.OpenFailed;
    try std.testing.expectEqual(@as(i32, 0), fat.fat_expand(&h, 2000));
    try std.testing.expectEqual(@as(u32, 2000), h.size);
    try std.testing.expectEqual(@as(u32, 2000), fat.fat_size(.Master, fs.bpb, 0, "E.BIN"));

    try std.testing.expectEqual(@as(i64, 1990), fat.fat_lseek(&h, 1990, 0));
    try std.testing.expectEqual(@as(i32, 10), fat.fat_puts(&h, "0123456789", 10));
    const back = try readAll(allocator, fs.bpb, "E.BIN");
    defer allocator.free(back);
    try std.testing.expectEqual(@as(usize, 2000), back.len);
    try std.testing.expectEqualStrings("0123456789", back[1990..2000]);

    // No growth when the requested length is not larger.
    try std.testing.expectEqual(@as(i32, 0), fat.fat_expand(&h, 10));
    try std.testing.expectEqual(@as(u32, 2000), h.size);
}

test "expand allocates clusters and updates the size on every FAT type" {
    for (all_kinds) |kind| try testExpand(kind);
}

fn testPutc(kind: Kind) !void {
    const allocator = std.testing.allocator;
    var fs = try setup(allocator, kind);
    defer fs.deinit();

    try std.testing.expect(fat.write_file(.Master, fs.bpb, 0, "P.TXT", "abc"));
    var h = fat.fat_open(.Master, fs.bpb, 0, "P.TXT") orelse return error.OpenFailed;
    _ = fat.fat_lseek(&h, 1, 0);
    try std.testing.expectEqual(@as(i32, 1), fat.fat_putc(&h, 'X'));
    try std.testing.expectEqual(@as(i32, 1), fat.fat_putc(&h, 'Y'));
    try expectFileText(allocator, fs.bpb, "P.TXT", "aXY");
}

test "putc overwrites in place on every FAT type" {
    for (all_kinds) |kind| try testPutc(kind);
}

fn testReadBounded(kind: Kind) !void {
    var fs = try setup(std.testing.allocator, kind);
    defer fs.deinit();

    var data: [1000]u8 = undefined;
    fillPattern(&data);
    try std.testing.expect(fat.write_file(.Master, fs.bpb, 0, "B.BIN", &data));

    var out: [700]u8 = undefined;
    const n = fat.read_file_bounded(.Master, fs.bpb, 0, "B.BIN", &out, out.len);
    try std.testing.expectEqual(@as(i32, 700), n);
    try std.testing.expectEqualSlices(u8, data[0..700], &out);
}

test "bounded reads stop at the caller's buffer size on every FAT type" {
    for (all_kinds) |kind| try testReadBounded(kind);
}

fn testEmptyFile(kind: Kind) !void {
    const allocator = std.testing.allocator;
    var fs = try setup(allocator, kind);
    defer fs.deinit();

    try std.testing.expect(fat.write_file(.Master, fs.bpb, 0, "EMPTY.TXT", ""));
    try std.testing.expectEqual(@as(u32, 0), fat.fat_size(.Master, fs.bpb, 0, "EMPTY.TXT"));
    var out: [4]u8 = undefined;
    try std.testing.expectEqual(@as(i32, 0), fat.read_file(.Master, fs.bpb, 0, "EMPTY.TXT", &out));

    var h = fat.fat_open(.Master, fs.bpb, 0, "EMPTY.TXT") orelse return error.OpenFailed;
    try std.testing.expectEqual(@as(i32, -1), fat.fat_gets(&h, &out, out.len));

    try std.testing.expect(fat.write_file(.Master, fs.bpb, 0, "EMPTY.TXT", "now content"));
    try expectFileText(allocator, fs.bpb, "EMPTY.TXT", "now content");
}

test "empty files round-trip on every FAT type" {
    for (all_kinds) |kind| try testEmptyFile(kind);
}

fn testErrors(kind: Kind) !void {
    var fs = try setup(std.testing.allocator, kind);
    defer fs.deinit();

    try std.testing.expect(fat.fat_open(.Master, fs.bpb, 0, "NOPE.TXT") == null);
    var out: [8]u8 = undefined;
    try std.testing.expectEqual(@as(i32, -1), fat.read_file(.Master, fs.bpb, 0, "NOPE.TXT", &out));
    try std.testing.expect(!fat.write_file(.Master, fs.bpb, 0, "NO_DIR/X.TXT", "x"));

    try std.testing.expect(fat.create_directory(.Master, fs.bpb, 0, "DIR"));
    try std.testing.expect(fat.fat_open(.Master, fs.bpb, 0, "DIR") == null);
}

test "missing paths and directories-as-files fail on every FAT type" {
    for (all_kinds) |kind| try testErrors(kind);
}

fn testOverwriteLonger(kind: Kind) !void {
    var fs = try setup(std.testing.allocator, kind);
    defer fs.deinit();

    var small: [100]u8 = undefined;
    fillPattern(&small);
    try std.testing.expect(fat.write_file(.Master, fs.bpb, 0, "O.BIN", &small));

    var big: [3000]u8 = undefined;
    fillPattern(&big);
    try std.testing.expect(fat.write_file(.Master, fs.bpb, 0, "O.BIN", &big));
    try expectFileText(std.testing.allocator, fs.bpb, "O.BIN", &big);
    const overwrite_cs = clusterBytes(fs.bpb);
    try std.testing.expectEqual(@as(u32, (3000 + overwrite_cs - 1) / overwrite_cs), usedClusters(fs.bpb));
}

test "overwriting with longer data grows the chain on every FAT type" {
    for (all_kinds) |kind| try testOverwriteLonger(kind);
}

fn testLfnBoundaries(kind: Kind) !void {
    const allocator = std.testing.allocator;
    var fs = try setup(allocator, kind);
    defer fs.deinit();

    const names = [_][]const u8{
        "exactly8.3",
        "thirteen.long",
        "fourteen_chars.txt",
        "name with spaces and.dots.txt",
    };
    for (names) |name| {
        try std.testing.expect(fat.write_file(.Master, fs.bpb, 0, name, name));
        try expectFileText(allocator, fs.bpb, name, name);
    }
}

test "long names around the 13-byte LFN boundary round-trip on every FAT type" {
    for (all_kinds) |kind| try testLfnBoundaries(kind);
}

fn testNestedPaths(kind: Kind) !void {
    const allocator = std.testing.allocator;
    var fs = try setup(allocator, kind);
    defer fs.deinit();

    try std.testing.expect(fat.create_directory(.Master, fs.bpb, 0, "SUB"));
    try std.testing.expect(fat.write_file(.Master, fs.bpb, 0, "SUB/IN.TXT", "nested"));
    try expectFileText(allocator, fs.bpb, "SUB/IN.TXT", "nested");
    try expectFileText(allocator, fs.bpb, "/SUB/IN.TXT", "nested");

    const res = fat.resolve_path(.Master, fs.bpb, 0, "SUB/IN.TXT").?;
    try std.testing.expectEqualStrings("IN.TXT", res.file_name);
    const dir_res = fat.resolve_path(.Master, fs.bpb, 0, "SUB/").?;
    try std.testing.expectEqualStrings(".", dir_res.file_name);

    const up = fat.resolve_path(.Master, fs.bpb, 0, "SUB/../SUB/IN.TXT").?;
    try std.testing.expectEqualStrings("IN.TXT", up.file_name);
}

test "nested paths and .. resolution work on every FAT type" {
    for (all_kinds) |kind| try testNestedPaths(kind);
}

fn testDirectoryLifecycle(kind: Kind) !void {
    var fs = try setup(std.testing.allocator, kind);
    defer fs.deinit();

    try std.testing.expect(fat.create_directory(.Master, fs.bpb, 0, "DIR"));
    const dir_entry = fat.find_entry(.Master, fs.bpb, 0, "DIR").?;
    const dir_cluster = entryCluster(dir_entry);
    try std.testing.expect((dir_entry.attr & 0x10) != 0);
    try std.testing.expect(fat.is_directory_empty(.Master, fs.bpb, dir_cluster));

    try std.testing.expect(fat.create_directory(.Master, fs.bpb, 0, "DIR/SUB"));
    try std.testing.expect(!fat.is_directory_empty(.Master, fs.bpb, dir_cluster));
    try std.testing.expect(!fat.delete_directory(.Master, fs.bpb, 0, "DIR", false));
    try std.testing.expect(fat.delete_directory(.Master, fs.bpb, 0, "DIR", true));
    try std.testing.expect(fat.find_entry(.Master, fs.bpb, 0, "DIR") == null);
}

test "directory create, emptiness check and recursive delete work on every FAT type" {
    for (all_kinds) |kind| try testDirectoryLifecycle(kind);
}

fn testDeleteAllInDirectory(kind: Kind) !void {
    var fs = try setup(std.testing.allocator, kind);
    defer fs.deinit();

    try std.testing.expect(fat.create_directory(.Master, fs.bpb, 0, "TRASH"));
    const trash = entryCluster(fat.find_entry(.Master, fs.bpb, 0, "TRASH").?);
    try std.testing.expect(fat.write_file(.Master, fs.bpb, 0, "TRASH/A.TXT", "a"));
    try std.testing.expect(fat.write_file(.Master, fs.bpb, 0, "TRASH/B.TXT", "bb"));
    try std.testing.expect(fat.create_directory(.Master, fs.bpb, 0, "TRASH/SUB"));
    try std.testing.expect(fat.write_file(.Master, fs.bpb, 0, "TRASH/SUB/C.TXT", "ccc"));

    fat.delete_all_in_directory(.Master, fs.bpb, trash, true, true, "");
    try std.testing.expect(fat.is_directory_empty(.Master, fs.bpb, trash));
}

test "delete_all_in_directory clears files and subdirectories on every FAT type" {
    for (all_kinds) |kind| try testDeleteAllInDirectory(kind);
}

fn testFindEntry(kind: Kind) !void {
    var fs = try setup(std.testing.allocator, kind);
    defer fs.deinit();

    try std.testing.expect(fat.write_file(.Master, fs.bpb, 0, "MIXED.TXT", "short"));
    try std.testing.expect(fat.find_entry(.Master, fs.bpb, 0, "mixed.txt") != null);
    try std.testing.expect(fat.find_entry_literal(.Master, fs.bpb, 0, "mixed.txt") != null);
    try std.testing.expect(fat.find_entry_location(.Master, fs.bpb, 0, "mixed.txt") != null);

    try std.testing.expect(fat.write_file(.Master, fs.bpb, 0, "A Long Name.txt", "long"));
    try std.testing.expect(fat.find_entry(.Master, fs.bpb, 0, "A Long Name.txt") != null);
    try std.testing.expect(fat.find_entry_literal(.Master, fs.bpb, 0, "A Long Name.txt") != null);
    try std.testing.expect(fat.find_entry_location_literal(.Master, fs.bpb, 0, "A Long Name.txt") != null);
    try std.testing.expect(fat.find_entry(.Master, fs.bpb, 0, "MISSING.TXT") == null);
}

test "entry lookup handles short and long names on every FAT type" {
    for (all_kinds) |kind| try testFindEntry(kind);
}

fn testRename(kind: Kind) !void {
    const allocator = std.testing.allocator;
    var fs = try setup(allocator, kind);
    defer fs.deinit();

    try std.testing.expect(fat.write_file(.Master, fs.bpb, 0, "OLD.TXT", "renamed"));
    try std.testing.expect(fat.rename_file(.Master, fs.bpb, 0, "OLD.TXT", "NEW.TXT"));
    try std.testing.expect(fat.find_entry(.Master, fs.bpb, 0, "OLD.TXT") == null);
    try expectFileText(allocator, fs.bpb, "NEW.TXT", "renamed");

    try std.testing.expect(fat.write_file(.Master, fs.bpb, 0, "OTHER.TXT", "x"));
    try std.testing.expect(!fat.rename_file(.Master, fs.bpb, 0, "NEW.TXT", "OTHER.TXT"));

    try std.testing.expect(fat.create_directory(.Master, fs.bpb, 0, "MOVE"));
    try std.testing.expect(fat.rename_file(.Master, fs.bpb, 0, "NEW.TXT", "MOVE/NEW.TXT"));
    try expectFileText(allocator, fs.bpb, "MOVE/NEW.TXT", "renamed");
}

test "rename handles new names, collisions and moves on every FAT type" {
    for (all_kinds) |kind| try testRename(kind);
}

fn testAttrib(kind: Kind) !void {
    var fs = try setup(std.testing.allocator, kind);
    defer fs.deinit();

    try std.testing.expect(fat.write_file(.Master, fs.bpb, 0, "A.TXT", "x"));
    try std.testing.expect(fat.set_file_attrib(.Master, fs.bpb, 0, "A.TXT", true, true, true, true));
    const entry = fat.find_entry(.Master, fs.bpb, 0, "A.TXT").?;
    try std.testing.expectEqual(@as(u8, 0x27), entry.attr & 0x27);

    // System files are protected from delete_file.
    try std.testing.expect(!fat.delete_file(.Master, fs.bpb, 0, "A.TXT"));
    try std.testing.expect(fat.set_file_attrib(.Master, fs.bpb, 0, "A.TXT", false, false, false, false));
    try std.testing.expect(fat.delete_file(.Master, fs.bpb, 0, "A.TXT"));
}

test "attribute changes are visible and honoured on every FAT type" {
    for (all_kinds) |kind| try testAttrib(kind);
}

fn testClusterHelpers(kind: Kind) !void {
    var fs = try setup(std.testing.allocator, kind);
    defer fs.deinit();

    var data: [3000]u8 = undefined;
    fillPattern(&data);
    try std.testing.expect(fat.write_file(.Master, fs.bpb, 0, "C.BIN", &data));

    const start = entryCluster(fat.find_entry(.Master, fs.bpb, 0, "C.BIN").?);
    const free = fat.find_free_cluster(.Master, fs.bpb).?;
    try std.testing.expectEqual(@as(u32, 0), fat.get_fat_entry(.Master, fs.bpb, free));
    const helpers_cs = clusterBytes(fs.bpb);
    try std.testing.expectEqual(@as(u32, (3000 + helpers_cs - 1) / helpers_cs), usedClusters(fs.bpb));

    fat.free_cluster_chain(.Master, fs.bpb, start);
    try std.testing.expectEqual(@as(u32, 0), usedClusters(fs.bpb));
    try std.testing.expectEqual(@as(u32, 0), fat.get_fat_entry(.Master, fs.bpb, start));
}

test "cluster allocation helpers work on every FAT type" {
    for (all_kinds) |kind| try testClusterHelpers(kind);
}

fn testCopyFile(kind: Kind) !void {
    const allocator = std.testing.allocator;
    var fs = try setup(allocator, kind);
    defer fs.deinit();

    try std.testing.expect(fat.write_file(.Master, fs.bpb, 0, "SRC.TXT", "copy me"));
    try std.testing.expect(fat.copy_file(.Master, fs.bpb, 0, "SRC.TXT", "DST.TXT"));
    try expectFileText(allocator, fs.bpb, "DST.TXT", "copy me");

    try std.testing.expect(fat.create_directory(.Master, fs.bpb, 0, "COPYDIR"));
    try std.testing.expect(fat.copy_file(.Master, fs.bpb, 0, "SRC.TXT", "COPYDIR/DST.TXT"));
    try expectFileText(allocator, fs.bpb, "COPYDIR/DST.TXT", "copy me");
}

test "copy_file copies content within and across directories on every FAT type" {
    for (all_kinds) |kind| try testCopyFile(kind);
}

fn testStream(kind: Kind) !void {
    var fs = try setup(std.testing.allocator, kind);
    defer fs.deinit();

    try std.testing.expect(fat.write_file(.Master, fs.bpb, 0, "S.TXT", "stream me"));
    try std.testing.expect(fat.stream_to_console(.Master, fs.bpb, 0, "S.TXT"));
    try std.testing.expect(!fat.stream_to_console(.Master, fs.bpb, 0, "NOPE.TXT"));
}

test "stream_to_console reports found and missing files on every FAT type" {
    for (all_kinds) |kind| try testStream(kind);
}

fn testListDirectory(kind: Kind) !void {
    var fs = try setup(std.testing.allocator, kind);
    defer fs.deinit();

    try std.testing.expect(fat.write_file(.Master, fs.bpb, 0, "ONE.TXT", "1"));
    try std.testing.expect(fat.write_file(.Master, fs.bpb, 0, "TWO.TXT", "22"));
    try std.testing.expect(fat.create_directory(.Master, fs.bpb, 0, "THREE"));
    fat.list_directory(.Master, fs.bpb, 0, false);
    fat.list_directory(.Master, fs.bpb, 0, true);
}

test "list_directory walks a populated directory on every FAT type" {
    for (all_kinds) |kind| try testListDirectory(kind);
}

test "get_name_from_raw rebuilds 8.3 names and applies case bits" {
    var entry: [32]u8 = @splat(0);
    @memcpy(entry[0..8], "README  ");
    @memcpy(entry[8..11], "TXT");
    const plain = fat.get_name_from_raw(&entry);
    try std.testing.expectEqualStrings("README.TXT", plain.buf[0..plain.len]);

    entry[12] = 0x18; // lowercase base name and extension
    const lower = fat.get_name_from_raw(&entry);
    try std.testing.expectEqualStrings("readme.txt", lower.buf[0..lower.len]);

    var no_ext: [32]u8 = @splat(0);
    @memcpy(no_ext[0..8], "NOEXT   ");
    @memcpy(no_ext[8..11], "   ");
    const no_ext_name = fat.get_name_from_raw(&no_ext);
    try std.testing.expectEqualStrings("NOEXT", no_ext_name.buf[0..no_ext_name.len]);
}

var progress_seen: u32 = 0;
var progress_total: u32 = 0;

fn progressCb(done: u32, total: u32) void {
    progress_seen = done;
    progress_total = total;
}

test "format reports progress and fat_sync succeeds" {
    var fs = try setup(std.testing.allocator, .fat12);
    defer fs.deinit();

    progress_seen = 0;
    progress_total = 0;
    try std.testing.expect(fat.format(.Master, fs.bpb, progressCb));
    try std.testing.expect(progress_total > 0);
    try std.testing.expectEqual(progress_total, progress_seen);

    try std.testing.expectEqual(@as(i32, 0), fat.fat_sync(.Master, fs.bpb));
}

test "format rejects an unknown FAT type" {
    var fs = try setup(std.testing.allocator, .fat12);
    defer fs.deinit();
    var bpb = fs.bpb;
    bpb.fat_type = .None;
    try std.testing.expect(!fat.format(.Master, bpb, null));
}

fn testAppendEdges(kind: Kind) !void {
    const allocator = std.testing.allocator;
    var fs = try setup(allocator, kind);
    defer fs.deinit();

    const cs = clusterBytes(fs.bpb);

    // Appending at an exact cluster boundary starts a new cluster.
    const head = try allocator.alloc(u8, cs);
    defer allocator.free(head);
    fillPattern(head);
    try std.testing.expect(fat.write_file(.Master, fs.bpb, 0, "BOUND.BIN", head));
    try std.testing.expect(fat.append_to_file(.Master, fs.bpb, 0, "BOUND.BIN", "tail"));
    const bound = try readAll(allocator, fs.bpb, "BOUND.BIN");
    defer allocator.free(bound);
    try std.testing.expectEqual(@as(usize, cs + 4), bound.len);
    try std.testing.expectEqualSlices(u8, head, bound[0..cs]);
    try std.testing.expectEqualStrings("tail", bound[cs..]);

    // Appending to an empty file allocates its first cluster.
    try std.testing.expect(fat.write_file(.Master, fs.bpb, 0, "EMPTY.BIN", ""));
    try std.testing.expect(fat.append_to_file(.Master, fs.bpb, 0, "EMPTY.BIN", "x"));
    try expectFileText(allocator, fs.bpb, "EMPTY.BIN", "x");

    // Appending into a missing directory fails through write_file.
    try std.testing.expect(!fat.append_to_file(.Master, fs.bpb, 0, "NO_DIR/X.TXT", "x"));
}

test "append handles cluster boundaries, empty files and missing directories" {
    for (all_kinds) |kind| try testAppendEdges(kind);
}

fn testDotEntries(kind: Kind) !void {
    var fs = try setup(std.testing.allocator, kind);
    defer fs.deinit();

    const dot = fat.find_entry_literal(.Master, fs.bpb, 0, ".").?;
    try std.testing.expect((dot.attr & 0x10) != 0);
    const dotdot = fat.find_entry_literal(.Master, fs.bpb, 0, "..").?;
    try std.testing.expect((dotdot.attr & 0x10) != 0);

    try std.testing.expect(fat.create_directory(.Master, fs.bpb, 0, "SUB"));
    const sub = entryCluster(fat.find_entry(.Master, fs.bpb, 0, "SUB").?);
    const sub_dot = fat.find_entry_literal(.Master, fs.bpb, sub, ".").?;
    try std.testing.expectEqual(sub, entryCluster(sub_dot));
    const sub_up = fat.find_entry_literal(.Master, fs.bpb, sub, "..").?;
    try std.testing.expect((sub_up.attr & 0x10) != 0);
}

test "dot entries resolve in the root and in subdirectories" {
    for (all_kinds) |kind| try testDotEntries(kind);
}

fn testRenameDirectoryAcrossParents(kind: Kind) !void {
    var fs = try setup(std.testing.allocator, kind);
    defer fs.deinit();

    try std.testing.expect(fat.create_directory(.Master, fs.bpb, 0, "A"));
    try std.testing.expect(fat.create_directory(.Master, fs.bpb, 0, "B"));
    try std.testing.expect(fat.create_directory(.Master, fs.bpb, 0, "A/SUB"));
    try std.testing.expect(fat.write_file(.Master, fs.bpb, 0, "A/SUB/F.TXT", "inner"));

    try std.testing.expect(fat.rename_file(.Master, fs.bpb, 0, "A/SUB", "B/SUB"));
    try std.testing.expect(fat.find_entry(.Master, fs.bpb, 0, "A/SUB") == null);
    try std.testing.expect(fat.find_entry(.Master, fs.bpb, 0, "B/SUB/F.TXT") != null);
    try expectFileText(std.testing.allocator, fs.bpb, "B/SUB/F.TXT", "inner");
}

test "moving a directory to another parent rewrites its .. entry" {
    for (all_kinds) |kind| try testRenameDirectoryAcrossParents(kind);
}
