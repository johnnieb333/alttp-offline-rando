//! The item tracker for randomizer runs. Everything it shows is read from the
//! game's own save data in work ram every frame, so there's nothing to click
//! and nothing to get wrong; everything it draws comes out of the seed ROM,
//! so it looks like the game and ships no art.
//!
//! Two layouts, drawn at any scale. Large puts the items and a table of the
//! dungeons on the left and both world maps stacked on the right; compact is
//! the narrow one, with the dungeons three across and the maps side by side.
//! Nearly every part can be switched off or changed in [Randomizer]. The
//! panel beside the game, the separate window and the overlay all draw it
//! (the overlay leaves the maps out, since it sits on top of the game).
const std = @import("std");
const data = @import("tracker_data.zig");
const hud = @import("hud_tables.zig");
const seed_info = @import("seed_info.zig");
const map_tables = @import("messaging_tables.zig");

pub const Mode = enum {
    off,
    panel,
    overlay,
    window,

    pub fn next(self: Mode) Mode {
        return switch (self) {
            .off => .panel,
            .panel => .overlay,
            .overlay => .window,
            .window => .off,
        };
    }

    pub fn label(self: Mode) []const u8 {
        return switch (self) {
            .off => "TRACKER OFF",
            .panel => "TRACKER: PANEL",
            .overlay => "TRACKER: OVERLAY",
            .window => "TRACKER: WINDOW",
        };
    }

    pub fn fromName(name: []const u8) ?Mode {
        const info = @typeInfo(Mode).@"enum";
        inline for (info.field_names, info.field_values) |field_name, value| {
            if (std.ascii.eqlIgnoreCase(name, field_name)) return @enumFromInt(value);
        }
        return null;
    }
};

// ------------------------------------------------------------ graphics

/// What the tracker draws with, decoded from the seed once.
pub const Gfx = struct {
    /// The inventory's 2bpp tiles as pixels 0..3, 64 to a tile; 384 tiles in
    /// the order the game loads them to vram.
    tiles: [384 * 64]u8 = @splat(0),
    /// The HUD's eight four-color palettes, as 0xRRGGBB.
    hud: [8][4]u32 = @splat(@splat(0)),
    have_icons: bool = false,
    /// Both world maps, 256x256: the middle of the mode 7 plane, where the
    /// world is (the rest is clouds).
    map: [2][256 * 256]u32 = @splat(@splat(0)),
    have_maps: bool = false,
    /// The maps shrunk to the size they were last drawn at.
    scaled: [2][256 * 256]u32 = @splat(@splat(0)),
    scaled_n: usize = 0,
    dungeon: DungeonLayouts = .{},
};

const kDungeonLayoutSizes = [_]usize{ 75, 125, 50, 75, 175, 75, 50, 75, 50, 200, 150, 75, 100, 200 };
const DungeonLayouts = struct {
    rooms: [14][200]u8 = @splat(@splat(15)),
    shapes: [14][200]u8 = @splat(@splat(0)),
    valid: bool = false,
};

fn romOffset(ea: u32) usize {
    return @as(usize, (ea >> 16) & 0x7f) * 0x8000 + @as(usize, ea & 0x7fff);
}

fn romWordChecked(rom: []const u8, ea: u32) ?u16 {
    if (ea & 0x8000 == 0) return null;
    const off = romOffset(ea);
    if (off + 2 > rom.len) return null;
    return @as(u16, rom[off]) | (@as(u16, rom[off + 1]) << 8);
}

// The randomizer can relocate these two pointer tables. Validate the whole
// table, including every tile-style index, before using either candidate.
fn tryDungeonTables(out: *DungeonLayouts, rom: []const u8, layout_table: u32, style_table: u32) bool {
    var decoded: DungeonLayouts = .{};
    for (kDungeonLayoutSizes, 0..) |len, dungeon| {
        const i: u32 = @intCast(dungeon * 2);
        const lp = romWordChecked(rom, layout_table + i) orelse return false;
        const sp = romWordChecked(rom, style_table + i) orelse return false;
        if (lp < 0x8000 or sp < 0x8000) return false;
        const lo = romOffset(0x0a0000 | @as(u32, lp));
        const so = romOffset(0x0a0000 | @as(u32, sp));
        if (lo + len > rom.len) return false;
        const rooms = rom[lo .. lo + len];
        var seen: [256]u8 = @splat(0xff);
        var style_index: usize = 0;
        for (rooms, 0..) |room, cell| {
            decoded.rooms[dungeon][cell] = room;
            if (room == 15) continue;
            if (so + style_index >= rom.len) return false;
            const style = rom[so + style_index];
            if (@as(usize, style) * 4 + 3 >= map_tables.kDungMap_Tab23.len) return false;
            style_index += 1;
            if (seen[room] == 0xff) {
                var shape: u8 = 0;
                for (0..4) |q| {
                    if (map_tables.kDungMap_Tab23[@as(usize, style) * 4 + q] != 0xb00)
                        shape |= @as(u8, 8) >> @as(u3, @intCast(q));
                }
                seen[room] = shape;
            }
            decoded.shapes[dungeon][cell] = seen[room];
        }
    }
    decoded.valid = true;
    out.* = decoded;
    return true;
}

/// Box-filters both maps to n x n (n <= 256), once per size.
fn scaleMaps(gfx: *Gfx, n: usize) void {
    if (gfx.scaled_n == n) return;
    for (0..2) |w| {
        for (0..n) |py| {
            for (0..n) |px| {
                const sx0 = px * 256 / n;
                const sy0 = py * 256 / n;
                const sx1 = @max(sx0 + 1, (px + 1) * 256 / n);
                const sy1 = @max(sy0 + 1, (py + 1) * 256 / n);
                var r: u32 = 0;
                var g: u32 = 0;
                var b: u32 = 0;
                var cnt: u32 = 0;
                for (sy0..sy1) |sy| {
                    for (sx0..sx1) |sx| {
                        const c = gfx.map[w][sy * 256 + sx];
                        r += c >> 16;
                        g += (c >> 8) & 0xff;
                        b += c & 0xff;
                        cnt += 1;
                    }
                }
                // A little darker, so the markers stand out.
                gfx.scaled[w][py * n + px] = blend((r / cnt) << 16 | (g / cnt) << 8 | (b / cnt), 0, 60);
            }
        }
    }
    gfx.scaled_n = n;
}

fn romByte(rom: []const u8, ea: u32) u8 {
    const off = ((ea >> 16) & 0x7f) * 0x8000 + (ea & 0x7fff);
    return rom[off % rom.len];
}

fn snesColor(c: u16) u32 {
    const r: u32 = c & 31;
    const g: u32 = (c >> 5) & 31;
    const b: u32 = (c >> 10) & 31;
    return (r << 3 | r >> 2) << 16 | (g << 3 | g >> 2) << 8 | (b << 3 | b >> 2);
}

/// The game's LZ-style graphics compression, as rom.zig has it.
fn decomp(out: []u8, rom: []const u8, ea_in: u32) ?usize {
    var ea = ea_in;
    var n: usize = 0;
    const next = struct {
        fn f(r: []const u8, p: *u32) u8 {
            const b = romByte(r, p.*);
            p.* += 1;
            if (p.* & 0xffff == 0) p.* += 0x8000;
            return b;
        }
    }.f;
    for (0..4096) |_| {
        const b = next(rom, &ea);
        if (b == 0xff) return n;
        var cmd: u8 = undefined;
        var len: usize = undefined;
        if (b & 0xe0 != 0xe0) {
            cmd = b & 0xe0;
            len = b & 0x1f;
        } else {
            cmd = (b << 3) & 0xe0;
            len = (@as(usize, b & 3) << 8) | next(rom, &ea);
        }
        len += 1;
        if (n + len > out.len) return null;
        if (cmd == 0) {
            for (0..len) |i| out[n + i] = next(rom, &ea);
        } else if (cmd & 0x80 != 0) {
            var from: usize = next(rom, &ea);
            from |= @as(usize, next(rom, &ea)) << 8;
            for (0..len) |i| {
                if (from + i >= n + i) return null;
                out[n + i] = out[from + i];
            }
        } else if (cmd & 0x40 == 0) {
            @memset(out[n..][0..len], next(rom, &ea));
        } else if (cmd & 0x20 == 0) {
            const b1 = next(rom, &ea);
            const b2 = next(rom, &ea);
            for (0..len) |i| out[n + i] = if (i & 1 == 0) b1 else b2;
        } else {
            var v = next(rom, &ea);
            for (0..len) |i| {
                out[n + i] = v;
                v +%= 1;
            }
        }
        n += len;
    }
    return null;
}

/// Decodes the icons and maps out of a Japanese-based ROM (every
/// randomizer seed is). Anything that doesn't decode is left out and drawn
/// plainly instead, rather than failing the run.
pub fn loadGfx(gfx: *Gfx, rom: []const u8) void {
    gfx.* = .{};
    if (rom.len < 0x100000) return;

    if (!tryDungeonTables(&gfx.dungeon, rom, 0x8af615, 0x8afbf4))
        _ = tryDungeonTables(&gfx.dungeon, rom, 0x8af605, 0x8afbe4);

    // The inventory's tiles: sheets 106, 107 and 105, found through the
    // game's own pointer table (bank, high and low bytes in three arrays),
    // which the randomizer repoints to its redrawn HUD.
    const kSheetTable = 0x5033;
    icons: {
        for ([3]usize{ 106, 107, 105 }, 0..) |sheet, slot| {
            const ea = @as(u32, rom[kSheetTable + sheet]) << 16 |
                @as(u32, rom[kSheetTable + 0xdf + sheet]) << 8 |
                rom[kSheetTable + 0x1be + sheet];
            var buf: [0x800]u8 = undefined;
            const n = decomp(&buf, rom, ea) orelse break :icons;
            if (n != 0x800) break :icons;
            for (0..128) |t| {
                for (0..8) |y| {
                    const d0 = buf[t * 16 + y * 2];
                    const d1 = buf[t * 16 + y * 2 + 1];
                    for (0..8) |x| {
                        const sh: u3 = @intCast(7 - x);
                        gfx.tiles[(slot * 128 + t) * 64 + y * 8 + x] = ((d0 >> sh) & 1) | ((d1 >> sh) & 1) << 1;
                    }
                }
            }
        }
        for (0..8) |p| {
            for (1..4) |j| gfx.hud[p][j] = snesColor(std.mem.readInt(u16, &.{ romByte(rom, 0x9BD660 + @as(u32, @intCast(p * 4 + j)) * 2), romByte(rom, 0x9BD661 + @as(u32, @intCast(p * 4 + j)) * 2) }, .little));
        }
        gfx.have_icons = true;
    }

    // The world maps: 8bpp mode 7 tiles, the light world's 64x64 tilemap in
    // four quarters, and the dark world's 32x32 middle laid over it with the
    // other half of the palette.
    const kMapTiles = 0x18c000;
    const kLightMap = 0x0ac739;
    const kDarkMap = 0x0ad739;
    const kMapPalette = 0x0adb39;
    var tilemap: [2][64 * 64]u8 = undefined;
    for (0..4) |q| {
        const x0 = (q & 1) * 32;
        const y0 = (q >> 1) * 32;
        for (0..32) |row| {
            for (0..32) |col| tilemap[0][(y0 + row) * 64 + x0 + col] = romByte(rom, kLightMap + @as(u32, @intCast(q * 1024 + row * 32 + col)));
        }
    }
    tilemap[1] = tilemap[0];
    for (0..32) |row| {
        for (0..32) |col| tilemap[1][(16 + row) * 64 + 16 + col] = romByte(rom, kDarkMap + @as(u32, @intCast(row * 32 + col)));
    }
    for (0..2) |w| {
        var pal: [128]u32 = undefined;
        for (&pal, 0..) |*p, i| {
            const a = kMapPalette + @as(u32, @intCast((w * 128 + i) * 2));
            p.* = snesColor(@as(u16, romByte(rom, a)) | @as(u16, romByte(rom, a + 1)) << 8);
        }
        for (0..256) |yy| {
            for (0..256) |xx| {
                const x = xx + 128;
                const y = yy + 128;
                const tile: u32 = tilemap[w][(y / 8) * 64 + x / 8];
                const idx = romByte(rom, kMapTiles + tile * 64 + @as(u32, @intCast((y % 8) * 8 + x % 8)));
                gfx.map[w][yy * 256 + xx] = pal[idx & 0x7f];
            }
        }
    }
    gfx.have_maps = true;
}

// --------------------------------------------------------------- state

/// What the player has, read from the save data ($7EF000 on).
pub const State = struct {
    save: *const [0x500]u8,
    work_ram: ?*const [0x20000]u8 = null,

    fn at(self: State, off: u16) u8 {
        return self.save[off];
    }

    fn has(self: State, c: data.Check) bool {
        return self.save[c.off] & c.mask != 0;
    }

    fn done(self: State, checks: []const data.Check) usize {
        var n: usize = 0;
        for (checks) |c| {
            if (self.has(c)) n += 1;
        }
        return n;
    }

    fn inWorldDark(self: State) bool {
        return self.at(0x3ca) & 0x40 != 0;
    }

    /// The per-dungeon saved counter is updated on exit; while actively in
    /// that dungeon use the live HUD count instead. Transitional screens for
    /// the active dungeon are deliberately unknown rather than stale.
    fn keysHeld(self: State, d: data.Dungeon) ?u8 {
        if (d.keys_found < 0x4e0 or d.keys_found >= 0x4f0) return null;
        const index: u16 = d.keys_found - 0x4e0;
        const ram = self.work_ram orelse return null;
        const palace = ram[0x40c];
        if (palace != 0xff and palace < 32) {
            const active = if (palace == 2) @as(u8, 0) else palace >> 1;
            if (active == index) {
                if (ram[0x10] != 7) return null;
                const live = self.at(0x36f);
                return if (live == 0xff) null else live;
            }
        }
        const saved = self.at(0x37c + index);
        return if (saved == 0xff) null else saved;
    }

    /// A reviewed slot-zero locked staircase. Room flags persist as a
    /// little-endian word per room; slot zero is 0x8000. The saved word may
    /// lag the live flag while the player is still in the same room.
    /// A missing flag is not proof that the route is closed.
    fn slotZeroStairsOpen(self: State, room: u8) bool {
        if (self.at(@as(u16, room) * 2 + 1) & 0x80 != 0) return true;
        const ram = self.work_ram orelse return false;
        if (ram[0x10] != 7 or ram[0xa0] != room or ram[0xa1] != 0) return false;
        return ram[0x401] & 0x80 != 0;
    }
};

pub fn stateFrom(work_ram: *const [0x20000]u8) State {
    return .{ .save = work_ram[0xf000..][0..0x500], .work_ram = work_ram };
}

// ------------------------------------------------------------- drawing

/// Where the tracker draws: 0x00RRGGBB pixels, `pitch` pixels a row, and a
/// whole-number scale from layout units to pixels.
pub const Canvas = struct {
    px: [*]u32,
    pitch: usize,
    w: usize,
    h: usize,
    scale: usize,
    /// 0..256: how much of the tracker shows over what's already there.
    alpha: u32 = 256,

    /// A pixel in layout units.
    pub fn put2(self: Canvas, x: usize, y: usize, rgb: u32) void {
        self.rect(x, y, 1, 1, rgb);
    }

    pub fn put(self: Canvas, x: usize, y: usize, rgb: u32) void {
        if (x >= self.w or y >= self.h) return;
        const p = &self.px[y * self.pitch + x];
        if (self.alpha >= 256) {
            p.* = rgb;
        } else {
            p.* = blend(p.*, rgb, self.alpha);
        }
    }

    /// Fills a rectangle given in layout units.
    fn rect(self: Canvas, x: usize, y: usize, w: usize, h: usize, rgb: u32) void {
        for (y * self.scale..(y + h) * self.scale) |py| {
            for (x * self.scale..(x + w) * self.scale) |px| self.put(px, py, rgb);
        }
    }
};

fn blend(a: u32, b: u32, t: u32) u32 {
    var out: u32 = 0;
    inline for (.{ 16, 8, 0 }) |sh| {
        const ca = (a >> sh) & 0xff;
        const cb = (b >> sh) & 0xff;
        out |= ((ca * (256 - t) + cb * t) >> 8) << sh;
    }
    return out;
}

fn dim(rgb: u32) u32 {
    return blend(rgb, 0x101010, 190);
}

// ------------------------------------------------------------- options

/// Everything about the tracker a player can choose, from [Randomizer] in
/// zelda3.ini. The defaults are what a first-time player sees.
pub const Options = struct {
    size: Size = .large,
    /// Which side of the game the panel goes on.
    side: Side = .right,
    items: bool = true,
    dungeons: bool = true,
    maps: Maps = .both,
    names: Names = .full,
    keys: bool = true,
    /// Big key, map and compass.
    dungeon_items: bool = true,
    bosses: bool = true,
    prizes: Prizes = .map,
    /// Which medallion Misery Mire and Turtle Rock want: a spoiler, so off.
    medallions: bool = false,
    counter: bool = true,
    missing: Missing = .dim,
    cleared: Cleared = .grey,
    markers: Markers = .large,
    background: Background = .dark,
    /// The overlay's opacity, in percent.
    opacity: u8 = 80,
    corner: Corner = .bottom_right,
    /// Small draws the overlay a pixel a unit, large at the panel's size.
    overlay_size: OverlaySize = .small,
    legend: bool = true,

    pub const Size = enum { large, compact };
    pub const Side = enum { right, left, center };
    pub const Maps = enum { both, current, off };
    pub const Names = enum { full, short };
    pub const Prizes = enum { map, always, off };
    pub const Missing = enum { dim, hide };
    pub const Cleared = enum { grey, hide };
    pub const Markers = enum { large, small };
    pub const Background = enum { dark, black, green, magenta };
    pub const Corner = enum { bottom_right, bottom_left, top_right, top_left };
    pub const OverlaySize = enum { small, large };

    /// Sets one option from its zelda3.ini key (TrackerSize and so on) and
    /// value. False when either isn't one of ours.
    pub fn set(self: *Options, key: []const u8, value: []const u8) bool {
        const kPrefix = "Tracker";
        if (key.len <= kPrefix.len or !std.ascii.startsWithIgnoreCase(key, kPrefix)) return false;
        const name = key[kPrefix.len..];
        inline for (.{
            .{ "Size", "size" },                .{ "Side", "side" },
            .{ "Items", "items" },              .{ "Dungeons", "dungeons" },
            .{ "Maps", "maps" },                .{ "Names", "names" },
            .{ "Keys", "keys" },                .{ "DungeonItems", "dungeon_items" },
            .{ "Bosses", "bosses" },            .{ "Prizes", "prizes" },
            .{ "Medallions", "medallions" },    .{ "Counter", "counter" },
            .{ "Missing", "missing" },          .{ "Cleared", "cleared" },
            .{ "Markers", "markers" },          .{ "Background", "background" },
            .{ "Opacity", "opacity" },          .{ "Corner", "corner" },
            .{ "OverlaySize", "overlay_size" },
            .{ "Legend", "legend" },
        }) |entry| {
            if (std.ascii.eqlIgnoreCase(name, entry[0])) {
                const field = &@field(self, entry[1]);
                const T = @TypeOf(field.*);
                const v = std.mem.trim(u8, value, " \t%");
                switch (@typeInfo(T)) {
                    .bool => field.* = parseBool(v) orelse return false,
                    .int => field.* = @intCast(std.math.clamp(std.fmt.parseInt(i32, v, 10) catch return false, 0, 100)),
                    .@"enum" => field.* = enumByName(T, v) orelse return false,
                    else => unreachable,
                }
                return true;
            }
        }
        return false;
    }
};

fn parseBool(v: []const u8) ?bool {
    for ([_][]const u8{ "1", "true", "on", "yes" }) |s| if (std.ascii.eqlIgnoreCase(v, s)) return true;
    for ([_][]const u8{ "0", "false", "off", "no" }) |s| if (std.ascii.eqlIgnoreCase(v, s)) return false;
    return null;
}

/// An enum value by name, with - standing in for _ the way the ini writes it.
fn enumByName(comptime T: type, v: []const u8) ?T {
    const info = @typeInfo(T).@"enum";
    inline for (info.field_names, info.field_values) |name, value| {
        if (name.len == v.len) {
            var same = true;
            for (name, v) |a, b| {
                const bb = if (b == '-') '_' else std.ascii.toLower(b);
                if (a != bb) same = false;
            }
            if (same) return @enumFromInt(value);
        }
    }
    return null;
}

/// What the tracker draws from: the graphics, the save data, the options
/// and, when the seed could be read, what it says about itself.
pub const Context = struct {
    gfx: *Gfx,
    st: State,
    opts: Options = .{},
    info: ?*const seed_info.Info = null,
};

// ------------------------------------------------------------- layout

/// The panel is always as tall as the game.
pub const kHeight = 224;
pub const kCompactWidth = 192;
/// The large layout: items and dungeons on the left, the maps on the right.
pub const kLeftWidth = 180;
pub const kMapsWidth = 110;
pub const kMaxWidth = kLeftWidth + kMapsWidth;

const Size2 = struct { w: usize, h: usize };

/// How big the tracker is drawn with these options, in layout units:
/// the panel and the window with maps, the overlay without.
pub fn size(o: Options, with_maps: bool) Size2 {
    const maps = with_maps and o.maps != .off;
    switch (o.size) {
        .compact => {
            var h: usize = 2;
            if (o.items) h += 82;
            if (o.dungeons or o.counter) h += 52;
            return .{ .w = kCompactWidth, .h = if (maps) kHeight else @max(h, 20) };
        },
        .large => {
            const left = o.items or o.dungeons or o.counter or !maps;
            const w: usize = (if (left) @as(usize, kLeftWidth) else 0) + (if (maps) @as(usize, kMapsWidth) else 0);
            return .{ .w = w, .h = if (maps) kHeight else @max(leftHeight(o), 20) };
        },
    }
}

/// How far down the large layout's left column goes.
fn leftHeight(o: Options) usize {
    var y: usize = 1;
    if (o.counter) y += 10;
    if (o.items) y += 82;
    if (o.dungeons) y += 9 + data.kDungeons.len * 9 + 1;
    return y;
}

// ------------------------------------------------------------- drawing

const Palette = struct { bg: u32, cell: u32, cell_on: u32 };

fn palette(b: Options.Background) Palette {
    return switch (b) {
        .dark => .{ .bg = 0x10141c, .cell = 0x1c2230, .cell_on = 0x2c3850 },
        .black => .{ .bg = 0x000000, .cell = 0x141418, .cell_on = 0x262a34 },
        // Keyed out by streaming software; the cells stay, as dark boxes.
        .green => .{ .bg = 0x00ff00, .cell = 0x1c2230, .cell_on = 0x2c3850 },
        .magenta => .{ .bg = 0xff00ff, .cell = 0x1c2230, .cell_on = 0x2c3850 },
    };
}

