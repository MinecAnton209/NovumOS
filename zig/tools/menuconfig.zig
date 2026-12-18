const std = @import("std");
const vaxis = @import("vaxis");
const config_schema = @import("config_schema");
const kconfig = config_schema.k;
const cfg_write = @import("cfg_write.zig");
const mini_regex = @import("mini_regex.zig");

const schema = &config_schema.schema;

const root_opt_keys = [_][]const u8{
    "USE_GARBAGE_COLLECTOR",
    "ENABLE_QUANTUM",
    "ENABLE_BUILTIN_SCRIPTS",
    "ENABLE_MOUSE",
    "ENABLE_SPEAKER",
    "ENABLE_SMP",
    "ENABLE_NOVA",
};

// Dependencies come from the schema (kconfig.Field.depends_on), so the menu,
// the help dialog and the kernel build agree on one source of truth.
fn findProvider(name: []const u8) ?[]const u8 {
    for (schema) |f| {
        if (std.mem.eql(u8, f.name, name)) return f.depends_on;
    }
    return null;
}

fn hasDependents(name: []const u8) bool {
    for (schema) |f| {
        const dep = f.depends_on orelse continue;
        if (std.mem.eql(u8, dep, name)) return true;
    }
    return false;
}

/// Comma-separated options that require `name`, or null when there are none.
fn dependentsList(arena: std.mem.Allocator, name: []const u8) ?[]const u8 {
    var buf: [160]u8 = undefined;
    var n: usize = 0;
    for (schema) |f| {
        const dep = f.depends_on orelse continue;
        if (!std.mem.eql(u8, dep, name)) continue;
        if (n > 0) {
            if (n + 2 > buf.len) break;
            @memcpy(buf[n..][0..2], ", ");
            n += 2;
        }
        const take = @min(f.name.len, buf.len - n);
        @memcpy(buf[n..][0..take], f.name[0..take]);
        n += take;
        if (n == buf.len) break;
    }
    if (n == 0) return null;
    return arena.dupe(u8, buf[0..n]) catch null;
}

fn isBoolEnabled(vals: []const kconfig.Option, name: []const u8) bool {
    for (schema, 0..) |f, i| {
        if (std.mem.eql(u8, f.name, name)) return vals[i] == .bool and vals[i].bool;
    }
    return false;
}

const submenu_defs = [_]struct { name: []const u8, keys: []const []const u8, children: []const usize }{
    .{ .name = "Debug output", .keys = &.{
        "ENABLE_SERIAL_DEBUG",   "ENABLE_EARLY_LFB_DEBUG", "ENABLE_FAT_DEBUG",
        "ENABLE_KERNEL_LOGGING", "ENABLE_BOOT_TRACE",      "ENABLE_SYSCALL_TRACE",
        "MOUSE_DEBUG",           "NOVA_DEBUG",
    }, .children = &.{} },
    .{ .name = "Audio", .keys = &.{ "ENABLE_BOOT_BEEP", "ENABLE_ERROR_BEEP" }, .children = &.{} },
    .{ .name = "Shell / System", .keys = &.{
        "ENABLE_DEBUG_COMMANDS",        "ENABLE_DEBUG_CRASH_COMMANDS", "HISTORY_SIZE",
        "ENABLE_DISK_HISTORY",          "ENABLE_EMBEDDED_ELFS",        "ENABLE_IDT_WATCHDOG",
        "ENABLE_IDT_WATCHDOG_SNAPSHOT", "ENABLE_RSOD_REBOOT",          "ENABLE_WELCOME_MESSAGE",
        "ENABLE_BOOT_SPINNER",
    }, .children = &.{} },
    .{ .name = "Fun / demos", .keys = &.{ "ENABLE_DOOMFIRE", "ENABLE_MATRIX", "ENABLE_RUST" }, .children = &.{} },
    .{ .name = "Drivers", .keys = &.{ "ENABLE_SERIAL_INPUT", "ENABLE_VGA_TEXT", "ENABLE_ACPI", "ENABLE_PCI", "ENABLE_ATA" }, .children = &.{5} },
    .{ .name = "Shell / Display", .keys = &.{ "ENABLE_CLOCK_IN_PROMPT", "ENABLE_STATUS_INDICATORS" }, .children = &.{} },
    .{ .name = "Filesystems", .keys = &.{
        "ENABLE_FAT12", "ENABLE_FAT16", "ENABLE_FAT32", "ENABLE_LFN",
    }, .children = &.{} },
    .{ .name = "Security", .keys = &.{ "NOVA_PATH_POLICY_ENABLED", "ENABLE_ASLR", "ENABLE_WX_SEPARATION" }, .children = &.{} },
    .{ .name = "Build", .keys = &.{"BUILD_HASH_SEED"}, .children = &.{} },
    .{ .name = "System", .keys = &.{ "ENABLE_MEM_STATS", "ENABLE_PROFILER", "ENABLE_DMESG", "ENABLE_PROCESS_ACCOUNTING", "ENABLE_STRIDE_SCHEDULER" }, .children = &.{} },
    .{ .name = "Memory / Sizes", .keys = &.{"HEAP_INITIAL_SIZE"}, .children = &.{} },
};

const Group = struct {
    name: []const u8,
    opt_indices: []const usize,
    children: []const usize,
};

fn schemaIndex(comptime name: []const u8) usize {
    @setEvalBranchQuota(10000);
    return comptime blk: {
        for (schema, 0..) |f, i| {
            if (std.mem.eql(u8, f.name, name)) break :blk i;
        }
        @compileError("menuconfig: key not in schema: " ++ name);
    };
}

const MenuItem = union(enum) {
    opt: usize,
    submenu: usize,
};

const is_child: [submenu_defs.len]bool = blk: {
    var arr: [submenu_defs.len]bool = @splat(false);
    for (submenu_defs) |sd| {
        for (sd.children) |c| arr[c] = true;
    }
    break :blk arr;
};

const root_submenu_count: usize = blk: {
    var n: usize = 0;
    for (0..is_child.len) |i| {
        if (!is_child[i]) n += 1;
    }
    break :blk n;
};

const root_items: [root_opt_keys.len + root_submenu_count]MenuItem = blk: {
    var items: [root_opt_keys.len + root_submenu_count]MenuItem = undefined;
    var n: usize = 0;
    for (root_opt_keys) |k| {
        items[n] = .{ .opt = schemaIndex(k) };
        n += 1;
    }
    for (0..submenu_defs.len) |si| {
        if (!is_child[si]) {
            items[n] = .{ .submenu = si };
            n += 1;
        }
    }
    break :blk items;
};

fn groupKeyIndices(comptime keys: []const []const u8) []const usize {
    var arr: [keys.len]usize = undefined;
    for (keys, 0..) |k, i| {
        arr[i] = schemaIndex(k);
    }
    const final_arr = arr;
    return &final_arr;
}

const submenus: [submenu_defs.len]Group = blk: {
    var s_arr: [submenu_defs.len]Group = undefined;
    var seen: [schema.len]bool = @splat(false);
    for (root_opt_keys) |k| {
        const idx = schemaIndex(k);
        if (seen[idx]) @compileError("menuconfig: duplicate key in root_opt_keys: " ++ k);
        seen[idx] = true;
    }
    for (submenu_defs, 0..) |sd, i| {
        for (sd.keys) |k| {
            const idx = schemaIndex(k);
            if (seen[idx]) @compileError("menuconfig: duplicate schema key: " ++ k);
            seen[idx] = true;
        }
        for (sd.children) |c| {
            if (c >= submenu_defs.len) @compileError("menuconfig: child submenu index out of range");
        }
        s_arr[i] = .{
            .name = sd.name,
            .opt_indices = groupKeyIndices(sd.keys),
            .children = sd.children,
        };
    }
    for (seen, 0..) |was_seen, i| {
        if (!was_seen) @compileError("menuconfig: missing key in menuconfig: " ++ schema[i].name);
    }
    break :blk s_arr;
};

fn clampScroll(cursor_row: usize, view: usize, cur_scroll: usize) usize {
    if (view == 0) return cur_scroll;
    if (cursor_row < cur_scroll) return cursor_row;
    if (cursor_row >= cur_scroll + view) return cursor_row - view + 1;
    return cur_scroll;
}

const DialogGeom = struct { x: i17, y: i17, w: u16, h: u16 };

/// Geometry of the main menu dialog; search pages reuse it so they cover it.
fn mainDialogGeom(win: vaxis.Window) DialogGeom {
    const w: u16 = if (win.width > 8) @min(win.width - 4, 88) else win.width;
    const h: u16 = if (win.height > 3) @min(win.height - 2, 32) else win.height;
    return .{
        .x = @intCast((win.width -| w) / 2),
        .y = 1 + @as(i17, @intCast((win.height -| 1 -| h) / 2)),
        .w = w,
        .h = h,
    };
}

fn parseEdit(buf: []const u8) ?u32 {
    return std.fmt.parseInt(u32, buf, 10) catch null;
}

// Colors matching Linux kernel ncurses menuconfig (lxdialog)
const col_bg_blue = vaxis.Cell.Color{ .rgb = .{ 0, 0, 168 } }; // Deep classic blue
const col_top_banner = vaxis.Cell.Color{ .rgb = .{ 85, 255, 255 } }; // Bright cyan
const col_dialog_bg = vaxis.Cell.Color{ .rgb = .{ 192, 192, 192 } }; // Light gray
const col_dialog_fg = vaxis.Cell.Color{ .rgb = .{ 0, 0, 0 } }; // Black text
const col_dialog_border = vaxis.Cell.Color{ .rgb = .{ 0, 0, 0 } }; // Dark border
const col_shadow = vaxis.Cell.Color{ .rgb = .{ 0, 0, 0 } }; // Drop shadow
const col_title = vaxis.Cell.Color{ .rgb = .{ 0, 128, 128 } }; // Cyan title
const col_sel_bg = vaxis.Cell.Color{ .rgb = .{ 0, 0, 168 } }; // Selection bar blue
const col_sel_fg = vaxis.Cell.Color{ .rgb = .{ 255, 255, 255 } }; // Selection bar white
const col_sel_tag = vaxis.Cell.Color{ .rgb = .{ 255, 255, 85 } }; // Selection tag yellow
const col_tag = vaxis.Cell.Color{ .rgb = .{ 0, 0, 168 } }; // Unselected tag blue
const col_hotkey = vaxis.Cell.Color{ .rgb = .{ 180, 0, 0 } }; // Hotkey red
const col_input_bg = vaxis.Cell.Color{ .rgb = .{ 255, 255, 255 } }; // Input box white
const col_input_fg = vaxis.Cell.Color{ .rgb = .{ 0, 0, 0 } }; // Input text black

const Hint = struct { key: []const u8, label: []const u8 };

const search_hints = [_]Hint{
    .{ .key = "Enter", .label = "Search" },
    .{ .key = "Esc", .label = "Cancel" },
};

const results_hints = [_]Hint{
    .{ .key = "Up/Down", .label = "Move" },
    .{ .key = "Enter", .label = "Jump" },
    .{ .key = "1-9", .label = "Jump direct" },
    .{ .key = "Ctrl-F", .label = "Help" },
    .{ .key = "Esc", .label = "Back" },
};

/// Draw a key legend at `row`/`col` and return its width in cells.
fn printHints(win: vaxis.Window, row: u16, col: u16, bg: vaxis.Cell.Color, key_color: vaxis.Cell.Color, label_color: vaxis.Cell.Color, hints: []const Hint) u16 {
    var segs: [32]vaxis.Segment = undefined;
    var n: usize = 0;
    var width: usize = 0;
    for (hints, 0..) |h, i| {
        if (i > 0) {
            segs[n] = .{ .text = "  ", .style = .{ .bg = bg } };
            n += 1;
            width += 2;
        }
        segs[n] = .{ .text = h.key, .style = .{ .fg = key_color, .bg = bg, .bold = true } };
        n += 1;
        width += h.key.len;
        segs[n] = .{ .text = " ", .style = .{ .bg = bg } };
        n += 1;
        width += 1;
        segs[n] = .{ .text = h.label, .style = .{ .fg = label_color, .bg = bg } };
        n += 1;
        width += h.label.len;
    }
    _ = win.print(segs[0..n], .{ .row_offset = row, .col_offset = col, .wrap = .none });
    return @intCast(width);
}

const Event = union(enum) {
    key_press: vaxis.Key,
    mouse: vaxis.Mouse,
    winsize: vaxis.Winsize,
};

var original: []const u8 = "";
var values: [schema.len]kconfig.Option = undefined;
var saved_values: [schema.len]kconfig.Option = undefined;
var config_file_exists: bool = true;
// Edited strings must outlive saved_values snapshots, so they are allocated
// in a session arena instead of pointing into reusable buffers.
var value_arena: std.heap.ArenaAllocator = undefined;

fn isDirty() bool {
    if (!config_file_exists) return true;
    for (0..schema.len) |i| {
        switch (values[i]) {
            .bool => |bv| {
                if (bv != saved_values[i].bool) return true;
            },
            .int => |iv| {
                if (iv != saved_values[i].int) return true;
            },
            .str => |sv| {
                if (!std.mem.eql(u8, sv, saved_values[i].str)) return true;
            },
        }
    }
    return false;
}

var current_menu: ?usize = null;
var menu_stack: [8]?usize = undefined;
var menu_cursor_stack: [8]usize = undefined;
var menu_depth: usize = 0;
var cursor: usize = 0;
var scroll: usize = 0;
var should_quit = false;
const Button = enum(u2) {
    select = 0,
    exit = 1,
    help = 2,
    save = 3,
};
var active_btn: Button = .select;
var save_modal_btn: enum(u1) { ok = 0, cancel = 1 } = .ok;
var confirm_modal_btn: enum(u2) { yes = 0, no = 1, cancel = 2 } = .yes;
var edit_modal_btn: enum(u1) { ok = 0, cancel = 1 } = .ok;

var mode: enum { nav, edit, help, save_dialog, confirm, search, search_results } = .nav;
/// Help can be opened from the menu or from the search results; remember
/// where to return and which option to describe.
var help_target: ?usize = null;
var help_return: @TypeOf(mode) = .nav;
/// After jumping from search results, exiting that menu returns to them.
var results_return: bool = false;
var results_return_depth: usize = 0;
var edit_target: usize = 0;
var edit_buf: [64]u8 = undefined;
var edit_len: usize = 0;
var search_buf: [64]u8 = undefined;
var search_len: usize = 0;
var search_matches: [schema.len]usize = undefined;
var search_match_count: usize = 0;
var search_sel: usize = 0;
var search_scroll: usize = 0;
var status: []const u8 = "";
var status_buf: [256]u8 = undefined;
var g_io: std.Io = undefined;
var g_alloc: std.mem.Allocator = undefined;
var frame_arena: std.heap.ArenaAllocator = undefined;

fn readText(io: std.Io, alloc: std.mem.Allocator, path: []const u8) ?[]const u8 {
    return std.Io.Dir.cwd().readFileAlloc(io, path, alloc, .limited(1024 * 1024)) catch |err| switch (err) {
        error.FileNotFound => null,
        else => {
            std.log.err("menuconfig: cannot read {s}: {s}", .{ path, @errorName(err) });
            std.process.exit(1);
        },
    };
}

