const std = @import("std");
const ata = @import("../ata.zig");

pub const FatCacheSize = 64;

var fat_cache_sectors: [FatCacheSize][512]u8 = undefined;
var fat_cache_sector: [FatCacheSize]u32 = undefined;
var fat_cache_count: usize = 0;
var fat_cache_drive: ata.Drive = undefined;
var fat_cache_init: bool = false;

fn fat_cache_init_internal(drive: ata.Drive) void {
    fat_cache_drive = drive;
    fat_cache_count = 0;
    fat_cache_init = true;
}

/// Invalidate the FAT sector cache entirely (call after mkfs/reformat).
pub fn invalidate_fat_cache() void {
    fat_cache_count = 0;
    fat_cache_init = false;
}

/// Keep the FAT sector cache coherent after a direct sector write: refresh
/// the cached copy when present (a missing sector will be read fresh).
pub fn fat_cache_store(drive: ata.Drive, sector: u32, data: *const [512]u8) void {
    if (!fat_cache_init or fat_cache_drive != drive) return;
    for (0..fat_cache_count) |i| {
        if (fat_cache_sector[i] != sector) continue;
        // The caller may hand back the cached buffer itself.
        if (@intFromPtr(&fat_cache_sectors[i]) == @intFromPtr(data)) return;
        @memcpy(fat_cache_sectors[i][0..], data[0..]);
        return;
    }
}

pub fn fat_read_cached_sector(drive: ata.Drive, sector: u32) [*]u8 {
    if (!fat_cache_init or fat_cache_drive != drive) {
        fat_cache_init_internal(drive);
    }

    for (0..fat_cache_count) |i| {
        if (fat_cache_sector[i] == sector) {
            return &fat_cache_sectors[i];
        }
    }

    if (fat_cache_count < FatCacheSize) {
        ata.read_sector(drive, sector, &fat_cache_sectors[fat_cache_count]);
        fat_cache_sector[fat_cache_count] = sector;
        fat_cache_count += 1;
        return &fat_cache_sectors[fat_cache_count - 1];
    }

    const oldest = 0;
    ata.read_sector(drive, sector, &fat_cache_sectors[oldest]);
    fat_cache_sector[oldest] = sector;
    return &fat_cache_sectors[oldest];
}

test "FAT sector cache serves hits until invalidated" {
    const t = std.testing;
    var image: [2 * 512]u8 = @splat(0);
    image[0] = 0x11;
    image[512] = 0x22;
    ata.test_image = &image;
    ata.partition_lba = 0;
    invalidate_fat_cache();
    defer {
        ata.test_image = &.{};
        invalidate_fat_cache();
    }

    const first = fat_read_cached_sector(.Master, 0);
    try t.expectEqual(@as(u8, 0x11), first[0]);

    // A cached sector keeps serving the old contents after the disk changes.
    image[0] = 0x33;
    const cached = fat_read_cached_sector(.Master, 0);
    try t.expectEqual(@as(u8, 0x11), cached[0]);

    const second = fat_read_cached_sector(.Master, 1);
    try t.expectEqual(@as(u8, 0x22), second[0]);

    invalidate_fat_cache();
    const fresh = fat_read_cached_sector(.Master, 0);
    try t.expectEqual(@as(u8, 0x33), fresh[0]);
}

test "FAT sector cache evicts the oldest slot when full" {
    const t = std.testing;
    var image: [FatCacheSize + 1][512]u8 = undefined;
    @memset(std.mem.sliceAsBytes(&image), 0);
    for (&image, 0..) |*sector, i| sector[0] = @intCast(i);
    ata.test_image = std.mem.sliceAsBytes(&image);
    ata.partition_lba = 0;
    invalidate_fat_cache();
    defer {
        ata.test_image = &.{};
        invalidate_fat_cache();
    }

    for (0..FatCacheSize + 1) |s| _ = fat_read_cached_sector(.Master, @intCast(s));

    // The last read overwrote slot 0, so sector 0 is re-read from the image.
    image[0][0] = 0xAA;
    const first = fat_read_cached_sector(.Master, 0);
    try t.expectEqual(@as(u8, 0xAA), first[0]);
}