const kText: u32 = 0xf0f0f4;
const kDim: u32 = 0x78808e;
const kFaint: u32 = 0x3a4252;
const kGood: u32 = 0x60d860;
const kGold: u32 = 0xf0c840;
const kBad: u32 = 0xe05050;
const kDone: u32 = 0x565e6a;
const kTodo: u32 = 0x60e0ff;
const kHeading: u32 = 0x9ad0ff;
const kMapColor: u32 = 0x78a8f0;
const kCompassColor: u32 = 0xf09050;

/// Draws a 16x16 inventory icon (four tile words, as the game's tables have
/// them) with its top left at x, y in layout units.
fn icon(cv: Canvas, gfx: *const Gfx, words: [4]u16, x: usize, y: usize, owned: bool) void {
    if (!gfx.have_icons) {
        cv.rect(x + 2, y + 2, 12, 12, if (owned) kText else kFaint);
        return;
    }
    for (words, 0..) |w, k| {
        const tile: usize = w & 0x3ff;
        if (tile >= 384) continue;
        const pal: usize = (w >> 10) & 7;
        const hflip = w & 0x4000 != 0;
        const vflip = w & 0x8000 != 0;
        const tx = x + (k & 1) * 8;
        const ty = y + (k >> 1) * 8;
        for (0..8) |py| {
            for (0..8) |px| {
                const sx = if (hflip) 7 - px else px;
                const sy = if (vflip) 7 - py else py;
                const v = gfx.tiles[tile * 64 + sy * 8 + sx];
                if (v == 0) continue;
                var rgb = gfx.hud[pal][v];
                if (!owned) rgb = dim(rgb);
                for (0..cv.scale) |dy| {
                    for (0..cv.scale) |dx| cv.put((tx + px) * cv.scale + dx, (ty + py) * cv.scale + dy, rgb);
                }
            }
        }
    }
}

fn item(table: anytype, i: usize) [4]u16 {
    return table[@min(i, table.len - 1)].v;
}

// A 3x5 font for the labels: each glyph is five rows of three bits.
const kGlyphs = " 0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZ/+-:.?'";
const kFont = [_]u15{
    0o00000, // space
    0o75557, 0o26227, 0o71747, 0o71717, 0o55711, 0o74717, 0o74757, 0o71111, 0o75757, 0o75717, // 0-9
    0o25755, 0o65656, 0o34443, 0o65556, 0o74647, 0o74644, 0o34553, 0o55755, 0o72227, 0o11153, // A-J
    0o55655, 0o44447, 0o57755, 0o65555, 0o25552, 0o65644, 0o25563, 0o65655, 0o34216, 0o72222, // K-T
    0o55557, 0o55552, 0o55775, 0o55255, 0o55222, 0o71247, // U-Z
    0o11244, 0o02720, 0o00700, 0o02020, 0o00002, 0o61202, 0o22000, // / + - : . ? '
};

/// Text in layout units at the canvas scale (glyphs are 4 units apart).
pub fn text(cv: Canvas, x: usize, y: usize, s: []const u8, rgb: u32) void {
    for (s, 0..) |ch, i| {
        const g = std.mem.indexOfScalar(u8, kGlyphs, std.ascii.toUpper(ch)) orelse continue;
        const bits = kFont[g];
        for (0..5) |row| {
            for (0..3) |col| {
                const shift: u4 = @intCast((4 - row) * 3 + (2 - col));
                if (bits >> shift & 1 != 0) cv.rect(x + i * 4 + col, y + row, 1, 1, rgb);
            }
        }
    }
}

/// Text with a black shadow, for putting over icons and maps.
fn shadowText(cv: Canvas, x: usize, y: usize, s: []const u8, rgb: u32) void {
    text(cv, x + 1, y + 1, s, 0x000000);
    text(cv, x, y, s, rgb);
}

fn fmt(buf: []u8, comptime f: []const u8, args: anytype) []const u8 {
    return std.fmt.bufPrint(buf, f, args) catch "?";
}

/// Full heart containers and the pieces toward the next one.
fn heartText(buf: []u8, st: State) []const u8 {
    return fmt(buf, "{d} {d}/4", .{ st.at(0x36c) / 8, st.at(0x36b) & 3 });
}

// Small pictures for the dungeon table, 7x7, a bit a pixel (bit 6 leftmost).
const Glyph = [7]u7;
const kKeyGlyph = Glyph{ 0b0011100, 0b0010100, 0b0011100, 0b0001000, 0b0001100, 0b0001000, 0b0001100 };
const kBigKeyGlyph = Glyph{ 0b0111110, 0b0100010, 0b0111110, 0b0001000, 0b0001110, 0b0001000, 0b0001110 };
const kMapGlyph = Glyph{ 0b1111111, 0b1000001, 0b1011101, 0b1000001, 0b1011001, 0b1000001, 0b1111111 };
const kCompassGlyph = Glyph{ 0b0011100, 0b0100010, 0b1001001, 0b1011101, 0b1001001, 0b0100010, 0b0011100 };
const kSkullGlyph = Glyph{ 0b0111110, 0b1111111, 0b1001001, 0b1111111, 0b0110110, 0b0101010, 0b0000000 };
const kCrystalGlyph = Glyph{ 0b0001000, 0b0011100, 0b0111110, 0b1111111, 0b0111110, 0b0011100, 0b0001000 };
const kPendantGlyph = Glyph{ 0b0011100, 0b0100010, 0b0011100, 0b0111110, 0b0111110, 0b0011100, 0b0001000 };

fn glyph(cv: Canvas, x: usize, y: usize, g: Glyph, rgb: u32) void {
    for (g, 0..) |row, ry| {
        for (0..7) |rx| {
            if (row >> @intCast(6 - rx) & 1 != 0) cv.rect(x + rx, y + ry, 1, 1, rgb);
        }
    }
}

/// A dungeon's prize as the tracker shows it: a glyph and its color, when
/// the options and what the player has found allow it to be known.
fn prizeLook(ctx: Context, di: usize) ?struct { g: Glyph, color: u32 } {
    if (ctx.opts.prizes == .off or di >= seed_info.kPrizeDungeons.len) return null;
    const info = ctx.info orelse return null;
    if (ctx.opts.prizes == .map and !ctx.st.has(data.kDungeons[di].map)) return null;
    return switch (info.prizes[di]) {
        .unknown => null,
        .green_pendant => .{ .g = kPendantGlyph, .color = 0x50d050 },
        .blue_pendant => .{ .g = kPendantGlyph, .color = 0x5890ff },
        .red_pendant => .{ .g = kPendantGlyph, .color = 0xf05050 },
        .crystal5, .crystal6 => .{ .g = kCrystalGlyph, .color = 0xff6070 },
        else => .{ .g = kCrystalGlyph, .color = 0x80c8ff },
    };
}


// Preliminary map logic: only normal, glitchless, unshuffled seeds.
// Unimplemented or uncertain cases use the blue unknown marker.
const MapAccess = enum { available, partial, blocked, done, unknown };
fn pilotSupported(info: ?*const seed_info.Info, st: State) bool {
    const i = info orelse return false;
    if (!std.mem.eql(u8, i.logic, "No Glitches") or !std.mem.eql(u8, i.game_type, "Item Randomizer")) return false;
    if (!std.mem.eql(u8, i.mode, "Open") and !std.mem.eql(u8, i.mode, "Standard")) return false;
    if (i.pseudo_boots or i.retro_keys) return false;
    // Progress 1 follows the uncle's item; Zelda reaches Sanctuary at 2.
    // Until rescue is complete the normal overworld route logic is unsafe.
    return !std.mem.eql(u8, i.mode, "Standard") or st.at(0x3c5) >= 2;
}
fn accessColor(access: MapAccess) u32 {
    return switch (access) { .available => kGood, .partial => kGold, .blocked => kBad, .done => kDone, .unknown => kTodo };
}
fn pilotLocation(st: State, loc: data.Location, supported: bool) MapAccess {
    return pilotLocationWithPlacement(st, loc, supported, .unknown);
}
fn pilotLocationWithPlacement(st: State, loc: data.Location, supported: bool, placement: seed_info.Placement) MapAccess {
    return pilotLocationWithSettings(st, loc, supported, placement, false);
}
fn pilotLocationWithSettings(st: State, loc: data.Location, supported: bool, placement: seed_info.Placement, swordless: bool) MapAccess {
    if (st.done(loc.checks) == loc.checks.len) return .done;
    if (!supported) return .unknown;
    if (std.mem.eql(u8, loc.name, "Flute Spot")) return if (st.at(0x34c) == 1 or st.at(0x38c) & 0x04 != 0) .available else .blocked;
    if (std.mem.eql(u8, loc.name, "Lumberjack Tree")) return if (st.at(0x355) != 0 and st.at(0x3c5) >= 3) .available else .blocked;
    // These normal-world checks have no item prerequisites in the pack.
    const free = [_][]const u8{ "Link's House", "Tavern", "Mushroom", "Lost Woods Hideout" };
    for (free) |name| if (std.mem.eql(u8, loc.name, name)) return .available;
    if (std.mem.eql(u8, loc.name, "Library") or std.mem.eql(u8, loc.name, "Bonk Rock"))
        return if (st.at(0x355) != 0) .available else .blocked;
    if (std.mem.eql(u8, loc.name, "Sick Kid")) {
        for (0..4) |i| if (st.at(0x35c + @as(u16, @intCast(i))) != 0) return .available;
        return .blocked;
    }
    // Additional standard overworld checks. Unknown means a possible refill
    // or route that this first pass cannot establish, not a blocked check.
    const name = loc.name;
    const boots = st.at(0x355) != 0;
    const flippers = st.at(0x356) != 0;
    const pearl = st.at(0x357) != 0;
    const hammer = st.at(0x34b) != 0;
    const hookshot = st.at(0x342) != 0;
    const glove = st.at(0x354) >= 1;
    const mitt = st.at(0x354) >= 2;
    const mirror = st.at(0x353) >= 2;
    const aga = st.at(0x3c5) >= 3;
    // In the supported normal world the inactive flute can be activated in
    // the village. The shared slot may instead currently show the shovel.
    const flute = st.at(0x34c) == 2 or st.at(0x34c) == 3 or st.at(0x38c) & 0x03 != 0;
    const lamp = st.at(0x34a) != 0;
    const rupees = @as(u16, st.at(0x360)) | (@as(u16, st.at(0x361)) << 8);
    const mountain = flute or (glove and lamp);
    const east_mountain = mountain and (hookshot or (mirror and hammer));
    const nw_dark = pearl and (mitt or (glove and hammer) or (aga and hookshot and (flippers or glove or hammer)));
    const south_dark = pearl and (mitt or (glove and hammer) or (aga and hammer) or (aga and hookshot and (flippers or glove)));
    // The generator's no-glitches item logic assumes bombs can be acquired;
    // zero bombs in the live counter does not put these checks out of logic.
    const bomb_checks = [_][]const u8{ "Kakariko Well", "Blind's Hut", "Chicken House", "Aginah's Cave", "Ice Rod Cave", "Sahasrahla's Hut", "Mini Moldorm Cave" };
    for (bomb_checks) |item_name| if (std.mem.eql(u8, name, item_name)) return .available;
    if (std.mem.eql(u8, name, "Bottle Merchant")) return if (rupees >= 100) .available else .unknown;
    if (std.mem.eql(u8, name, "Race Game")) return if (rupees >= 20) .available else .unknown;
    if (std.mem.eql(u8, name, "King Zora")) {
        if (!glove and !flippers) return .blocked;
        return if (rupees >= 500) .available else .unknown;
    }
    if (std.mem.eql(u8, name, "Sunken Treasure")) return .available;
    if (std.mem.eql(u8, name, "Magic Bat")) {
        // In normal no-glitches logic powder is mandatory. The alternate
        // entrance is the Dark World peg area and a return with the mirror.
        const powder = st.at(0x38c) & 0x10 != 0;
        return required(powder and (hammer or (mirror and mitt and nw_dark)));
    }
    if (std.mem.eql(u8, name, "King's Tomb")) return required(boots and (mitt or (mirror and nw_dark)));
    if (std.mem.eql(u8, name, "Desert Ledge"))
        return required(st.at(0x34e) != 0 or (flute and mitt and mirror));
    if (std.mem.eql(u8, name, "Lake Hylia Island"))
        return required(flippers and pearl and mirror and (aga or mitt or (glove and hammer)));
    if (std.mem.eql(u8, name, "Hobo") or std.mem.eql(u8, name, "Waterfall Fairy") or std.mem.eql(u8, name, "Zora's Ledge"))
        return if (flippers) .available else .blocked;
    if (std.mem.eql(u8, name, "Sahasrahla")) return if (st.at(0x374) & 4 != 0) .available else .blocked;
    if (std.mem.eql(u8, name, "Master Sword Pedestal")) {
        if (st.at(0x374) & 7 != 7) return .blocked;
        // Basic placement needs the Book; advanced does not. Placement is
        // not reliably encoded in the seed metadata currently available.
        if (st.at(0x34e) != 0 or placement == .advanced) return .available;
        return if (placement == .basic) .blocked else .unknown;
    }
    if (std.mem.eql(u8, name, "Potion Shop")) {
        // The witch consumes the mushroom but remembers the hand-in as a
        // room flag. The reward remains accessible until it is collected.
        return if (st.at(0x344) == 1 or st.at(0x38c) & 0x20 != 0 or st.at(0x212) & 0x80 != 0) .available else .blocked;
    }
    if (std.mem.eql(u8, name, "Link's Uncle")) {
        // The secret passage is reachable after the uncle's reward; leave
        // the uncle itself unknown until its spawn rules are verified.
        return if (st.has(loc.checks[0]) and !st.has(loc.checks[1])) .available else .unknown;
    }
    if (std.mem.eql(u8, name, "Mimic Cave")) {
        // The normal route exits Turtle Rock; the generator requires two
        // keys in addition to the mirror and hammer. Only claim a sufficient
        // advanced-placement route when two unused keys are actually held.
        if (!mirror or !hammer or !pearl or !mitt or !mountain or st.at(0x350) == 0) return .blocked;
        const held = st.keysHeld(data.kDungeons[9]);
        const sword = st.at(0x359) >= 1 and st.at(0x359) <= 4;
        const all_medallions = st.at(0x347) != 0 and st.at(0x348) != 0 and st.at(0x349) != 0;
        if (placement == .advanced and flute and (sword or swordless) and all_medallions and held != null and held.? >= 2) return .available;
        return .unknown;
    }
    if (std.mem.eql(u8, name, "Spike Cave")) {
        if (!pearl or !glove or !hammer or !mountain) return .blocked;
        if (st.at(0x352) == 0 and st.at(0x351) == 0) return .blocked;
        // The generator needs two magic bars with the cape. Half or quarter
        // magic establishes that without relying on bottle refill settings.
        if (st.at(0x352) != 0 and st.at(0x37b) != 0) return .available;
        // Byrna invulnerability and bottle refills vary by seed settings.
        return .unknown;
    }
    if (std.mem.eql(u8, name, "Pyramid Fairy")) {
        // A sufficient normal-world route: lift a rock to the dark world,
        // take the super bomb across the hammer bridge, then open the cave.
        // If the cave is already open or another route is used, keep unknown
        // until the corresponding world flag has been verified.
        const red_crystals = st.at(0x37a) & 0x05 == 0x05;
        const smith_home = st.at(0x3c9) & 0x20 != 0;
        // The big bomb permanently opens the entrance. Once its overworld
        // event flag is set, returning only needs a route to the pyramid in
        // human form; payment and the bomb shop need not be repeated.
        const cave_open = st.at(0x2db) & 0x02 != 0;
        const pyramid_human = pearl and (aga or (glove and hammer) or (mitt and flippers));
        if (cave_open and pyramid_human) return .available;
        if (!cave_open and !red_crystals) return .blocked;
        return if (pearl and glove and hammer and red_crystals and smith_home and rupees >= 100) .available else .unknown;
    }
    // These normal-world no-glitches routes are complete for the connector's
    // supported item randomizer. Missing mandatory items mean blocked.
    if (std.mem.eql(u8, name, "C-Shaped House") or std.mem.eql(u8, name, "Brewery")) return required(nw_dark);
    if (std.mem.eql(u8, name, "Hammer Pegs")) return required(nw_dark and mitt and hammer);
    if (std.mem.eql(u8, name, "Stumpy") or std.mem.eql(u8, name, "Hype Cave")) return required(south_dark);
    if (std.mem.eql(u8, name, "Cave 45")) return required(south_dark and mirror);
    if (std.mem.eql(u8, name, "Graveyard Ledge")) return required(nw_dark and mirror);
    if (std.mem.eql(u8, name, "Pyramid")) return required(aga or (pearl and ((glove and hammer) or (mitt and flippers))));
    if (std.mem.eql(u8, name, "Spectacle Rock Cave")) return required(mountain);
    if (std.mem.eql(u8, name, "Spectacle Rock")) return required(mountain and mirror);
    if (std.mem.eql(u8, name, "Spiral Cave")) return required(east_mountain);
    if (std.mem.eql(u8, name, "Hookshot Cave")) return required(east_mountain and mitt and pearl and hookshot);
    if (std.mem.eql(u8, name, "Hookshot Cave (Bottom)")) {
        if (!(east_mountain and mitt and pearl)) return .blocked;
        if (hookshot or (boots and placement == .advanced)) return .available;
        return if (placement == .basic) .blocked else .unknown;
    }
    if (std.mem.eql(u8, name, "Superbunny Cave")) return required(east_mountain and mitt and pearl);
    if (std.mem.eql(u8, name, "Floating Island")) return required(east_mountain and pearl and mitt and mirror);
    if (std.mem.eql(u8, name, "Checkerboard Cave")) return required(flute and mitt and mirror);
    if (std.mem.eql(u8, name, "Mire Shed")) return required(flute and mitt and pearl);
    if (std.mem.eql(u8, name, "Paradox Cave")) return required(east_mountain);
    if (std.mem.eql(u8, name, "Chest Game")) return if (!nw_dark) .blocked else if (rupees >= 30) .available else .unknown;
    if (std.mem.eql(u8, name, "Digging Game")) return if (!south_dark) .blocked else if (rupees >= 80) .available else .unknown;
    if (std.mem.eql(u8, name, "Catfish"))
        return required(pearl and ((mitt and flippers) or (glove and hammer) or (aga and glove)));
    if (std.mem.eql(u8, name, "Lost Old Man")) return required(mountain and lamp);
    if (std.mem.eql(u8, name, "Bumper Cave Ledge")) {
        if (!nw_dark or !glove or st.at(0x352) == 0) return .blocked;
        if (hookshot or placement == .advanced) return .available;
        return if (placement == .basic) .blocked else .unknown;
    }
    if (std.mem.eql(u8, name, "Blacksmith") or std.mem.eql(u8, name, "Purple Chest")) {
        if (!nw_dark or !mitt) return .blocked;
        if (!mirror and placement == .basic) return .blocked;
        if (!mirror and placement == .unknown) return .unknown;
        // The chest's precise smith-return event is still not proved by the
        // reward flag; don't assume it has spawned before that flag is set.
        if (std.mem.eql(u8, name, "Purple Chest") and st.at(0x411) & 0x04 == 0) return .unknown;
        return .available;
    }
    const master_sword = st.at(0x359) >= 2 and st.at(0x359) <= 4;
    const can_read_tablet = master_sword or (swordless and hammer);
    const book = st.at(0x34e) != 0;
    if (std.mem.eql(u8, name, "Ether Tablet"))
        return required(mountain and (mirror or (hookshot and hammer)) and book and can_read_tablet);
    if (std.mem.eql(u8, name, "Bombos Tablet"))
        return required(south_dark and mirror and book and can_read_tablet);
    return .unknown;
}
// EmoTracker requires both the bow inventory flag and the item slot. If
// they disagree, treat the boss requirement as uncertain instead of guessing.
fn bowAvailable(st: State) ?bool {
    const flagged = st.at(0x38e) & 0x80 != 0;
    const in_slot = st.at(0x340) != 0;
    if (flagged != in_slot) return null;
    return flagged;
}

fn easternAccess(st: State, d: data.Dungeon, supported: bool) MapAccess {
    return easternAccessWithPlacement(st, d, supported, .unknown);
}
fn easternAccessWithPlacement(st: State, d: data.Dungeon, supported: bool, placement: seed_info.Placement) MapAccess {
    return easternAccessWithLocalKey(st, d, supported, placement, false);
}
fn easternAccessWithLocalKey(st: State, d: data.Dungeon, supported: bool, placement: seed_info.Placement, local_key_proven: bool) MapAccess {
    if (st.done(d.checks) == d.checks.len) return .done;
    if (!supported) return .unknown;
    const bow_state = bowAvailable(st);
    const bow = bow_state orelse false;
    const lamp = st.at(0x34a) != 0;
    const bigkey = st.has(d.big_key) or local_key_proven;
    // The five chest flags are room-number times two, boss flag is separate.
    const checks = [_]data.Check{
        .{ .off = 0x172, .mask = 0x10 }, // cannonball
        .{ .off = 0x154, .mask = 0x10 }, // map
        .{ .off = 0x150, .mask = 0x10 }, // compass
        .{ .off = 0x152, .mask = 0x10 }, // big chest
        .{ .off = 0x170, .mask = 0x10 }, // big key chest
        .{ .off = 0x191, .mask = 0x08 }, // boss
    };
    if (bigkey and bow_state == null and !st.has(checks[5])) return .unknown;
    // Without the lamp, fire-rod access depends on item-placement logic,
    // which the current seed metadata does not identify reliably.
    if (!lamp and st.at(0x345) != 0 and bigkey and bow and !st.has(checks[5]) and placement == .unknown) return .unknown;
    // Low arrow supply may still be refillable; avoid claiming certainty.
    if (bigkey and bow and st.at(0x377) < 6 and !st.has(checks[5])) return .unknown;
    const boss_light = lamp or (placement == .advanced and st.at(0x345) != 0);
    const reachable = [_]bool{ true, true, true, bigkey, lamp, bigkey and bow and boss_light };
    var remaining: usize = 0;
    var available: usize = 0;
    for (checks, reachable) |check, can_get| {
        if (!st.has(check)) { remaining += 1; if (can_get) available += 1; }
    }
    if (available == 0) return .blocked;
    if (available == remaining) return .available;
    return .partial;
}
// Combine each remaining check. An unknown key or room keeps the marker blue
// unless at least one remaining check is known reachable and another blocked.
fn remainingAccess(st: State, d: data.Dungeon, states: []const MapAccess) MapAccess {
    if (states.len != d.checks.len) return .unknown;
    var can: usize = 0;
    var cannot: usize = 0;
    var uncertain: usize = 0;
    for (d.checks, states) |check, state| {
        if (st.has(check)) continue;
        switch (state) {
            .available => can += 1,
            .blocked => cannot += 1,
            else => uncertain += 1,
        }
    }
    if (can == 0 and cannot == 0 and uncertain == 0) return .done;
    if (can != 0 and cannot != 0) return .partial;
    if (uncertain != 0) return .unknown;
    if (can == 0) return .blocked;
    return .available;
}
fn required(ok: bool) MapAccess { return if (ok) .available else .blocked; }