/// Re-point str values into `original` after it has been replaced: slices
/// from the old buffer (or from defconfig) would otherwise dangle.
fn reparseStrValues() void {
    inline for (schema, 0..) |f, i| {
        switch (f.default) {
            .str => |d| values[i] = .{ .str = kconfig.get([]const u8, schema, original, f.name) orelse d },
            else => {},
        }
    }
}

/// True when text contains an active CONFIG_<name>= line.
/// Comments, blank lines and "# CONFIG_X is not set" lines do not count.
fn hasKey(text: []const u8, name: []const u8) bool {
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |raw| {
        var line = raw;
        while (line.len > 0 and (line[line.len - 1] == '\r' or line[line.len - 1] == ' ' or line[line.len - 1] == '\t')) line = line[0 .. line.len - 1];
        while (line.len > 0 and (line[0] == ' ' or line[0] == '\t')) line = line[1..];
        if (line.len == 0 or line[0] == '#') continue;
        const eq = std.mem.indexOfScalar(u8, line, '=') orelse continue;
        const key = std.mem.trim(u8, line[0..eq], " \t");
        if (!std.mem.startsWith(u8, key, "CONFIG_")) continue;
        if (std.mem.eql(u8, key["CONFIG_".len..], name)) return true;
    }
    return false;
}

/// Fill vals for schema fields missing from config_text, preferring
/// values from defconfig_text and falling back to schema defaults.
/// Returns the number of fields filled. Pure (no I/O): the caller
/// decides whether to persist the result.
fn resolveMissing(
    comptime s: []const kconfig.Field,
    config_text: []const u8,
    defconfig_text: []const u8,
    vals: []kconfig.Option,
) usize {
    var added: usize = 0;
    inline for (s, 0..) |f, i| {
        if (!hasKey(config_text, f.name)) {
            vals[i] = switch (f.default) {
                .bool => .{ .bool = kconfig.flag(s, defconfig_text, f.name) },
                .int => .{ .int = kconfig.get(u32, s, defconfig_text, f.name) orelse f.default.int },
                .str => .{ .str = kconfig.get([]const u8, s, defconfig_text, f.name) orelse f.default.str },
            };
            added += 1;
        }
    }
    return added;
}

/// Append schema fields missing from the loaded .config, taking values
/// from defconfig (schema defaults when defconfig lacks them too).
/// Never changes effective configuration: the build already resolves
/// missing keys through defconfig into schema defaults. Writes .config
/// immediately so quitting without saving keeps the file complete.
fn syncNewKeys(alloc: std.mem.Allocator, defconfig_text: []const u8) usize {
    const added = resolveMissing(schema, original, defconfig_text, &values);
    if (added == 0) return 0;
    const merged = cfg_write.merge(alloc, schema, original, &values) catch {
        status = "out of memory";
        return 0;
    };
    if (kconfig.validate(schema, merged) != null) {
        alloc.free(merged);
        status = "sync failed: merged config invalid";
        return 0;
    }
    std.Io.Dir.cwd().writeFile(g_io, .{ .sub_path = ".config", .data = merged }) catch |err| {
        alloc.free(merged);
        status = std.fmt.bufPrint(&status_buf, "sync write .config failed: {s}", .{@errorName(err)}) catch "sync write failed";
        return 0;
    };
    alloc.free(original);
    original = merged;
    reparseStrValues();
    saved_values = values;
    return added;
}

fn currentCount() usize {
    if (current_menu) |g| {
        return submenus[g].opt_indices.len + submenus[g].children.len;
    } else {
        return root_items.len;
    }
}

const CursorItem = union(enum) { opt: usize, submenu: usize };

fn itemUnderCursor() ?CursorItem {
    if (current_menu) |g| {
        const n_opts = submenus[g].opt_indices.len;
        if (cursor < n_opts) return .{ .opt = submenus[g].opt_indices[cursor] };
        const c = cursor - n_opts;
        if (c < submenus[g].children.len) return .{ .submenu = submenus[g].children[c] };
    } else {
        if (cursor < root_items.len) {
            switch (root_items[cursor]) {
                .opt => |idx| return .{ .opt = idx },
                .submenu => |si| return .{ .submenu = si },
            }
        }
    }
    return null;
}

fn optUnderCursor() ?usize {
    if (itemUnderCursor()) |it| {
        switch (it) {
            .opt => |idx| return idx,
            .submenu => return null,
        }
    }
    return null;
}

fn drawShadow(win: vaxis.Window, x: i17, y: i17, w: u16, h: u16) void {
    const shadow_cell = vaxis.Cell{
        .char = .{ .grapheme = " ", .width = 1 },
        .style = .{ .bg = col_shadow },
    };
    // Right shadow (2 columns wide)
    var r: u16 = 1;
    while (r <= h) : (r += 1) {
        const row: u16 = @intCast(@as(i32, @intCast(y)) + r);
        const col1: u16 = @intCast(@as(i32, @intCast(x)) + w);
        const col2: u16 = @intCast(@as(i32, @intCast(x)) + w + 1);
        win.writeCell(col1, row, shadow_cell);
        win.writeCell(col2, row, shadow_cell);
    }
    // Bottom shadow (1 row high)
    var c: u16 = 2;
    while (c <= w + 1) : (c += 1) {
        const col: u16 = @intCast(@as(i32, @intCast(x)) + c);
        const row: u16 = @intCast(@as(i32, @intCast(y)) + h);
        win.writeCell(col, row, shadow_cell);
    }
}

fn renderOptRow(win: vaxis.Window, arena: std.mem.Allocator, r: usize, opt_idx: usize, is_cursor: bool) void {
    const f = schema[opt_idx];
    const bg_color = if (is_cursor) col_sel_bg else col_dialog_bg;
    const fg_color = if (is_cursor) col_sel_fg else col_dialog_fg;
    const tag_color = if (is_cursor) col_sel_tag else col_tag;

    switch (values[opt_idx]) {
        .bool => |bv| {
            const tag = if (bv) "[*]" else "[ ]";
            const help_text = std.fmt.allocPrint(arena, " {s}", .{f.help}) catch f.help;
            _ = win.print(&[_]vaxis.Segment{
                .{ .text = "  ", .style = .{ .bg = bg_color } },
                .{ .text = tag, .style = .{ .fg = tag_color, .bg = bg_color, .bold = true } },
                .{ .text = help_text, .style = .{ .fg = fg_color, .bg = bg_color, .bold = is_cursor } },
            }, .{ .row_offset = @intCast(r), .col_offset = 0, .wrap = .none });
        },
        .int => |iv| {
            const tag = std.fmt.allocPrint(arena, "({d})", .{iv}) catch "(?)";
            const help_text = std.fmt.allocPrint(arena, " {s}", .{f.help}) catch f.help;
            _ = win.print(&[_]vaxis.Segment{
                .{ .text = "  ", .style = .{ .bg = bg_color } },
                .{ .text = tag, .style = .{ .fg = tag_color, .bg = bg_color, .bold = true } },
                .{ .text = help_text, .style = .{ .fg = fg_color, .bg = bg_color, .bold = is_cursor } },
            }, .{ .row_offset = @intCast(r), .col_offset = 0, .wrap = .none });
        },
        .str => |sv| {
            const tag = std.fmt.allocPrint(arena, "({s})", .{sv}) catch "(?)";
            const help_text = std.fmt.allocPrint(arena, " {s}", .{f.help}) catch f.help;
            _ = win.print(&[_]vaxis.Segment{
                .{ .text = "  ", .style = .{ .bg = bg_color } },
                .{ .text = tag, .style = .{ .fg = tag_color, .bg = bg_color, .bold = true } },
                .{ .text = help_text, .style = .{ .fg = fg_color, .bg = bg_color, .bold = is_cursor } },
            }, .{ .row_offset = @intCast(r), .col_offset = 0, .wrap = .none });
        },
    }
}

fn render(win: vaxis.Window) void {
    _ = frame_arena.reset(.retain_capacity);
    const arena = frame_arena.allocator();

    // 1. Fill root screen with deep blue
    win.fill(.{
        .char = .{ .grapheme = " ", .width = 1 },
        .style = .{ .bg = col_bg_blue },
    });

    if (win.height < 6 or win.width < 20) return;

    // 2. Top title banner: .config - NovumOS Kernel Configuration
    const banner_text = if (isDirty())
        " .config - NovumOS Kernel Configuration [modified]"
    else
        " .config - NovumOS Kernel Configuration";

    _ = win.print(&[_]vaxis.Segment{.{
        .text = banner_text,
        .style = .{ .fg = col_top_banner, .bg = col_bg_blue, .bold = true },
    }}, .{ .row_offset = 0, .col_offset = 0, .wrap = .none });

    // 3. Main Dialog Box dimensions
    const geom = mainDialogGeom(win);
    const dw = geom.w;
    const dh = geom.h;
    const dx = geom.x;
    const dy = geom.y;

    // Draw drop shadow for main dialog
    if (win.width >= dw + 4 and win.height >= dh + 2) {
        drawShadow(win, dx, dy, dw, dh);
    }

    // Outer Dialog Box
    const dialog_box = win.child(.{
        .x_off = dx,
        .y_off = dy,
        .width = dw,
        .height = dh,
        .border = .{
            .where = .all,
            .glyphs = .single_square,
            .style = .{ .fg = col_dialog_border, .bg = col_dialog_bg },
        },
    });
    dialog_box.fill(.{
        .char = .{ .grapheme = " ", .width = 1 },
        .style = .{ .bg = col_dialog_bg },
    });

    // Dialog title in top border
    const title_str = if (current_menu) |g|
        std.fmt.allocPrint(arena, " NovumOS: {s} ", .{submenus[g].name}) catch " NovumOS Kernel Configuration "
    else
        " NovumOS Kernel Configuration ";

    const title_x: u16 = if (dw > title_str.len) @intCast((dw - @as(u16, @intCast(title_str.len))) / 2) else 1;
    _ = win.print(&[_]vaxis.Segment{.{
        .text = title_str,
        .style = .{ .fg = col_title, .bg = col_dialog_bg, .bold = true },
    }}, .{ .row_offset = @intCast(dy), .col_offset = @intCast(dx + @as(i17, @intCast(title_x))), .wrap = .none });

    // Dialog instructions
    if (dh >= 10) {
        _ = dialog_box.print(&[_]vaxis.Segment{
            .{ .text = "Arrows navigate  ", .style = .{ .fg = col_dialog_fg, .bg = col_dialog_bg } },
            .{ .text = "<Enter>", .style = .{ .fg = col_tag, .bg = col_dialog_bg, .bold = true } },
            .{ .text = " select/edit  ", .style = .{ .fg = col_dialog_fg, .bg = col_dialog_bg } },
            .{ .text = "<Space>", .style = .{ .fg = col_tag, .bg = col_dialog_bg, .bold = true } },
            .{ .text = " toggle  ", .style = .{ .fg = col_dialog_fg, .bg = col_dialog_bg } },
            .{ .text = "[*]", .style = .{ .fg = col_tag, .bg = col_dialog_bg, .bold = true } },
            .{ .text = " on  ", .style = .{ .fg = col_dialog_fg, .bg = col_dialog_bg } },
            .{ .text = "[ ]", .style = .{ .fg = col_tag, .bg = col_dialog_bg, .bold = true } },
            .{ .text = " off", .style = .{ .fg = col_dialog_fg, .bg = col_dialog_bg } },
        }, .{ .row_offset = 0, .col_offset = 1, .wrap = .none });

        _ = dialog_box.print(&[_]vaxis.Segment{
            .{ .text = "<s>", .style = .{ .fg = col_hotkey, .bg = col_dialog_bg, .bold = true } },
            .{ .text = " save  ", .style = .{ .fg = col_dialog_fg, .bg = col_dialog_bg } },
            .{ .text = "</>", .style = .{ .fg = col_tag, .bg = col_dialog_bg, .bold = true } },
            .{ .text = " search  ", .style = .{ .fg = col_dialog_fg, .bg = col_dialog_bg } },
            .{ .text = "<r>", .style = .{ .fg = col_hotkey, .bg = col_dialog_bg, .bold = true } },
            .{ .text = " reset  ", .style = .{ .fg = col_dialog_fg, .bg = col_dialog_bg } },
            .{ .text = "<?>", .style = .{ .fg = col_tag, .bg = col_dialog_bg, .bold = true } },
            .{ .text = " help  ", .style = .{ .fg = col_dialog_fg, .bg = col_dialog_bg } },
            .{ .text = "<q>", .style = .{ .fg = col_hotkey, .bg = col_dialog_bg, .bold = true } },
            .{ .text = " exit", .style = .{ .fg = col_dialog_fg, .bg = col_dialog_bg } },
        }, .{ .row_offset = 1, .col_offset = 1, .wrap = .none });
    }

    // Inner Menu Box
    const inner_top: i17 = if (dh >= 10) 3 else 1;
    const inner_h: u16 = if (dh > 7) dh - 6 else 2;
    const inner_w: u16 = if (dw > 4) dw - 4 else dw;

    const inner_box = dialog_box.child(.{
        .x_off = 1,
        .y_off = inner_top,
        .width = inner_w,
        .height = inner_h,
        .border = .{
            .where = .all,
            .glyphs = .single_square,
            .style = .{ .fg = col_dialog_border, .bg = col_dialog_bg },
        },
    });
    inner_box.fill(.{
        .char = .{ .grapheme = " ", .width = 1 },
        .style = .{ .bg = col_dialog_bg },
    });

    const list_h: usize = inner_box.height;
    const total_items: usize = currentCount();
    scroll = clampScroll(cursor, list_h, scroll);

    // Scroll indicators on inner box top / bottom border
    if (scroll > 0) {
        _ = dialog_box.print(&[_]vaxis.Segment{.{
            .text = "(-)",
            .style = .{ .fg = col_tag, .bg = col_dialog_bg, .bold = true },
        }}, .{ .row_offset = @intCast(inner_top), .col_offset = @intCast(inner_w - 5), .wrap = .none });
    }
    if (scroll + list_h < total_items) {
        _ = dialog_box.print(&[_]vaxis.Segment{.{
            .text = "(+)",
            .style = .{ .fg = col_tag, .bg = col_dialog_bg, .bold = true },
        }}, .{ .row_offset = @intCast(inner_top + @as(i17, @intCast(inner_h)) - 1), .col_offset = @intCast(inner_w - 5), .wrap = .none });
    }

    // Render rows
    var r: usize = 0;
    while (r < list_h and scroll + r < total_items) : (r += 1) {
        const item_idx = scroll + r;
        const is_cursor = (item_idx == cursor);

        // Selection highlight across full inner width
        if (is_cursor) {
            var c: u16 = 0;
            while (c < inner_box.width) : (c += 1) {
                inner_box.writeCell(c, @intCast(r), .{
                    .char = .{ .grapheme = " ", .width = 1 },
                    .style = .{ .bg = col_sel_bg },
                });
            }
        }

        if (current_menu) |g| {
            const n_opts = submenus[g].opt_indices.len;
            if (item_idx < n_opts) {
                renderOptRow(inner_box, arena, r, submenus[g].opt_indices[item_idx], is_cursor);
            } else {
                const si = submenus[g].children[item_idx - n_opts];
                const group_text = std.fmt.allocPrint(arena, "    {s}  --->", .{submenus[si].name}) catch submenus[si].name;
                _ = inner_box.print(&[_]vaxis.Segment{.{
                    .text = group_text,
                    .style = if (is_cursor)
                        .{ .fg = col_sel_tag, .bg = col_sel_bg, .bold = true }
                    else
                        .{ .fg = col_tag, .bg = col_dialog_bg, .bold = true },
                }}, .{ .row_offset = @intCast(r), .col_offset = 0, .wrap = .none });
            }
        } else {
            // Root menu: options on top, followed by submenus
            switch (root_items[item_idx]) {
                .opt => |opt_idx| {
                    renderOptRow(inner_box, arena, r, opt_idx, is_cursor);
                },
                .submenu => |si| {
                    const group_text = std.fmt.allocPrint(arena, "    {s}  --->", .{submenus[si].name}) catch submenus[si].name;
                    _ = inner_box.print(&[_]vaxis.Segment{.{
                        .text = group_text,
                        .style = if (is_cursor)
                            .{ .fg = col_sel_tag, .bg = col_sel_bg, .bold = true }
                        else
                            .{ .fg = col_tag, .bg = col_dialog_bg, .bold = true },
                    }}, .{ .row_offset = @intCast(r), .col_offset = 0, .wrap = .none });
                },
            }
        }
    }

    // Bottom action buttons inside main dialog
    if (dh >= 6) {
        const btn_row: u16 = dh - 3;
        const btn_str_len: u16 = 48;
        const btn_start: u16 = if (dw > btn_str_len) (dw - btn_str_len) / 2 else 1;

        const is_sel = (active_btn == .select);
        const is_exit = (active_btn == .exit);
        const is_help = (active_btn == .help);
        const is_save = (active_btn == .save);

        _ = dialog_box.print(&[_]vaxis.Segment{
            // <Select>
            if (is_sel)
                .{ .text = "<Select>", .style = .{ .fg = col_sel_fg, .bg = col_sel_bg, .bold = true } }
            else
                .{ .text = "<S", .style = .{ .fg = col_dialog_fg, .bg = col_dialog_bg } },
            if (!is_sel)
                .{ .text = "e", .style = .{ .fg = col_hotkey, .bg = col_dialog_bg, .bold = true } }
            else
                .{ .text = "" },
            if (!is_sel)
                .{ .text = "lect>", .style = .{ .fg = col_dialog_fg, .bg = col_dialog_bg } }
            else
                .{ .text = "" },
            .{ .text = "    ", .style = .{ .bg = col_dialog_bg } },

            // < Exit >
            if (is_exit)
                .{ .text = "< Exit >", .style = .{ .fg = col_sel_fg, .bg = col_sel_bg, .bold = true } }
            else
                .{ .text = "< Exit >", .style = .{ .fg = col_dialog_fg, .bg = col_dialog_bg } },
            .{ .text = "    ", .style = .{ .bg = col_dialog_bg } },

            // < Help >
            if (is_help)
                .{ .text = "< Help >", .style = .{ .fg = col_sel_fg, .bg = col_sel_bg, .bold = true } }
            else
                .{ .text = "< ", .style = .{ .fg = col_dialog_fg, .bg = col_dialog_bg } },
            if (!is_help)
                .{ .text = "H", .style = .{ .fg = col_hotkey, .bg = col_dialog_bg, .bold = true } }
            else
                .{ .text = "" },
            if (!is_help)
                .{ .text = "elp >", .style = .{ .fg = col_dialog_fg, .bg = col_dialog_bg } }
            else
                .{ .text = "" },
            .{ .text = "    ", .style = .{ .bg = col_dialog_bg } },

            // < Save >
            if (is_save)
                .{ .text = "< Save >", .style = .{ .fg = col_sel_fg, .bg = col_sel_bg, .bold = true } }
            else
                .{ .text = "< ", .style = .{ .fg = col_dialog_fg, .bg = col_dialog_bg } },
            if (!is_save)
                .{ .text = "S", .style = .{ .fg = col_hotkey, .bg = col_dialog_bg, .bold = true } }
            else
                .{ .text = "" },
            if (!is_save)
                .{ .text = "ave >", .style = .{ .fg = col_dialog_fg, .bg = col_dialog_bg } }
            else
                .{ .text = "" },
        }, .{ .row_offset = btn_row, .col_offset = btn_start, .wrap = .none });

        // Status message if present
        if (status.len > 0) {
            _ = dialog_box.print(&[_]vaxis.Segment{.{
                .text = status,
                .style = .{ .fg = col_hotkey, .bg = col_dialog_bg, .bold = true },
            }}, .{ .row_offset = dh - 2, .col_offset = 2, .wrap = .none });
        }
    }

    // Modal dialogs rendered on top
    switch (mode) {
        .nav => {},
        .help => renderHelpModal(win, arena),
        .edit => renderEditModal(win, arena),
        .save_dialog => renderSaveModal(win),
        .confirm => renderConfirmModal(win),
        .search => renderSearchModal(win, arena),
        .search_results => renderSearchResultsModal(win, arena),
    }
}

