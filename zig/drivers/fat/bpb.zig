const std = @import("std");
const common = @import("../../commands/common.zig");
const config = @import("../../config.zig");
const ata = @import("../ata.zig");
const cache = @import("cache.zig");

/// BPB cache: drive enum → parsed BPB.
/// Avoids re-reading sector 0 on every file syscall.
var bpb_cache: struct {
    master: ?BPB = null,
    slave: ?BPB = null,
    valid: bool = false,
} = .{};

pub const FatType = enum {
    None,
    FAT12,
    FAT16,
    FAT32,
};

pub const BPB = struct {
    oem_name: [8]u8,
    bytes_per_sector: u16,
    sectors_per_cluster: u8,
    reserved_sectors: u16,
    num_fats: u8,
    root_entries: u16,
    total_sectors_16: u16,
    media_descriptor: u8,
    sectors_per_fat: u16,
    sectors_per_track: u16,
    num_heads: u16,
    hidden_sectors: u32,
    total_sectors_32: u32,

    first_fat_sector: u32,
    first_root_dir_sector: u32,
    first_data_sector: u32,
    root_dir_sectors: u32,
    fat_type: FatType,

    sectors_per_fat32: u32,
    root_cluster: u32,
};

pub fn read_bpb(drive: ata.Drive) ?BPB {
    // Fast path: check cache
    const cached: ?BPB = switch (drive) {
        .Master => bpb_cache.master,
        .Slave => bpb_cache.slave,
    };
    if (cached) |bpb| if (bpb_cache.valid) return bpb else {};

    // Slow path: read sector 0 and parse
    var buffer: [512]u8 = undefined;
    ata.read_sector(drive, 0, &buffer);

    if (buffer[510] != 0x55 or buffer[511] != 0xAA) return null;

    if (config.ENABLE_FAT_DEBUG) {
        common.printZ("DBG read_bpb: bytes_per_sec=");
        common.printNum(@intCast(@as(u16, buffer[11]) | (@as(u16, buffer[12]) << 8)));
        common.printZ(" spc=");
        common.printNum(@intCast(buffer[13]));
        common.printZ(" reserved=");
        common.printNum(@intCast(@as(u16, buffer[14]) | (@as(u16, buffer[15]) << 8)));
        common.printZ(" num_fats=");
        common.printNum(@intCast(buffer[16]));
        common.printZ(" root_ent=");
        common.printNum(@intCast(@as(u16, buffer[17]) | (@as(u16, buffer[18]) << 8)));
        common.printZ(" tot16=");
        common.printNum(@intCast(@as(u16, buffer[19]) | (@as(u16, buffer[20]) << 8)));
        common.printZ(" media=");
        common.printNum(@intCast(buffer[21]));
        common.printZ(" spf=");
        common.printNum(@intCast(@as(u16, buffer[22]) | (@as(u16, buffer[23]) << 8)));
        common.printZ("\n");
    }

    var bpb: BPB = undefined;

    for (0..8) |i| bpb.oem_name[i] = buffer[3 + i];

    bpb.bytes_per_sector = @as(u16, buffer[11]) | (@as(u16, buffer[12]) << 8);
    bpb.sectors_per_cluster = buffer[13];
    bpb.reserved_sectors = @as(u16, buffer[14]) | (@as(u16, buffer[15]) << 8);
    bpb.num_fats = buffer[16];
    bpb.root_entries = @as(u16, buffer[17]) | (@as(u16, buffer[18]) << 8);
    bpb.total_sectors_16 = @as(u16, buffer[19]) | (@as(u16, buffer[20]) << 8);
    bpb.media_descriptor = buffer[21];
    bpb.sectors_per_fat = @as(u16, buffer[22]) | (@as(u16, buffer[23]) << 8);
    bpb.sectors_per_track = @as(u16, buffer[24]) | (@as(u16, buffer[25]) << 8);
    bpb.num_heads = @as(u16, buffer[26]) | (@as(u16, buffer[27]) << 8);
    bpb.hidden_sectors = @as(u32, buffer[28]) | (@as(u32, buffer[29]) << 8) | (@as(u32, buffer[30]) << 16) | (@as(u32, buffer[31]) << 24);
    bpb.total_sectors_32 = @as(u32, buffer[32]) | (@as(u32, buffer[33]) << 8) | (@as(u32, buffer[34]) << 16) | (@as(u32, buffer[35]) << 24);

    if (bpb.bytes_per_sector != 512) return null;

    const is_fat12 = common.std_mem_eql(buffer[0x36..0x3E], "FAT12   ");
    const is_fat16 = common.std_mem_eql(buffer[0x36..0x3E], "FAT16   ");
    const is_fat32 = common.std_mem_eql(buffer[0x52..0x5A], "FAT32   ");

    if (!is_fat12 and !is_fat16 and !is_fat32) return null;

    if (is_fat12 and !config.ENABLE_FAT12) return null;
    if (is_fat16 and !config.ENABLE_FAT16) return null;
    if (is_fat32 and !config.ENABLE_FAT32) return null;

    bpb.sectors_per_fat32 = @as(u32, buffer[36]) | (@as(u32, buffer[37]) << 8) | (@as(u32, buffer[38]) << 16) | (@as(u32, buffer[39]) << 24);
    bpb.root_cluster = @as(u32, buffer[44]) | (@as(u32, buffer[45]) << 8) | (@as(u32, buffer[46]) << 16) | (@as(u32, buffer[47]) << 24);

    const spf = if (bpb.sectors_per_fat == 0) bpb.sectors_per_fat32 else bpb.sectors_per_fat;

    bpb.root_dir_sectors = ((@as(u32, bpb.root_entries) * 32) + (bpb.bytes_per_sector - 1)) / bpb.bytes_per_sector;
    bpb.first_fat_sector = bpb.reserved_sectors;
    bpb.first_root_dir_sector = bpb.first_fat_sector + (bpb.num_fats * spf);
    bpb.first_data_sector = bpb.first_root_dir_sector + bpb.root_dir_sectors;

    const total_sectors = if (bpb.total_sectors_16 == 0) bpb.total_sectors_32 else bpb.total_sectors_16;
    const data_sectors = total_sectors - (bpb.reserved_sectors + (bpb.num_fats * spf) + bpb.root_dir_sectors);
    const total_clusters = data_sectors / bpb.sectors_per_cluster;

    if (bpb.sectors_per_fat == 0) {
        bpb.fat_type = .FAT32;
    } else if (total_clusters < 4085) {
        bpb.fat_type = .FAT12;
    } else {
        bpb.fat_type = .FAT16;
    }

    // Store in cache
    bpb_cache.valid = true;
    switch (drive) {
        .Master => bpb_cache.master = bpb,
        .Slave => bpb_cache.slave = bpb,
    }
    return bpb;
}