fn mapDungeonAccess(st: State, d: data.Dungeon, supported: bool) MapAccess {
    return mapDungeonAccessWithSettings(st, d, supported, 7, .unknown, false);
}
fn mapDungeonAccessWithSettings(st: State, d: data.Dungeon, supported: bool, tower_requirement: u8, placement: seed_info.Placement, swordless: bool) MapAccess {
    return mapDungeonAccessWithLocalKey(st, d, supported, tower_requirement, placement, swordless, false);
}
fn mapDungeonAccessWithLocalKey(st: State, d: data.Dungeon, supported: bool, tower_requirement: u8, placement: seed_info.Placement, swordless: bool, local_key_proven: bool) MapAccess {
    if (std.mem.eql(u8, d.name, "Eastern Palace")) return easternAccessWithPlacement(st, d, supported, placement);
    if (st.done(d.checks) == d.checks.len) return .done;
    if (!supported) return .unknown;
    const name = d.name;
    const glove = st.at(0x354) >= 1;
    const mitt = st.at(0x354) >= 2;
    const hammer = st.at(0x34b) != 0;
    const hookshot = st.at(0x342) != 0;
    const pearl = st.at(0x357) != 0;
    const mirror = st.at(0x353) >= 2;
    const flippers = st.at(0x356) != 0;
    const aga = st.at(0x3c5) >= 3;
    const flute = st.at(0x34c) == 2 or st.at(0x34c) == 3 or st.at(0x38c) & 0x03 != 0;
    const lamp = st.at(0x34a) != 0;
    const mountain = flute or (glove and lamp);
    const northwest = pearl and (mitt or (glove and hammer) or (aga and hookshot and (flippers or glove or hammer)));
    const south = pearl and (mitt or (glove and hammer) or (aga and hammer) or (aga and hookshot and (flippers or glove)));
    // A red marker here only means the entrance cannot be reached in this
    // supported game mode. Once it can, blue remains until the remaining
    // individual chest and boss requirements have been verified.
    if (std.mem.eql(u8, name, "Desert Palace")) {
        if (st.at(0x34e) == 0 and !(flute and mitt and mirror)) return .blocked;
        const bigkey = st.has(d.big_key) or local_key_proven;
        const boots = st.at(0x355) != 0;
        const fire = lamp or st.at(0x345) != 0;
        const held = st.keysHeld(d);
        const sword = st.at(0x359) >= 1 and st.at(0x359) <= 4;
        const combat = sword or hammer or st.at(0x350) != 0 or st.at(0x345) != 0;
        // Leave the boss uncertain if its one held key might instead be
        // needed by an unfinished front key-chest route.
        const boss: MapAccess = if (!bigkey or !glove or !fire) .blocked else if (held != null and held.? > 0 and combat and
            st.has(d.checks[3]) and st.has(d.checks[4])) .available else .unknown;
        var states = [_]MapAccess{ required(bigkey), required(boots), .available, .unknown, .unknown, boss };
        if (held != null and held.? > 0) {
            states[3] = .available; // Compass Chest
            if (combat) states[4] = .available; // Big Key Chest
            // Do not promise both routes with one key until their door
            // history and any key in a chest are established.
            if (held.? == 1 and !st.has(d.checks[3]) and !st.has(d.checks[4])) states[4] = .unknown;
        }
        return remainingAccess(st, d, &states);
    } else if (std.mem.eql(u8, name, "Tower of Hera")) {
        if (!mountain or !(mirror or (hookshot and hammer))) return .blocked;
        const bigkey = st.has(d.big_key) or local_key_proven;
        const fire = lamp or st.at(0x345) != 0;
        const sword = st.at(0x359) >= 1 and st.at(0x359) <= 4;
        const held = st.keysHeld(d);
        // The Hera lobby basement stair is room 0x77, slot zero.
        const basement_open = (held != null and held.? > 0) or st.slotZeroStairsOpen(0x77);
        const key_check: MapAccess = if (!fire) .blocked else if (basement_open) .available else .unknown;
        // On the normal Hera entrance route, both the compass chest and
        // big chest require the big key and no small-key door.
        const upper: MapAccess = required(bigkey);
        // Moldorm accepts a sword or hammer; the normal upper route only
        // requires the big key, subject to shuffled map/compass handling.
        const boss: MapAccess = required(bigkey and (sword or hammer));
        const states = [_]MapAccess{ .available, .available, key_check, upper, upper, boss };
        return remainingAccess(st, d, &states);
    } else if (std.mem.eql(u8, name, "Palace of Darkness")) {
        if (!pearl or !(aga or (glove and hammer) or (mitt and flippers))) return .blocked;
        const money = @as(u16, st.at(0x360)) | (@as(u16, st.at(0x361)) << 8);
        // Kiki's fee may already have been paid, so low money is uncertain.
        if (money < 110) return .unknown;
        var states: [14]MapAccess = @splat(.unknown);
        states[0] = .available;
        const bow = bowAvailable(st);
        // The map chest and arena ledge require the bow. With arrows in
        // hand these are reachable without spending a dungeon key.
        const bow_chest: MapAccess = if (bow == null) .unknown else if (!bow.?) .blocked else if (st.at(0x377) != 0) .available else .unknown;
        states[1] = bow_chest; states[2] = bow_chest;
        if (hammer and bow_chest == .available) { states[3] = .available; states[5] = .available; }
        const bigkey = st.has(d.big_key);
        if (!lamp or !bigkey) states[6] = .blocked; // Big Chest
        if (!lamp) { states[9] = .blocked; states[10] = .blocked; } // Dark Maze
        if (!lamp and (st.at(0x345) == 0 or placement == .basic)) {
            states[11] = .blocked; states[12] = .blocked; // Dark Basement
        }
        if (!hammer or !lamp or !bigkey or (bow != null and !bow.?)) states[13] = .blocked;
        return remainingAccess(st, d, &states);
    } else if (std.mem.eql(u8, name, "Swamp Palace")) {
        if (!south or !mirror or !flippers) return .blocked;
        const bigkey = st.has(d.big_key);
        const key = st.keysHeld(d);
        // The Swamp entrance stair is room 0x28, slot zero.
        const key_proven = (key != null and key.? > 0) or st.slotZeroStairsOpen(0x28);
        // The generator assumes bombs can be obtained. A held key proves
        // the route; zero keys does not prove the door is still locked.
        const bomb_map: MapAccess = if (key_proven) .available else .unknown;
        const behind_hammer: MapAccess = if (!hammer) .blocked else if (key_proven) .available else .unknown;
        const flooded: MapAccess = if (!hammer or !hookshot) .blocked else if (key_proven) .available else .unknown;
        const big_chest: MapAccess = if (!hammer or !bigkey) .blocked else if (key_proven) .available else .unknown;
        // Hammer and hookshot satisfy Arrghus's combat requirement. Basic
        // placement also requires a master sword unless the seed is swordless.
        const sword = st.at(0x359);
        const boss_combat_proven = placement == .advanced or swordless or (sword >= 2 and sword <= 4);
        const boss: MapAccess = if (!hammer or !hookshot) .blocked else if (key_proven and boss_combat_proven) .available else .unknown;
        const states = [_]MapAccess{ .available, bomb_map, big_chest, behind_hammer,
            behind_hammer, behind_hammer, flooded, flooded, flooded, boss };
        return remainingAccess(st, d, &states);
    } else if (std.mem.eql(u8, name, "Skull Woods")) {
        if (!northwest) return .blocked;
        const bigkey = st.has(d.big_key);
        const fire = st.at(0x345) != 0;
        const sword_level = st.at(0x359);
        const sword = sword_level >= 1 and sword_level <= 4;
        // Bridge Room only needs the fire rod and human form in the
        // supported no-glitches route; the boss needs a sword unless swordless.
        const bridge: MapAccess = if (fire) .available else .blocked;
        const held = st.keysHeld(d);
        // Three held keys satisfy the generator's final-section key count.
        // A master sword works in both placement modes; Advanced also permits
        // a basic sword or a hammer in a swordless seed.
        const combat = (sword_level >= 2 and sword_level <= 4) or
            (placement == .advanced and (sword or (swordless and hammer)));
        const boss: MapAccess = if (!fire or (!sword and !swordless)) .blocked else if (held != null and held.? >= 3 and combat) .available else .unknown;
        const states = [_]MapAccess{ .available, .available, .available, .available,
            required(bigkey), .available, bridge, boss };
        return remainingAccess(st, d, &states);
    } else if (std.mem.eql(u8, name, "Thieves' Town")) {
        if (!northwest) return .blocked;
        const bigkey = st.has(d.big_key) or local_key_proven;
        // One held key is sufficient to open this chest's door. With no
        // key the door may already be open, so keep that case unknown.
        const held = st.keysHeld(d);
        var big_chest: MapAccess = if (!bigkey or !hammer) .blocked else if (held != null and held.? > 0) .available else .unknown;
        const attic: MapAccess = if (!bigkey) .blocked else if (held != null and held.? > 0) .available else .unknown;
        // One key may be needed for either of two doors. Unless one check is
        // already done, don't promise that both can be collected without
        // knowing opened-door history or the item inside the big chest.
        if (big_chest == .available and attic == .available and held.? == 1 and
            !st.has(d.checks[4]) and !st.has(d.checks[6])) big_chest = .unknown;
        const sword = st.at(0x359) >= 1 and st.at(0x359) <= 4;
        const byrna = st.at(0x351) != 0;
        const cape = st.at(0x352) != 0;
        const combat = sword or hammer or st.at(0x350) != 0 or byrna;
        const basic_combat = swordless or (sword and (cape or byrna));
        // One held key can open the attic route. Blind has additional
        // placement-dependent combat requirements; when placement is
        // unknown, prove the stricter Basic case before showing reachable.
        const boss: MapAccess = if (!bigkey) .blocked else if (held != null and held.? > 0 and combat and
            (placement == .advanced or basic_combat)) .available else .unknown;
        const states = [_]MapAccess{ .available, .available, .available, .available,
            attic, required(bigkey), big_chest, boss };
        return remainingAccess(st, d, &states);
    } else if (std.mem.eql(u8, name, "Ice Palace")) {
        const sword = st.at(0x359) >= 1 and st.at(0x359) <= 4;
        const can_melt = st.at(0x345) != 0 or (st.at(0x347) != 0 and (sword or swordless));
        if (!pearl or !mitt or !flippers or !can_melt) return .blocked;
        const bigkey = st.has(d.big_key);
        var states: [8]MapAccess = @splat(.unknown);
        // The same melting requirement opens the entrance and Freezor room.
        states[4] = .available;
        states[6] = required(bigkey);
        // The generator requires the hammer for both checks beyond Spike
        // Room. The remaining route depends on keys and item placement.
        if (!hammer) { states[1] = .blocked; states[2] = .blocked; }
        if (!bigkey or !hammer) states[7] = .blocked;
        return remainingAccess(st, d, &states);
    } else if (std.mem.eql(u8, name, "Misery Mire")) {
        const boots = st.at(0x355) != 0;
        const sword = st.at(0x359) >= 1 and st.at(0x359) <= 4;
        const all_medallions = st.at(0x347) != 0 and st.at(0x348) != 0 and st.at(0x349) != 0;
        const any_medallion = st.at(0x347) != 0 or st.at(0x348) != 0 or st.at(0x349) != 0;
        // All of these are required by the normal no-glitches route,
        // regardless of the still-hidden required medallion or placement.
        if (!flute or !mitt or !pearl or (!boots and !hookshot) or !any_medallion or (!sword and !swordless)) return .blocked;
        // All three avoids reading or revealing the required medallion.
        if (!(flute and mitt and pearl and (boots or hookshot) and (sword or swordless) and all_medallions)) return .unknown;
        // The generator also requires a way to defeat eight enemies to
        // enter. These weapons prove it; bow and Byrna can also work under
        // additional conditions, so absence of proof remains unknown.
        if (!sword and st.at(0x350) == 0 and !hammer and st.at(0x345) == 0) return .unknown;
        var states: [8]MapAccess = @splat(.unknown);
        states[0] = .available; // bridge chest
        const bigkey = st.has(d.big_key);
        const held = st.keysHeld(d);
        const key_proven = held != null and held.? > 0;
        states[5] = required(bigkey); // big chest
        // The generator permits either key to reach lobby and map chest.
        if (bigkey or key_proven) { states[2] = .available; states[6] = .available; }
        // Generator boss access always requires Somaria, a lamp and the
        // dungeon big key; key routes and combat may still be uncertain.
        if (st.at(0x350) == 0 or !lamp or !bigkey) states[7] = .blocked;
        return remainingAccess(st, d, &states);
    } else if (std.mem.eql(u8, name, "Turtle Rock")) {
        const sword = st.at(0x359) >= 1 and st.at(0x359) <= 4;
        const all_medallions = st.at(0x347) != 0 and st.at(0x348) != 0 and st.at(0x349) != 0;
        const any_medallion = st.at(0x347) != 0 or st.at(0x348) != 0 or st.at(0x349) != 0;
        // The upper entrance is the no-glitches route. Do not disclose which
        // medallion is required; only reject the case of having none.
        if (!mountain or !(hookshot or (mirror and hammer)) or !mitt or !pearl or !hammer or st.at(0x350) == 0 or !any_medallion or (!sword and !swordless)) return .blocked;
        // This is a sufficient route; alternative routes remain unknown.
        if (!(flute and mirror and hammer and mitt and pearl and st.at(0x350) != 0 and (sword or swordless) and all_medallions)) return .unknown;
        var states: [12]MapAccess = @splat(.unknown);
        states[0] = .available; // compass chest
        // The front roller-room pair has no small-key requirement on the
        // proven upper entrance route.
        states[1] = required(st.at(0x345) != 0); states[2] = states[1];
        const held = st.keysHeld(d);
        if (held != null and held.? > 0) states[3] = .available; // Chain Chomps
        const bigkey = st.has(d.big_key);
        if (!bigkey) states[5] = .blocked;
        // The supported no-glitches upper route reaches Eye Bridge only
        // through the lamp and big-key doors. Small-key history remains
        // unknown, so neither prerequisite proves the route by itself.
        if (!lamp or !bigkey) {
            for (7..11) |i| states[i] = .blocked;
        }
        if (!lamp or !bigkey or st.at(0x345) == 0 or st.at(0x346) == 0) states[11] = .blocked;
        return remainingAccess(st, d, &states);
    } else if (std.mem.eql(u8, name, "Ganon's Tower")) {
        // The loaded ROM provides its own crystal requirement. Unknown or
        // malformed requirements must not be treated as a zero-crystal seed.
        const crystals = @popCount(st.at(0x37a) & 0x7f);
        if (tower_requirement > 7) return .unknown;
        if (crystals < tower_requirement or !pearl) return .blocked;
        if (!(mitt and hammer and flute and (hookshot or mirror))) return .unknown;
        var states: [27]MapAccess = @splat(.unknown);
        states[12] = .available; states[13] = .available; // Hope Room
        states[18] = required(st.at(0x350) != 0); // Tile Room
        // DMs Room has no key requirement in the generator; its four
        // chests only need the hammer (already established) and hookshot.
        for (1..5) |i| states[i] = required(hookshot);
        // Firesnake and Randomizer Room also require the hookshot, but
        // additional small-key routes are not yet established.
        if (!hookshot) for (6..11) |i| { states[i] = .blocked; };
        const fire = st.at(0x345) != 0;
        const somaria = st.at(0x350) != 0;
        const boots = st.at(0x355) != 0;
        if (!hookshot and (!boots or placement == .basic)) states[5] = .blocked;
        if (!st.has(d.big_key) or !((hammer and hookshot) or (fire and somaria))) states[11] = .blocked;
        if (!fire or !somaria) for (19..23) |i| { states[i] = .blocked; };
        return remainingAccess(st, d, &states);
    } else if (std.mem.eql(u8, name, "Castle Tower")) {
        const sword = st.at(0x359);
        const cape = st.at(0x352) != 0;
        const proven_entry = aga or cape or (sword >= 2 and sword <= 4) or (swordless and hammer);
        // Hammer alone opens the barrier only in the loaded swordless seed.
        if (!proven_entry) return if (hammer) .unknown else .blocked;
        // A cape opens the barrier, but the generator additionally requires
        // a way to defeat the tower guards. Other weapons can also work;
        // leave those combinations unknown until their details are known.
        const combat_proven = (sword >= 1 and sword <= 4) or hammer or st.at(0x345) != 0 or st.at(0x350) != 0;
        if (!combat_proven) return .unknown;
        const held = st.keysHeld(d);
        // A held key is sufficient for the Dark Maze's small-key door.
        // With no key it might already be open, so do not call that blocked.
        const dark: MapAccess = if (!lamp) .blocked else if (held != null and held.? > 0) .available else .unknown;
        const states = [_]MapAccess{ .available, dark };
        return remainingAccess(st, d, &states);
    }
    return .unknown;
}

// Key-shuffled Eastern: the front checks and big chest have no small-key
// requirement. Dark rooms and the boss retain unknown key-door state.
fn easternShuffledAccess(st: State, d: data.Dungeon) MapAccess {
    if (st.done(d.checks) == d.checks.len) return .done;
    const bigkey = st.has(d.big_key);
    const lamp = st.at(0x34a) != 0;
    const fire = st.at(0x345) != 0;
    const bow = bowAvailable(st);
    const dark: MapAccess = if (lamp) .unknown else .blocked;
    const boss: MapAccess = if (!bigkey or (bow != null and !bow.?) or (!lamp and !fire)) .blocked else .unknown;
    const states = [_]MapAccess{ .available, .available, .available, required(bigkey), dark, boss };
    return remainingAccess(st, d, &states);
}
fn rawMapAccessFor(st: State, d: data.Dungeon, info: ?*const seed_info.Info) MapAccess {
    if (!pilotSupported(info, st)) return mapDungeonAccess(st, d, false);
    const i = info orelse return mapDungeonAccess(st, d, false);
    const shuffled_small_keys = switch (i.verified_small_keys) {
        .local => false, .shuffled => true, .unknown => i.shuffled_keys,
    };
    // With maps/compasses shuffled the generator can require them for a
    // boss, except when an item is itself on that boss. We do not inspect
    // hidden items, and metadata combines the two shuffle flags.
    if (i.shuffled_maps_compasses and (!st.has(d.map) or !st.has(d.compass))) {
        if (d.boss) |boss| {
            if (!st.has(boss)) return mapDungeonAccess(st, d, false);
        }
    }
    if (std.mem.eql(u8, i.mode, "Open") and std.mem.eql(u8, d.name, "Hyrule Castle")) {
        // Map chest and Sanctuary are open; the sewer secret room is
        // reachable from outside with a glove. Key doors remain uncertain.
        const dark: MapAccess = if (st.at(0x34a) != 0) .available else if (st.at(0x345) == 0 or i.item_placement == .basic) .blocked else if (i.item_placement == .advanced) .available else .unknown;
        const secret: MapAccess = if (st.at(0x354) >= 1) .available else .unknown;
        const key_count = st.keysHeld(d);
        const sword = st.at(0x359) >= 1 and st.at(0x359) <= 4;
        const locked: MapAccess = if (key_count != null and key_count.? > 0 and sword) .available else .unknown;
        const states = [_]MapAccess{ .available, locked, locked, dark, secret, secret, secret, .available };
        return remainingAccess(st, d, &states);
    }
    if (!shuffled_small_keys and i.verified_big_keys == .local and std.mem.eql(u8, d.name, "Eastern Palace")) {
        // The normal generator places the local Big Key in an accessible
        // non-self-locked chest. Only infer it when the Lamp opens every
        // candidate and at least one candidate remains unopened.
        const candidates = [_]data.Check{
            .{ .off = 0x172, .mask = 0x10 }, .{ .off = 0x154, .mask = 0x10 },
            .{ .off = 0x150, .mask = 0x10 }, .{ .off = 0x170, .mask = 0x10 },
        };
        var unchecked = false;
        for (candidates) |candidate| { if (!st.has(candidate)) unchecked = true; }
        if (!unchecked and !st.has(d.big_key)) return .unknown;
        const local_key_proven = st.at(0x34a) != 0 and unchecked;
        return easternAccessWithLocalKey(st, d, true, i.item_placement, local_key_proven);
    }
    if (!shuffled_small_keys and i.verified_big_keys == .local and std.mem.eql(u8, d.name, "Desert Palace")) {
        // The key can be in the map, torch, compass or big-key chest. Prove
        // each unopened candidate reachable without reusing the same small key.
        const boots = st.at(0x355) != 0;
        const held = st.keysHeld(d);
        const hammer = st.at(0x34b) != 0;
        const sword = st.at(0x359) >= 1 and st.at(0x359) <= 4;
        const combat = sword or hammer or st.at(0x350) != 0 or st.at(0x345) != 0;
        const compass_done = st.has(d.checks[3]);
        const key_chest_done = st.has(d.checks[4]);
        const small_key = held != null and held.? > 0;
        const both_doors_proven = compass_done or key_chest_done or (held != null and held.? >= 2);
        const all_candidates_proven = (st.has(d.checks[1]) or boots) and
            (compass_done or small_key) and (key_chest_done or (small_key and combat)) and
            (compass_done or key_chest_done or both_doors_proven);
        var unchecked = false;
        for (d.checks[1..5]) |candidate| { if (!st.has(candidate)) unchecked = true; }
        if (!unchecked and !st.has(d.big_key)) return .unknown;
        return mapDungeonAccessWithLocalKey(st, d, true, i.tower_crystals, i.item_placement, i.swordless, all_candidates_proven and unchecked);
    }
    if (!shuffled_small_keys and i.verified_big_keys == .local and std.mem.eql(u8, d.name, "Tower of Hera")) {
        // Big Key can be behind the basement small-key door. Only assume it
        // is collectable if all three possible non-big-key checks are reachable.
        const held = st.keysHeld(d);
        const basement_open = (held != null and held.? > 0) or st.slotZeroStairsOpen(0x77);
        const fire = st.at(0x34a) != 0 or st.at(0x345) != 0;
        var unchecked = false;
        for (d.checks[0..3]) |candidate| { if (!st.has(candidate)) unchecked = true; }
        if (!unchecked and !st.has(d.big_key)) return .unknown;
        return mapDungeonAccessWithLocalKey(st, d, true, i.tower_crystals, i.item_placement, i.swordless, basement_open and fire and unchecked);
    }
    if (!shuffled_small_keys and i.verified_big_keys == .local and std.mem.eql(u8, d.name, "Thieves' Town")) {
        // The Big Key must be in one of the four accessible front chests;
        // the attic, cell, big chest and boss require that key first.
        var unchecked = false;
        for (d.checks[0..4]) |candidate| { if (!st.has(candidate)) unchecked = true; }
        if (!unchecked and !st.has(d.big_key)) return .unknown;
        return mapDungeonAccessWithLocalKey(st, d, true, i.tower_crystals, i.item_placement, i.swordless, unchecked);
    }
    if (shuffled_small_keys) {
        if (std.mem.eql(u8, d.name, "Eastern Palace")) return easternShuffledAccess(st, d);
        const reviewed = [_][]const u8{ "Desert Palace", "Tower of Hera", "Palace of Darkness", "Swamp Palace", "Skull Woods", "Thieves' Town", "Ice Palace", "Misery Mire", "Turtle Rock", "Ganon's Tower", "Castle Tower" };
        for (reviewed) |name| {
            if (std.mem.eql(u8, d.name, name)) return mapDungeonAccessWithSettings(st, d, true, i.tower_crystals, i.item_placement, i.swordless);
        }
        return mapDungeonAccess(st, d, false);
    }
    return mapDungeonAccessWithSettings(st, d, true, i.tower_crystals, i.item_placement, i.swordless);
}