fn renderHelpModal(win: vaxis.Window, arena: std.mem.Allocator) void {
    const mw: u16 = @min(win.width -| 4, 72);
    const mh: u16 = @min(win.height -| 2, 16);
    const mx: i17 = @intCast((win.width -| mw) / 2);
    const my: i17 = @intCast((win.height -| mh) / 2);

    drawShadow(win, mx, my, mw, mh);

    const modal = win.child(.{
        .x_off = mx,
        .y_off = my,
        .width = mw,
        .height = mh,
        .border = .{
            .where = .all,
            .glyphs = .single_square,
            .style = .{ .fg = col_dialog_border, .bg = col_dialog_bg },
        },
    });
    modal.fill(.{
        .char = .{ .grapheme = " ", .width = 1 },
        .style = .{ .bg = col_dialog_bg },
    });

    const text_win = modal.child(.{
        .x_off = 1,
        .y_off = 0,
        .width = if (modal.width > 2) modal.width - 2 else modal.width,
        .height = modal.height,
    });

    if (help_target orelse optUnderCursor()) |opt_idx| {
        const f = schema[opt_idx];
        const title_str = std.fmt.allocPrint(arena, " Help: CONFIG_{s} ", .{f.name}) catch " Help ";
        const tx: u16 = if (mw > title_str.len) @intCast((mw - @as(u16, @intCast(title_str.len))) / 2) else 1;
        _ = win.print(&[_]vaxis.Segment{.{
            .text = title_str,
            .style = .{ .fg = col_title, .bg = col_dialog_bg, .bold = true },
        }}, .{ .row_offset = @intCast(my), .col_offset = @intCast(mx + @as(i17, @intCast(tx))), .wrap = .none });

        const key_str = std.fmt.allocPrint(arena, "Symbol: CONFIG_{s}", .{f.name}) catch "";
        _ = text_win.print(&[_]vaxis.Segment{.{
            .text = key_str,
            .style = .{ .fg = col_dialog_fg, .bg = col_dialog_bg, .bold = true },
        }}, .{ .row_offset = 0, .col_offset = 0, .wrap = .none });

        const prompt_str = std.fmt.allocPrint(arena, "Prompt: {s}", .{f.help}) catch "";
        _ = text_win.print(&[_]vaxis.Segment{.{
            .text = prompt_str,
            .style = .{ .fg = col_dialog_fg, .bg = col_dialog_bg, .bold = true },
        }}, .{ .row_offset = 1, .col_offset = 0, .wrap = .none });

        const desc_text = if (f.desc.len > 0) f.desc else f.help;
        _ = text_win.print(&[_]vaxis.Segment{.{
            .text = desc_text,
            .style = .{ .fg = col_dialog_fg, .bg = col_dialog_bg },
        }}, .{ .row_offset = 3, .col_offset = 0, .wrap = .word });

        // Dependency hint
        if (findProvider(f.name)) |req| {
            const dep_row: u16 = text_win.height -| 6;
            _ = text_win.print(&[_]vaxis.Segment{.{
                .text = std.fmt.allocPrint(arena, "Depends: CONFIG_{s}=y", .{req}) catch "Depends: ?",
                .style = .{ .fg = col_tag, .bg = col_dialog_bg, .bold = true },
            }}, .{ .row_offset = dep_row, .col_offset = 0, .wrap = .none });
        }

        const val_str = switch (values[opt_idx]) {
            .bool => |bv| if (bv) "Current value: [*] y (enabled)" else "Current value: [ ] n (disabled)",
            .int => |iv| std.fmt.allocPrint(arena, "Current value: {d}", .{iv}) catch "",
            .str => |sv| std.fmt.allocPrint(arena, "Current value: \"{s}\"", .{sv}) catch "",
        };
        _ = text_win.print(&[_]vaxis.Segment{.{
            .text = val_str,
            .style = .{ .fg = col_tag, .bg = col_dialog_bg, .bold = true },
        }}, .{ .row_offset = text_win.height -| 3, .col_offset = 0, .wrap = .none });
    } else {
        // Help on submenu category (root or nested)
        const si = switch (itemUnderCursor() orelse return) {
            .submenu => |s| s,
            else => return,
        };
        const grp = submenus[si];
        const title_str = std.fmt.allocPrint(arena, " Help: {s} ", .{grp.name}) catch " Help ";
        const tx: u16 = if (mw > title_str.len) @intCast((mw - @as(u16, @intCast(title_str.len))) / 2) else 1;
        _ = win.print(&[_]vaxis.Segment{.{
            .text = title_str,
            .style = .{ .fg = col_title, .bg = col_dialog_bg, .bold = true },
        }}, .{ .row_offset = @intCast(my), .col_offset = @intCast(mx + @as(i17, @intCast(tx))), .wrap = .none });

        _ = text_win.print(&[_]vaxis.Segment{.{
            .text = "Submenu category.",
            .style = .{ .fg = col_dialog_fg, .bg = col_dialog_bg, .bold = true },
        }}, .{ .row_offset = 0, .col_offset = 0, .wrap = .none });

        const desc = std.fmt.allocPrint(arena, "Contains {d} options for {s}.", .{ grp.opt_indices.len, grp.name }) catch "";
        _ = text_win.print(&[_]vaxis.Segment{.{
            .text = desc,
            .style = .{ .fg = col_dialog_fg, .bg = col_dialog_bg },
        }}, .{ .row_offset = 2, .col_offset = 0, .wrap = .word });

        _ = text_win.print(&[_]vaxis.Segment{.{
            .text = "Press <Enter> or <Space> to open this submenu.",
            .style = .{ .fg = col_tag, .bg = col_dialog_bg, .bold = true },
        }}, .{ .row_offset = 4, .col_offset = 0, .wrap = .none });
    }

    const btn_str = "<  OK  >";
    const bx: u16 = if (mw > btn_str.len) @intCast((mw - @as(u16, @intCast(btn_str.len))) / 2) else 1;
    _ = modal.print(&[_]vaxis.Segment{.{
        .text = btn_str,
        .style = .{ .fg = col_sel_fg, .bg = col_sel_bg, .bold = true },
    }}, .{ .row_offset = modal.height - 1, .col_offset = bx, .wrap = .none });
}

fn renderEditModal(win: vaxis.Window, arena: std.mem.Allocator) void {
    const f = schema[edit_target];

    const mw: u16 = @min(win.width -| 4, 56);
    const mh: u16 = @min(win.height -| 2, 10);
    const mx: i17 = @intCast((win.width -| mw) / 2);
    const my: i17 = @intCast((win.height -| mh) / 2);

    drawShadow(win, mx, my, mw, mh);

    const modal = win.child(.{
        .x_off = mx,
        .y_off = my,
        .width = mw,
        .height = mh,
        .border = .{
            .where = .all,
            .glyphs = .single_square,
            .style = .{ .fg = col_dialog_border, .bg = col_dialog_bg },
        },
    });
    modal.fill(.{
        .char = .{ .grapheme = " ", .width = 1 },
        .style = .{ .bg = col_dialog_bg },
    });

    const title_str = std.fmt.allocPrint(arena, " CONFIG_{s} ", .{f.name}) catch " Edit ";
    const tx: u16 = if (mw > title_str.len) @intCast((mw - @as(u16, @intCast(title_str.len))) / 2) else 1;
    _ = win.print(&[_]vaxis.Segment{.{
        .text = title_str,
        .style = .{ .fg = col_title, .bg = col_dialog_bg, .bold = true },
    }}, .{ .row_offset = @intCast(my), .col_offset = @intCast(mx + @as(i17, @intCast(tx))), .wrap = .none });

    const prompt = switch (f.default) {
        .int => "Please enter a decimal value:",
        .str => "Please enter a text value:",
        .bool => "",
    };
    _ = modal.print(&[_]vaxis.Segment{.{
        .text = prompt,
        .style = .{ .fg = col_dialog_fg, .bg = col_dialog_bg },
    }}, .{ .row_offset = 0, .col_offset = 2, .wrap = .none });

    // Input field with white background
    const input_box_w = mw - 8;
    const input_line = modal.child(.{
        .x_off = 3,
        .y_off = 2,
        .width = input_box_w,
        .height = 3,
        .border = .{
            .where = .all,
            .glyphs = .single_square,
            .style = .{ .fg = col_dialog_border, .bg = col_input_bg },
        },
    });
    input_line.fill(.{
        .char = .{ .grapheme = " ", .width = 1 },
        .style = .{ .bg = col_input_bg },
    });

    const input_text = std.fmt.allocPrint(arena, " {s}_", .{edit_buf[0..edit_len]}) catch "";
    _ = input_line.print(&[_]vaxis.Segment{.{
        .text = input_text,
        .style = .{ .fg = col_input_fg, .bg = col_input_bg, .bold = true },
    }}, .{ .row_offset = 0, .col_offset = 0, .wrap = .none });

    if (status.len > 0) {
        _ = modal.print(&[_]vaxis.Segment{.{
            .text = status,
            .style = .{ .fg = col_hotkey, .bg = col_dialog_bg, .bold = true },
        }}, .{ .row_offset = 5, .col_offset = 3, .wrap = .none });
    }

    const is_ok = (edit_modal_btn == .ok);
    const is_cancel = (edit_modal_btn == .cancel);

    _ = modal.print(&[_]vaxis.Segment{
        // < Ok >
        if (is_ok)
            .{ .text = "<  Ok  >", .style = .{ .fg = col_sel_fg, .bg = col_sel_bg, .bold = true } }
        else
            .{ .text = "< ", .style = .{ .fg = col_dialog_fg, .bg = col_dialog_bg } },
        if (!is_ok)
            .{ .text = "O", .style = .{ .fg = col_hotkey, .bg = col_dialog_bg, .bold = true } }
        else
            .{ .text = "" },
        if (!is_ok)
            .{ .text = "k  >", .style = .{ .fg = col_dialog_fg, .bg = col_dialog_bg } }
        else
            .{ .text = "" },
        .{ .text = "        ", .style = .{ .bg = col_dialog_bg } },

        // < Cancel >
        if (is_cancel)
            .{ .text = "< Cancel >", .style = .{ .fg = col_sel_fg, .bg = col_sel_bg, .bold = true } }
        else
            .{ .text = "< Cancel >", .style = .{ .fg = col_dialog_fg, .bg = col_dialog_bg } },
    }, .{ .row_offset = modal.height - 2, .col_offset = 12, .wrap = .none });
}

