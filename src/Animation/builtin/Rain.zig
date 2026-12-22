const std = @import("std");
const Terminal = @import("../../terminal.zig");
const Rect = Terminal.Rect;
const BoxLedge = @import("../BoxLedge.zig");
const Depth = @import("../depth.zig");

const Rain = @This();

const ticks_per_eighth = 30;
const full_ticks = 10;
const max_drops = 48;
const slow_speed = 2;
const fast_speed = 4;
const units_per_cell = Depth.units_per_cell;
const half_cell = units_per_cell / 2;

const Drop = struct {
    x: u31,
    y: i64, // Half-rows from the top.
    speed: u3,
    kind: enum { rain, bead, drip } = .rain,
};

const Splash = struct { x: u31, y: u31 };

allocator: std.mem.Allocator,
random: std.Random,
ramp: Depth.Ramp,
width: u31 = 0,
height: u31 = 0,
drops: [max_drops]Drop = undefined,
drop_count: usize = 0,
splashes: [max_drops]Splash = undefined,
splash_count: usize = 0,
puddles: std.ArrayList(bool) = .empty,
wet_count: usize = 0,
rise_ticks: u8 = 0,
water_depth: u64 = 0, // Eighths of a cell.
hold: u8 = 0,
phase: enum { puddles, rising, holding, draining } = .puddles,

pub fn init(allocator: std.mem.Allocator, win: Rect, random: std.Random, ramp: Depth.Ramp) !Rain {
    var self: Rain = .{
        .allocator = allocator,
        .random = random,
        .ramp = ramp,
    };
    try self.reserveColumns(win);
    self.resize(win);
    return self;
}

pub fn deinit(self: *Rain) void {
    self.puddles.deinit(self.allocator);
    self.* = undefined;
}

pub fn reserveColumns(self: *Rain, win: Rect) !void {
    if (win.height == 0) return;
    try self.puddles.appendNTimes(self.allocator, false, win.width -| self.puddles.items.len);
}

pub fn resize(self: *Rain, win: Rect) void {
    if (win.isEmpty()) return;
    if (win.width == self.width and win.height == self.height) return;

    const old_width = self.width;
    const old_height = self.height;
    self.width = win.width;
    self.height = win.height;
    self.water_depth = @min(self.water_depth, self.fullDepth());
    self.splash_count = 0;

    for (&self.drops) |*drop| {
        if (old_width == 0) {
            drop.* = self.spawn();
            drop.y = self.random.uintLessThan(u32, self.airHeight());
        } else if (drop.kind == .bead) {
            drop.* = self.spawn();
        } else {
            drop.x = @intCast(@as(u64, drop.x) * win.width / old_width);
            drop.y = @divTrunc(drop.y * win.height, old_height);
        }
    }

    const area = @as(u64, win.width) * win.height;
    self.drop_count = @intCast(std.math.clamp(area / 90, 1, self.drops.len));
    self.wet_count = std.mem.countScalar(bool, self.puddles.items[0..self.width], true);
    if (self.phase == .rising and self.water_depth == 0 and self.wet_count < self.width) {
        self.phase = .puddles;
    }
}

pub fn update(self: *Rain, ledge: ?BoxLedge) void {
    self.splash_count = 0;
    self.advanceFlood();
    if (self.phase == .draining) return;
    for (self.drops[0..self.drop_count]) |*drop| {
        const surface = self.airHeight();
        if (drop.kind == .bead) {
            if (ledge) |box| {
                if (drop.y < surface and box.contains(drop.x)) {
                    self.moveBead(drop, box);
                    continue;
                }
            }
            drop.* = self.spawn();
            continue;
        }

        const previous_y = drop.y;
        drop.y += drop.speed;
        if (drop.kind == .rain) {
            if (ledge) |box| {
                const roof = (@as(i64, box.row) + 1) * 2;
                if (roof <= surface and previous_y < roof and drop.y >= roof and
                    box.contains(drop.x))
                {
                    drop.kind = .bead;
                    drop.y = @as(i64, box.row) * 2;
                    self.splash(drop.*, box.row);
                    continue;
                }
            }
        }
        if (drop.y >= surface) {
            self.splash(drop.*, @intCast(@divCeil(surface, 2) -| 1));
            self.recordImpact(drop.x);
            drop.* = self.spawn();
        }
    }
}

fn moveBead(self: *const Rain, drop: *Drop, box: BoxLedge) void {
    const right = box.left + box.width - 1;
    const toward_left = drop.x - box.left <= right - drop.x;
    const corner = if (toward_left) box.left else right;
    if (drop.x != corner) {
        if (toward_left) drop.x -= 1 else drop.x += 1;
        return;
    }

    drop.kind = .drip;
    drop.speed = slow_speed;
    if (toward_left and corner > 0) {
        drop.x -= 1;
    } else if (!toward_left and corner + 1 < self.width) {
        drop.x += 1;
    } else {
        drop.y = @as(i64, box.below) * 2;
    }
}