// Item-placement mode is not reliably available in seed metadata. Only
// show a definite reachable result when the stricter basic requirements are
// satisfied too. Three starting hearts may not count as collected health in
// the generator, so these thresholds deliberately include that margin.
fn basicDungeonRequirementsProven(st: State, d: data.Dungeon, i: *const seed_info.Info) bool {
    const moderate = [_][]const u8{ "Palace of Darkness", "Swamp Palace", "Skull Woods", "Thieves' Town" };
    const severe = [_][]const u8{ "Ice Palace", "Misery Mire", "Turtle Rock", "Ganon's Tower" };
    var level: u8 = 0;
    for (moderate) |name| if (std.mem.eql(u8, d.name, name)) { level = 1; break; };
    for (severe) |name| if (std.mem.eql(u8, d.name, name)) { level = 2; break; };
    if (level == 0) return true;
    const sword = st.at(0x359);
    if (!i.swordless and (sword < level or sword > 4)) return false;
    const min_health: u8 = if (level == 1) 80 else 120;
    if (st.at(0x36c) < min_health) return false;
    var bottles: u8 = 0;
    for (0..4) |idx| if (st.at(0x35c + @as(u16, @intCast(idx))) != 0) { bottles += 1; };
    if (level == 1 and bottles < 1) return false;
    if (level == 2 and bottles < 2 and st.at(0x35b) == 0) return false;
    // Basic Mire also requires hookshot rather than boots for entry.
    if (std.mem.eql(u8, d.name, "Misery Mire") and st.at(0x342) == 0) return false;
    return true;
}
fn mapAccessFor(st: State, d: data.Dungeon, info: ?*const seed_info.Info) MapAccess {
    const result = rawMapAccessFor(st, d, info);
    if (result != .available and result != .partial) return result;
    const i = info orelse return .unknown;
    if (i.item_placement != .advanced and !basicDungeonRequirementsProven(st, d, i)) return .unknown;
    return result;
}

/// Draws the whole tracker, or the overlay's part of it (no maps), onto
/// `cv`, whose size should be size(ctx.opts, with_maps) times its scale.
pub fn draw(cv: Canvas, ctx: Context, with_maps: bool) void {
    const o = ctx.opts;
    const pal = palette(o.background);
    const sz = size(o, with_maps);
    cv.rect(0, 0, sz.w, sz.h, pal.bg);
    const maps = with_maps and o.maps != .off;
    switch (o.size) {
        .compact => {
            var y: usize = 2;
            if (o.items) {
                drawItems(cv, ctx, pal, 4, y, 24);
                y += 82;
            }
            if (o.dungeons or o.counter) {
                drawDungeonGrid(cv, ctx, pal, y);
                y += 52;
            }
            if (maps) {
                y = @max(y, 138);
                drawCompactMaps(cv, ctx, pal, y);
            }
        },
        .large => {
            const left = o.items or o.dungeons or o.counter or !maps;
            if (left) {
                var y: usize = 1;
                if (o.counter) {
                    drawCounter(cv, ctx, 3, y);
                    y += 10;
                }
                if (o.items) {
                    drawItems(cv, ctx, pal, 3, y, 22);
                    y += 82;
                }
                if (o.dungeons) drawDungeonTable(cv, ctx, pal, 2, y);
            }
            if (maps) drawLargeMaps(cv, ctx, pal, if (left) kLeftWidth else 0);
        },
    }
}

const kDungeonNames = [_][]const u8{
    "HYRULE CASTLE", "HYRULE CASTLE", "EASTERN", "DESERT", "CASTLE TOWER", "SWAMP",
    "PALACE DARK", "MISERY MIRE", "SKULL WOODS", "ICE PALACE", "HERA",
    "THIEVES TOWN", "TURTLE ROCK", "GANON TOWER",
};

const LiveDungeon = struct { index: usize, floor: u8, room: u8, raw_room: u8 };

fn mapDungeonRoom(raw: u8) u8 {
    return switch (raw) { 137 => 169, 167 => 119, 79 => 190, else => raw };
}

// A doorway can update the room ID before Link crosses the room boundary.
// Continue marking the previous mapped room while coordinates still place him
// there, but only when that room actually exists on the current floor.
fn markerDungeonRoom(live: LiveDungeon, ram: *const [0x20000]u8, layouts: *const DungeonLayouts) u8 {
    if (ram[0x11] == 0 or ram[0xa3] != 0) return live.room;
    const prev = ram[0xa2];
    const px_x = @as(u16, ram[0x22]) | (@as(u16, ram[0x23]) << 8);
    const px_y = @as(u16, ram[0x20]) | (@as(u16, ram[0x21]) << 8);
    const physical: u8 = @as(u8, @truncate((px_x >> 9) & 15)) | (@as(u8, @truncate((px_y >> 9) & 15)) << 4);
    if (prev == live.raw_room or physical != prev) return live.room;
    const mapped = mapDungeonRoom(prev);
    const start = @as(usize, live.floor) * 25;
    for (layouts.rooms[live.index][start..][0..25]) |room| {
        if (room == mapped) return mapped;
    }
    return live.room;
}


fn liveDungeon(st: State) ?LiveDungeon {
    const ram = st.work_ram orelse return null;
    if (ram[0x10] != 7 or ram[0x1b] == 0 or ram[0x40d] != 0) return null;
    const palace = ram[0x40c];
    if (palace == 0xff or palace & 1 != 0) return null;
    const idx: usize = palace >> 1;
    if (idx >= kDungeonLayoutSizes.len or ram[0xa1] != 0) return null;
    const raw = ram[0xa0];
    const mapped = mapDungeonRoom(raw);
    const floor = @as(u8, @truncate(map_tables.kDungMap_Tab5[idx] & 15)) +% ram[0xa4];
    if (@as(usize, floor) >= kDungeonLayoutSizes[idx] / 25) return null;
    return .{ .index = idx, .floor = floor, .room = mapped, .raw_room = raw };
}

/// Draw the current floor in the centered layout's empty side area. The room
/// arrangement comes from the loaded seed; grey quadrants have not been seen.
pub fn drawDungeonMap(cv: Canvas, ctx: Context) void {
    if (!ctx.gfx.dungeon.valid) return;
    const live = liveDungeon(ctx.st) orelse return;
    const ram = ctx.st.work_ram orelse return;
    text(cv, 4, 9, "DUNGEON", kHeading);
    text(cv, 4, 18, kDungeonNames[live.index], kText);
    const floor_raw: i8 = @bitCast(ram[0xa4]);
    var buf: [16]u8 = undefined;
    const floor_label = if (floor_raw < 0)
        fmt(&buf, "B{d}", .{-@as(i16, floor_raw)})
    else
        fmt(&buf, "{d}F", .{@as(u16, @intCast(floor_raw)) + 1});
    text(cv, 4, 27, floor_label, kGold);
    const origin_x: usize = 2;
    const origin_y: usize = 40;
    const cell_size: usize = 13;
    const marker_room = markerDungeonRoom(live, ram, &ctx.gfx.dungeon);
    const px_x = @as(u16, ram[0x22]) | (@as(u16, ram[0x23]) << 8);
    const px_y = @as(u16, ram[0x20]) | (@as(u16, ram[0x21]) << 8);
    for (0..25) |cell| {
        const offset = @as(usize, live.floor) * 25 + cell;
        const room = ctx.gfx.dungeon.rooms[live.index][offset];
        if (room == 15) continue;
        const shape = ctx.gfx.dungeon.shapes[live.index][offset];
        var visited = ctx.st.at(@as(u16, room) * 2) & 15;
        if (room == live.raw_room and ram[0x11] == 0) visited |= ram[0x408] & 15;
        const x = origin_x + (cell % 5) * cell_size;
        const y = origin_y + (cell / 5) * cell_size;
        for (0..4) |q| {
            const mask = @as(u8, 8) >> @as(u3, @intCast(q));
            if (shape & mask == 0) continue;
            const color: u32 = if (visited & mask != 0) 0x77afcb else 0x454b56;
            cv.rect(x + (q % 2) * 6, y + (q / 2) * 6, 6, 6, color);
        }
        if (room == marker_room) {
            const dx = @as(usize, (px_x & 0x1e0) >> 5) * 10 / 16;
            const dy = @as(usize, (px_y & 0x1e0) >> 5) * 10 / 16;
            cv.rect(x + 1 + dx, y + 1 + dy, 2, 2, kGold);
        }
    }
    text(cv, 4, 113, "GREY UNSEEN", kDim);
    text(cv, 4, 122, "BLUE VISITED", kText);
    text(cv, 4, 131, "YELLOW YOU", kGold);
}

/// Items found out of the seed's total, hearts, and crystals against what
/// Ganon's Tower and Ganon want.
fn drawCounter(cv: Canvas, ctx: Context, x: usize, y: usize) void {
    const st = ctx.st;
    var buf: [32]u8 = undefined;
    const found = @as(u16, st.at(0x423)) | @as(u16, st.at(0x424)) << 8;
    const total: u16 = if (ctx.info) |i| i.total_items else 0;
    text(cv, x, y + 1, "ITEMS", kHeading);
    text(cv, x + 24, y + 1, if (total != 0) fmt(&buf, "{d}/{d}", .{ found, total }) else fmt(&buf, "{d}", .{found}), kText);
    text(cv, x + 66, y + 1, "HEARTS", kHeading);
    text(cv, x + 94, y + 1, heartText(&buf, st), kText);
    const crystals = @popCount(st.at(0x37a) & 0x7f);
    if (ctx.info) |i| {
        text(cv, x + 120, y + 1, "GT", kHeading);
        text(cv, x + 130, y + 1, fmt(&buf, "{d}/{d}", .{ crystals, i.tower_crystals }), if (crystals >= i.tower_crystals) kGood else kText);
        text(cv, x + 146, y + 1, "GAN", kHeading);
        text(cv, x + 160, y + 1, fmt(&buf, "{d}/{d}", .{ crystals, i.ganon_crystals }), if (crystals >= i.ganon_crystals) kGood else kText);
    }
}

/// The inventory, 8 across and 4 down, `pitch` units apart.
fn drawItems(cv: Canvas, ctx: Context, pal: Palette, x0: usize, y0: usize, pitch: usize) void {
    const st = ctx.st;
    const inv = st.at(0x38c); // what's been found of the items that share a slot
    const bows = st.at(0x38e);
    var bottles: usize = 0;
    for (0..4) |i| {
        if (st.at(0x35c + @as(u16, @intCast(i))) != 0) bottles += 1;
    }
    const sword = st.at(0x359);
    const Entry = struct { words: [4]u16, owned: bool, count: usize = 0 };
    const any_bow = bows & 0x80 != 0 or st.at(0x340) != 0;
    const silver = bows & 0x40 != 0 or st.at(0x340) >= 3;
    const entries = [_]Entry{
        .{ .words = item(hud.kHudItemBow, if (silver) 3 else 1), .owned = any_bow },
        .{ .words = item(hud.kHudItemBoomerang, 1), .owned = inv & 0x80 != 0 },
        .{ .words = item(hud.kHudItemBoomerang, 2), .owned = inv & 0x40 != 0 },
        .{ .words = item(hud.kHudItemHookshot, 1), .owned = st.at(0x342) != 0 },
        .{ .words = item(hud.kHudItemBombs, 1), .owned = st.at(0x38d) & 0x02 != 0 or st.at(0x343) != 0 },
        .{ .words = item(hud.kHudItemMushroom, 1), .owned = inv & 0x28 != 0 },
        .{ .words = item(hud.kHudItemMushroom, 2), .owned = inv & 0x10 != 0 },
        .{ .words = item(hud.kHudItemFireRod, 1), .owned = st.at(0x345) != 0 },

        .{ .words = item(hud.kHudItemIceRod, 1), .owned = st.at(0x346) != 0 },
        .{ .words = item(hud.kHudItemBombos, 1), .owned = st.at(0x347) != 0 },
        .{ .words = item(hud.kHudItemEther, 1), .owned = st.at(0x348) != 0 },
        .{ .words = item(hud.kHudItemQuake, 1), .owned = st.at(0x349) != 0 },
        .{ .words = item(hud.kHudItemTorch, 1), .owned = st.at(0x34a) != 0 },
        .{ .words = item(hud.kHudItemHammer, 1), .owned = st.at(0x34b) != 0 },
        .{ .words = item(hud.kHudItemFlute, 1), .owned = inv & 0x04 != 0 },
        .{ .words = item(hud.kHudItemFlute, 2), .owned = inv & 0x03 != 0 },

        .{ .words = item(hud.kHudItemBugNet, 1), .owned = st.at(0x34d) != 0 },
        .{ .words = item(hud.kHudItemBookMudora, 1), .owned = st.at(0x34e) != 0 },
        .{ .words = item(hud.kHudItemBottles, 2), .owned = bottles != 0, .count = bottles },
        .{ .words = item(hud.kHudItemCaneSomaria, 1), .owned = st.at(0x350) != 0 },
        .{ .words = item(hud.kHudItemCaneByrna, 1), .owned = st.at(0x351) != 0 },
        .{ .words = item(hud.kHudItemCape, 1), .owned = st.at(0x352) != 0 },
        .{ .words = item(hud.kHudItemMirror, 2), .owned = st.at(0x353) >= 2 },
        .{ .words = item(hud.kHudItemBoots, 1), .owned = st.at(0x355) != 0 },

        .{ .words = item(hud.kHudItemGloves, @max(st.at(0x354), 1)), .owned = st.at(0x354) != 0 },
        .{ .words = item(hud.kHudItemFlippers, 1), .owned = st.at(0x356) != 0 },
        .{ .words = item(hud.kHudItemMoonPearl, 1), .owned = st.at(0x357) != 0 },
        .{ .words = item(hud.kHudItemSword, if (sword >= 1 and sword <= 4) sword else 1), .owned = sword >= 1 and sword <= 4 },
        .{ .words = item(hud.kHudItemShield, @max(st.at(0x35a), 1)), .owned = st.at(0x35a) != 0 },
        .{ .words = item(hud.kHudItemArmor, st.at(0x35b)), .owned = true },
        .{ .words = item(hud.kHudPendants0, 1), .owned = st.at(0x374) & 0x07 != 0, .count = @popCount(st.at(0x374) & 0x07) },
        .{ .words = .{ 0x2D44, 0x2D45, 0xffff, 0xffff }, .owned = st.at(0x37a) & 0x7f != 0, .count = @popCount(st.at(0x37a) & 0x7f) },
    };
    const kPendantsAt = 30;
    for (entries, 0..) |e, i| {
        const x = x0 + (i % 8) * pitch;
        const y = y0 + (i / 8) * 20;
        cv.rect(x, y, 20, 19, if (e.owned) pal.cell_on else pal.cell);
        if (e.owned or ctx.opts.missing == .dim) icon(cv, ctx.gfx, e.words, x + 2, y + 1, e.owned);
        if (e.count > 1 or (e.count == 1 and i >= kPendantsAt)) {
            var buf: [4]u8 = undefined;
            shadowText(cv, x + 15, y + 13, fmt(&buf, "{d}", .{e.count}), kText);
        }
    }
    // Half or quarter magic, in the armor's corner.
    const magic = st.at(0x37b);
    if (magic != 0) shadowText(cv, x0 + 5 * pitch + 1, y0 + 3 * 20 + 13, if (magic == 1) "1/2" else "1/4", kGold);

    // Which medallion each of the two medallion dungeons wants, under it.
    if (ctx.opts.medallions) if (ctx.info) |info| {
        for ([_]seed_info.Medallion{ .bombos, .ether, .quake }, 0..) |m, k| {
            const mm = info.misery_mire == m;
            const tr = info.turtle_rock == m;
            if (!mm and !tr) continue;
            const label: []const u8 = if (mm and tr) "BOTH" else if (mm) "MM" else "TR";
            shadowText(cv, x0 + (1 + k) * pitch + 1, y0 + 20 + 13, label, kGold);
        }
    };
}

/// The dungeons as a table, one to a row, for the large layout.
fn drawDungeonTable(cv: Canvas, ctx: Context, pal: Palette, x0: usize, y0: usize) void {
    const o = ctx.opts;
    const st = ctx.st;
    const name_w: usize = if (o.names == .full) 72 else 16;
    // Column positions, leaving out the ones switched off.
    const left_x = x0 + 4 + name_w + 2;
    var cur = left_x + 14;
    const keys_x = cur;
    if (o.keys) cur += 10;
    const items_x = cur;
    if (o.dungeon_items) cur += 26;
    const boss_x = cur;
    if (o.bosses) cur += 10;
    const prize_x = cur;
    if (o.prizes != .off) cur += 10;
    const right = cur;

    // The headings: words where there's room, pictures where there isn't.
    if (o.names == .full) text(cv, x0 + 4, y0 + 1, "DUNGEON", kHeading);
    text(cv, left_x - 2, y0 + 1, "LEFT", kHeading);
    if (o.keys) glyph(cv, keys_x, y0, kKeyGlyph, kHeading);
    if (o.dungeon_items) {
        glyph(cv, items_x, y0, kBigKeyGlyph, kHeading);
        glyph(cv, items_x + 8, y0, kMapGlyph, kHeading);
        glyph(cv, items_x + 16, y0, kCompassGlyph, kHeading);
    }
    if (o.bosses) glyph(cv, boss_x, y0, kSkullGlyph, kHeading);
    if (o.prizes != .off) glyph(cv, prize_x, y0, kCrystalGlyph, kHeading);

    var buf: [8]u8 = undefined;
    for (data.kDungeons, 0..) |d, i| {
        const y = y0 + 9 + i * 9;
        const status = accessColor(mapAccessFor(st, d, ctx.info));
        cv.rect(x0, y, right - x0, 8, pal.cell);
        // Match the dungeon map marker; boss progress has its own icon.
        cv.rect(x0, y, 2, 8, status);
        text(cv, x0 + 4, y + 2, if (o.names == .full) d.name else d.short, if (status == kDone) kDim else kText);
        const left = d.checks.len - st.done(d.checks);
        const n = fmt(&buf, "{d}", .{left});
        text(cv, left_x + 10 - n.len * 4, y + 2, n, if (left == 0) kGood else kGold);
        if (o.keys) {
            const keys = st.at(d.keys_found);
            text(cv, keys_x + 2, y + 2, if (keys == 0) "-" else fmt(&buf, "{d}", .{keys}), if (keys == 0) kFaint else kText);
        }
        if (o.dungeon_items) {
            glyph(cv, items_x, y, kBigKeyGlyph, if (st.has(d.big_key)) kGold else kFaint);
            glyph(cv, items_x + 8, y, kMapGlyph, if (st.has(d.map)) kMapColor else kFaint);
            glyph(cv, items_x + 16, y, kCompassGlyph, if (st.has(d.compass)) kCompassColor else kFaint);
        }
        if (o.bosses) if (d.boss) |b| glyph(cv, boss_x, y, kSkullGlyph, if (st.has(b)) kGood else kBad);
        if (o.prizes != .off and i < seed_info.kPrizeDungeons.len) {
            if (prizeLook(ctx, i)) |p| glyph(cv, prize_x, y, p.g, p.color) else text(cv, prize_x + 2, y + 2, "?", kFaint);
        }
    }
}

/// The dungeons three across, for the compact layout. The two spare cells
/// at the end hold the item count.
fn drawDungeonGrid(cv: Canvas, ctx: Context, pal: Palette, top: usize) void {
    const o = ctx.opts;
    const st = ctx.st;
    var buf: [16]u8 = undefined;
    if (o.dungeons) for (data.kDungeons, 0..) |d, i| {
        const x = (i % 3) * 64;
        const y = top + (i / 3) * 10;
        cv.rect(x + 1, y, 62, 9, pal.cell);
        const status = accessColor(mapAccessFor(st, d, ctx.info));
        cv.rect(x + 1, y, 1, 9, status);
        // The name takes the prize's color once it's known.
        const name_color = if (prizeLook(ctx, i)) |p| p.color else if (status == kDone) kDim else kText;
        text(cv, x + 3, y + 2, d.short, name_color);
        const left = d.checks.len - st.done(d.checks);
        text(cv, x + 16, y + 2, fmt(&buf, "{d}", .{left}), if (left == 0) kGood else kGold);
        if (o.keys) {
            const keys = st.at(d.keys_found);
            if (keys != 0) text(cv, x + 25, y + 2, fmt(&buf, "{d}", .{keys}), kDim);
        }
        if (o.dungeon_items) {
            glyph(cv, x + 31, y + 1, kBigKeyGlyph, if (st.has(d.big_key)) kGold else kFaint);
            glyph(cv, x + 39, y + 1, kMapGlyph, if (st.has(d.map)) kMapColor else kFaint);
            glyph(cv, x + 47, y + 1, kCompassGlyph, if (st.has(d.compass)) kCompassColor else kFaint);
        }
        if (o.bosses) if (d.boss) |b| glyph(cv, x + 55, y + 1, kSkullGlyph, if (st.has(b)) kGood else kBad);
    };
    if (o.counter) {
        const y = top + 4 * 10 + 2;
        const found = @as(u16, st.at(0x423)) | @as(u16, st.at(0x424)) << 8;
        const total: u16 = if (ctx.info) |i| i.total_items else 0;
        text(cv, 68, y, "ITEMS", kHeading);
        text(cv, 92, y, if (total != 0) fmt(&buf, "{d}/{d}", .{ found, total }) else fmt(&buf, "{d}", .{found}), kText);
        text(cv, 140, y, "HEARTS", kHeading);
        text(cv, 168, y, heartText(&buf, st), kText);
    }
}

fn drawCompactMaps(cv: Canvas, ctx: Context, pal: Palette, top: usize) void {
    const kSize = 84;
    if (ctx.opts.maps == .current) {
        const world: data.World = if (ctx.st.inWorldDark()) .dark else .light;
        drawMap(cv, ctx, pal, world, (kCompactWidth - kSize) / 2, top, kSize, false);
        return;
    }
    drawMap(cv, ctx, pal, .light, 8, top, kSize, true);
    drawMap(cv, ctx, pal, .dark, 8 + kSize + 8, top, kSize, true);
}