fn renderConfirmModal(win: vaxis.Window) void {
    const mw: u16 = @min(win.width -| 4, 52);
    const mh: u16 = @min(win.height -| 2, 8);
    const mx: i17 = @intCast((win.width -| mw) / 2);
    const my: i17 = @intCast((win.height -| mh) / 2);

    drawShadow(win, mx, my, mw, mh);

    const modal = win.child(.{
        .x_off = mx,
        .y_off = my,
        .width = mw,
        .height = mh,
        .border = .{
            .where = .all,
            .glyphs = .single_square,
            .style = .{ .fg = col_dialog_border, .bg = col_dialog_bg },
        },
    });
    modal.fill(.{
        .char = .{ .grapheme = " ", .width = 1 },
        .style = .{ .bg = col_dialog_bg },
    });

    if (isDirty()) {
        const title_str = " Save Configuration ";
        const tx: u16 = if (mw > title_str.len) @intCast((mw - @as(u16, @intCast(title_str.len))) / 2) else 1;
        _ = win.print(&[_]vaxis.Segment{.{
            .text = title_str,
            .style = .{ .fg = col_title, .bg = col_dialog_bg, .bold = true },
        }}, .{ .row_offset = @intCast(my), .col_offset = @intCast(mx + @as(i17, @intCast(tx))), .wrap = .none });

        _ = modal.print(&[_]vaxis.Segment{.{
            .text = "Do you wish to save your new configuration?",
            .style = .{ .fg = col_dialog_fg, .bg = col_dialog_bg, .bold = true },
        }}, .{ .row_offset = 1, .col_offset = 3, .wrap = .none });

        const is_yes = (confirm_modal_btn == .yes);
        const is_no = (confirm_modal_btn == .no);
        const is_cancel = (confirm_modal_btn == .cancel);

        _ = modal.print(&[_]vaxis.Segment{
            // < Yes >
            if (is_yes)
                .{ .text = "< Yes >", .style = .{ .fg = col_sel_fg, .bg = col_sel_bg, .bold = true } }
            else
                .{ .text = "< ", .style = .{ .fg = col_dialog_fg, .bg = col_dialog_bg } },
            if (!is_yes)
                .{ .text = "Y", .style = .{ .fg = col_hotkey, .bg = col_dialog_bg, .bold = true } }
            else
                .{ .text = "" },
            if (!is_yes)
                .{ .text = "es >", .style = .{ .fg = col_dialog_fg, .bg = col_dialog_bg } }
            else
                .{ .text = "" },
            .{ .text = "    ", .style = .{ .bg = col_dialog_bg } },

            // < No >
            if (is_no)
                .{ .text = "< No >", .style = .{ .fg = col_sel_fg, .bg = col_sel_bg, .bold = true } }
            else
                .{ .text = "< ", .style = .{ .fg = col_dialog_fg, .bg = col_dialog_bg } },
            if (!is_no)
                .{ .text = "N", .style = .{ .fg = col_hotkey, .bg = col_dialog_bg, .bold = true } }
            else
                .{ .text = "" },
            if (!is_no)
                .{ .text = "o >", .style = .{ .fg = col_dialog_fg, .bg = col_dialog_bg } }
            else
                .{ .text = "" },
            .{ .text = "    ", .style = .{ .bg = col_dialog_bg } },

            // < Cancel >
            if (is_cancel)
                .{ .text = "< Cancel >", .style = .{ .fg = col_sel_fg, .bg = col_sel_bg, .bold = true } }
            else
                .{ .text = "< Cancel >", .style = .{ .fg = col_dialog_fg, .bg = col_dialog_bg } },
        }, .{ .row_offset = modal.height - 2, .col_offset = 6, .wrap = .none });
    } else {
        const title_str = " Exit Configuration ";
        const tx: u16 = if (mw > title_str.len) @intCast((mw - @as(u16, @intCast(title_str.len))) / 2) else 1;
        _ = win.print(&[_]vaxis.Segment{.{
            .text = title_str,
            .style = .{ .fg = col_title, .bg = col_dialog_bg, .bold = true },
        }}, .{ .row_offset = @intCast(my), .col_offset = @intCast(mx + @as(i17, @intCast(tx))), .wrap = .none });

        const prompt_str = "Do you wish to exit?";
        const px: u16 = if (mw > prompt_str.len) @intCast((mw - @as(u16, @intCast(prompt_str.len))) / 2) else 2;
        _ = modal.print(&[_]vaxis.Segment{.{
            .text = prompt_str,
            .style = .{ .fg = col_dialog_fg, .bg = col_dialog_bg, .bold = true },
        }}, .{ .row_offset = 1, .col_offset = px, .wrap = .none });

        const is_yes = (confirm_modal_btn == .yes);
        const is_no = (confirm_modal_btn == .no or confirm_modal_btn == .cancel);

        _ = modal.print(&[_]vaxis.Segment{
            // < Yes >
            if (is_yes)
                .{ .text = "< Yes >", .style = .{ .fg = col_sel_fg, .bg = col_sel_bg, .bold = true } }
            else
                .{ .text = "< ", .style = .{ .fg = col_dialog_fg, .bg = col_dialog_bg } },
            if (!is_yes)
                .{ .text = "Y", .style = .{ .fg = col_hotkey, .bg = col_dialog_bg, .bold = true } }
            else
                .{ .text = "" },
            if (!is_yes)
                .{ .text = "es >", .style = .{ .fg = col_dialog_fg, .bg = col_dialog_bg } }
            else
                .{ .text = "" },
            .{ .text = "        ", .style = .{ .bg = col_dialog_bg } },

            // < No >
            if (is_no)
                .{ .text = "< No >", .style = .{ .fg = col_sel_fg, .bg = col_sel_bg, .bold = true } }
            else
                .{ .text = "< ", .style = .{ .fg = col_dialog_fg, .bg = col_dialog_bg } },
            if (!is_no)
                .{ .text = "N", .style = .{ .fg = col_hotkey, .bg = col_dialog_bg, .bold = true } }
            else
                .{ .text = "" },
            if (!is_no)
                .{ .text = "o >", .style = .{ .fg = col_dialog_fg, .bg = col_dialog_bg } }
            else
                .{ .text = "" },
        }, .{ .row_offset = modal.height - 2, .col_offset = 14, .wrap = .none });
    }
}

fn renderSaveModal(win: vaxis.Window) void {
    const mw: u16 = @min(win.width -| 4, 56);
    const mh: u16 = 11;
    const mx: i17 = @intCast((win.width -| mw) / 2);
    const my: i17 = @intCast((win.height -| mh) / 2);

    drawShadow(win, mx, my, mw, mh);

    const modal = win.child(.{
        .x_off = mx,
        .y_off = my,
        .width = mw,
        .height = mh,
        .border = .{
            .where = .all,
            .glyphs = .single_square,
            .style = .{ .fg = col_dialog_border, .bg = col_dialog_bg },
        },
    });
    modal.fill(.{
        .char = .{ .grapheme = " ", .width = 1 },
        .style = .{ .bg = col_dialog_bg },
    });

    const title_str = " Save Configuration ";
    const tx: u16 = if (mw > title_str.len) @intCast((mw - @as(u16, @intCast(title_str.len))) / 2) else 1;
    _ = win.print(&[_]vaxis.Segment{.{
        .text = title_str,
        .style = .{ .fg = col_title, .bg = col_dialog_bg, .bold = true },
    }}, .{ .row_offset = @intCast(my), .col_offset = @intCast(mx + @as(i17, @intCast(tx))), .wrap = .none });

    _ = modal.print(&[_]vaxis.Segment{.{
        .text = "Save configuration to .config?",
        .style = .{ .fg = col_dialog_fg, .bg = col_dialog_bg, .bold = true },
    }}, .{ .row_offset = 1, .col_offset = 3, .wrap = .none });

    _ = modal.print(&[_]vaxis.Segment{.{
        .text = "Press <Enter> to commit, <Esc> to cancel.",
        .style = .{ .fg = col_tag, .bg = col_dialog_bg },
    }}, .{ .row_offset = 3, .col_offset = 3, .wrap = .none });

    if (status.len > 0) {
        _ = modal.print(&[_]vaxis.Segment{.{
            .text = status,
            .style = .{ .fg = col_hotkey, .bg = col_dialog_bg, .bold = true },
        }}, .{ .row_offset = 5, .col_offset = 3, .wrap = .word });
    }

    const is_ok = (save_modal_btn == .ok);
    const is_cancel = (save_modal_btn == .cancel);

    _ = modal.print(&[_]vaxis.Segment{
        // < Ok >
        if (is_ok)
            .{ .text = "<  Ok  >", .style = .{ .fg = col_sel_fg, .bg = col_sel_bg, .bold = true } }
        else
            .{ .text = "< ", .style = .{ .fg = col_dialog_fg, .bg = col_dialog_bg } },
        if (!is_ok)
            .{ .text = "O", .style = .{ .fg = col_hotkey, .bg = col_dialog_bg, .bold = true } }
        else
            .{ .text = "" },
        if (!is_ok)
            .{ .text = "k  >", .style = .{ .fg = col_dialog_fg, .bg = col_dialog_bg } }
        else
            .{ .text = "" },
        .{ .text = "        ", .style = .{ .bg = col_dialog_bg } },

        // < Cancel >
        if (is_cancel)
            .{ .text = "< Cancel >", .style = .{ .fg = col_sel_fg, .bg = col_sel_bg, .bold = true } }
        else
            .{ .text = "< Cancel >", .style = .{ .fg = col_dialog_fg, .bg = col_dialog_bg } },
    }, .{ .row_offset = modal.height - 2, .col_offset = 12, .wrap = .none });
}

fn renderSearchModal(win: vaxis.Window, arena: std.mem.Allocator) void {
    const geom = mainDialogGeom(win);
    const mw = geom.w;
    const mh = geom.h;
    const mx = geom.x;
    const my = geom.y;

    drawShadow(win, mx, my, mw, mh);

    const modal = win.child(.{
        .x_off = mx,
        .y_off = my,
        .width = mw,
        .height = mh,
        .border = .{
            .where = .all,
            .glyphs = .single_square,
            .style = .{ .fg = col_dialog_border, .bg = col_dialog_bg },
        },
    });
    modal.fill(.{
        .char = .{ .grapheme = " ", .width = 1 },
        .style = .{ .bg = col_dialog_bg },
    });

    const title_str = " Search Configuration ";
    const tx: u16 = if (mw > title_str.len) @intCast((mw - @as(u16, @intCast(title_str.len))) / 2) else 1;
    _ = win.print(&[_]vaxis.Segment{.{
        .text = title_str,
        .style = .{ .fg = col_title, .bg = col_dialog_bg, .bold = true },
    }}, .{ .row_offset = @intCast(my), .col_offset = @intCast(mx + @as(i17, @intCast(tx))), .wrap = .none });

    const input_line = modal.child(.{
        .x_off = 2,
        .y_off = 1,
        .width = if (mw > 6) mw - 6 else mw,
        .height = 3,
        .border = .{
            .where = .all,
            .glyphs = .single_square,
            .style = .{ .fg = col_dialog_border, .bg = col_input_bg },
        },
    });
    input_line.fill(.{
        .char = .{ .grapheme = " ", .width = 1 },
        .style = .{ .bg = col_input_bg },
    });
    const input_text = std.fmt.allocPrint(arena, " {s}_", .{search_buf[0..search_len]}) catch "";
    _ = input_line.print(&[_]vaxis.Segment{.{
        .text = input_text,
        .style = .{ .fg = col_input_fg, .bg = col_input_bg, .bold = true },
    }}, .{ .row_offset = 0, .col_offset = 0, .wrap = .none });

    if (status.len > 0 and modal.height >= 6) {
        _ = modal.print(&[_]vaxis.Segment{.{
            .text = status,
            .style = .{ .fg = col_hotkey, .bg = col_dialog_bg, .bold = true },
        }}, .{ .row_offset = modal.height - 5, .col_offset = 2, .wrap = .word });
    }

    if (modal.height >= 4) {
        _ = modal.print(&[_]vaxis.Segment{.{
            .text = "regex: ^ $ . * + ? [ ]   terms AND   CONFIG_ optional",
            .style = .{ .fg = col_dialog_fg, .bg = col_dialog_bg },
        }}, .{ .row_offset = modal.height - 3, .col_offset = 2, .wrap = .none });
    }

    if (modal.height >= 2) {
        _ = printHints(modal, modal.height - 1, 2, col_dialog_bg, col_hotkey, col_dialog_fg, &search_hints);
    }
}

fn optionValueText(arena: std.mem.Allocator, idx: usize) []const u8 {
    return switch (values[idx]) {
        .bool => |b| if (b) "y" else "n",
        .int => |v| std.fmt.allocPrint(arena, "{d}", .{v}) catch "?",
        .str => |s| std.fmt.allocPrint(arena, "\"{s}\"", .{s}) catch "?",
    };
}

const MatchRange = struct { start: usize, end: usize };

/// Terms without regex metacharacters can be highlighted literally.
fn isLiteralTerm(term: []const u8) bool {
    var t = term;
    if (t.len > 0 and t[0] == '^') t = t[1..];
    if (t.len > 0 and t[t.len - 1] == '$') t = t[0 .. t.len - 1];
    if (t.len == 0) return false;
    for (t) |c| {
        switch (c) {
            '.', '*', '+', '?', '[', ']', '\\' => return false,
            else => {},
        }
    }
    return true;
}

/// First occurrence per literal term, sorted and merged.
fn collectMatchRanges(ranges: []MatchRange, query: []const u8, text: []const u8) usize {
    var count: usize = 0;
    var terms = std.mem.tokenizeScalar(u8, query, ' ');
    while (terms.next()) |term| {
        if (!isLiteralTerm(term)) continue;
        var t = term;
        if (t[0] == '^') t = t[1..];
        if (t.len > 0 and t[t.len - 1] == '$') t = t[0 .. t.len - 1];
        var i: usize = 0;
        while (i + t.len <= text.len) : (i += 1) {
            if (std.ascii.eqlIgnoreCase(text[i .. i + t.len], t)) {
                if (count < ranges.len) {
                    ranges[count] = .{ .start = i, .end = i + t.len };
                    count += 1;
                }
                break;
            }
        }
    }

    var i: usize = 1;
    while (i < count) : (i += 1) {
        var j = i;
        while (j > 0 and ranges[j - 1].start > ranges[j].start) : (j -= 1) {
            const tmp = ranges[j - 1];
            ranges[j - 1] = ranges[j];
            ranges[j] = tmp;
        }
    }

    var out: usize = 0;
    for (ranges[0..count]) |rg| {
        if (out > 0 and rg.start <= ranges[out - 1].end) {
            ranges[out - 1].end = @max(ranges[out - 1].end, rg.end);
        } else {
            ranges[out] = rg;
            out += 1;
        }
    }
    return out;
}