fn splash(self: *Rain, drop: Drop, impact_row: u31) void {
    if (drop.speed != fast_speed or impact_row == 0) return;
    self.splashes[self.splash_count] = .{ .x = drop.x, .y = impact_row - 1 };
    self.splash_count += 1;
}

fn recordImpact(self: *Rain, x: u31) void {
    if (self.phase != .puddles) return;
    self.wetFloor(x);
    if (self.wet_count != self.width) return;

    // In eighth-block mode the joined puddles already form the first waterline.
    self.water_depth = if (self.ramp == .half) 0 else 1;
    self.rise_ticks = 0;
    self.phase = .rising;
}

fn wetFloor(self: *Rain, x: u31) void {
    const floor = self.puddles.items[0..self.width];
    if (self.wet_count == floor.len) return;
    var destination: usize = x;
    if (floor[x]) {
        for (1..floor.len) |distance| {
            const left = distance <= x and !floor[x - distance];
            const right = distance < floor.len - x and !floor[x + distance];
            if (!left and !right) continue;
            destination = if (left and (!right or self.random.boolean()))
                x - distance
            else
                x + distance;
            break;
        }
    }
    floor[destination] = true;
    self.wet_count += 1;
}

fn advanceFlood(self: *Rain) void {
    switch (self.phase) {
        .puddles => {},
        .rising => {
            const step: u8 = if (self.ramp == .half) half_cell else 1;
            self.rise_ticks += 1;
            if (self.rise_ticks == ticks_per_eighth * step) {
                self.rise_ticks = 0;
                self.water_depth = @min(self.water_depth + step, self.fullDepth());
            }
            if (self.water_depth == self.fullDepth()) {
                self.phase = .holding;
                self.hold = full_ticks;
            }
        },
        .holding => {
            self.hold -= 1;
            if (self.hold == 0) self.phase = .draining;
        },
        .draining => {
            self.water_depth -|= half_cell;
            if (self.water_depth != 0) return;
            for (self.puddles.items) |*puddle| {
                puddle.* = puddle.* and self.random.uintLessThan(u8, 8) == 0;
            }
            self.wet_count = std.mem.countScalar(bool, self.puddles.items[0..self.width], true);
            for (&self.drops) |*drop| drop.* = self.spawn();
            self.phase = .puddles;
        },
    }
}

pub fn draw(
    self: *const Rain,
    win: Rect,
    dim_colors: bool,
    terminal_color: *const Terminal.Color,
) !void {
    if (win.isEmpty()) return;
    const blue: Terminal.Attributes = .{ .fg = terminal_color.namedColor(.blue, .{}) };
    if (self.phase != .draining) try self.drawDrops(win, blue);

    // A drop may share a cell with a partially filled water block.
    if (self.water_depth == 0) {
        const glyph = if (self.ramp == .half) '_' else self.ramp.glyph(1);
        for (self.puddles.items[0..win.width], 0..) |puddle, x| {
            if (puddle) try win.setCell(@intCast(x), win.height - 1, glyph, blue);
        }
    } else {
        const water: Depth.Style = .{
            .ramp = self.ramp,
            .attrs = .{ .fg = terminal_color.namedColor(.blue, .{ .dim = dim_colors }) },
        };
        for (0..win.width) |x| {
            try Depth.drawColumn(win, @intCast(x), win.height, self.water_depth, water);
        }
    }
}

fn drawDrops(self: *const Rain, win: Rect, blue: Terminal.Attributes) !void {
    const surface = self.airHeight();
    for (self.drops[0..self.drop_count]) |drop| {
        if (drop.y < 0 or drop.y >= surface) continue;
        const glyph: u21 = switch (drop.kind) {
            .rain => '|',
            .bead => '.',
            .drip => ',',
        };
        try win.setCell(drop.x, @intCast(@divTrunc(drop.y, 2)), glyph, blue);
    }
    for (self.splashes[0..self.splash_count]) |mark| {
        if (@as(u64, mark.y) * 2 >= surface) continue;
        if (mark.x > 0) try win.setCell(mark.x - 1, mark.y, '`', blue);
        if (mark.x + 1 < win.width) try win.setCell(mark.x + 1, mark.y, ',', blue);
    }
}

fn fullDepth(self: *const Rain) u64 {
    return @as(u64, self.height) * units_per_cell;
}

fn airHeight(self: *const Rain) u32 {
    // Drops move in half-rows, so round the space above the water up to that grid.
    return @intCast(@divCeil(self.fullDepth() - self.water_depth, half_cell));
}

fn spawn(self: *const Rain) Drop {
    return .{
        .x = self.random.uintLessThan(u31, self.width),
        .y = -@as(i64, self.random.intRangeAtMost(u8, 2, 20)),
        .speed = if (self.random.boolean()) slow_speed else fast_speed,
    };
}