fn drawLargeMaps(cv: Canvas, ctx: Context, pal: Palette, x0: usize) void {
    const o = ctx.opts;
    if (o.maps == .current) {
        const world: data.World = if (ctx.st.inWorldDark()) .dark else .light;
        const s = 104;
        text(cv, x0 + 3, 2, if (world == .light) "LIGHT WORLD" else "DARK WORLD", kHeading);
        drawMap(cv, ctx, pal, world, x0 + 3, 9, s, false);
        if (o.legend) drawLegend(cv, o, x0 + 3, 9 + s + 4);
        return;
    }
    const s: usize = if (o.legend) 98 else 101;
    text(cv, x0 + 6, 1, "LIGHT WORLD", kHeading);
    drawMap(cv, ctx, pal, .light, x0 + 6, 8, s, true);
    text(cv, x0 + 6, 8 + s + 3, "DARK WORLD", kHeading);
    drawMap(cv, ctx, pal, .dark, x0 + 6, 8 + s + 10, s, true);
    if (o.legend) drawLegend(cv, o, x0 + 6, 8 + s + 10 + s + 3);
}

/// What the marker colors mean.
fn drawLegend(cv: Canvas, o: Options, x: usize, y: usize) void {
    _ = o;
    cv.rect(x, y, 4, 4, kGood); text(cv, x + 5, y, "GO", kDim);
    cv.rect(x + 15, y, 4, 4, kGold); text(cv, x + 20, y, "SOME", kDim);
    cv.rect(x + 38, y, 4, 4, kBad); text(cv, x + 43, y, "NO", kDim);
    cv.rect(x + 54, y, 4, 4, kDone); text(cv, x + 59, y, "DONE", kDim);
    cv.rect(x + 77, y, 4, 4, kTodo); text(cv, x + 82, y, "?", kDim);
}

fn drawMap(cv: Canvas, ctx: Context, pal: Palette, world: data.World, x0: usize, top: usize, size_u: usize, show_here: bool) void {
    const gfx = ctx.gfx;
    const st = ctx.st;
    const o = ctx.opts;
    const wi: usize = @intFromEnum(world);
    const n = @min(size_u * cv.scale, 256);
    if (gfx.have_maps) scaleMaps(gfx, n);
    const here = st.inWorldDark() == (world == .dark);
    cv.rect(x0 - 1, top - 1, size_u + 2, size_u + 2, if (here and show_here) kGold else pal.cell);
    const px0 = x0 * cv.scale;
    const py0 = top * cv.scale;
    if (gfx.have_maps) {
        // Drawn at the size it was shrunk to, centered in its box.
        const off = (size_u * cv.scale - n) / 2;
        for (0..n) |py| {
            for (0..n) |px| cv.put(px0 + off + px, py0 + off + py, gfx.scaled[wi][py * n + px]);
        }
    } else {
        cv.rect(x0, top, size_u, size_u, if (world == .light) 0x305830 else 0x403050);
    }
    const small: usize = if (o.markers == .large) 3 else 2;
    const supported = pilotSupported(ctx.info, st);
    for (data.kLocations) |loc| {
        if (loc.world != world) continue;
        const access = pilotLocationWithSettings(st, loc, supported, if (ctx.info) |info| info.item_placement else .unknown, if (ctx.info) |info| info.swordless else false);
        if (access == .done and o.cleared == .hide) continue;
        marker(cv, x0, top, size_u, loc.x, loc.y, small, accessColor(access));
    }
    for (data.kDungeons) |d| {
        if (d.world != world) continue;
        const access = mapAccessFor(st, d, ctx.info);
        if (access == .done and o.cleared == .hide) continue;
        marker(cv, x0, top, size_u, d.x, d.y, small + 2, accessColor(access));
    }
}

/// A square marker centered on a map position given in percent.
fn marker(cv: Canvas, x0: usize, y0: usize, size_u: usize, px: f32, py: f32, r: usize, color: u32) void {
    const cx: usize = @intFromFloat(@as(f32, @floatFromInt(size_u)) * px / 100.0);
    const cy: usize = @intFromFloat(@as(f32, @floatFromInt(size_u)) * py / 100.0);
    const x = x0 + @min(cx, size_u - 1);
    const y = y0 + @min(cy, size_u - 1);
    const lx = x -| r / 2;
    const ly = y -| r / 2;
    cv.rect(lx, ly, r + 1, r + 1, 0x000000);
    cv.rect(lx, ly, r, r, color);
}

test "modes cycle through all four and back" {
    var m = Mode.off;
    for (0..4) |_| m = m.next();
    try std.testing.expectEqual(Mode.off, m);
    try std.testing.expectEqual(Mode.overlay, Mode.fromName("Overlay").?);
}

test "the font has a glyph for every character it claims" {
    try std.testing.expectEqual(kGlyphs.len, kFont.len);
}

test "heart display counts pieces without changing full heart capacity" {
    var ram: [0x500]u8 = @splat(0);
    const st = State{ .save = &ram };
    var buf: [32]u8 = undefined;
    ram[0x36c] = 3 * 8;
    for ([_][]const u8{ "3 0/4", "3 1/4", "3 2/4", "3 3/4" }, 0..) |expected, pieces| {
        ram[0x36b] = @intCast(pieces);
        try std.testing.expectEqualStrings(expected, heartText(&buf, st));
    }
    ram[0x36c] = 4 * 8; ram[0x36b] = 0;
    try std.testing.expectEqualStrings("4 0/4", heartText(&buf, st));
    ram[0x36c] = 20 * 8; ram[0x36b] = 3;
    try std.testing.expectEqualStrings("20 3/4", heartText(&buf, st));
}

test "dungeon floor follows active room and rejects unsafe states" {
    var ram: [0x20000]u8 = @splat(0);
    const st = stateFrom(&ram);
    try std.testing.expect(liveDungeon(st) == null);
    ram[0x10] = 7; ram[0x1b] = 1; ram[0x40c] = 4; ram[0xa0] = 0x59;
    const live = liveDungeon(st).?;
    try std.testing.expectEqual(@as(usize, 2), live.index);
    try std.testing.expectEqual(@as(u8, 0), live.floor);
    try std.testing.expectEqual(@as(u8, 0x59), live.room);
    ram[0xa4] = 1;
    try std.testing.expectEqual(@as(u8, 1), liveDungeon(st).?.floor);
    ram[0xa4] = 2;
    try std.testing.expect(liveDungeon(st) == null);
    ram[0xa4] = 0; ram[0xa0] = 137;
    try std.testing.expectEqual(@as(u8, 169), liveDungeon(st).?.room);
    ram[0x40c] = 0xff;
    try std.testing.expect(liveDungeon(st) == null);
}

test "dungeon display separates visited and unseen quadrants" {
    var ram: [0x20000]u8 = @splat(0);
    ram[0x10] = 7; ram[0x1b] = 1; ram[0x40c] = 4; ram[0xa0] = 99;
    ram[0xf000 + 5 * 2] = 8;
    var gfx: Gfx = .{};
    gfx.dungeon.valid = true;
    gfx.dungeon.rooms[2][0] = 5;
    gfx.dungeon.shapes[2][0] = 15;
    var pixels: [70 * 224]u32 = @splat(0);
    const cv = Canvas{ .px = &pixels, .pitch = 70, .w = 70, .h = 224, .scale = 1 };
    drawDungeonMap(cv, .{ .gfx = &gfx, .st = stateFrom(&ram) });
    try std.testing.expectEqual(@as(u32, 0x77afcb), pixels[40 * 70 + 2]);
    try std.testing.expectEqual(@as(u32, 0x454b56), pixels[40 * 70 + 8]);
    try std.testing.expectEqual(@as(u32, 0x454b56), pixels[46 * 70 + 2]);
}

test "dungeon marker follows coordinates across room transition" {
    var ram: [0x20000]u8 = @splat(0);
    ram[0x10] = 7; ram[0x1b] = 1; ram[0x40c] = 4;
    ram[0xa0] = 98; ram[0xa2] = 97; ram[0x11] = 2;
    ram[0x22] = 0xf4; ram[0x23] = 3; // x = 1012, still in room 97
    ram[0x20] = 0xf8; ram[0x21] = 12; // y = 3320
    var gfx: Gfx = .{};
    gfx.dungeon.valid = true;
    gfx.dungeon.rooms[2][0] = 97; gfx.dungeon.rooms[2][1] = 98;
    gfx.dungeon.shapes[2][0] = 15; gfx.dungeon.shapes[2][1] = 15;
    const live = liveDungeon(stateFrom(&ram)).?;
    try std.testing.expectEqual(@as(u8, 97), markerDungeonRoom(live, &ram, &gfx.dungeon));
    ram[0x22] = 0; ram[0x23] = 4; // x = 1024, now in room 98
    try std.testing.expectEqual(@as(u8, 98), markerDungeonRoom(live, &ram, &gfx.dungeon));
    ram[0x22] = 0xf4; ram[0x23] = 3;
    gfx.dungeon.rooms[2][0] = 15; // absent previous room must not be invented
    try std.testing.expectEqual(@as(u8, 98), markerDungeonRoom(live, &ram, &gfx.dungeon));
}

test "dungeon transition does not apply old live visits to destination" {
    var ram: [0x20000]u8 = @splat(0);
    ram[0x10] = 7; ram[0x1b] = 1; ram[0x40c] = 4; ram[0xa0] = 98;
    ram[0x11] = 2; ram[0x408] = 8;
    var gfx: Gfx = .{};
    gfx.dungeon.valid = true; gfx.dungeon.rooms[2][0] = 98; gfx.dungeon.shapes[2][0] = 15;
    var pixels: [70 * 224]u32 = @splat(0);
    const cv = Canvas{ .px = &pixels, .pitch = 70, .w = 70, .h = 224, .scale = 1 };
    drawDungeonMap(cv, .{ .gfx = &gfx, .st = stateFrom(&ram) });
    try std.testing.expectEqual(@as(u32, 0x454b56), pixels[40 * 70 + 2]);
    ram[0x11] = 0;
    drawDungeonMap(cv, .{ .gfx = &gfx, .st = stateFrom(&ram) });
    try std.testing.expectEqual(@as(u32, 0x77afcb), pixels[40 * 70 + 2]);
}

test "dungeon layout decoding checks every pointer and tile style" {
    const rom = try std.testing.allocator.alloc(u8, 0x100000);
    defer std.testing.allocator.free(rom);
    @memset(rom, 0);
    for (kDungeonLayoutSizes, 0..) |len, i| {
        const lp: u16 = @intCast(0x8000 + i * 200);
        const sp: u16 = @intCast(0x9000 + i * 200);
        const lto = romOffset(0x8af615) + i * 2;
        const sto = romOffset(0x8afbf4) + i * 2;
        std.mem.writeInt(u16, rom[lto..][0..2], lp, .little);
        std.mem.writeInt(u16, rom[sto..][0..2], sp, .little);
        const lo = romOffset(0x0a0000 | @as(u32, lp));
        @memset(rom[lo .. lo + len], 15);
        rom[lo] = 5;
        rom[romOffset(0x0a0000 | @as(u32, sp))] = 0;
    }
    var layout: DungeonLayouts = .{};
    try std.testing.expect(tryDungeonTables(&layout, rom, 0x8af615, 0x8afbf4));
    try std.testing.expectEqual(@as(u8, 5), layout.rooms[0][0]);
    try std.testing.expectEqual(@as(u8, 15), layout.shapes[0][0]);
    rom[romOffset(0x0a9000)] = 255;
    try std.testing.expect(!tryDungeonTables(&layout, rom, 0x8af615, 0x8afbf4));
}

test "options read the way zelda3.ini writes them" {
    var o = Options{};
    try std.testing.expect(o.set("TrackerSize", "compact"));
    try std.testing.expect(o.set("TrackerCorner", "top-left"));
    try std.testing.expect(o.set("TrackerOpacity", "60%"));
    try std.testing.expect(o.set("TrackerLegend", "0"));
    try std.testing.expect(!o.set("TrackerSize", "enormous"));
    try std.testing.expect(!o.set("Tracker", "panel"));
    try std.testing.expectEqual(Options.Size.compact, o.size);
    try std.testing.expectEqual(Options.Corner.top_left, o.corner);
    try std.testing.expectEqual(@as(u8, 60), o.opacity);
    try std.testing.expect(!o.legend);
}

test "every layout fits beside the game" {
    inline for (.{ Options.Size.large, Options.Size.compact }) |sz| {
        for ([_]bool{ false, true }) |legend| {
            const o = Options{ .size = sz, .legend = legend };
            const s = size(o, true);
            try std.testing.expect(s.w <= kMaxWidth and s.h <= kHeight);
            try std.testing.expect(size(o, false).h <= kHeight);
        }
    }
    // The large left column, everything on, fits the game's height.
    try std.testing.expect(leftHeight(.{}) <= kHeight);
}


test "northwest and south routes agree with generator across inventory combinations" {
    var ram: [0x500]u8 = @splat(0);
    const st = State{ .save = &ram };
    var northwest: ?data.Location = null;
    var south: ?data.Location = null;
    for (data.kLocations) |loc| {
        if (std.mem.eql(u8, loc.name, "C-Shaped House")) northwest = loc;
        if (std.mem.eql(u8, loc.name, "Hype Cave")) south = loc;
    }
    for (0..128) |bits| {
        const pearl = bits & 1 != 0;
        const glove = bits & 2 != 0;
        const mitt = bits & 4 != 0;
        const hammer = bits & 8 != 0;
        const hookshot = bits & 16 != 0;
        const flippers = bits & 32 != 0;
        const aga = bits & 64 != 0;
        if (mitt and !glove) continue;
        ram = @splat(0);
        ram[0x357] = @intFromBool(pearl);
        ram[0x354] = if (mitt) 2 else @intFromBool(glove);
        ram[0x34b] = @intFromBool(hammer);
        ram[0x342] = @intFromBool(hookshot);
        ram[0x356] = @intFromBool(flippers);
        ram[0x3c5] = if (aga) 3 else 1;
        // This spells out the generator's nested region relationships;
        // it is intentionally different from the tracker simplification.
        const northeast = aga or (pearl and glove and hammer) or (pearl and mitt and (hammer or flippers));
        const expected_nw = pearl and ((northeast and hookshot and (glove or hammer or flippers)) or (hammer and glove) or mitt);
        const expected_south = (pearl and northeast and hammer) or expected_nw;
        try std.testing.expectEqual(required(expected_nw), pilotLocation(st, northwest.?, true));
        try std.testing.expectEqual(required(expected_south), pilotLocation(st, south.?, true));
    }
}

test "placement-sensitive overworld routes use verified setting" {
    var ram: [0x500]u8 = @splat(0);
    const st = State{ .save = &ram };
    for (data.kLocations) |loc| {
        if (std.mem.eql(u8, loc.name, "Master Sword Pedestal")) {
            ram[0x374] = 7;
            try std.testing.expectEqual(MapAccess.blocked, pilotLocationWithPlacement(st, loc, true, .basic));
            try std.testing.expectEqual(MapAccess.available, pilotLocationWithPlacement(st, loc, true, .advanced));
            try std.testing.expectEqual(MapAccess.unknown, pilotLocationWithPlacement(st, loc, true, .unknown));
            ram = @splat(0);
        }
        if (std.mem.eql(u8, loc.name, "Hookshot Cave (Bottom)")) {
            ram[0x34c] = 3; ram[0x353] = 2; ram[0x34b] = 1;
            ram[0x354] = 2; ram[0x357] = 1; ram[0x355] = 1;
            try std.testing.expectEqual(MapAccess.blocked, pilotLocationWithPlacement(st, loc, true, .basic));
            try std.testing.expectEqual(MapAccess.available, pilotLocationWithPlacement(st, loc, true, .advanced));
            try std.testing.expectEqual(MapAccess.unknown, pilotLocationWithPlacement(st, loc, true, .unknown));
            ram = @splat(0);
        }
        if (std.mem.eql(u8, loc.name, "Blacksmith")) {
            ram[0x354] = 2; ram[0x357] = 1;
            try std.testing.expectEqual(MapAccess.blocked, pilotLocationWithPlacement(st, loc, true, .basic));
            try std.testing.expectEqual(MapAccess.available, pilotLocationWithPlacement(st, loc, true, .advanced));
            ram = @splat(0);
        }
    }
}

test "swordless tablets and a guaranteed spike cave route" {
    var ram: [0x500]u8 = @splat(0);
    const st = State{ .save = &ram };
    for (data.kLocations) |loc| {
        if (std.mem.eql(u8, loc.name, "Ether Tablet")) {
            ram[0x34c] = 3; ram[0x353] = 2; ram[0x34e] = 1; ram[0x34b] = 1;
            try std.testing.expectEqual(MapAccess.blocked, pilotLocationWithSettings(st, loc, true, .advanced, false));
            try std.testing.expectEqual(MapAccess.available, pilotLocationWithSettings(st, loc, true, .advanced, true));
            ram = @splat(0);
        }
        if (std.mem.eql(u8, loc.name, "Spike Cave")) {
            ram[0x357] = 1; ram[0x354] = 1; ram[0x34b] = 1;
            ram[0x34a] = 1;
            try std.testing.expectEqual(MapAccess.blocked, pilotLocation(st, loc, true));
            ram[0x352] = 1;
            try std.testing.expectEqual(MapAccess.unknown, pilotLocation(st, loc, true));
            ram[0x37b] = 1;
            try std.testing.expectEqual(MapAccess.available, pilotLocation(st, loc, true));
            ram[0x34a] = 0;
            try std.testing.expectEqual(MapAccess.blocked, pilotLocation(st, loc, true));
            ram = @splat(0);
        }
        if (std.mem.eql(u8, loc.name, "Lake Hylia Island")) {
            ram[0x356] = 1; ram[0x357] = 1; ram[0x353] = 2; ram[0x3c5] = 3;
            try std.testing.expectEqual(MapAccess.available, pilotLocation(st, loc, true));
            ram[0x3c5] = 1;
            try std.testing.expectEqual(MapAccess.blocked, pilotLocation(st, loc, true));
            ram = @splat(0);
        }
    }
}

test "eastern boss fire rod route depends on placement" {
    var ram: [0x500]u8 = @splat(0);
    const st = State{ .save = &ram };
    const d = data.kDungeons[0];
    for (d.checks[0..5]) |check| ram[check.off] |= check.mask;
    ram[0x367] |= 0x20; ram[0x38e] |= 0x80; ram[0x340] = 1;
    ram[0x377] = 6; ram[0x345] = 1;
    try std.testing.expectEqual(MapAccess.blocked, easternAccessWithPlacement(st, d, true, .basic));
    try std.testing.expectEqual(MapAccess.available, easternAccessWithPlacement(st, d, true, .advanced));
    try std.testing.expectEqual(MapAccess.unknown, easternAccessWithPlacement(st, d, true, .unknown));
}

test "placement affects dungeon entry and open castle dark room" {
    var ram: [0x500]u8 = @splat(0);
    const st = State{ .save = &ram };
    var info = seed_info.Info{ .logic = "No Glitches", .game_type = "Item Randomizer", .mode = "Open" };
    const thieves = data.kDungeons[6];
    for (thieves.checks[1..]) |check| ram[check.off] |= check.mask;
    ram[0x354] = 2; ram[0x357] = 1;
    try std.testing.expectEqual(MapAccess.unknown, mapAccessFor(st, thieves, &info));
    info.item_placement = .advanced;
    try std.testing.expectEqual(MapAccess.available, mapAccessFor(st, thieves, &info));
    info.item_placement = .basic;
    try std.testing.expectEqual(MapAccess.unknown, mapAccessFor(st, thieves, &info));

    ram = @splat(0);
    const castle = data.kDungeons[11];
    for (castle.checks, 0..) |check, idx| if (idx != 3) { ram[check.off] |= check.mask; };
    ram[0x345] = 1;
    try std.testing.expectEqual(MapAccess.blocked, mapAccessFor(st, castle, &info));
    info.item_placement = .advanced;
    try std.testing.expectEqual(MapAccess.available, mapAccessFor(st, castle, &info));
    info.item_placement = .unknown;
    try std.testing.expectEqual(MapAccess.unknown, mapAccessFor(st, castle, &info));
}

test "castle tower entry also needs a way to defeat guards" {
    var ram: [0x500]u8 = @splat(0);
    const st = State{ .save = &ram };
    const tower = data.kDungeons[12];
    ram[tower.checks[1].off] |= tower.checks[1].mask;
    ram[0x352] = 1;
    try std.testing.expectEqual(MapAccess.unknown, mapDungeonAccess(st, tower, true));
    ram[0x359] = 1;
    try std.testing.expectEqual(MapAccess.available, mapDungeonAccess(st, tower, true));
    // The generator requires the lamp for the dark maze even with Fire Rod.
    ram[tower.checks[1].off] &= ~tower.checks[1].mask;
    ram[tower.checks[0].off] |= tower.checks[0].mask;
    ram[0x345] = 1;
    try std.testing.expectEqual(MapAccess.blocked, mapDungeonAccess(st, tower, true));
    ram[0x34a] = 1;
    try std.testing.expectEqual(MapAccess.unknown, mapDungeonAccess(st, tower, true));
}

test "tower uses the loaded seed crystal requirement" {
    var ram: [0x500]u8 = @splat(0);
    const st = State{ .save = &ram };
    const tower = data.kDungeons[10];
    for (tower.checks) |check| ram[check.off] |= check.mask;
    for (tower.checks[12..14]) |check| ram[check.off] &= ~check.mask;
    ram[0x357] = 1; ram[0x354] = 2; ram[0x34b] = 1;
    ram[0x34c] = 3; ram[0x342] = 1; ram[0x37a] = 0x03;
    var info = seed_info.Info{ .logic = "No Glitches", .game_type = "Item Randomizer", .mode = "Open", .tower_crystals = 2 };
    try std.testing.expectEqual(MapAccess.available, rawMapAccessFor(st, tower, &info));
    info.tower_crystals = 3;
    try std.testing.expectEqual(MapAccess.blocked, rawMapAccessFor(st, tower, &info));
    info.tower_crystals = 8;
    try std.testing.expectEqual(MapAccess.unknown, rawMapAccessFor(st, tower, &info));
}

test "northwest mirror routes require the location items" {
    var ram: [0x500]u8 = @splat(0);
    const st = State{ .save = &ram };
    for (data.kLocations) |loc| {
        if (std.mem.eql(u8, loc.name, "King's Tomb")) {
            ram[0x357] = 1; ram[0x354] = 1; ram[0x34b] = 1; ram[0x353] = 2;
            try std.testing.expectEqual(MapAccess.blocked, pilotLocation(st, loc, true));
            ram[0x355] = 1;
            try std.testing.expectEqual(MapAccess.available, pilotLocation(st, loc, true));
            ram = @splat(0);
        }
        if (std.mem.eql(u8, loc.name, "Magic Bat")) {
            ram[0x357] = 1; ram[0x354] = 2; ram[0x353] = 2;
            try std.testing.expectEqual(MapAccess.blocked, pilotLocation(st, loc, true));
            ram[0x38c] = 0x10;
            try std.testing.expectEqual(MapAccess.available, pilotLocation(st, loc, true));
            ram = @splat(0);
        }
    }
}