fn appendHighlighted(segs: []vaxis.Segment, n: *usize, text: []const u8, ranges: []const MatchRange, base: vaxis.Cell.Style, hl: vaxis.Cell.Style) void {
    var cur: usize = 0;
    for (ranges) |rg| {
        if (rg.start > cur) {
            segs[n.*] = .{ .text = text[cur..rg.start], .style = base };
            n.* += 1;
        }
        segs[n.*] = .{ .text = text[rg.start..rg.end], .style = hl };
        n.* += 1;
        cur = rg.end;
    }
    if (cur < text.len) {
        segs[n.*] = .{ .text = text[cur..], .style = base };
        n.* += 1;
    }
}

/// One line of a classic mconf symbol block: Symbol, Type, Prompt, Location
/// with a numbered jump marker, Depends on and Required by.
fn renderResultLine(screen: vaxis.Window, arena: std.mem.Allocator, idx: usize, line: usize, jump_num: usize, row: u16, is_sel: bool) void {
    const f = schema[idx];
    const hl = is_sel and line == 0;
    const bg = if (hl) col_sel_bg else col_dialog_bg;
    const fg = if (hl) col_sel_fg else col_dialog_fg;

    if (hl) {
        var c: u16 = 0;
        while (c < screen.width) : (c += 1) {
            screen.writeCell(c, row, .{
                .char = .{ .grapheme = " ", .width = 1 },
                .style = .{ .bg = col_sel_bg },
            });
        }
    }

    var names: [8][]const u8 = undefined;
    const depth = @max(optionLocationComponents(idx, &names), 1);
    const spaces = "                                                                ";

    if (line == 0) {
        var ranges_buf: [16]MatchRange = undefined;
        const nr = collectMatchRanges(&ranges_buf, effectiveQuery(), f.name);
        var segs: [40]vaxis.Segment = undefined;
        var n: usize = 0;
        const base: vaxis.Cell.Style = .{ .fg = fg, .bg = bg, .bold = true };
        const hl_style: vaxis.Cell.Style = .{ .fg = if (is_sel) col_sel_tag else col_hotkey, .bg = bg, .bold = true };
        segs[n] = .{ .text = "Symbol: ", .style = base };
        n += 1;
        appendHighlighted(&segs, &n, f.name, ranges_buf[0..nr], base, hl_style);
        segs[n] = .{ .text = std.fmt.allocPrint(arena, " [={s}]", .{optionValueText(arena, idx)}) catch "", .style = base };
        n += 1;
        _ = screen.print(segs[0..n], .{ .row_offset = row, .col_offset = 2, .wrap = .none });
        return;
    }

    var text: []const u8 = "";
    var style: vaxis.Cell.Style = .{ .fg = fg, .bg = bg };
    if (line == 1) {
        text = std.fmt.allocPrint(arena, "Type  : {s}", .{optionTypeName(f)}) catch "";
    } else if (line == 2) {
        text = std.fmt.allocPrint(arena, "Prompt: {s}", .{f.help}) catch "";
    } else if (line == 3) {
        text = "  Location:";
    } else if (line < 4 + depth) {
        const k = line - 4;
        const indent = @min(2 * (k + 2), spaces.len);
        if (k + 1 == depth) {
            const pad = if (indent > 3) indent - 3 else 0;
            text = std.fmt.allocPrint(arena, "({d}){s}-> {s}", .{ jump_num, spaces[0..pad], names[k] }) catch "";
            style = .{ .fg = if (is_sel) col_sel_fg else col_tag, .bg = bg, .bold = true };
        } else {
            text = std.fmt.allocPrint(arena, "{s}-> {s}", .{ spaces[0..indent], names[k] }) catch "";
        }
    } else {
        const dep_base = 4 + depth;
        const has_dep = f.depends_on != null;
        if (has_dep and line == dep_base) {
            text = std.fmt.allocPrint(arena, "  Depends on: {s}", .{f.depends_on.?}) catch "";
            style = .{ .fg = col_tag, .bg = bg };
        } else if (line == dep_base + @intFromBool(has_dep)) {
            if (dependentsList(arena, f.name)) |list| {
                text = std.fmt.allocPrint(arena, "  Required by: {s}", .{list}) catch "";
                style = .{ .fg = col_tag, .bg = bg };
            }
        }
    }

    _ = screen.print(&[_]vaxis.Segment{.{ .text = text, .style = style }}, .{ .row_offset = row, .col_offset = 2, .wrap = .none });
}

fn renderSearchResultsModal(win: vaxis.Window, arena: std.mem.Allocator) void {
    const geom = mainDialogGeom(win);
    const mw = geom.w;
    const mh = geom.h;
    const mx = geom.x;
    const my = geom.y;

    drawShadow(win, mx, my, mw, mh);

    const modal = win.child(.{
        .x_off = mx,
        .y_off = my,
        .width = mw,
        .height = mh,
        .border = .{
            .where = .all,
            .glyphs = .single_square,
            .style = .{ .fg = col_dialog_border, .bg = col_dialog_bg },
        },
    });
    modal.fill(.{
        .char = .{ .grapheme = " ", .width = 1 },
        .style = .{ .bg = col_dialog_bg },
    });

    const title_str = std.fmt.allocPrint(arena, " Search Results ({d}): {s} ", .{ search_match_count, search_buf[0..search_len] }) catch " Search Results ";
    const tx: u16 = if (mw > title_str.len) @intCast((mw - @as(u16, @intCast(title_str.len))) / 2) else 1;
    _ = win.print(&[_]vaxis.Segment{.{
        .text = title_str,
        .style = .{ .fg = col_title, .bg = col_dialog_bg, .bold = true },
    }}, .{ .row_offset = @intCast(my), .col_offset = @intCast(mx + @as(i17, @intCast(tx))), .wrap = .none });

    // Classic mconf-style blocks, one per symbol, scrolled by lines.
    const list_h: usize = if (modal.height > 1) @as(usize, modal.height) - 1 else 0;

    if (search_match_count == 0) {
        _ = modal.print(&[_]vaxis.Segment{.{
            .text = "No matches",
            .style = .{ .fg = col_dialog_fg, .bg = col_dialog_bg, .bold = true },
        }}, .{ .row_offset = 1, .col_offset = 2, .wrap = .none });
    } else if (list_h > 0) {
        const sel_start = resultBlockStart(search_sel);
        const sel_h = resultBlockHeight(search_matches[search_sel]);
        if (sel_start < search_scroll) search_scroll = sel_start;
        if (sel_start + sel_h > search_scroll + list_h) search_scroll = sel_start + sel_h - list_h;
        const total = resultTotalLines();
        if (search_scroll + list_h > total) search_scroll = total -| list_h;

        var line: usize = 0;
        var row: u16 = 0;
        outer: for (search_matches[0..search_match_count], 0..) |idx, mi| {
            const h = resultBlockHeight(idx);
            var l: usize = 0;
            while (l < h) : (l += 1) {
                const abs = line + l;
                if (abs < search_scroll) continue;
                if (row >= list_h) break :outer;
                renderResultLine(modal, arena, idx, l, mi % 9 + 1, @intCast(row), mi == search_sel);
                row += 1;
            }
            line += h;
        }
    }

    if (modal.height >= 2) {
        _ = printHints(modal, modal.height - 1, 2, col_dialog_bg, col_hotkey, col_dialog_fg, &results_hints);
    }
}

fn saveDialogKey(key: vaxis.Key) void {
    if (key.matches(vaxis.Key.left, .{}) or key.matches(vaxis.Key.right, .{}) or key.matches(vaxis.Key.tab, .{})) {
        save_modal_btn = if (save_modal_btn == .ok) .cancel else .ok;
        return;
    }
    if (key.matches(vaxis.Key.enter, .{}) or key.matches(vaxis.Key.space, .{})) {
        if (save_modal_btn == .cancel or doSave()) mode = .nav;
        return;
    }
    if (key.matches('y', .{}) or key.matches('Y', .{}) or key.matches('o', .{}) or key.matches('O', .{})) {
        if (doSave()) mode = .nav;
        return;
    }
    if (key.matches(vaxis.Key.escape, .{}) or key.matches('n', .{}) or key.matches('N', .{}) or key.matches('c', .{ .ctrl = true })) {
        mode = .nav;
        return;
    }
}

fn requestQuit() void {
    confirm_modal_btn = .yes;
    mode = .confirm;
}

var dep_err_buf: [256]u8 = undefined;

/// Returns a message naming the first enabled option whose provider is off, or null when consistent.
fn findDependencyConflict(vals: []const kconfig.Option, buf: []u8) ?[]const u8 {
    for (schema, 0..) |f, i| {
        if (vals[i] != .bool or !vals[i].bool) continue;
        const provider = findProvider(f.name) orelse continue;
        if (!isBoolEnabled(vals, provider)) {
            return std.fmt.bufPrint(buf, "CONFIG_{s}=y needs CONFIG_{s}=y: enable CONFIG_{s} or disable CONFIG_{s}", .{ f.name, provider, provider, f.name }) catch "dependency conflict";
        }
    }
    return null;
}

fn doSave() bool {
    if (findDependencyConflict(values[0..], &dep_err_buf)) |err| {
        status = err;
        return false;
    }
    const new_text = cfg_write.merge(g_alloc, schema, original, &values) catch {
        status = "out of memory";
        return false;
    };
    if (kconfig.validate(schema, new_text)) |d| {
        status = std.fmt.bufPrint(&status_buf, "invalid config: line {d}: {s} '{s}'", .{
            d.line, @tagName(d.kind), d.key,
        }) catch "merged config invalid";
        g_alloc.free(new_text);
        return false;
    }
    std.Io.Dir.cwd().writeFile(g_io, .{ .sub_path = ".config", .data = new_text }) catch |err| {
        status = std.fmt.bufPrint(&status_buf, "write .config failed: {s}", .{@errorName(err)}) catch "write failed";
        g_alloc.free(new_text);
        return false;
    };
    g_alloc.free(original);
    original = new_text;
    reparseStrValues();
    saved_values = values;
    config_file_exists = true;
    status = "Configuration saved to .config";
    return true;
}

fn cascadeDisable(name: []const u8) void {
    for (schema, 0..) |f, i| {
        const provider = f.depends_on orelse continue;
        if (!std.mem.eql(u8, provider, name)) continue;
        if (values[i] == .bool and values[i].bool) {
            values[i] = .{ .bool = false };
            cascadeDisable(f.name);
        }
    }
}

/// Set a bool option while keeping the dependency graph consistent.
/// Returns false (with a status message) when the provider is off.
fn setBool(idx: usize, want: bool) bool {
    if (values[idx] != .bool) return false;
    if (values[idx].bool == want) return true;
    if (want) {
        if (schema[idx].depends_on) |provider| {
            if (!isBoolEnabled(values[0..], provider)) {
                status = std.fmt.bufPrint(&status_buf, "Cannot enable {s}: requires CONFIG_{s}=y first", .{ schema[idx].name, provider }) catch "requires dependency";
                return false;
            }
        }
    } else {
        cascadeDisable(schema[idx].name);
    }
    values[idx] = .{ .bool = want };
    status = "";
    return true;
}

fn resetOption(idx: usize) void {
    switch (schema[idx].default) {
        .bool => |b| {
            if (!setBool(idx, b)) return;
        },
        .int => |v| values[idx] = .{ .int = v },
        .str => |s| values[idx] = .{ .str = s },
    }
    status = std.fmt.bufPrint(&status_buf, "reset CONFIG_{s} to default", .{schema[idx].name}) catch "reset to default";
}

fn beginEdit(idx: usize) void {
    edit_target = idx;
    edit_modal_btn = .ok;
    switch (values[idx]) {
        .int => |iv| edit_len = (std.fmt.bufPrint(&edit_buf, "{d}", .{iv}) catch unreachable).len,
        .str => |sv| {
            edit_len = @min(sv.len, edit_buf.len);
            @memcpy(edit_buf[0..edit_len], sv[0..edit_len]);
        },
        .bool => return,
    }
    mode = .edit;
}

fn commitEdit() bool {
    const field = schema[edit_target];
    const text = edit_buf[0..edit_len];
    switch (field.default) {
        .bool => return false,
        .int => {
            const v = std.fmt.parseInt(u32, text, 10) catch {
                status = "not a valid u32";
                return false;
            };
            values[edit_target] = .{ .int = v };
        },
        .str => {
            if (std.mem.indexOfScalar(u8, text, '"') != null) {
                status = "text value cannot contain '\"'";
                return false;
            }
            const dup = value_arena.allocator().dupe(u8, text) catch {
                status = "out of memory";
                return false;
            };
            values[edit_target] = .{ .str = dup };
        },
    }
    mode = .nav;
    status = "";
    return true;
}

fn performSelectAction() void {
    const it = itemUnderCursor() orelse return;
    switch (it) {
        .submenu => |si| {
            if (menu_depth < menu_stack.len) {
                menu_stack[menu_depth] = current_menu;
                menu_cursor_stack[menu_depth] = cursor;
                menu_depth += 1;
            }
            current_menu = si;
            cursor = 0;
            scroll = 0;
            status = "";
        },
        .opt => |idx| {
            switch (values[idx]) {
                .bool => |bv| _ = setBool(idx, !bv),
                .int, .str => beginEdit(idx),
            }
        },
    }
}

fn performExitAction() void {
    // Leaving the menu we jumped into brings the search results back,
    // like mconf's search loop.
    if (results_return and menu_depth == results_return_depth) {
        results_return = false;
        mode = .search_results;
        status = "";
        return;
    }
    if (menu_depth > 0) {
        menu_depth -= 1;
        current_menu = menu_stack[menu_depth];
        cursor = menu_cursor_stack[menu_depth];
        scroll = 0;
        status = "";
    } else {
        requestQuit();
    }
}

fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (needle.len > haystack.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        var match = true;
        for (needle, 0..) |c, j| {
            if (std.ascii.toLower(haystack[i + j]) != std.ascii.toLower(c)) {
                match = false;
                break;
            }
        }
        if (match) return true;
    }
    return false;
}

/// Match one search term against `haystack` as a case-insensitive regex.
fn matchTerm(haystack: []const u8, term: []const u8) bool {
    return mini_regex.matches(term, haystack);
}

/// Space-separated terms must all match (Kconfiglib-style AND), each term
/// against the name, help text or description.
fn matchesQuery(f: kconfig.Field, query: []const u8) bool {
    var terms = std.mem.tokenizeScalar(u8, query, ' ');
    while (terms.next()) |term| {
        if (!matchTerm(f.name, term) and
            !matchTerm(f.help, term) and
            !matchTerm(f.desc, term)) return false;
    }
    return true;
}

/// The query without an optional CONFIG_ prefix, like mconf.
fn effectiveQuery() []const u8 {
    const q = search_buf[0..search_len];
    if (q.len >= "CONFIG_".len and std.ascii.eqlIgnoreCase(q[0.."CONFIG_".len], "CONFIG_")) {
        return q["CONFIG_".len..];
    }
    return q;
}

