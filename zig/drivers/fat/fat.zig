const std = @import("std");
const ata = @import("../ata.zig");

pub const cache = @import("cache.zig");
pub const bpb_mod = @import("bpb.zig");
pub const dir = @import("dir.zig");
pub const file = @import("file.zig");

pub const FatCacheSize = cache.FatCacheSize;
pub const fat_read_cached_sector = cache.fat_read_cached_sector;

pub const FatType = bpb_mod.FatType;
pub const BPB = bpb_mod.BPB;
pub const read_bpb = bpb_mod.read_bpb;
pub const invalidate_bpb_cache = bpb_mod.invalidate_bpb_cache;
pub const disabled_fs_name = bpb_mod.disabled_fs_name;
pub const report_bpb_error = bpb_mod.report_bpb_error;
pub const DirEntry = bpb_mod.DirEntry;
pub const LfnState = bpb_mod.LfnState;
pub const extract_lfn_part = bpb_mod.extract_lfn_part;
pub const consume_lfn_entry = dir.consume_lfn_entry;

pub const EntryLocation = dir.EntryLocation;
pub const FatName = dir.FatName;
pub const PathResolution = dir.PathResolution;
pub const ResolvedPath = dir.ResolvedPath;
pub const list_directory = dir.list_directory;
pub const resolve_path = dir.resolve_path;
pub const resolve_full_path = dir.resolve_full_path;
pub const find_entry = dir.find_entry;
pub const find_entry_literal = dir.find_entry_literal;
pub const find_entry_location = dir.find_entry_location;
pub const find_entry_location_literal = dir.find_entry_location_literal;
pub const delete_file = dir.delete_file;
pub const delete_directory = dir.delete_directory;
pub const is_directory_empty = dir.is_directory_empty;
pub const delete_all_in_directory = dir.delete_all_in_directory;
pub const copy_file = dir.copy_file;
pub const copy_file_literal = dir.copy_file_literal;
pub const copy_directory = dir.copy_directory;
pub const copy_directory_literal = dir.copy_directory_literal;
pub const create_directory = dir.create_directory;
pub const set_file_attrib = dir.set_file_attrib;
pub const rename_file = dir.rename_file;
pub const get_name_from_raw = dir.get_name_from_raw;
pub const get_fat_entry = dir.get_fat_entry;
pub const set_fat_entry = dir.set_fat_entry;
pub const add_directory_entry = dir.add_directory_entry;
pub const find_free_cluster = dir.find_free_cluster;
pub const free_cluster_chain = dir.free_cluster_chain;

pub const read_file = file.read_file;
pub const read_file_bounded = file.read_file_bounded;
pub const read_file_literal = file.read_file_literal;
pub const stream_to_console = file.stream_to_console;
pub const stream_to_console_literal = file.stream_to_console_literal;
pub const write_file = file.write_file;
pub const append_to_file = file.append_to_file;

pub const FileHandle = file.FileHandle;
pub const fat_open = file.fat_open;
pub const fat_size = file.fat_size;
pub const fat_getcwd = file.fat_getcwd;
pub const fat_getcwd_len = file.fat_getcwd_len;
pub const fat_lseek = file.fat_lseek;
pub const fat_tell = file.fat_tell;
pub const fat_truncate = file.fat_truncate;
pub const fat_sync = file.fat_sync;
pub const fat_expand = file.fat_expand;
pub const fat_forward = file.fat_forward;
pub const fat_gets = file.fat_gets;
pub const fat_puts = file.fat_puts;
pub const fat_putc = file.fat_putc;

pub fn format(drive: ata.Drive, bpb: BPB, progress_cb: ?*const fn (u32, u32) void) bool {
    // Every FAT sector is rewritten below, so cached copies are stale.
    cache.invalidate_fat_cache();
    var buffer: [512]u8 = @splat(0);

    const spf: u32 = if (bpb.sectors_per_fat == 0) bpb.sectors_per_fat32 else bpb.sectors_per_fat;
    // FAT32 keeps its root directory in a cluster, FAT12/16 in a fixed area.
    const root_dir_sectors: u32 = if (bpb.fat_type == .FAT32) bpb.sectors_per_cluster else bpb.root_dir_sectors;
    const total_fat_sectors: u32 = @as(u32, bpb.num_fats) * spf;

    const total_ops = total_fat_sectors + root_dir_sectors;
    var current_op: u32 = 0;

    var sector: u32 = bpb.first_fat_sector;
    var end_sector: u32 = bpb.first_fat_sector + total_fat_sectors;

    while (sector < end_sector) : (sector += 1) {
        ata.write_sector(drive, @intCast(sector), &buffer);
        current_op += 1;
        if (progress_cb) |cb| cb(current_op, total_ops);
    }

    if (bpb.fat_type == .FAT32) {
        sector = bpb.first_data_sector + (bpb.root_cluster - 2) * bpb.sectors_per_cluster;
    } else {
        sector = bpb.first_root_dir_sector;
    }
    end_sector = sector + root_dir_sectors;
    while (sector < end_sector) : (sector += 1) {
        ata.write_sector(drive, @intCast(sector), &buffer);
        current_op += 1;
        if (progress_cb) |cb| cb(current_op, total_ops);
    }

    ata.read_sector(drive, @intCast(bpb.first_fat_sector), &buffer);
    switch (bpb.fat_type) {
        .None => return false,
        .FAT12 => {
            buffer[0] = 0xF8;
            buffer[1] = 0xFF;
            buffer[2] = 0xFF;
        },
        .FAT16 => {
            buffer[0] = 0xF8;
            buffer[1] = 0xFF;
            buffer[2] = 0xFF;
            buffer[3] = 0xFF;
        },
        .FAT32 => {
            std.mem.writeInt(u32, buffer[0..4], 0x0FFFFFF8, .little);
            std.mem.writeInt(u32, buffer[4..8], 0x0FFFFFFF, .little);
        },
    }
    ata.write_sector(drive, @intCast(bpb.first_fat_sector), &buffer);

    if (bpb.num_fats > 1) {
        ata.write_sector(drive, @intCast(bpb.first_fat_sector + spf), &buffer);
    }

    // The root directory cluster needs an end-of-chain entry. It may live in
    // any FAT sector, so go through the regular entry writer.
    if (bpb.fat_type == .FAT32) {
        dir.set_fat_entry(drive, bpb, bpb.root_cluster, 0x0FFFFFFF);
    }

    // FAT32 sector 1 holds the FSInfo block; reset it so stale free counts
    // from a previous filesystem are not trusted.
    if (bpb.fat_type == .FAT32 and bpb.reserved_sectors >= 2) {
        var fsinfo: [512]u8 = @splat(0);
        std.mem.writeInt(u32, fsinfo[0..4], 0x41615252, .little);
        std.mem.writeInt(u32, fsinfo[484..488], 0x61417272, .little);
        std.mem.writeInt(u32, fsinfo[488..492], 0xFFFFFFFF, .little);
        std.mem.writeInt(u32, fsinfo[492..496], 0xFFFFFFFF, .little);
        std.mem.writeInt(u32, fsinfo[508..512], 0xAA550000, .little);
        ata.write_sector(drive, 1, &fsinfo);
    }

    return true;
}