test "pilot map access tracks items and remaining checks" {
    var ram: [0x500]u8 = @splat(0);
    const st = State{ .save = &ram };
    var flute: ?data.Location = null;
    var tree: ?data.Location = null;
    for (data.kLocations) |loc| {
        if (std.mem.eql(u8, loc.name, "Flute Spot")) flute = loc;
        if (std.mem.eql(u8, loc.name, "Lumberjack Tree")) tree = loc;
    }
    const f = flute.?; const t = tree.?; const ep = data.kDungeons[0];
    try std.testing.expectEqual(MapAccess.blocked, pilotLocation(st, f, true));
    ram[0x34c] = 1;
    try std.testing.expectEqual(MapAccess.available, pilotLocation(st, f, true));
    try std.testing.expectEqual(MapAccess.blocked, pilotLocation(st, t, true));
    ram[0x355] = 1; ram[0x3c5] = 3;
    try std.testing.expectEqual(MapAccess.available, pilotLocation(st, t, true));
    try std.testing.expectEqual(MapAccess.partial, easternAccess(st, ep, true));
    ram[0x172] |= 0x10; ram[0x154] |= 0x10; ram[0x150] |= 0x10;
    try std.testing.expectEqual(MapAccess.blocked, easternAccess(st, ep, true));
    ram[0x34a] = 1;
    try std.testing.expectEqual(MapAccess.partial, easternAccess(st, ep, true));
    ram[0x367] |= 0x20; ram[0x38e] |= 0x80; ram[0x340] = 1; ram[0x377] = 10;
    try std.testing.expectEqual(MapAccess.available, easternAccess(st, ep, true));
    ram[0x152] |= 0x10; ram[0x170] |= 0x10; ram[0x191] |= 0x08;
    try std.testing.expectEqual(MapAccess.done, easternAccess(st, ep, true));
    try std.testing.expectEqual(MapAccess.unknown, pilotLocation(st, t, false));
}


test "simple normal world checks use boots and bottles" {
    var ram: [0x500]u8 = @splat(0);
    const st = State{ .save = &ram };
    for (data.kLocations) |loc| {
        if (std.mem.eql(u8, loc.name, "Library") or std.mem.eql(u8, loc.name, "Bonk Rock")) {
            try std.testing.expectEqual(MapAccess.blocked, pilotLocation(st, loc, true));
            ram[0x355] = 1;
            try std.testing.expectEqual(MapAccess.available, pilotLocation(st, loc, true));
            ram[0x355] = 0;
        }
        if (std.mem.eql(u8, loc.name, "Sick Kid")) {
            try std.testing.expectEqual(MapAccess.blocked, pilotLocation(st, loc, true));
            ram[0x35c] = 1;
            try std.testing.expectEqual(MapAccess.available, pilotLocation(st, loc, true));
            ram[0x35c] = 0;
        }
    }
}

test "overworld access uses inventory and keeps uncertain regions unknown" {
    var ram: [0x500]u8 = @splat(0);
    const st = State{ .save = &ram };
    for (data.kLocations) |loc| {
        if (std.mem.eql(u8, loc.name, "Hobo")) {
            try std.testing.expectEqual(MapAccess.blocked, pilotLocation(st, loc, true));
            ram[0x356] = 1;
            try std.testing.expectEqual(MapAccess.available, pilotLocation(st, loc, true));
            ram[0x356] = 0;
        }
        if (std.mem.eql(u8, loc.name, "Sahasrahla")) {
            try std.testing.expectEqual(MapAccess.blocked, pilotLocation(st, loc, true));
            ram[0x374] = 4;
            try std.testing.expectEqual(MapAccess.available, pilotLocation(st, loc, true));
            ram[0x374] = 0;
        }
        if (std.mem.eql(u8, loc.name, "Kakariko Well")) {
            try std.testing.expectEqual(MapAccess.available, pilotLocation(st, loc, true));
            ram[0x343] = 1;
            try std.testing.expectEqual(MapAccess.available, pilotLocation(st, loc, true));
            ram[0x343] = 0;
        }
        if (std.mem.eql(u8, loc.name, "C-Shaped House")) {
            try std.testing.expectEqual(MapAccess.blocked, pilotLocation(st, loc, true));
            ram[0x357] = 1; ram[0x354] = 2;
            try std.testing.expectEqual(MapAccess.available, pilotLocation(st, loc, true));
            ram[0x357] = 0; ram[0x354] = 0;
        }
    }
}

test "mire, catfish and tablets need verified routes" {
    var ram: [0x500]u8 = @splat(0);
    const st = State{ .save = &ram };
    for (data.kLocations) |loc| {
        if (std.mem.eql(u8, loc.name, "Mire Shed")) {
            try std.testing.expectEqual(MapAccess.blocked, pilotLocation(st, loc, true));
            ram[0x34c] = 3; ram[0x354] = 2; ram[0x357] = 1;
            try std.testing.expectEqual(MapAccess.available, pilotLocation(st, loc, true));
            ram[0x34c] = 0; ram[0x354] = 0; ram[0x357] = 0;
        }
        if (std.mem.eql(u8, loc.name, "Catfish")) {
            try std.testing.expectEqual(MapAccess.blocked, pilotLocation(st, loc, true));
            ram[0x357] = 1; ram[0x354] = 1; ram[0x34b] = 1;
            try std.testing.expectEqual(MapAccess.available, pilotLocation(st, loc, true));
            ram[0x357] = 0; ram[0x354] = 0; ram[0x34b] = 0;
        }
        if (std.mem.eql(u8, loc.name, "Ether Tablet")) {
            try std.testing.expectEqual(MapAccess.blocked, pilotLocation(st, loc, true));
            ram[0x34c] = 3; ram[0x353] = 2; ram[0x34e] = 1; ram[0x359] = 2;
            try std.testing.expectEqual(MapAccess.available, pilotLocation(st, loc, true));
            ram[0x34c] = 0; ram[0x353] = 0; ram[0x34e] = 0; ram[0x359] = 0;
        }
    }
}


test "dungeon entry checks do not claim unverified chests" {
    var ram: [0x500]u8 = @splat(0);
    const st = State{ .save = &ram };
    for (data.kDungeons) |d| {
        if (std.mem.eql(u8, d.name, "Desert Palace")) {
            try std.testing.expectEqual(MapAccess.blocked, mapDungeonAccess(st, d, true));
            ram[0x34e] = 1;
            try std.testing.expectEqual(MapAccess.partial, mapDungeonAccess(st, d, true));
            ram[0x34e] = 0;
            try std.testing.expectEqual(MapAccess.unknown, mapDungeonAccess(st, d, false));
        }
        if (std.mem.eql(u8, d.name, "Ice Palace")) {
            try std.testing.expectEqual(MapAccess.blocked, mapDungeonAccess(st, d, true));
            ram[0x357] = 1; ram[0x354] = 2; ram[0x356] = 1; ram[0x345] = 1;
            try std.testing.expectEqual(MapAccess.partial, mapDungeonAccess(st, d, true));
            ram[0x357] = 0; ram[0x354] = 0; ram[0x356] = 0; ram[0x345] = 0;
        }
    }
}


test "remaining checks distinguish reachable blocked and uncertain" {
    var ram: [0x500]u8 = @splat(0);
    const st = State{ .save = &ram };
    const d = data.kDungeons[1];
    const all_yes = [_]MapAccess{ .available, .available, .available, .available, .available, .available };
    const mixed = [_]MapAccess{ .available, .blocked, .unknown, .unknown, .unknown, .unknown };
    const uncertain = [_]MapAccess{ .available, .unknown, .unknown, .unknown, .unknown, .unknown };
    try std.testing.expectEqual(MapAccess.available, remainingAccess(st, d, &all_yes));
    try std.testing.expectEqual(MapAccess.partial, remainingAccess(st, d, &mixed));
    try std.testing.expectEqual(MapAccess.unknown, remainingAccess(st, d, &uncertain));
    for (d.checks) |check| ram[check.off] |= check.mask;
    try std.testing.expectEqual(MapAccess.done, remainingAccess(st, d, &mixed));
}

test "dungeon markers consider unchecked rooms and keys" {
    var ram: [0x500]u8 = @splat(0);
    const st = State{ .save = &ram };
    for (data.kDungeons) |d| {
        if (std.mem.eql(u8, d.name, "Skull Woods")) {
            try std.testing.expectEqual(MapAccess.blocked, mapDungeonAccess(st, d, true));
            ram[0x357] = 1; ram[0x354] = 2;
            try std.testing.expectEqual(MapAccess.partial, mapDungeonAccess(st, d, true));
            ram[0x357] = 0; ram[0x354] = 0;
        }
        if (std.mem.eql(u8, d.name, "Thieves' Town")) {
            ram[0x357] = 1; ram[0x354] = 2;
            try std.testing.expectEqual(MapAccess.partial, mapDungeonAccess(st, d, true));
            ram[0x357] = 0; ram[0x354] = 0;
        }
    }
}

test "late dungeon checks avoid guessing required medallions" {
    var ram: [0x500]u8 = @splat(0);
    const st = State{ .save = &ram };
    for (data.kDungeons) |d| {
        if (std.mem.eql(u8, d.name, "Misery Mire")) {
            try std.testing.expectEqual(MapAccess.blocked, mapDungeonAccess(st, d, true));
            ram[0x34c] = 3; ram[0x354] = 2; ram[0x357] = 1; ram[0x355] = 1;
            ram[0x359] = 1; ram[0x347] = 1; ram[0x348] = 1; ram[0x349] = 1;
            try std.testing.expectEqual(MapAccess.partial, mapDungeonAccess(st, d, true));
            ram[0x34c] = 0; ram[0x354] = 0; ram[0x357] = 0; ram[0x355] = 0;
            ram[0x359] = 0; ram[0x347] = 0; ram[0x348] = 0; ram[0x349] = 0;
        }
        if (std.mem.eql(u8, d.name, "Turtle Rock")) {
            try std.testing.expectEqual(MapAccess.blocked, mapDungeonAccess(st, d, true));
            ram[0x34c] = 3; ram[0x353] = 2; ram[0x34b] = 1; ram[0x354] = 2;
            ram[0x357] = 1; ram[0x350] = 1; ram[0x359] = 1;
            ram[0x347] = 1; ram[0x348] = 1; ram[0x349] = 1;
            try std.testing.expectEqual(MapAccess.partial, mapDungeonAccess(st, d, true));
            ram[0x34c] = 0; ram[0x353] = 0; ram[0x34b] = 0; ram[0x354] = 0;
            ram[0x357] = 0; ram[0x350] = 0; ram[0x359] = 0;
            ram[0x347] = 0; ram[0x348] = 0; ram[0x349] = 0;
        }
    }
}

test "medallion dungeon entrances respect loaded swordless setting" {
    var ram: [0x500]u8 = @splat(0);
    const st = State{ .save = &ram };
    const mire = data.kDungeons[8];
    const turtle = data.kDungeons[9];
    ram[0x34c] = 3; ram[0x354] = 2; ram[0x357] = 1; ram[0x355] = 1;
    ram[0x353] = 2; ram[0x34b] = 1; ram[0x350] = 1;
    ram[0x347] = 1; ram[0x348] = 1; ram[0x349] = 1;
    for ([_]data.Dungeon{ mire, turtle }) |d| {
        try std.testing.expectEqual(MapAccess.blocked, mapDungeonAccessWithSettings(st, d, true, 7, .advanced, false));
        try std.testing.expect(mapDungeonAccessWithSettings(st, d, true, 7, .advanced, true) != .blocked);
    }
}


test "potion shop remains available after witch accepts mushroom" {
    var ram: [0x500]u8 = @splat(0);
    const st = State{ .save = &ram };
    for (data.kLocations) |loc| {
        if (std.mem.eql(u8, loc.name, "Potion Shop")) {
            try std.testing.expectEqual(MapAccess.blocked, pilotLocation(st, loc, true));
            ram[0x344] = 1;
            try std.testing.expectEqual(MapAccess.available, pilotLocation(st, loc, true));
            ram[0x344] = 0; ram[0x212] = 0x80;
            try std.testing.expectEqual(MapAccess.available, pilotLocation(st, loc, true));
            ram[0x411] |= 0x20;
            try std.testing.expectEqual(MapAccess.done, pilotLocation(st, loc, true));
        }
    }
}


test "pyramid fairy verified route checks bomb shop and crystals" {
    var ram: [0x500]u8 = @splat(0);
    const st = State{ .save = &ram };
    for (data.kLocations) |loc| {
        if (std.mem.eql(u8, loc.name, "Pyramid Fairy")) {
            try std.testing.expectEqual(MapAccess.blocked, pilotLocation(st, loc, true));
            ram[0x357] = 1; ram[0x354] = 1; ram[0x34b] = 1;
            ram[0x37a] = 5; ram[0x3c9] = 0x20; ram[0x360] = 100;
            try std.testing.expectEqual(MapAccess.available, pilotLocation(st, loc, true));
            ram[0x3c9] = 0;
            try std.testing.expectEqual(MapAccess.unknown, pilotLocation(st, loc, true));
        }
    }
}


test "dungeon keys use live count and reject stale transitions" {
    var ram: [0x20000]u8 = @splat(0);
    ram[0x40c] = 0xff; // outside the dungeon
    const st = stateFrom(&ram);
    var thieves: ?data.Dungeon = null;
    for (data.kDungeons) |d| {
        if (std.mem.eql(u8, d.name, "Thieves' Town")) thieves = d;
    }
    const d = thieves.?;
    ram[0xf387] = 2; // saved count, index 11
    try std.testing.expectEqual(@as(?u8, 2), st.keysHeld(d));
    ram[0x40c] = 22; // active dungeon index 11, encoded times two
    ram[0x10] = 7;
    ram[0xf36f] = 1;
    try std.testing.expectEqual(@as(?u8, 1), st.keysHeld(d));
    ram[0xf36f] = 0;
    try std.testing.expectEqual(@as(?u8, 0), st.keysHeld(d));
    // Leave only the big chest unchecked and supply its other prerequisites.
    for (d.checks, 0..) |check, i| {
        if (i != 6) ram[0xf000 + check.off] |= check.mask;
    }
    ram[0xf357] = 1; ram[0xf354] = 2; ram[0xf34b] = 1; ram[0xf366] |= 0x10;
    try std.testing.expectEqual(MapAccess.unknown, mapDungeonAccess(st, d, true));
    ram[0xf36f] = 1;
    try std.testing.expectEqual(MapAccess.available, mapDungeonAccess(st, d, true));
    ram[0x10] = 14; // transitional or menu state is intentionally unknown
    try std.testing.expectEqual(@as(?u8, null), st.keysHeld(d));
}

test "all dungeon key counters select the matching saved or active slot" {
    var ram: [0x20000]u8 = @splat(0);
    const st = stateFrom(&ram);
    for (data.kDungeons) |d| {
        const idx: u8 = @intCast(d.keys_found - 0x4e0);
        ram[0x40c] = 0xff;
        ram[0xf37c + @as(usize, idx)] = 2;
        try std.testing.expectEqual(@as(?u8, 2), st.keysHeld(d));
        // Hyrule Castle's two palace IDs use the same key counter.
        ram[0x40c] = if (idx == 0) 2 else idx * 2;
        ram[0x10] = 7;
        ram[0xf36f] = 1;
        try std.testing.expectEqual(@as(?u8, 1), st.keysHeld(d));
        ram[0xf36f] = 0xff;
        try std.testing.expectEqual(@as(?u8, null), st.keysHeld(d));
        ram[0x40c] = 0xff;
        ram[0xf37c + @as(usize, idx)] = 0xff;
        try std.testing.expectEqual(@as(?u8, null), st.keysHeld(d));
    }
}


test "shared item slots use owned flags instead of current selection" {
    var ram: [0x500]u8 = @splat(0);
    const st = State{ .save = &ram };
    for (data.kLocations) |loc| {
        if (std.mem.eql(u8, loc.name, "Flute Spot")) {
            ram[0x34c] = 3; ram[0x38c] = 0x05;
            try std.testing.expectEqual(MapAccess.available, pilotLocation(st, loc, true));
            ram[0x34c] = 0; ram[0x38c] = 0;
        }
        if (std.mem.eql(u8, loc.name, "Potion Shop")) {
            ram[0x344] = 2; ram[0x38c] = 0x30;
            try std.testing.expectEqual(MapAccess.available, pilotLocation(st, loc, true));
            ram[0x344] = 0; ram[0x38c] = 0;
        }
        if (std.mem.eql(u8, loc.name, "Spectacle Rock Cave")) {
            ram[0x34c] = 1; ram[0x38c] = 0x04;
            try std.testing.expectEqual(MapAccess.blocked, pilotLocation(st, loc, true));
            ram[0x34c] = 1; ram[0x38c] = 0x06;
            // Normal-world generator logic allows activating the flute.
            try std.testing.expectEqual(MapAccess.available, pilotLocation(st, loc, true));
            ram[0x38c] = 0x05;
            try std.testing.expectEqual(MapAccess.available, pilotLocation(st, loc, true));
            ram[0x34c] = 0; ram[0x38c] = 0;
        }
    }
}


test "bow needs both matching randomizer inventory flags" {
    var ram: [0x500]u8 = @splat(0);
    const st = State{ .save = &ram };
    try std.testing.expectEqual(@as(?bool, false), bowAvailable(st));
    ram[0x38e] = 0x80;
    try std.testing.expectEqual(@as(?bool, null), bowAvailable(st));
    ram[0x340] = 1;
    try std.testing.expectEqual(@as(?bool, true), bowAvailable(st));
    ram[0x38e] = 0;
    try std.testing.expectEqual(@as(?bool, null), bowAvailable(st));
}


test "shuffled keys preserve definite Eastern checks without guessing doors" {
    var ram: [0x500]u8 = @splat(0);
    const st = State{ .save = &ram };
    const info = seed_info.Info{ .logic = "No Glitches", .game_type = "Item Randomizer", .mode = "Open", .shuffled_keys = true };
    const ep = data.kDungeons[0];
    try std.testing.expect(pilotSupported(&info, st));
    try std.testing.expectEqual(MapAccess.partial, mapAccessFor(st, ep, &info));
    ram[0x172] |= 0x10; ram[0x154] |= 0x10; ram[0x150] |= 0x10;
    try std.testing.expectEqual(MapAccess.blocked, mapAccessFor(st, ep, &info));
    ram[0x34a] = 1;
    try std.testing.expectEqual(MapAccess.unknown, mapAccessFor(st, ep, &info));
}


test "shuffled maps and compasses keep unverified bosses unknown" {
    var ram: [0x500]u8 = @splat(0);
    const st = State{ .save = &ram };
    var info = seed_info.Info{ .logic = "No Glitches", .game_type = "Item Randomizer", .mode = "Open", .shuffled_maps_compasses = true };
    const ep = data.kDungeons[0];
    try std.testing.expectEqual(MapAccess.unknown, mapAccessFor(st, ep, &info));
    ram[ep.map.off] |= ep.map.mask;
    ram[ep.compass.off] |= ep.compass.mask;
    try std.testing.expectEqual(MapAccess.partial, mapAccessFor(st, ep, &info));
    info.shuffled_maps_compasses = false;
    try std.testing.expectEqual(MapAccess.partial, mapAccessFor(st, ep, &info));
}


test "open castle tracks known checks without assuming key doors" {
    var ram: [0x500]u8 = @splat(0);
    const st = State{ .save = &ram };
    const info = seed_info.Info{ .logic = "No Glitches", .game_type = "Item Randomizer", .mode = "Open", .shuffled_keys = true };
    const castle = data.kDungeons[11];
    try std.testing.expectEqual(MapAccess.partial, mapAccessFor(st, castle, &info));
    ram[0x0e2] |= 0x10; ram[0x100] |= 0x10;
    ram[0x34a] = 1; ram[0x354] = 1;
    try std.testing.expectEqual(MapAccess.available, mapAccessFor(st, castle, &info));
    for (castle.checks) |check| ram[check.off] |= check.mask;
    try std.testing.expectEqual(MapAccess.done, mapAccessFor(st, castle, &info));
}


test "pedestal requires a confirmed placement independent route" {
    var ram: [0x500]u8 = @splat(0);
    const st = State{ .save = &ram };
    for (data.kLocations) |loc| {
        if (std.mem.eql(u8, loc.name, "Master Sword Pedestal")) {
            try std.testing.expectEqual(MapAccess.blocked, pilotLocation(st, loc, true));
            ram[0x374] = 7;
            try std.testing.expectEqual(MapAccess.unknown, pilotLocation(st, loc, true));
            ram[0x34e] = 1;
            try std.testing.expectEqual(MapAccess.available, pilotLocation(st, loc, true));
        }
    }
}

test "castle locked chests use verified held key and weapon" {
    var ram: [0x20000]u8 = @splat(0);
    ram[0x40c] = 0xff;
    const st = stateFrom(&ram);
    const d = data.kDungeons[11];
    const info = seed_info.Info{ .logic = "No Glitches", .game_type = "Item Randomizer", .mode = "Open", .shuffled_keys = true };
    for (d.checks, 0..) |check, idx| {
        if (idx != 1 and idx != 2) ram[0xf000 + check.off] |= check.mask;
    }
    ram[0xf359] = 1;
    try std.testing.expectEqual(MapAccess.unknown, mapAccessFor(st, d, &info));
    ram[0xf37c] = 1;
    try std.testing.expectEqual(MapAccess.available, mapAccessFor(st, d, &info));
}

test "skull woods bridge is reachable without sword" {
    var ram: [0x500]u8 = @splat(0);
    const st = State{ .save = &ram };
    const d = data.kDungeons[5];
    for (d.checks, 0..) |check, idx| {
        if (idx != 6) ram[check.off] |= check.mask;
    }
    ram[0x357] = 1; ram[0x354] = 2;
    try std.testing.expectEqual(MapAccess.blocked, mapDungeonAccess(st, d, true));
    ram[0x345] = 1;
    try std.testing.expectEqual(MapAccess.available, mapDungeonAccess(st, d, true));
}

test "skull woods boss respects swordless mode" {
    var ram: [0x500]u8 = @splat(0);
    const st = State{ .save = &ram };
    const d = data.kDungeons[5];
    for (d.checks, 0..) |check, idx| if (idx != 7) { ram[check.off] |= check.mask; };
    ram[0x357] = 1; ram[0x354] = 2; ram[0x345] = 1;
    try std.testing.expectEqual(MapAccess.blocked, mapDungeonAccessWithSettings(st, d, true, 7, .advanced, false));
    try std.testing.expectEqual(MapAccess.unknown, mapDungeonAccessWithSettings(st, d, true, 7, .advanced, true));
    ram[0x359] = 1;
    try std.testing.expectEqual(MapAccess.unknown, mapDungeonAccessWithSettings(st, d, true, 7, .advanced, false));
}