/// Rebuild the result list for the current query.
fn refreshSearch() void {
    search_match_count = 0;
    const query = effectiveQuery();
    for (schema, 0..) |f, i| {
        if (matchesQuery(f, query)) {
            search_matches[search_match_count] = i;
            search_match_count += 1;
        }
    }
    if (search_sel >= search_match_count) search_sel = search_match_count -| 1;
}

fn findRowInSubmenu(si: usize, target: usize, path: *[8]usize, depth: *usize) ?usize {
    if (depth.* >= path.len) return null;
    path[depth.*] = si;
    depth.* += 1;
    for (submenus[si].opt_indices, 0..) |oi, r| {
        if (oi == target) return r;
    }
    for (submenus[si].children) |c| {
        if (findRowInSubmenu(c, target, path, depth)) |r| return r;
    }
    depth.* -= 1;
    return null;
}

/// Collect the submenu names leading to `target`; returns true when found.
fn findPathInMenu(si: usize, target: usize, names: *[8][]const u8, depth: *usize) bool {
    if (depth.* >= names.len) return false;
    names[depth.*] = submenus[si].name;
    depth.* += 1;
    for (submenus[si].opt_indices) |oi| {
        if (oi == target) return true;
    }
    for (submenus[si].children) |c| {
        if (findPathInMenu(c, target, names, depth)) return true;
    }
    depth.* -= 1;
    return false;
}

/// Short type label for a schema field.
fn optionTypeName(f: kconfig.Field) []const u8 {
    return switch (f.default) {
        .bool => "bool",
        .int => "int",
        .str => "string",
    };
}

/// Fill `names` with the menu path leading to `target` and return its depth.
fn optionLocationComponents(target: usize, names: *[8][]const u8) usize {
    for (root_items) |item| {
        switch (item) {
            .opt => |oi| {
                if (oi == target) {
                    names[0] = "Main menu";
                    return 1;
                }
            },
            .submenu => |si| {
                var depth: usize = 0;
                if (findPathInMenu(si, target, names, &depth)) return depth;
            },
        }
    }
    return 0;
}

/// Menu location of an option, e.g. "Drivers -> Shell / Display".
fn optionLocation(arena: std.mem.Allocator, target: usize) []const u8 {
    var names: [8][]const u8 = undefined;
    const depth = optionLocationComponents(target, &names);
    if (depth == 0) return "";
    var buf: [128]u8 = undefined;
    var n: usize = 0;
    for (names[0..depth], 0..) |name, k| {
        if (k > 0 and n + 4 <= buf.len) {
            @memcpy(buf[n..][0..4], " -> ");
            n += 4;
        }
        const take = @min(name.len, buf.len - n);
        @memcpy(buf[n..][0..take], name[0..take]);
        n += take;
    }
    return arena.dupe(u8, buf[0..n]) catch "";
}

/// Lines a result block occupies on the results page.
fn resultBlockHeight(idx: usize) usize {
    var names: [8][]const u8 = undefined;
    const depth = @max(optionLocationComponents(idx, &names), 1);
    const dep: usize = @intFromBool(schema[idx].depends_on != null) + @intFromBool(hasDependents(schema[idx].name));
    return 4 + depth + dep;
}

/// First line of result `mi` given the current scroll offset of the list.
fn resultBlockStart(mi: usize) usize {
    var start: usize = 0;
    for (search_matches[0..mi]) |idx| start += resultBlockHeight(idx);
    return start;
}

/// Total lines needed by every result block.
fn resultTotalLines() usize {
    var total: usize = 0;
    for (search_matches[0..search_match_count]) |idx| total += resultBlockHeight(idx);
    return total;
}

/// Which result block occupies an absolute list line.
fn resultAtLine(line: usize) ?usize {
    var start: usize = 0;
    for (search_matches[0..search_match_count], 0..) |idx, mi| {
        const h = resultBlockHeight(idx);
        if (line >= start and line < start + h) return mi;
        start += h;
    }
    return null;
}

/// Open the menus leading to `target` and put the cursor on its row.
fn goToOption(target: usize) void {
    for (root_items, 0..) |it, r| {
        switch (it) {
            .opt => |oi| if (oi == target) {
                current_menu = null;
                menu_depth = 0;
                cursor = r;
                scroll = 0;
                return;
            },
            .submenu => |si| {
                var path: [8]usize = undefined;
                var depth: usize = 0;
                if (findRowInSubmenu(si, target, &path, &depth)) |row| {
                    for (0..depth) |k| {
                        menu_stack[k] = if (k == 0) null else path[k - 1];
                        menu_cursor_stack[k] = 0;
                    }
                    menu_depth = depth;
                    current_menu = path[depth - 1];
                    cursor = row;
                    scroll = 0;
                    return;
                }
            },
        }
    }
}

/// Jump to the highlighted search result and close the search pages.
/// Exiting the target menu afterwards returns to the result list.
fn jumpToSelected() void {
    if (search_match_count == 0) {
        status = "no match";
        return;
    }
    const idx = search_matches[search_sel];
    goToOption(idx);
    results_return = true;
    results_return_depth = menu_depth;
    status = std.fmt.bufPrint(&status_buf, "found: CONFIG_{s}", .{schema[idx].name}) catch "found";
    mode = .nav;
}

/// Move the result cursor to entry `n`; false when there is no such entry.
fn selectResult(n: usize) bool {
    if (n >= search_match_count) return false;
    search_sel = n;
    return true;
}

fn searchKey(key: vaxis.Key) void {
    if (key.matches(vaxis.Key.escape, .{}) or key.matches('c', .{ .ctrl = true })) {
        mode = .nav;
        status = "";
        return;
    }
    if (key.matches(vaxis.Key.enter, .{})) {
        refreshSearch();
        if (search_match_count == 0) {
            status = "no match";
            return;
        }
        search_sel = 0;
        search_scroll = 0;
        status = "";
        mode = .search_results;
        return;
    }
    if (key.matches(vaxis.Key.backspace, .{})) {
        if (search_len > 0) search_len -= 1;
        return;
    }
    if (key.codepoint >= 32 and key.codepoint < 127 and !key.mods.ctrl and !key.mods.alt and search_len < search_buf.len) {
        search_buf[search_len] = @intCast(key.codepoint);
        search_len += 1;
    }
}

fn resultsKey(key: vaxis.Key) void {
    if (key.matches(vaxis.Key.escape, .{}) or key.matches('c', .{ .ctrl = true })) {
        mode = .search;
        status = "";
        return;
    }
    // Back to the input to refine the query.
    if (key.matches('/', .{})) {
        mode = .search;
        return;
    }
    // Show help for the highlighted result without leaving the list.
    if (key.matches('f', .{ .ctrl = true })) {
        if (search_match_count > 0) {
            help_target = search_matches[search_sel];
            help_return = .search_results;
            mode = .help;
        }
        return;
    }
    if (key.matches(vaxis.Key.up, .{}) or key.matches('k', .{})) {
        if (search_sel > 0) search_sel -= 1;
        return;
    }
    if (key.matches(vaxis.Key.down, .{}) or key.matches('j', .{})) {
        if (search_sel + 1 < search_match_count) search_sel += 1;
        return;
    }
    if (key.matches(vaxis.Key.page_up, .{})) {
        search_sel = search_sel -| 10;
        return;
    }
    if (key.matches(vaxis.Key.page_down, .{})) {
        search_sel = @min(search_sel + 10, search_match_count -| 1);
        return;
    }
    if (key.matches(vaxis.Key.home, .{})) {
        search_sel = 0;
        return;
    }
    if (key.matches(vaxis.Key.end, .{})) {
        search_sel = search_match_count -| 1;
        return;
    }
    if (key.matches(vaxis.Key.enter, .{})) {
        jumpToSelected();
        return;
    }
    if (key.codepoint >= '1' and key.codepoint <= '9' and !key.mods.ctrl and !key.mods.alt) {
        if (selectResult(@intCast(key.codepoint - '1'))) jumpToSelected();
    }
}

fn navKey(key: vaxis.Key) void {
    if (key.matches('c', .{ .ctrl = true })) return requestQuit();

    // Left / Right arrow or Tab changes active action button
    if (key.matches(vaxis.Key.left, .{})) {
        active_btn = @fromBackingInt(@intCast((@as(u8, @backingInt(active_btn)) + 3) % 4));
        return;
    }
    if (key.matches(vaxis.Key.right, .{})) {
        active_btn = @fromBackingInt(@intCast((@as(u8, @backingInt(active_btn)) + 1) % 4));
        return;
    }
    if (key.matches(vaxis.Key.tab, .{})) {
        active_btn = @fromBackingInt(@intCast((@as(u8, @backingInt(active_btn)) + 1) % 4));
        return;
    }

    // Esc or q exits current submenu or requests quitting
    if (key.matches(vaxis.Key.escape, .{}) or key.matches('q', .{})) {
        performExitAction();
        return;
    }

    // e / E triggers Select action
    if (key.matches('e', .{}) or key.matches('E', .{})) {
        performSelectAction();
        return;
    }

    if (key.matches('?', .{}) or key.matches('h', .{}) or key.matches('H', .{})) {
        mode = .help;
        return;
    }
    if (key.matches('s', .{}) or key.matches('S', .{})) {
        save_modal_btn = .ok;
        mode = .save_dialog;
        return;
    }

    if (key.matches(vaxis.Key.down, .{}) or key.matches('j', .{})) {
        status = "";
        if (cursor + 1 < currentCount()) cursor += 1;
        return;
    }
    if (key.matches(vaxis.Key.up, .{}) or key.matches('k', .{})) {
        status = "";
        if (cursor > 0) cursor -= 1;
        return;
    }
    if (key.matches(vaxis.Key.page_down, .{})) {
        status = "";
        cursor = @min(cursor + 10, currentCount() -| 1);
        return;
    }
    if (key.matches(vaxis.Key.page_up, .{})) {
        status = "";
        cursor = cursor -| 10;
        return;
    }
    if (key.matches(vaxis.Key.home, .{})) {
        status = "";
        cursor = 0;
        return;
    }
    if (key.matches(vaxis.Key.end, .{})) {
        status = "";
        cursor = currentCount() -| 1;
        return;
    }

    // Direct hotkeys for bool toggle: y / n, honouring dependencies.
    if (key.matches('y', .{}) or key.matches('Y', .{})) {
        if (optUnderCursor()) |idx| _ = setBool(idx, true);
        return;
    }
    if (key.matches('n', .{}) or key.matches('N', .{})) {
        if (optUnderCursor()) |idx| _ = setBool(idx, false);
        return;
    }

    // Reset the highlighted option to its schema default.
    if (key.matches('r', .{}) or key.matches('R', .{})) {
        if (optUnderCursor()) |idx| resetOption(idx);
        return;
    }

    // Search across every option; Enter opens the results page.
    if (key.matches('/', .{})) {
        search_len = 0;
        search_sel = 0;
        search_scroll = 0;
        status = "";
        mode = .search;
        return;
    }

    // Space toggles the item directly under cursor (authentic menuconfig behavior)
    if (key.matches(vaxis.Key.space, .{})) {
        status = "";
        performSelectAction();
        return;
    }

    // Enter executes the selected bottom action button
    if (key.matches(vaxis.Key.enter, .{})) {
        status = "";
        switch (active_btn) {
            .select => performSelectAction(),
            .exit => performExitAction(),
            .help => {
                mode = .help;
            },
            .save => {
                save_modal_btn = .ok;
                mode = .save_dialog;
            },
        }
        return;
    }
}

fn editKey(key: vaxis.Key) void {
    if (key.matches('c', .{ .ctrl = true }) or key.matches(vaxis.Key.escape, .{})) {
        mode = .nav;
        status = "";
        return;
    }
    if (key.matches(vaxis.Key.left, .{}) or key.matches(vaxis.Key.right, .{}) or key.matches(vaxis.Key.tab, .{})) {
        edit_modal_btn = if (edit_modal_btn == .ok) .cancel else .ok;
        return;
    }
    if (key.matches(vaxis.Key.enter, .{})) {
        if (edit_modal_btn == .cancel) {
            mode = .nav;
            status = "";
            return;
        }
        _ = commitEdit();
        return;
    }
    if (key.matches(vaxis.Key.backspace, .{})) {
        if (edit_len > 0) edit_len -= 1;
        return;
    }
    if (key.mods.ctrl or key.mods.alt or edit_len >= edit_buf.len) return;
    const is_str = switch (schema[edit_target].default) {
        .str => true,
        else => false,
    };
    const printable = key.codepoint >= 32 and key.codepoint < 127;
    const is_digit = key.codepoint >= '0' and key.codepoint <= '9';
    if (printable and (is_str or is_digit)) {
        edit_buf[edit_len] = @intCast(key.codepoint);
        edit_len += 1;
    }
}

fn closeHelp() void {
    mode = help_return;
    help_return = .nav;
    help_target = null;
}

fn helpKey(key: vaxis.Key) void {
    if (key.matches(vaxis.Key.enter, .{}) or
        key.matches(vaxis.Key.space, .{}) or
        key.matches(vaxis.Key.escape, .{}) or
        key.matches('q', .{}) or
        key.matches('h', .{}) or
        key.matches('?', .{}) or
        key.matches('c', .{ .ctrl = true }))
    {
        closeHelp();
    }
}

fn confirmKey(key: vaxis.Key) void {
    if (isDirty()) {
        if (key.matches(vaxis.Key.left, .{})) {
            confirm_modal_btn = @fromBackingInt(@intCast((@as(u8, @backingInt(confirm_modal_btn)) + 2) % 3));
            return;
        }
        if (key.matches(vaxis.Key.right, .{}) or key.matches(vaxis.Key.tab, .{})) {
            confirm_modal_btn = @fromBackingInt(@intCast((@as(u8, @backingInt(confirm_modal_btn)) + 1) % 3));
            return;
        }
        if (key.matches(vaxis.Key.enter, .{}) or key.matches(vaxis.Key.space, .{})) {
            switch (confirm_modal_btn) {
                .yes => {
                    if (doSave()) should_quit = true else mode = .nav;
                },
                .no => {
                    should_quit = true;
                },
                .cancel => {
                    mode = .nav;
                },
            }
            return;
        }
        if (key.matches('y', .{}) or key.matches('Y', .{})) {
            if (doSave()) should_quit = true else mode = .nav;
            return;
        }
        if (key.matches('n', .{}) or key.matches('N', .{})) {
            should_quit = true;
            return;
        }
        if (key.matches(vaxis.Key.escape, .{}) or key.matches('c', .{}) or key.matches('C', .{})) {
            mode = .nav;
            return;
        }
    } else {
        if (key.matches(vaxis.Key.left, .{}) or key.matches(vaxis.Key.right, .{}) or key.matches(vaxis.Key.tab, .{})) {
            confirm_modal_btn = if (confirm_modal_btn == .yes) .no else .yes;
            return;
        }
        if (key.matches(vaxis.Key.enter, .{}) or key.matches(vaxis.Key.space, .{})) {
            if (confirm_modal_btn == .yes) {
                should_quit = true;
            } else {
                mode = .nav;
            }
            return;
        }
        if (key.matches('y', .{}) or key.matches('Y', .{})) {
            should_quit = true;
            return;
        }
        if (key.matches('n', .{}) or key.matches('N', .{}) or key.matches(vaxis.Key.escape, .{}) or key.matches('c', .{}) or key.matches('C', .{})) {
            mode = .nav;
            return;
        }
    }
}