/// Name of the on-disk FAT variant when it is compiled out (e.g. "FAT12"),
/// or null when the disk is genuinely unformatted/unknown or supported.
/// Distinguishes "FS disabled in config" from "disk not formatted":
/// read_bpb returns null for both, so error paths call this before blaming format.
pub fn disabled_fs_name(drive: ata.Drive) ?[]const u8 {
    var buffer: [512]u8 = undefined;
    ata.read_sector(drive, 0, &buffer);
    if (buffer[510] != 0x55 or buffer[511] != 0xAA) return null;
    if (common.std_mem_eql(buffer[0x36..0x3E], "FAT12   ")) {
        if (!config.ENABLE_FAT12) return "FAT12";
        return null;
    }
    if (common.std_mem_eql(buffer[0x36..0x3E], "FAT16   ")) {
        if (!config.ENABLE_FAT16) return "FAT16";
        return null;
    }
    if (common.std_mem_eql(buffer[0x52..0x5A], "FAT32   ")) {
        if (!config.ENABLE_FAT32) return "FAT32";
        return null;
    }
    return null;
}

/// Report why read_bpb failed: compiled-out FS vs genuinely unformatted disk.
/// Single choke point so no caller can blame formatting for a config gate.
pub fn report_bpb_error(drive: ata.Drive) void {
    if (disabled_fs_name(drive)) |fs_name| {
        common.printError("Error: ");
        common.printZ(fs_name);
        common.printZ(" support disabled in build config\n");
    } else {
        common.printError("Error: Disk not formatted\n");
    }
}

/// Invalidate the BPB cache for a drive (call after mkfs/reformat).
pub fn invalidate_bpb_cache(drive: ata.Drive) void {
    switch (drive) {
        .Master => bpb_cache.master = null,
        .Slave => bpb_cache.slave = null,
    }
    cache.invalidate_fat_cache();
}

pub const DirEntry = struct {
    name: [8]u8,
    ext: [3]u8,
    attr: u8,
    reserved: u8,
    creation_time_tenth: u8,
    creation_time: u16,
    creation_date: u16,
    last_access_date: u16,
    first_cluster_high: u16,
    write_time: u16,
    write_date: u16,
    first_cluster_low: u16,
    file_size: u32,
};

pub const LfnState = struct {
    buf: [256]u8,
    active: bool,
    checksum: u8,
};

pub fn extract_lfn_part(buf: []const u8, start: usize, count: usize, out: []u8, out_offset: usize) void {
    for (0..count) |j| {
        if (out_offset + j >= out.len) return;
        const char_low = buf[start + j * 2];
        const char_high = buf[start + j * 2 + 1];
        if (char_low == 0 and char_high == 0) {
            out[out_offset + j] = 0;
            return;
        }
        out[out_offset + j] = if (char_high == 0) char_low else '?';
    }
}

test "extract_lfn_part copies UTF-16 low bytes and stops at NUL" {
    const t = std.testing;
    // "Hi", a NUL terminator, then a non-ASCII code unit (U+0441).
    const buf = [_]u8{ 'H', 0, 'i', 0, 0, 0, 'X', 0, 0x41, 0x04 };
    var out: [8]u8 = @splat(0xEE);

    extract_lfn_part(&buf, 0, 5, &out, 0);
    try t.expectEqual(@as(u8, 'H'), out[0]);
    try t.expectEqual(@as(u8, 'i'), out[1]);
    try t.expectEqual(@as(u8, 0), out[2]);
    try t.expectEqual(@as(u8, 0xEE), out[3]);

    extract_lfn_part(&buf, 8, 1, &out, 4);
    try t.expectEqual(@as(u8, '?'), out[4]);
}