test "skull woods boss uses held keys and placement combat" {
    var ram: [0x20000]u8 = @splat(0);
    ram[0x40c] = 0xff;
    const st = stateFrom(&ram);
    const d = data.kDungeons[5];
    for (d.checks, 0..) |check, idx| if (idx != 7) { ram[0xf000 + check.off] |= check.mask; };
    ram[0xf357] = 1; ram[0xf354] = 2; ram[0xf345] = 1;
    ram[0xf359] = 1; ram[0xf384] = 3;
    try std.testing.expectEqual(MapAccess.available, mapDungeonAccessWithSettings(st, d, true, 7, .advanced, false));
    try std.testing.expectEqual(MapAccess.unknown, mapDungeonAccessWithSettings(st, d, true, 7, .basic, false));
    ram[0xf359] = 2;
    try std.testing.expectEqual(MapAccess.available, mapDungeonAccessWithSettings(st, d, true, 7, .unknown, false));
    ram[0xf384] = 2;
    try std.testing.expectEqual(MapAccess.unknown, mapDungeonAccessWithSettings(st, d, true, 7, .advanced, false));
    ram[0xf384] = 3; ram[0xf359] = 0; ram[0xf34b] = 1;
    try std.testing.expectEqual(MapAccess.available, mapDungeonAccessWithSettings(st, d, true, 7, .advanced, true));
    try std.testing.expectEqual(MapAccess.unknown, mapDungeonAccessWithSettings(st, d, true, 7, .basic, true));
}


test "placement uncertainty does not overstate dungeon access" {
    var ram: [0x500]u8 = @splat(0);
    const st = State{ .save = &ram };
    const info = seed_info.Info{ .logic = "No Glitches", .game_type = "Item Randomizer", .mode = "Open" };
    const d = data.kDungeons[6];
    ram[0x357] = 1; ram[0x354] = 2;
    try std.testing.expectEqual(MapAccess.partial, rawMapAccessFor(st, d, &info));
    try std.testing.expectEqual(MapAccess.unknown, mapAccessFor(st, d, &info));
    ram[0x359] = 1; ram[0x36c] = 80; ram[0x35c] = 1;
    try std.testing.expectEqual(MapAccess.partial, mapAccessFor(st, d, &info));
    for (d.checks) |check| ram[check.off] |= check.mask;
    ram[0x359] = 0; ram[0x36c] = 24; ram[0x35c] = 0;
    try std.testing.expectEqual(MapAccess.done, mapAccessFor(st, d, &info));
}

test "standard mode keeps overworld logic unknown until Zelda reaches Sanctuary" {
    var ram: [0x500]u8 = @splat(0);
    const st = State{ .save = &ram };
    const info = seed_info.Info{ .logic = "No Glitches", .game_type = "Item Randomizer", .mode = "Standard" };
    try std.testing.expect(!pilotSupported(&info, st));
    ram[0x3c5] = 1; // Uncle's item does not complete the rescue.
    try std.testing.expect(!pilotSupported(&info, st));
    ram[0x3c5] = 2; // Zelda has arrived at Sanctuary.
    try std.testing.expect(pilotSupported(&info, st));
}

test "swordless mire does not claim the bridge without proven combat" {
    var ram: [0x500]u8 = @splat(0);
    const st = State{ .save = &ram };
    const d = data.kDungeons[8];
    for (d.checks, 0..) |check, idx| if (idx != 0) { ram[check.off] |= check.mask; };
    ram[0x34c] = 3; ram[0x354] = 2; ram[0x357] = 1; ram[0x355] = 1;
    ram[0x347] = 1; ram[0x348] = 1; ram[0x349] = 1;
    try std.testing.expectEqual(MapAccess.unknown, mapDungeonAccessWithSettings(st, d, true, 7, .advanced, true));
    ram[0x34b] = 1;
    try std.testing.expectEqual(MapAccess.available, mapDungeonAccessWithSettings(st, d, true, 7, .advanced, true));
}

test "mire boss requires lamp big key and somaria" {
    var ram: [0x500]u8 = @splat(0);
    const st = State{ .save = &ram };
    const d = data.kDungeons[8];
    for (d.checks, 0..) |check, idx| if (idx != 7) { ram[check.off] |= check.mask; };
    ram[0x34c] = 3; ram[0x354] = 2; ram[0x357] = 1; ram[0x355] = 1;
    ram[0x359] = 1; ram[0x347] = 1; ram[0x348] = 1; ram[0x349] = 1;
    ram[0x350] = 1; ram[0x34a] = 1; ram[d.big_key.off] |= d.big_key.mask;
    try std.testing.expectEqual(MapAccess.unknown, mapDungeonAccessWithSettings(st, d, true, 7, .advanced, false));
    ram[0x34a] = 0;
    try std.testing.expectEqual(MapAccess.blocked, mapDungeonAccessWithSettings(st, d, true, 7, .advanced, false));
    ram[0x34a] = 1; ram[d.big_key.off] &= ~d.big_key.mask;
    try std.testing.expectEqual(MapAccess.blocked, mapDungeonAccessWithSettings(st, d, true, 7, .advanced, false));
    ram[d.big_key.off] |= d.big_key.mask; ram[0x350] = 0;
    try std.testing.expectEqual(MapAccess.blocked, mapDungeonAccessWithSettings(st, d, true, 7, .advanced, false));
}


test "palace of darkness bow checks distinguish an empty inventory" {
    var ram: [0x500]u8 = @splat(0);
    const st = State{ .save = &ram };
    const d = data.kDungeons[3];
    for (d.checks, 0..) |check, idx| if (idx != 1 and idx != 2) { ram[check.off] |= check.mask; };
    ram[0x357] = 1; ram[0x354] = 2; ram[0x356] = 1; ram[0x360] = 110;
    try std.testing.expectEqual(MapAccess.blocked, mapDungeonAccess(st, d, true));
    ram[0x340] = 1; ram[0x38e] = 0x80;
    try std.testing.expectEqual(MapAccess.unknown, mapDungeonAccess(st, d, true));
    ram[0x377] = 1;
    try std.testing.expectEqual(MapAccess.available, mapDungeonAccess(st, d, true));
}

test "palace of darkness dark checks respect lamp and placement" {
    const d = data.kDungeons[3];
    for ([_]usize{ 6, 9, 10, 11, 12, 13 }) |target| {
        var ram: [0x500]u8 = @splat(0);
        const st = State{ .save = &ram };
        for (d.checks, 0..) |check, idx| if (idx != target) { ram[check.off] |= check.mask; };
        ram[0x357] = 1; ram[0x354] = 2; ram[0x356] = 1; ram[0x360] = 110;
        ram[0x34b] = 1; ram[0x340] = 1; ram[0x38e] = 0x80; ram[0x377] = 10;
        ram[d.big_key.off] |= d.big_key.mask;
        try std.testing.expectEqual(MapAccess.blocked, mapDungeonAccessWithSettings(st, d, true, 7, .advanced, false));
        ram[0x34a] = 1;
        try std.testing.expectEqual(MapAccess.unknown, mapDungeonAccessWithSettings(st, d, true, 7, .advanced, false));
        if (target == 11 or target == 12) {
            ram[0x34a] = 0; ram[0x345] = 1;
            try std.testing.expectEqual(MapAccess.blocked, mapDungeonAccessWithSettings(st, d, true, 7, .basic, false));
            try std.testing.expectEqual(MapAccess.unknown, mapDungeonAccessWithSettings(st, d, true, 7, .advanced, false));
            try std.testing.expectEqual(MapAccess.unknown, mapDungeonAccessWithSettings(st, d, true, 7, .unknown, false));
        }
    }
}

test "swamp map chest uses a verified key and logical bomb supply" {
    var ram: [0x20000]u8 = @splat(0);
    ram[0x40c] = 0xff;
    const st = stateFrom(&ram);
    const d = data.kDungeons[4];
    for (d.checks, 0..) |check, idx| if (idx != 1) { ram[0xf000 + check.off] |= check.mask; };
    ram[0xf357] = 1; ram[0xf354] = 2; ram[0xf353] = 2; ram[0xf356] = 1;
    ram[0xf343] = 1;
    try std.testing.expectEqual(MapAccess.unknown, mapDungeonAccess(st, d, true));
    ram[0xf381] = 1;
    try std.testing.expectEqual(MapAccess.available, mapDungeonAccess(st, d, true));
}

test "swamp boss needs the verified entrance key and placement combat" {
    var ram: [0x20000]u8 = @splat(0);
    ram[0x40c] = 0xff;
    const st = stateFrom(&ram);
    const d = data.kDungeons[4];
    for (d.checks, 0..) |check, idx| if (idx != 9) { ram[0xf000 + check.off] |= check.mask; };
    ram[0xf357] = 1; ram[0xf354] = 2; ram[0xf353] = 2; ram[0xf356] = 1;
    ram[0xf34b] = 1; ram[0xf342] = 1; ram[0xf381] = 1;
    try std.testing.expectEqual(MapAccess.available, mapDungeonAccessWithSettings(st, d, true, 7, .advanced, false));
    try std.testing.expectEqual(MapAccess.unknown, mapDungeonAccessWithSettings(st, d, true, 7, .basic, false));
    try std.testing.expectEqual(MapAccess.available, mapDungeonAccessWithSettings(st, d, true, 7, .basic, true));
    ram[0xf359] = 2;
    try std.testing.expectEqual(MapAccess.available, mapDungeonAccessWithSettings(st, d, true, 7, .unknown, false));
    ram[0xf381] = 0;
    try std.testing.expectEqual(MapAccess.unknown, mapDungeonAccessWithSettings(st, d, true, 7, .advanced, false));
}


test "shuffled turtle rock keeps confirmed compass route" {
    var ram: [0x500]u8 = @splat(0);
    const st = State{ .save = &ram };
    const d = data.kDungeons[9];
    const info = seed_info.Info{ .logic = "No Glitches", .game_type = "Item Randomizer", .mode = "Open", .shuffled_keys = true };
    ram[0x34c] = 3; ram[0x353] = 2; ram[0x34b] = 1; ram[0x354] = 2;
    ram[0x357] = 1; ram[0x350] = 1; ram[0x359] = 2;
    ram[0x347] = 1; ram[0x348] = 1; ram[0x349] = 1;
    ram[0x36c] = 120; ram[0x35b] = 1;
    try std.testing.expectEqual(MapAccess.partial, mapAccessFor(st, d, &info));
}


test "generator logic treats bombs as obtainable for early locations" {
    var ram: [0x500]u8 = @splat(0);
    const st = State{ .save = &ram };
    const names = [_][]const u8{ "Kakariko Well", "Blind's Hut", "Chicken House", "Aginah's Cave", "Ice Rod Cave", "Sahasrahla's Hut", "Mini Moldorm Cave" };
    var found: usize = 0;
    for (data.kLocations) |loc| {
        for (names) |name| {
            if (std.mem.eql(u8, loc.name, name)) {
                found += 1;
                try std.testing.expectEqual(MapAccess.available, pilotLocation(st, loc, true));
            }
        }
    }
    try std.testing.expectEqual(@as(usize, names.len), found);
}


test "swamp generator logic permits zero held bombs" {
    var ram: [0x20000]u8 = @splat(0);
    ram[0x40c] = 0xff;
    const st = stateFrom(&ram);
    const d = data.kDungeons[4];
    for (d.checks, 0..) |check, idx| { if (idx != 1) ram[0xf000 + check.off] |= check.mask; }
    ram[0xf357] = 1; ram[0xf354] = 2; ram[0xf353] = 2; ram[0xf356] = 1; ram[0xf381] = 1;
    try std.testing.expectEqual(MapAccess.available, mapDungeonAccess(st, d, true));
}

test "swamp entrance staircase uses its own saved or live open flag" {
    var ram: [0x20000]u8 = @splat(0);
    ram[0x40c] = 0xff;
    const st = stateFrom(&ram);
    const d = data.kDungeons[4];
    for (d.checks, 0..) |check, idx| if (idx != 1) { ram[0xf000 + check.off] |= check.mask; };
    ram[0xf357] = 1; ram[0xf354] = 2; ram[0xf353] = 2; ram[0xf356] = 1;
    try std.testing.expectEqual(MapAccess.unknown, mapDungeonAccess(st, d, true));
    ram[0xf051] |= 0x40; // A different door slot is not the staircase.
    try std.testing.expectEqual(MapAccess.unknown, mapDungeonAccess(st, d, true));
    ram[0xf051] |= 0x80; // Saved room 0x28, slot zero.
    try std.testing.expectEqual(MapAccess.available, mapDungeonAccess(st, d, true));
    ram[0xf051] = 0;
    ram[0x40c] = 10; ram[0x10] = 7; ram[0xa0] = 0x28; ram[0xa1] = 0;
    ram[0x401] = 0x80; // Live state after opening and spending the key.
    try std.testing.expectEqual(MapAccess.available, mapDungeonAccess(st, d, true));
    ram[0xa0] = 0x29; // A similar live flag in another room proves nothing.
    try std.testing.expectEqual(MapAccess.unknown, mapDungeonAccess(st, d, true));
    ram[0xa0] = 0x28; ram[0x10] = 14; // Transition/menu state can be stale.
    try std.testing.expectEqual(MapAccess.unknown, mapDungeonAccess(st, d, true));
}

test "hera basement chest needs fire and its own locked staircase" {
    var ram: [0x20000]u8 = @splat(0);
    ram[0x40c] = 0xff;
    const st = stateFrom(&ram);
    const d = data.kDungeons[2];
    for (d.checks, 0..) |check, idx| if (idx != 2) { ram[0xf000 + check.off] |= check.mask; };
    ram[0xf34c] = 3; ram[0xf353] = 2;
    try std.testing.expectEqual(MapAccess.blocked, mapDungeonAccess(st, d, true));
    ram[0xf345] = 1;
    try std.testing.expectEqual(MapAccess.unknown, mapDungeonAccess(st, d, true));
    ram[0xf386] = 1;
    try std.testing.expectEqual(MapAccess.available, mapDungeonAccess(st, d, true));
    ram[0xf386] = 0; ram[0xf0ef] = 0x40;
    try std.testing.expectEqual(MapAccess.unknown, mapDungeonAccess(st, d, true));
    ram[0xf0ef] = 0x80;
    try std.testing.expectEqual(MapAccess.available, mapDungeonAccess(st, d, true));
    ram[0xf0ef] = 0; ram[0x40c] = 20; ram[0x10] = 7; ram[0xa0] = 0x77;
    ram[0x401] = 0x80;
    try std.testing.expectEqual(MapAccess.available, mapDungeonAccess(st, d, true));
    ram[0xa0] = 0x76;
    try std.testing.expectEqual(MapAccess.unknown, mapDungeonAccess(st, d, true));
}

test "hera upper chests require big key but no small key" {
    var ram: [0x500]u8 = @splat(0);
    const st = State{ .save = &ram };
    const d = data.kDungeons[2];
    for (d.checks, 0..) |check, idx| if (idx != 3 and idx != 4) { ram[check.off] |= check.mask; };
    ram[0x34c] = 3; ram[0x353] = 2;
    try std.testing.expectEqual(MapAccess.blocked, mapDungeonAccessWithSettings(st, d, true, 7, .advanced, false));
    ram[d.big_key.off] |= d.big_key.mask;
    try std.testing.expectEqual(MapAccess.available, mapDungeonAccessWithSettings(st, d, true, 7, .advanced, false));
}

test "hera boss needs big key and sword or hammer" {
    var ram: [0x500]u8 = @splat(0);
    const st = State{ .save = &ram };
    const d = data.kDungeons[2];
    for (d.checks, 0..) |check, idx| if (idx != 5) { ram[check.off] |= check.mask; };
    ram[0x34c] = 3; ram[0x353] = 2;
    try std.testing.expectEqual(MapAccess.blocked, mapDungeonAccessWithSettings(st, d, true, 7, .advanced, false));
    ram[d.big_key.off] |= d.big_key.mask;
    try std.testing.expectEqual(MapAccess.blocked, mapDungeonAccessWithSettings(st, d, true, 7, .advanced, false));
    ram[0x34b] = 1;
    try std.testing.expectEqual(MapAccess.available, mapDungeonAccessWithSettings(st, d, true, 7, .advanced, false));
    ram[0x34b] = 0; ram[0x359] = 1;
    try std.testing.expectEqual(MapAccess.available, mapDungeonAccessWithSettings(st, d, true, 7, .advanced, false));
}

test "normal overworld checks reject missing mandatory items" {
    var ram: [0x500]u8 = @splat(0);
    const st = State{ .save = &ram };
    for (data.kLocations) |loc| {
        if (std.mem.eql(u8, loc.name, "Magic Bat")) {
            ram[0x34b] = 1;
            try std.testing.expectEqual(MapAccess.blocked, pilotLocation(st, loc, true));
            ram[0x38c] = 0x10;
            try std.testing.expectEqual(MapAccess.available, pilotLocation(st, loc, true));
            ram[0x34b] = 0; ram[0x353] = 2; ram[0x354] = 2;
            try std.testing.expectEqual(MapAccess.blocked, pilotLocation(st, loc, true));
            ram[0x357] = 1;
            try std.testing.expectEqual(MapAccess.available, pilotLocation(st, loc, true));
            ram = @splat(0);
        }
        if (std.mem.eql(u8, loc.name, "Blacksmith")) {
            ram[0x357] = 1; ram[0x354] = 1; ram[0x34b] = 1; ram[0x353] = 2;
            try std.testing.expectEqual(MapAccess.blocked, pilotLocationWithPlacement(st, loc, true, .advanced));
            ram[0x354] = 2; ram[0x353] = 0;
            try std.testing.expectEqual(MapAccess.blocked, pilotLocationWithPlacement(st, loc, true, .basic));
            try std.testing.expectEqual(MapAccess.unknown, pilotLocationWithPlacement(st, loc, true, .unknown));
            try std.testing.expectEqual(MapAccess.available, pilotLocationWithPlacement(st, loc, true, .advanced));
            ram = @splat(0);
        }
        if (std.mem.eql(u8, loc.name, "Bumper Cave Ledge")) {
            ram[0x357] = 1; ram[0x354] = 2;
            try std.testing.expectEqual(MapAccess.blocked, pilotLocationWithPlacement(st, loc, true, .advanced));
            ram[0x352] = 1;
            try std.testing.expectEqual(MapAccess.blocked, pilotLocationWithPlacement(st, loc, true, .basic));
            try std.testing.expectEqual(MapAccess.unknown, pilotLocationWithPlacement(st, loc, true, .unknown));
            try std.testing.expectEqual(MapAccess.available, pilotLocationWithPlacement(st, loc, true, .advanced));
            ram[0x342] = 1;
            try std.testing.expectEqual(MapAccess.available, pilotLocationWithPlacement(st, loc, true, .basic));
            ram = @splat(0);
        }
    }
}

test "magic bat follows generator routes for all relevant inventory combinations" {
    var ram: [0x500]u8 = @splat(0);
    const st = State{ .save = &ram };
    const loc = for (data.kLocations) |v| {
        if (std.mem.eql(u8, v.name, "Magic Bat")) break v;
    } else unreachable;
    // No-glitches generator rule: powder, and either hammer or the mirror
    // route reached through NW Dark World with pearl and Titan's Mitts.
    for (0..32) |bits| {
        const powder = bits & 1 != 0;
        const hammer = bits & 2 != 0;
        const mirror = bits & 4 != 0;
        const mitt = bits & 8 != 0;
        const pearl = bits & 16 != 0;
        ram = @splat(0);
        ram[0x38c] = if (powder) 0x10 else 0;
        ram[0x34b] = @intFromBool(hammer);
        ram[0x353] = if (mirror) 2 else 0;
        ram[0x354] = if (mitt) 2 else 0;
        ram[0x357] = @intFromBool(pearl);
        const expected = powder and (hammer or (mirror and mitt and pearl));
        try std.testing.expectEqual(required(expected), pilotLocation(st, loc, true));
    }
}

test "tower crystal threshold uses the loaded value in all ordinary cases" {
    var ram: [0x500]u8 = @splat(0);
    const st = State{ .save = &ram };
    const tower = data.kDungeons[10];
    for (tower.checks, 0..) |check, idx| if (idx != 12 and idx != 13) { ram[check.off] |= check.mask; };
    ram[0x357] = 1; ram[0x354] = 2; ram[0x34b] = 1;
    ram[0x34c] = 3; ram[0x342] = 1;
    var info = seed_info.Info{ .logic = "No Glitches", .game_type = "Item Randomizer", .mode = "Open", .item_placement = .advanced };
    for (0..128) |bits| {
        ram[0x37a] = @intCast(bits);
        for (0..8) |required_crystals| {
            info.tower_crystals = @intCast(required_crystals);
            const expected: MapAccess = if (@popCount(@as(u8, @intCast(bits))) >= required_crystals) .available else .blocked;
            try std.testing.expectEqual(expected, mapAccessFor(st, tower, &info));
        }
    }
}

test "mimic cave recognizes a proven two-key route" {
    var ram: [0x20000]u8 = @splat(0);
    ram[0x40c] = 0xff;
    const st = stateFrom(&ram);
    for (data.kLocations) |loc| {
        if (!std.mem.eql(u8, loc.name, "Mimic Cave")) continue;
        ram[0xf34c] = 3; ram[0xf353] = 2; ram[0xf34b] = 1;
        ram[0xf354] = 2; ram[0xf357] = 1; ram[0xf350] = 1; ram[0xf359] = 1;
        ram[0xf347] = 1; ram[0xf348] = 1; ram[0xf349] = 1;
        ram[0xf388] = 1;
        try std.testing.expectEqual(MapAccess.unknown, pilotLocationWithPlacement(st, loc, true, .advanced));
        ram[0xf388] = 2;
        try std.testing.expectEqual(MapAccess.available, pilotLocationWithPlacement(st, loc, true, .advanced));
        try std.testing.expectEqual(MapAccess.unknown, pilotLocationWithPlacement(st, loc, true, .basic));
        try std.testing.expectEqual(MapAccess.unknown, pilotLocationWithPlacement(st, loc, true, .unknown));
        ram[0xf350] = 0;
        try std.testing.expectEqual(MapAccess.blocked, pilotLocationWithPlacement(st, loc, true, .advanced));
    }
}

test "pyramid fairy uses the opened wall without paying again" {
    var ram: [0x500]u8 = @splat(0);
    const st = State{ .save = &ram };
    for (data.kLocations) |loc| {
        if (!std.mem.eql(u8, loc.name, "Pyramid Fairy")) continue;
        ram[0x2db] = 0x02;
        ram[0x3c5] = 3;
        try std.testing.expectEqual(MapAccess.unknown, pilotLocation(st, loc, true));
        ram[0x357] = 1;
        try std.testing.expectEqual(MapAccess.available, pilotLocation(st, loc, true));
        ram[0x22c] |= 0x30;
        try std.testing.expectEqual(MapAccess.done, pilotLocation(st, loc, true));
    }
}