fn handleKey(key: vaxis.Key) void {
    switch (mode) {
        .nav => navKey(key),
        .edit => editKey(key),
        .help => helpKey(key),
        .save_dialog => saveDialogKey(key),
        .confirm => confirmKey(key),
        .search => searchKey(key),
        .search_results => resultsKey(key),
    }
}

fn handleNavMouse(mouse: vaxis.Mouse, win: vaxis.Window) void {
    if (mouse.button == .wheel_up) {
        status = "";
        if (cursor > 0) cursor -= 1;
        return;
    }
    if (mouse.button == .wheel_down) {
        status = "";
        if (cursor + 1 < currentCount()) cursor += 1;
        return;
    }

    if (win.height < 6 or win.width < 20) return;

    const dw: u16 = if (win.width > 8) @min(win.width - 4, 88) else win.width;
    const dh: u16 = if (win.height > 3) @min(win.height - 2, 32) else win.height;
    const dx: i16 = @intCast((win.width -| dw) / 2);
    const dy: i16 = 1 + @as(i16, @intCast((win.height -| 1 -| dh) / 2));

    const inner_top: i16 = if (dh >= 10) 3 else 1;
    const inner_h: u16 = if (dh > 7) dh - 6 else 2;
    const inner_w: u16 = if (dw > 4) dw - 4 else dw;

    const list_y_start: i16 = dy + inner_top + 1;
    const list_h: i16 = @intCast(if (inner_h > 2) inner_h - 2 else 0);
    const list_x_start: i16 = dx + 2;
    const list_x_end: i16 = dx + @as(i16, @intCast(inner_w)) - 2;

    const is_in_list = (mouse.col >= list_x_start and mouse.col <= list_x_end and
        mouse.row >= list_y_start and mouse.row < list_y_start + list_h);

    const btn_y: i16 = dy + @as(i16, @intCast(dh)) - 3;
    const btn_str_len: u16 = 48;
    const btn_start: u16 = if (dw > btn_str_len) (dw - btn_str_len) / 2 else 1;
    const btn_x: i16 = dx + @as(i16, @intCast(btn_start));

    // Hover / motion tracking
    if (mouse.type == .motion or mouse.type == .drag) {
        if (is_in_list) {
            const r: usize = @intCast(mouse.row - list_y_start);
            const item_idx = scroll + r;
            if (item_idx < currentCount()) {
                cursor = item_idx;
            }
        } else if (dh >= 6 and mouse.row == btn_y) {
            if (mouse.col >= btn_x and mouse.col < btn_x + 10) {
                active_btn = .select;
            } else if (mouse.col >= btn_x + 10 and mouse.col < btn_x + 22) {
                active_btn = .exit;
            } else if (mouse.col >= btn_x + 22 and mouse.col < btn_x + 34) {
                active_btn = .help;
            } else if (mouse.col >= btn_x + 34 and mouse.col < btn_x + 48) {
                active_btn = .save;
            }
        }
        return;
    }

    // Middle click (СКМ) opens Help/Info
    if (mouse.button == .middle and mouse.type == .press) {
        if (is_in_list) {
            const r: usize = @intCast(mouse.row - list_y_start);
            const item_idx = scroll + r;
            if (item_idx < currentCount()) {
                cursor = item_idx;
            }
        }
        status = "";
        mode = .help;
        return;
    }

    if (mouse.button != .left or mouse.type != .press) return;

    // Check click on item list
    if (is_in_list) {
        const r: usize = @intCast(mouse.row - list_y_start);
        const item_idx = scroll + r;
        if (item_idx < currentCount()) {
            status = "";
            if (cursor == item_idx) {
                performSelectAction();
            } else {
                cursor = item_idx;
            }
        }
        return;
    }

    // Check click on bottom buttons
    if (dh >= 6 and mouse.row == btn_y) {
        if (mouse.col >= btn_x and mouse.col < btn_x + 10) {
            status = "";
            active_btn = .select;
            performSelectAction();
            return;
        }
        if (mouse.col >= btn_x + 10 and mouse.col < btn_x + 22) {
            status = "";
            active_btn = .exit;
            performExitAction();
            return;
        }
        if (mouse.col >= btn_x + 22 and mouse.col < btn_x + 34) {
            status = "";
            active_btn = .help;
            mode = .help;
            return;
        }
        if (mouse.col >= btn_x + 34 and mouse.col < btn_x + 48) {
            status = "";
            active_btn = .save;
            save_modal_btn = .ok;
            mode = .save_dialog;
            return;
        }
    }
}

fn handleHelpMouse(mouse: vaxis.Mouse, _: vaxis.Window) void {
    if (mouse.button == .left and mouse.type == .press) {
        closeHelp();
    }
}

fn handleEditMouse(mouse: vaxis.Mouse, win: vaxis.Window) void {
    const mw: u16 = @min(win.width -| 4, 56);
    const mh: u16 = @min(win.height -| 2, 10);
    const mx: i16 = @intCast((win.width -| mw) / 2);
    const my: i16 = @intCast((win.height -| mh) / 2);

    const btn_y: i16 = my + @as(i16, @intCast(mh)) - 2;
    const btn_x: i16 = mx + 12;

    if (mouse.type == .motion or mouse.type == .drag) {
        if (mouse.row == btn_y) {
            if (mouse.col >= btn_x and mouse.col < btn_x + 10) {
                edit_modal_btn = .ok;
            } else if (mouse.col >= btn_x + 10 and mouse.col < btn_x + 24) {
                edit_modal_btn = .cancel;
            }
        }
        return;
    }

    if (mouse.button != .left or mouse.type != .press) return;

    if (mouse.row == btn_y) {
        if (mouse.col >= btn_x and mouse.col < btn_x + 10) {
            // <  Ok  >
            _ = commitEdit();
            return;
        }
        if (mouse.col >= btn_x + 10 and mouse.col < btn_x + 24) {
            // < Cancel >
            mode = .nav;
            status = "";
            return;
        }
    }
    // Clicking outside modal dismisses
    if (mouse.col < mx or mouse.col >= mx + @as(i16, @intCast(mw)) or
        mouse.row < my or mouse.row >= my + @as(i16, @intCast(mh)))
    {
        mode = .nav;
        status = "";
    }
}

fn handleSaveMouse(mouse: vaxis.Mouse, win: vaxis.Window) void {
    const mw: u16 = @min(win.width -| 4, 56);
    const mh: u16 = @min(win.height -| 2, 11);
    const mx: i16 = @intCast((win.width -| mw) / 2);
    const my: i16 = @intCast((win.height -| mh) / 2);

    const btn_y: i16 = my + @as(i16, @intCast(mh)) - 2;
    const btn_x: i16 = mx + 12;

    if (mouse.type == .motion or mouse.type == .drag) {
        if (mouse.row == btn_y) {
            if (mouse.col >= btn_x and mouse.col < btn_x + 10) {
                save_modal_btn = .ok;
            } else if (mouse.col >= btn_x + 10 and mouse.col < btn_x + 24) {
                save_modal_btn = .cancel;
            }
        }
        return;
    }

    if (mouse.button != .left or mouse.type != .press) return;

    if (mouse.row == btn_y) {
        if (mouse.col >= btn_x and mouse.col < btn_x + 10) {
            // < Ok >
            _ = doSave();
            mode = .nav;
            return;
        }
        if (mouse.col >= btn_x + 10 and mouse.col < btn_x + 24) {
            // < Cancel >
            mode = .nav;
            return;
        }
    }
    // Clicking outside modal dismisses
    if (mouse.col < mx or mouse.col >= mx + @as(i16, @intCast(mw)) or
        mouse.row < my or mouse.row >= my + @as(i16, @intCast(mh)))
    {
        mode = .nav;
    }
}

fn handleConfirmMouse(mouse: vaxis.Mouse, win: vaxis.Window) void {
    const mw: u16 = @min(win.width -| 4, 52);
    const mh: u16 = @min(win.height -| 2, 8);
    const mx: i16 = @intCast((win.width -| mw) / 2);
    const my: i16 = @intCast((win.height -| mh) / 2);

    const btn_y: i16 = my + @as(i16, @intCast(mh)) - 2;

    if (mouse.type == .motion or mouse.type == .drag) {
        if (mouse.row == btn_y) {
            if (isDirty()) {
                const btn_x: i16 = mx + 6;
                if (mouse.col >= btn_x and mouse.col < btn_x + 9) {
                    confirm_modal_btn = .yes;
                } else if (mouse.col >= btn_x + 9 and mouse.col < btn_x + 19) {
                    confirm_modal_btn = .no;
                } else if (mouse.col >= btn_x + 19 and mouse.col < btn_x + 32) {
                    confirm_modal_btn = .cancel;
                }
            } else {
                const btn_x: i16 = mx + 14;
                if (mouse.col >= btn_x and mouse.col < btn_x + 11) {
                    confirm_modal_btn = .yes;
                } else if (mouse.col >= btn_x + 11 and mouse.col < btn_x + 24) {
                    confirm_modal_btn = .no;
                }
            }
        }
        return;
    }

    if (mouse.button != .left or mouse.type != .press) return;

    if (isDirty()) {
        const btn_x: i16 = mx + 6;
        if (mouse.row == btn_y) {
            if (mouse.col >= btn_x and mouse.col < btn_x + 9) {
                // < Yes >
                if (doSave()) should_quit = true else mode = .nav;
                return;
            }
            if (mouse.col >= btn_x + 9 and mouse.col < btn_x + 19) {
                // < No >
                should_quit = true;
                return;
            }
            if (mouse.col >= btn_x + 19 and mouse.col < btn_x + 32) {
                // < Cancel >
                mode = .nav;
                return;
            }
        }
    } else {
        const btn_x: i16 = mx + 14;
        if (mouse.row == btn_y) {
            if (mouse.col >= btn_x and mouse.col < btn_x + 11) {
                // < Yes >
                should_quit = true;
                return;
            }
            if (mouse.col >= btn_x + 11 and mouse.col < btn_x + 24) {
                // < No >
                mode = .nav;
                return;
            }
        }
    }
    // Clicking outside modal cancels
    if (mouse.col < mx or mouse.col >= mx + @as(i16, @intCast(mw)) or
        mouse.row < my or mouse.row >= my + @as(i16, @intCast(mh)))
    {
        mode = .nav;
    }
}

fn handleSearchResultsMouse(mouse: vaxis.Mouse, win: vaxis.Window) void {
    if (mouse.button == .wheel_up) {
        if (search_sel > 0) search_sel -= 1;
        return;
    }
    if (mouse.button == .wheel_down) {
        if (search_sel + 1 < search_match_count) search_sel += 1;
        return;
    }

    if (win.height < 6 or win.width < 20) return;

    const geom = mainDialogGeom(win);
    const mw: i16 = @intCast(geom.w);
    const mh: i16 = @intCast(geom.h);
    const mx: i16 = @intCast(geom.x);
    const my: i16 = @intCast(geom.y);

    const list_h: usize = if (mh > 3) @as(usize, @intCast(mh)) - 3 else 0;
    const list_y_start: i16 = my + 1;
    const list_x_start: i16 = mx + 2;
    const list_x_end: i16 = mx + mw - 3;

    if (mouse.button != .left or mouse.type != .press) return;
    if (mouse.col < list_x_start or mouse.col > list_x_end or
        mouse.row < list_y_start or mouse.row >= list_y_start + @as(i16, @intCast(list_h))) return;

    const r: usize = @intCast(mouse.row - list_y_start);
    const picked = resultAtLine(search_scroll + r) orelse return;
    if (picked >= search_match_count) return;
    if (picked == search_sel) {
        jumpToSelected();
    } else {
        search_sel = picked;
    }
}

fn handleMouse(mouse: vaxis.Mouse, win: vaxis.Window) void {
    switch (mode) {
        .nav => handleNavMouse(mouse, win),
        .edit => handleEditMouse(mouse, win),
        .help => handleHelpMouse(mouse, win),
        .save_dialog => handleSaveMouse(mouse, win),
        .confirm => handleConfirmMouse(mouse, win),
        .search => {},
        .search_results => handleSearchResultsMouse(mouse, win),
    }
}

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const alloc = init.gpa;
    g_io = io;
    g_alloc = alloc;
    frame_arena = std.heap.ArenaAllocator.init(alloc);
    defer frame_arena.deinit();
    value_arena = std.heap.ArenaAllocator.init(alloc);
    defer value_arena.deinit();

    const source: []const u8 = blk: {
        if (readText(io, alloc, ".config")) |t| {
            original = t;
            config_file_exists = true;
            break :blk ".config";
        }
        config_file_exists = false;
        if (readText(io, alloc, "defconfig")) |t| {
            original = t;
            break :blk "defconfig";
        }
        original = try alloc.dupe(u8, "");
        break :blk "(schema defaults)";
    };
    defer alloc.free(original);

    if (kconfig.validate(schema, original)) |d| {
        if (d.first_line) |fl| {
            std.log.err("invalid config in {s} at line {d}: duplicate key '{s}' (first at line {d})", .{ source, d.line, d.key, fl });
        } else {
            std.log.err("invalid config in {s} at line {d}: {s} key '{s}' detail '{s}'", .{ source, d.line, @tagName(d.kind), d.key, d.detail });
        }
        std.process.exit(1);
    }

    inline for (schema, 0..) |f, i| {
        values[i] = switch (f.default) {
            .bool => .{ .bool = kconfig.flag(schema, original, f.name) },
            .int => .{ .int = kconfig.get(u32, schema, original, f.name) orelse f.default.int },
            .str => .{ .str = kconfig.get([]const u8, schema, original, f.name) orelse f.default.str },
        };
    }
    saved_values = values;
    cursor = 0;

    // A stale .config may predate newly added options: append them now so
    // the file stays complete. Values come from defconfig (schema defaults
    // when defconfig lacks them too). Effective configuration is unchanged;
    // str values are re-resolved from the merged .config afterwards.
    if (config_file_exists) {
        const defconfig_text: []const u8 = readText(io, alloc, "defconfig") orelse "";
        defer if (defconfig_text.len > 0) alloc.free(defconfig_text);
        const added = syncNewKeys(alloc, defconfig_text);
        if (added > 0) {
            const origin: []const u8 = if (defconfig_text.len > 0) "defconfig" else "schema defaults";
            status = std.fmt.bufPrint(&status_buf, "added {d} new option(s) from {s} to .config", .{ added, origin }) catch "synced new options";
        }
    }

    var buffer: [1024]u8 = undefined;
    var tty = try vaxis.Tty.init(io, &buffer);
    defer tty.deinit();

    var vx = try vaxis.init(io, alloc, init.environ_map, .{});
    defer vx.deinit(alloc, tty.writer());

    var loop: vaxis.Loop(Event) = .init(io, &tty, &vx);
    try loop.start();
    defer loop.stop();

    try vx.enterAltScreen(tty.writer());
    try vx.queryTerminal(tty.writer(), .fromSeconds(1));
    try vx.setMouseMode(tty.writer(), true);

    render(vx.window());
    try vx.render(tty.writer());

    while (!should_quit) {
        const event = try loop.nextEvent();
        switch (event) {
            .key_press => |key| handleKey(key),
            .mouse => |mouse| handleMouse(mouse, vx.window()),
            .winsize => |ws| try vx.resize(alloc, tty.writer(), ws),
        }
        render(vx.window());
        try vx.render(tty.writer());
    }
}

test "menus cover every schema option exactly once" {
    var total_opts: usize = 0;
    var seen: [schema.len]bool = @splat(false);
    for (root_items) |item| {
        switch (item) {
            .opt => |idx| {
                try std.testing.expect(!seen[idx]);
                seen[idx] = true;
                total_opts += 1;
            },
            .submenu => {},
        }
    }
    for (submenus) |s| {
        for (s.opt_indices) |idx| {
            try std.testing.expect(!seen[idx]);
            seen[idx] = true;
            total_opts += 1;
        }
    }
    try std.testing.expectEqual(schema.len, total_opts);
    for (seen) |s| {
        try std.testing.expect(s);
    }
}

test "clampScroll follows the cursor at both edges and survives zero height" {
    try std.testing.expectEqual(@as(usize, 0), clampScroll(0, 10, 5));
    try std.testing.expectEqual(@as(usize, 11), clampScroll(20, 10, 5));
    try std.testing.expectEqual(@as(usize, 5), clampScroll(7, 10, 5));
    try std.testing.expectEqual(@as(usize, 5), clampScroll(50, 0, 5));
}

test "parseEdit accepts plain u32s and rejects empty or overflowing input" {
    try std.testing.expectEqual(@as(?u32, 12), parseEdit("12"));
    try std.testing.expectEqual(@as(?u32, null), parseEdit(""));
    try std.testing.expectEqual(@as(?u32, null), parseEdit("4294967296"));
}

test "hasKey detects active keys and ignores comments" {
    const text = "# header\nCONFIG_A=y\n  CONFIG_B = 2 \n# CONFIG_C is not set\nCONFIG_AB=y\nCONFIG_NOPREFIX\n";
    try std.testing.expect(hasKey(text, "A"));
    try std.testing.expect(hasKey(text, "B"));
    try std.testing.expect(!hasKey(text, "C"));
    try std.testing.expect(hasKey(text, "AB"));
    try std.testing.expect(!hasKey(text, "A_B"));
    try std.testing.expect(!hasKey(text, "NOPREFIX"));
    try std.testing.expect(!hasKey(text, "MISSING"));
}

test "hasKey handles CRLF and exact-name matching" {
    try std.testing.expect(hasKey("CONFIG_A=y\r\n", "A"));
    try std.testing.expect(!hasKey("CONFIG_AB=y", "A"));
    try std.testing.expect(!hasKey("", "A"));
}

test "resolveMissing prefers defconfig, falls back to schema defaults" {
    const config_text = "CONFIG_OPT_OLD=n\n";
    const defconfig_text = "CONFIG_OPT_BOOL=y\nCONFIG_OPT_STR=\"hi\"\n";
    var vals: [sync_mini.len]kconfig.Option = undefined;
    vals[3] = .{ .bool = false };
    const added = resolveMissing(&sync_mini, config_text, defconfig_text, vals[0..]);
    try std.testing.expectEqual(@as(usize, 3), added);
    try std.testing.expectEqual(true, vals[0].bool);
    try std.testing.expectEqual(@as(u32, 7), vals[1].int);
    try std.testing.expectEqualStrings("hi", vals[2].str);
    try std.testing.expectEqual(false, vals[3].bool);
}

test "resolveMissing returns zero when nothing is missing" {
    var vals: [sync_mini_single.len]kconfig.Option = undefined;
    const added = resolveMissing(&sync_mini_single, "CONFIG_OPT_BOOL=n\n", "", vals[0..]);
    try std.testing.expectEqual(@as(usize, 0), added);
}

const sync_mini = [_]kconfig.Field{
    .{ .name = "OPT_BOOL", .default = .{ .bool = false }, .help = "b" },
    .{ .name = "OPT_INT", .default = .{ .int = 7 }, .help = "i" },
    .{ .name = "OPT_STR", .default = .{ .str = "dflt" }, .help = "s" },
    .{ .name = "OPT_OLD", .default = .{ .bool = true }, .help = "o" },
};

const sync_mini_single = [_]kconfig.Field{
    .{ .name = "OPT_BOOL", .default = .{ .bool = false }, .help = "b" },
};

fn setBoolOpt(vals: []kconfig.Option, name: []const u8, on: bool) void {
    for (schema, 0..) |f, i| {
        if (std.mem.eql(u8, f.name, name)) vals[i] = .{ .bool = on };
    }
}

fn defaultValues() [schema.len]kconfig.Option {
    var vals: [schema.len]kconfig.Option = undefined;
    for (schema, 0..) |f, i| vals[i] = f.default;
    return vals;
}

test "shipped defaults have no dependency conflicts" {
    var vals = defaultValues();
    var buf: [256]u8 = undefined;
    try std.testing.expectEqual(@as(?[]const u8, null), findDependencyConflict(&vals, &buf));
}

test "enabled dependent with disabled provider reports both option names" {
    var vals = defaultValues();
    var buf: [256]u8 = undefined;
    setBoolOpt(&vals, "ENABLE_DMESG", true);
    setBoolOpt(&vals, "ENABLE_KERNEL_LOGGING", false);
    const msg = findDependencyConflict(&vals, &buf) orelse return error.ExpectedConflict;
    try std.testing.expectEqualStrings(
        "CONFIG_ENABLE_DMESG=y needs CONFIG_ENABLE_KERNEL_LOGGING=y: enable CONFIG_ENABLE_KERNEL_LOGGING or disable CONFIG_ENABLE_DMESG",
        msg,
    );
}

test "enabling the provider clears the dependency conflict" {
    var vals = defaultValues();
    var buf: [256]u8 = undefined;
    setBoolOpt(&vals, "ENABLE_DMESG", true);
    setBoolOpt(&vals, "ENABLE_KERNEL_LOGGING", true);
    try std.testing.expectEqual(@as(?[]const u8, null), findDependencyConflict(&vals, &buf));
}

test "disabled dependent ignores its provider state" {
    var vals = defaultValues();
    var buf: [256]u8 = undefined;
    setBoolOpt(&vals, "ENABLE_DMESG", false);
    setBoolOpt(&vals, "ENABLE_KERNEL_LOGGING", false);
    try std.testing.expectEqual(@as(?[]const u8, null), findDependencyConflict(&vals, &buf));
}

test "conflict message falls back to a generic text when the buffer is too small" {
    var vals = defaultValues();
    var buf: [8]u8 = undefined;
    setBoolOpt(&vals, "ENABLE_DMESG", true);
    setBoolOpt(&vals, "ENABLE_KERNEL_LOGGING", false);
    try std.testing.expectEqualStrings("dependency conflict", findDependencyConflict(&vals, &buf).?);
}

test "isDirty accurately detects modifications and reversions" {
    config_file_exists = true;
    for (schema, 0..) |f, i| {
        values[i] = f.default;
        saved_values[i] = f.default;
    }
    try std.testing.expect(!isDirty());

    // When config file does not exist, it is considered dirty even with default values
    config_file_exists = false;
    try std.testing.expect(isDirty());
    config_file_exists = true;

    // Modify a boolean
    values[0] = switch (values[0]) {
        .bool => |b| .{ .bool = !b },
        else => values[0],
    };
    try std.testing.expect(isDirty());

    // Revert it back
    values[0] = saved_values[0];
    try std.testing.expect(!isDirty());
}

test "schema dependencies point at bool options" {
    for (schema) |f| {
        const provider = f.depends_on orelse continue;
        var found = false;
        for (schema) |g| {
            if (!std.mem.eql(u8, g.name, provider)) continue;
            found = true;
            switch (g.default) {
                .bool => {},
                else => return error.ProviderNotBool,
            }
        }
        try std.testing.expect(found);
    }
}

test "setBool refuses to enable without its provider and cascades on disable" {
    values = defaultValues();
    saved_values = values;
    try std.testing.expect(setBool(schemaIndex("ENABLE_ACPI"), false));
    try std.testing.expectEqual(false, values[schemaIndex("ENABLE_SMP")].bool);
    try std.testing.expect(!setBool(schemaIndex("ENABLE_SMP"), true));
    values = defaultValues();
    saved_values = values;
}

test "cascadeDisable walks the dependency chain transitively" {
    values = defaultValues();
    saved_values = values;
    _ = setBool(schemaIndex("ENABLE_IDT_WATCHDOG"), true);
    _ = setBool(schemaIndex("ENABLE_IDT_WATCHDOG_SNAPSHOT"), true);
    cascadeDisable("ENABLE_IDT_WATCHDOG");
    try std.testing.expectEqual(false, values[schemaIndex("ENABLE_IDT_WATCHDOG_SNAPSHOT")].bool);
    values = defaultValues();
    saved_values = values;
}

test "search matches names, help and descriptions case-insensitively" {
    try std.testing.expect(containsIgnoreCase("ENABLE_IDT_WATCHDOG", "idt_watch"));
    try std.testing.expect(!containsIgnoreCase("ENABLE_IDT_WATCHDOG", "uart"));

    const query = "watchdog";
    @memcpy(search_buf[0..query.len], query);
    search_len = query.len;
    search_sel = 0;
    refreshSearch();
    try std.testing.expect(search_match_count > 0);
    var found = false;
    for (search_matches[0..search_match_count]) |i| {
        if (std.mem.eql(u8, schema[i].name, "ENABLE_IDT_WATCHDOG")) found = true;
    }
    try std.testing.expect(found);

    const miss = "no such option xyz";
    @memcpy(search_buf[0..miss.len], miss);
    search_len = miss.len;
    refreshSearch();
    try std.testing.expectEqual(@as(usize, 0), search_match_count);
    search_len = 0;
}

test "selectResult bounds the result cursor" {
    search_len = 0;
    refreshSearch();
    search_sel = 0;
    try std.testing.expect(selectResult(0));
    try std.testing.expect(selectResult(search_match_count - 1));
    try std.testing.expect(!selectResult(search_match_count));
    try std.testing.expectEqual(search_match_count - 1, search_sel);

    search_sel = 999;
    refreshSearch();
    try std.testing.expectEqual(search_match_count - 1, search_sel);
}

test "anchored terms and AND-combined terms narrow the search" {
    try std.testing.expect(matchTerm("ENABLE_FAT32", "^enable_fat"));
    try std.testing.expect(matchTerm("ENABLE_FAT32", "fat32$"));
    try std.testing.expect(!matchTerm("ENABLE_FAT32", "^fat32$"));
    try std.testing.expect(matchTerm("ENABLE_FAT32", "fat"));

    const f = kconfig.Field{ .name = "ENABLE_SMP", .help = "Symmetric multiprocessing", .default = .{ .bool = false } };
    try std.testing.expect(matchesQuery(f, "enable smp"));
    try std.testing.expect(matchesQuery(f, "^enable smp$"));
    try std.testing.expect(!matchesQuery(f, "enable uart"));
    try std.testing.expect(matchesQuery(f, ""));
}

test "effectiveQuery drops an optional CONFIG_ prefix" {
    const q = "CONFIG_ENABLE_SMP";
    @memcpy(search_buf[0..q.len], q);
    search_len = q.len;
    try std.testing.expectEqualStrings("ENABLE_SMP", effectiveQuery());

    const lower = "config_enable_smp";
    @memcpy(search_buf[0..lower.len], lower);
    search_len = lower.len;
    try std.testing.expectEqualStrings("enable_smp", effectiveQuery());
    search_len = 0;
}

test "leaving a jumped-to menu returns to the search results" {
    values = defaultValues();
    saved_values = values;
    goToOption(schemaIndex("ENABLE_CLOCK_IN_PROMPT"));
    results_return = true;
    results_return_depth = menu_depth;
    mode = .nav;

    performExitAction();
    try std.testing.expect(mode == .search_results);
    try std.testing.expect(!results_return);

    mode = .nav;
    current_menu = null;
    menu_depth = 0;
    cursor = 0;
    scroll = 0;
}

test "result blocks map lines back to matches" {
    search_len = 0;
    refreshSearch();
    search_sel = 0;
    search_scroll = 0;
    const first_h = resultBlockHeight(search_matches[0]);
    try std.testing.expectEqual(@as(usize, 0), resultBlockStart(0));
    try std.testing.expectEqual(first_h, resultBlockStart(1));
    try std.testing.expectEqual(@as(?usize, 0), resultAtLine(0));
    try std.testing.expectEqual(@as(?usize, 0), resultAtLine(first_h - 1));
    try std.testing.expectEqual(@as(?usize, 1), resultAtLine(first_h));
    try std.testing.expectEqual(@as(?usize, null), resultAtLine(resultTotalLines()));
}

test "literal match ranges are collected, sorted and merged" {
    var ranges: [8]MatchRange = undefined;
    const n = collectMatchRanges(&ranges, "FAT fat32", "ENABLE_FAT32");
    try std.testing.expectEqual(@as(usize, 1), n);
    try std.testing.expectEqual(@as(usize, 7), ranges[0].start);
    try std.testing.expectEqual(@as(usize, 12), ranges[0].end);

    try std.testing.expectEqual(@as(usize, 0), collectMatchRanges(&ranges, "F.T", "FAT"));
}

test "dependentsList names options that require a symbol" {
    const list = dependentsList(std.testing.allocator, "ENABLE_IDT_WATCHDOG") orelse return error.ExpectedDependents;
    defer std.testing.allocator.free(list);
    try std.testing.expect(std.mem.indexOf(u8, list, "ENABLE_IDT_WATCHDOG_SNAPSHOT") != null);
    try std.testing.expectEqual(@as(?[]const u8, null), dependentsList(std.testing.allocator, "ENABLE_NO_SUCH_OPTION"));
}

test "optionLocation reports the full menu path" {
    const path = optionLocation(std.testing.allocator, schemaIndex("ENABLE_CLOCK_IN_PROMPT"));
    defer std.testing.allocator.free(path);
    try std.testing.expectEqualStrings("Drivers -> Shell / Display", path);
    const root_path = optionLocation(std.testing.allocator, schemaIndex("ENABLE_SMP"));
    defer std.testing.allocator.free(root_path);
    try std.testing.expectEqualStrings("Main menu", root_path);
}

test "goToOption opens the nested menus leading to an option" {
    values = defaultValues();
    saved_values = values;
    // "Shell / Display" (index 5) is nested under "Drivers" (index 4).
    goToOption(schemaIndex("ENABLE_CLOCK_IN_PROMPT"));
    try std.testing.expectEqual(@as(?usize, 5), current_menu);
    try std.testing.expectEqual(@as(usize, 2), menu_depth);
    try std.testing.expectEqual(@as(?usize, null), menu_stack[0]);
    try std.testing.expectEqual(@as(?usize, 4), menu_stack[1]);
    try std.testing.expectEqual(@as(usize, 0), cursor);
    current_menu = null;
    menu_depth = 0;
    cursor = 0;
    scroll = 0;
}