test "thieves attic recognizes verified big and small key" {
    var ram: [0x20000]u8 = @splat(0);
    ram[0x40c] = 0xff;
    const st = stateFrom(&ram);
    const d = data.kDungeons[6];
    for (d.checks, 0..) |check, idx| { if (idx != 4) ram[0xf000 + check.off] |= check.mask; }
    ram[0xf357] = 1; ram[0xf354] = 2; ram[0xf366] |= 0x10;
    try std.testing.expectEqual(MapAccess.unknown, mapDungeonAccess(st, d, true));
    ram[0xf387] = 1;
    try std.testing.expectEqual(MapAccess.available, mapDungeonAccess(st, d, true));
}

test "thieves attic and big chest do not promise two doors with one key" {
    var ram: [0x20000]u8 = @splat(0);
    ram[0x40c] = 0xff;
    const st = stateFrom(&ram);
    const d = data.kDungeons[6];
    for (d.checks, 0..) |check, idx| if (idx != 4 and idx != 6) { ram[0xf000 + check.off] |= check.mask; };
    ram[0xf357] = 1; ram[0xf354] = 2; ram[0xf34b] = 1;
    ram[0xf000 + d.big_key.off] |= d.big_key.mask;
    ram[0xf387] = 1;
    try std.testing.expectEqual(MapAccess.unknown, mapDungeonAccessWithSettings(st, d, true, 7, .advanced, false));
    ram[0xf387] = 2;
    try std.testing.expectEqual(MapAccess.available, mapDungeonAccessWithSettings(st, d, true, 7, .advanced, false));
    ram[0xf387] = 1;
    ram[0xf000 + d.checks[4].off] |= d.checks[4].mask;
    try std.testing.expectEqual(MapAccess.available, mapDungeonAccessWithSettings(st, d, true, 7, .advanced, false));
}

test "thieves boss respects key and placement combat requirements" {
    var ram: [0x20000]u8 = @splat(0);
    ram[0x40c] = 0xff;
    const st = stateFrom(&ram);
    const d = data.kDungeons[6];
    for (d.checks, 0..) |check, idx| if (idx != 7) { ram[0xf000 + check.off] |= check.mask; };
    ram[0xf357] = 1; ram[0xf354] = 2; ram[0xf387] = 1;
    ram[0xf000 + d.big_key.off] |= d.big_key.mask; ram[0xf34b] = 1;
    try std.testing.expectEqual(MapAccess.available, mapDungeonAccessWithSettings(st, d, true, 7, .advanced, false));
    try std.testing.expectEqual(MapAccess.unknown, mapDungeonAccessWithSettings(st, d, true, 7, .basic, false));
    try std.testing.expectEqual(MapAccess.available, mapDungeonAccessWithSettings(st, d, true, 7, .basic, true));
    ram[0xf359] = 1; ram[0xf352] = 1;
    try std.testing.expectEqual(MapAccess.available, mapDungeonAccessWithSettings(st, d, true, 7, .unknown, false));
    ram[0xf387] = 0;
    try std.testing.expectEqual(MapAccess.unknown, mapDungeonAccessWithSettings(st, d, true, 7, .advanced, false));
}

test "castle tower dark maze uses lamp and held key" {
    var ram: [0x20000]u8 = @splat(0);
    ram[0x40c] = 0xff;
    const st = stateFrom(&ram);
    const d = data.kDungeons[12];
    ram[0xf000 + d.checks[0].off] |= d.checks[0].mask;
    ram[0xf359] = 2; ram[0xf380] = 1;
    try std.testing.expectEqual(MapAccess.blocked, mapDungeonAccessWithSettings(st, d, true, 7, .advanced, false));
    ram[0xf34a] = 1;
    try std.testing.expectEqual(MapAccess.available, mapDungeonAccessWithSettings(st, d, true, 7, .advanced, false));
    ram[0xf380] = 0;
    try std.testing.expectEqual(MapAccess.unknown, mapDungeonAccessWithSettings(st, d, true, 7, .advanced, false));
}

test "desert key chests avoid promising two routes with one key" {
    var ram: [0x20000]u8 = @splat(0);
    ram[0x40c] = 0xff;
    const st = stateFrom(&ram);
    const d = data.kDungeons[1];
    for (d.checks, 0..) |check, idx| if (idx != 3 and idx != 4) { ram[0xf000 + check.off] |= check.mask; };
    ram[0xf34e] = 1; ram[0xf359] = 1; ram[0xf37f] = 1;
    try std.testing.expectEqual(MapAccess.unknown, mapDungeonAccessWithSettings(st, d, true, 7, .advanced, false));
    ram[0xf000 + d.checks[3].off] |= d.checks[3].mask;
    try std.testing.expectEqual(MapAccess.available, mapDungeonAccessWithSettings(st, d, true, 7, .advanced, false));
    ram[0xf359] = 0;
    try std.testing.expectEqual(MapAccess.unknown, mapDungeonAccessWithSettings(st, d, true, 7, .advanced, false));
    ram[0xf37f] = 0;
    try std.testing.expectEqual(MapAccess.unknown, mapDungeonAccessWithSettings(st, d, true, 7, .advanced, false));
}

test "desert boss held-key route avoids unfinished front key chests" {
    var ram: [0x20000]u8 = @splat(0);
    ram[0x40c] = 0xff;
    const st = stateFrom(&ram);
    const d = data.kDungeons[1];
    for (d.checks, 0..) |check, idx| if (idx != 5) { ram[0xf000 + check.off] |= check.mask; };
    ram[0xf34e] = 1; ram[0xf354] = 1; ram[0xf34a] = 1; ram[0xf359] = 1;
    ram[0xf37f] = 1; ram[0xf000 + d.big_key.off] |= d.big_key.mask;
    try std.testing.expectEqual(MapAccess.available, mapDungeonAccessWithSettings(st, d, true, 7, .advanced, false));
    ram[0xf000 + d.checks[3].off] &= ~d.checks[3].mask;
    try std.testing.expectEqual(MapAccess.unknown, mapDungeonAccessWithSettings(st, d, true, 7, .advanced, false));
    ram[0xf000 + d.checks[3].off] |= d.checks[3].mask;
    ram[0xf37f] = 0;
    try std.testing.expectEqual(MapAccess.unknown, mapDungeonAccessWithSettings(st, d, true, 7, .advanced, false));
    ram[0xf37f] = 1; ram[0xf359] = 0;
    try std.testing.expectEqual(MapAccess.unknown, mapDungeonAccessWithSettings(st, d, true, 7, .advanced, false));
}


test "mire big key opens its chest lobby and map routes" {
    var ram: [0x500]u8 = @splat(0);
    const st = State{ .save = &ram };
    const d = data.kDungeons[8];
    for (d.checks, 0..) |check, idx| {
        if (idx != 2 and idx != 5 and idx != 6) ram[check.off] |= check.mask;
    }
    ram[0x34c] = 3; ram[0x354] = 2; ram[0x357] = 1; ram[0x355] = 1;
    ram[0x359] = 1; ram[0x347] = 1; ram[0x348] = 1; ram[0x349] = 1;
    try std.testing.expectEqual(MapAccess.unknown, mapDungeonAccess(st, d, true));
    ram[0x367] |= 0x01;
    try std.testing.expectEqual(MapAccess.available, mapDungeonAccess(st, d, true));
}


test "ice freezor and big chest track their requirements" {
    var ram: [0x500]u8 = @splat(0);
    const st = State{ .save = &ram };
    const d = data.kDungeons[7];
    for (d.checks, 0..) |check, idx| { if (idx != 4 and idx != 6) ram[check.off] |= check.mask; }
    ram[0x357] = 1; ram[0x354] = 2; ram[0x356] = 1; ram[0x345] = 1;
    try std.testing.expectEqual(MapAccess.partial, mapDungeonAccess(st, d, true));
    ram[0x366] |= 0x40;
    try std.testing.expectEqual(MapAccess.available, mapDungeonAccess(st, d, true));
}

test "ice map and big key chests require hammer but not assumed reachable" {
    var ram: [0x500]u8 = @splat(0);
    const st = State{ .save = &ram };
    const d = data.kDungeons[7];
    for (d.checks, 0..) |check, idx| if (idx != 1 and idx != 2) { ram[check.off] |= check.mask; };
    ram[0x357] = 1; ram[0x354] = 2; ram[0x356] = 1; ram[0x345] = 1;
    try std.testing.expectEqual(MapAccess.blocked, mapDungeonAccessWithSettings(st, d, true, 7, .advanced, false));
    ram[0x34b] = 1;
    try std.testing.expectEqual(MapAccess.unknown, mapDungeonAccessWithSettings(st, d, true, 7, .advanced, false));
}

test "ice bombos and castle tower use the loaded swordless setting" {
    var ram: [0x500]u8 = @splat(0);
    const st = State{ .save = &ram };
    var info = seed_info.Info{ .logic = "No Glitches", .game_type = "Item Randomizer", .mode = "Open", .item_placement = .advanced };
    const ice = data.kDungeons[7];
    for (ice.checks, 0..) |check, idx| if (idx != 4) { ram[check.off] |= check.mask; };
    ram[0x357] = 1; ram[0x354] = 2; ram[0x356] = 1; ram[0x347] = 1;
    try std.testing.expectEqual(MapAccess.blocked, mapAccessFor(st, ice, &info));
    info.swordless = true;
    try std.testing.expectEqual(MapAccess.available, mapAccessFor(st, ice, &info));
    info.swordless = false; ram[0x359] = 1;
    try std.testing.expectEqual(MapAccess.available, mapAccessFor(st, ice, &info));

    ram = @splat(0);
    const tower = data.kDungeons[12];
    ram[tower.checks[1].off] |= tower.checks[1].mask;
    ram[0x34b] = 1;
    try std.testing.expectEqual(MapAccess.unknown, mapAccessFor(st, tower, &info));
    info.swordless = true;
    try std.testing.expectEqual(MapAccess.available, mapAccessFor(st, tower, &info));
}

test "turtle rock roller checks require fire rod" {
    var ram: [0x500]u8 = @splat(0);
    const st = State{ .save = &ram };
    const d = data.kDungeons[9];
    for (d.checks, 0..) |check, idx| { if (idx != 1 and idx != 2) ram[check.off] |= check.mask; }
    ram[0x34c] = 3; ram[0x353] = 2; ram[0x34b] = 1; ram[0x354] = 2;
    ram[0x357] = 1; ram[0x350] = 1; ram[0x359] = 2;
    ram[0x347] = 1; ram[0x348] = 1; ram[0x349] = 1;
    try std.testing.expectEqual(MapAccess.blocked, mapDungeonAccess(st, d, true));
    ram[0x345] = 1;
    try std.testing.expectEqual(MapAccess.available, mapDungeonAccess(st, d, true));
}

test "turtle rock eye bridge requires lamp and big key on normal route" {
    var ram: [0x500]u8 = @splat(0);
    const st = State{ .save = &ram };
    const d = data.kDungeons[9];
    for (d.checks, 0..) |check, idx| if (idx < 7 or idx == 11) { ram[check.off] |= check.mask; };
    ram[0x34c] = 3; ram[0x353] = 2; ram[0x34b] = 1; ram[0x354] = 2;
    ram[0x357] = 1; ram[0x350] = 1; ram[0x359] = 1;
    ram[0x347] = 1; ram[0x348] = 1; ram[0x349] = 1;
    try std.testing.expectEqual(MapAccess.blocked, mapDungeonAccessWithSettings(st, d, true, 7, .advanced, false));
    ram[0x34a] = 1;
    try std.testing.expectEqual(MapAccess.blocked, mapDungeonAccessWithSettings(st, d, true, 7, .advanced, false));
    ram[d.big_key.off] |= d.big_key.mask;
    try std.testing.expectEqual(MapAccess.unknown, mapDungeonAccessWithSettings(st, d, true, 7, .advanced, false));
    ram[0x34a] = 0;
    try std.testing.expectEqual(MapAccess.blocked, mapDungeonAccessWithSettings(st, d, true, 7, .advanced, false));
}

test "ganons tower tile room uses somaria" {
    var ram: [0x500]u8 = @splat(0);
    const st = State{ .save = &ram };
    const d = data.kDungeons[10];
    for (d.checks, 0..) |check, idx| { if (idx != 18) ram[check.off] |= check.mask; }
    ram[0x37a] = 0x7f; ram[0x357] = 1; ram[0x354] = 2; ram[0x34b] = 1;
    ram[0x34c] = 3; ram[0x342] = 1;
    try std.testing.expectEqual(MapAccess.blocked, mapDungeonAccess(st, d, true));
    ram[0x350] = 1;
    try std.testing.expectEqual(MapAccess.available, mapDungeonAccess(st, d, true));
}

test "ganons tower compass room needs fire rod and somaria" {
    const d = data.kDungeons[10];
    for (19..23) |target| {
        var ram: [0x500]u8 = @splat(0);
        const st = State{ .save = &ram };
        for (d.checks, 0..) |check, idx| if (idx != target) { ram[check.off] |= check.mask; };
        ram[0x37a] = 0x7f; ram[0x357] = 1; ram[0x354] = 2; ram[0x34b] = 1;
        ram[0x34c] = 3; ram[0x342] = 1;
        try std.testing.expectEqual(MapAccess.blocked, mapDungeonAccessWithSettings(st, d, true, 7, .advanced, false));
        ram[0x345] = 1;
        try std.testing.expectEqual(MapAccess.blocked, mapDungeonAccessWithSettings(st, d, true, 7, .advanced, false));
        ram[0x350] = 1;
        try std.testing.expectEqual(MapAccess.unknown, mapDungeonAccessWithSettings(st, d, true, 7, .advanced, false));
    }
}

test "ganons tower dms room does not need small keys" {
    const d = data.kDungeons[10];
    for (1..5) |target| {
        var ram: [0x500]u8 = @splat(0);
        const st = State{ .save = &ram };
        for (d.checks, 0..) |check, idx| if (idx != target) { ram[check.off] |= check.mask; };
        ram[0x37a] = 0x7f; ram[0x357] = 1; ram[0x354] = 2; ram[0x34b] = 1;
        ram[0x34c] = 3; ram[0x353] = 2;
        try std.testing.expectEqual(MapAccess.blocked, mapDungeonAccessWithSettings(st, d, true, 7, .advanced, false));
        ram[0x342] = 1;
        try std.testing.expectEqual(MapAccess.available, mapDungeonAccessWithSettings(st, d, true, 7, .advanced, false));
    }
}

test "ganons tower firesnake and randomizer rooms require hookshot" {
    const d = data.kDungeons[10];
    for (6..11) |target| {
        var ram: [0x500]u8 = @splat(0);
        const st = State{ .save = &ram };
        for (d.checks, 0..) |check, idx| if (idx != target) { ram[check.off] |= check.mask; };
        ram[0x37a] = 0x7f; ram[0x357] = 1; ram[0x354] = 2; ram[0x34b] = 1;
        ram[0x34c] = 3; ram[0x353] = 2;
        try std.testing.expectEqual(MapAccess.blocked, mapDungeonAccessWithSettings(st, d, true, 7, .advanced, false));
        ram[0x342] = 1;
        try std.testing.expectEqual(MapAccess.unknown, mapDungeonAccessWithSettings(st, d, true, 7, .advanced, false));
    }
}

test "ganons tower map chest distinguishes boots placement rule" {
    var ram: [0x500]u8 = @splat(0);
    const st = State{ .save = &ram };
    const d = data.kDungeons[10];
    for (d.checks, 0..) |check, idx| if (idx != 5) { ram[check.off] |= check.mask; };
    ram[0x37a] = 0x7f; ram[0x357] = 1; ram[0x354] = 2; ram[0x34b] = 1;
    ram[0x34c] = 3; ram[0x353] = 2;
    try std.testing.expectEqual(MapAccess.blocked, mapDungeonAccessWithSettings(st, d, true, 7, .advanced, false));
    ram[0x355] = 1;
    try std.testing.expectEqual(MapAccess.blocked, mapDungeonAccessWithSettings(st, d, true, 7, .basic, false));
    try std.testing.expectEqual(MapAccess.unknown, mapDungeonAccessWithSettings(st, d, true, 7, .advanced, false));
    try std.testing.expectEqual(MapAccess.unknown, mapDungeonAccessWithSettings(st, d, true, 7, .unknown, false));
}

test "ganons tower big chest needs big key and a suitable route" {
    var ram: [0x500]u8 = @splat(0);
    const st = State{ .save = &ram };
    const d = data.kDungeons[10];
    for (d.checks, 0..) |check, idx| if (idx != 11) { ram[check.off] |= check.mask; };
    ram[0x37a] = 0x7f; ram[0x357] = 1; ram[0x354] = 2; ram[0x34b] = 1;
    ram[0x34c] = 3; ram[0x353] = 2;
    try std.testing.expectEqual(MapAccess.blocked, mapDungeonAccessWithSettings(st, d, true, 7, .advanced, false));
    ram[d.big_key.off] |= d.big_key.mask;
    try std.testing.expectEqual(MapAccess.blocked, mapDungeonAccessWithSettings(st, d, true, 7, .advanced, false));
    ram[0x342] = 1;
    try std.testing.expectEqual(MapAccess.unknown, mapDungeonAccessWithSettings(st, d, true, 7, .advanced, false));
}

test "eastern infers a local key only with verified seed setting and reachable candidates" {
    var ram: [0x500]u8 = @splat(0);
    const st = State{ .save = &ram };
    const d = data.kDungeons[0];
    var info = seed_info.Info{ .logic = "No Glitches", .game_type = "Item Randomizer", .mode = "Open", .item_placement = .basic, .verified_big_keys = .local };
    ram[0x38e] = 0x80; ram[0x340] = 1; ram[0x34a] = 1; ram[0x377] = 20;
    try std.testing.expectEqual(MapAccess.available, mapAccessFor(st, d, &info));
    info.verified_big_keys = .shuffled;
    try std.testing.expectEqual(MapAccess.partial, mapAccessFor(st, d, &info));
    info.verified_big_keys = .unknown;
    try std.testing.expectEqual(MapAccess.partial, mapAccessFor(st, d, &info));
    info.verified_big_keys = .local;
    ram[0x340] = 0; ram[0x38e] = 0;
    try std.testing.expectEqual(MapAccess.partial, mapAccessFor(st, d, &info));
    ram[0x340] = 1; ram[0x38e] = 0x80; ram[0x34a] = 0;
    try std.testing.expectEqual(MapAccess.partial, mapAccessFor(st, d, &info));
    ram[0x34a] = 1;
    for ([_]usize{0,1,2,4}) |i| ram[d.checks[i].off] |= d.checks[i].mask;
    try std.testing.expectEqual(MapAccess.unknown, mapAccessFor(st, d, &info));
}

test "hera local big key requires verified mode and accessible basement" {
    var ram: [0x20000]u8 = @splat(0);
    ram[0x40c] = 0xff;
    const st = stateFrom(&ram);
    const d = data.kDungeons[2];
    var info = seed_info.Info{ .logic = "No Glitches", .game_type = "Item Randomizer", .mode = "Open", .item_placement = .basic, .verified_big_keys = .local };
    ram[0xf34c] = 3; ram[0xf353] = 2; ram[0xf34a] = 1; ram[0xf359] = 1;
    ram[0xf386] = 1;
    try std.testing.expectEqual(MapAccess.available, mapAccessFor(st, d, &info));
    info.verified_big_keys = .shuffled;
    try std.testing.expectEqual(MapAccess.partial, mapAccessFor(st, d, &info));
    info.verified_big_keys = .local;
    ram[0xf386] = 0;
    try std.testing.expectEqual(MapAccess.partial, mapAccessFor(st, d, &info));
    ram[0xf0ef] = 0x80;
    try std.testing.expectEqual(MapAccess.available, mapAccessFor(st, d, &info));
    ram[0xf34a] = 0;
    try std.testing.expectEqual(MapAccess.partial, mapAccessFor(st, d, &info));
}

test "thieves town local big key uses only reachable front chests" {
    var ram: [0x20000]u8 = @splat(0); ram[0x40c] = 0xff;
    const st = stateFrom(&ram); const d = data.kDungeons[6];
    var info = seed_info.Info{ .logic = "No Glitches", .game_type = "Item Randomizer", .mode = "Open", .item_placement = .advanced, .verified_big_keys = .local };
    ram[0xf357] = 1; ram[0xf354] = 2; ram[0xf34b] = 1; ram[0xf359] = 1; ram[0xf387] = 2;
    try std.testing.expectEqual(MapAccess.available, mapAccessFor(st, d, &info));
    info.verified_big_keys = .shuffled;
    try std.testing.expectEqual(MapAccess.partial, mapAccessFor(st, d, &info));
    info.verified_big_keys = .local;
    for (d.checks[0..4]) |check| ram[0xf000 + check.off] |= check.mask;
    try std.testing.expectEqual(MapAccess.unknown, mapAccessFor(st, d, &info));
}

test "verified loaded seed key setting takes precedence over menu flags" {
    var ram: [0x500]u8 = @splat(0);
    const st = State{ .save = &ram }; const d = data.kDungeons[0];
    var info = seed_info.Info{ .logic = "No Glitches", .game_type = "Item Randomizer", .mode = "Open", .item_placement = .basic, .shuffled_keys = true, .verified_big_keys = .local, .verified_small_keys = .local };
    ram[0x38e] = 0x80; ram[0x340] = 1; ram[0x34a] = 1; ram[0x377] = 20;
    try std.testing.expectEqual(MapAccess.available, mapAccessFor(st, d, &info));
    info.shuffled_keys = false; info.verified_big_keys = .shuffled; info.verified_small_keys = .shuffled;
    try std.testing.expectEqual(MapAccess.partial, mapAccessFor(st, d, &info));
}

test "desert local big key inference respects small key routes" {
    var ram: [0x20000]u8 = @splat(0); ram[0x40c] = 0xff;
    const st = stateFrom(&ram); const d = data.kDungeons[1];
    var info = seed_info.Info{ .logic = "No Glitches", .game_type = "Item Randomizer", .mode = "Open", .item_placement = .advanced, .verified_big_keys = .local, .verified_small_keys = .local };
    ram[0xf34e] = 1; ram[0xf354] = 1; ram[0xf355] = 1; ram[0xf34a] = 1; ram[0xf359] = 1; ram[0xf37f] = 1;
    for (d.checks[3..5]) |check| ram[0xf000 + check.off] |= check.mask;
    try std.testing.expectEqual(MapAccess.available, mapAccessFor(st, d, &info));
    info.verified_big_keys = .shuffled;
    try std.testing.expectEqual(MapAccess.partial, mapAccessFor(st, d, &info));
    info.verified_big_keys = .local; ram[0xf37f] = 0;
    try std.testing.expectEqual(MapAccess.unknown, mapAccessFor(st, d, &info));
}
