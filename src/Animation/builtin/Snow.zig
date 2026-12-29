const std = @import("std");
const tb = @import("termbox2");
const terminal = @import("../../terminal.zig");
const Rect = terminal.Rect;
const depth = @import("../depth.zig");

const Snow = @This();

const units_per_cell = depth.units_per_cell;
const half_cell = units_per_cell / 2;
const quarter_cell = units_per_cell / 4;
const ledge_base_depth = 1;

const Flake = struct {
    const Layer = enum { near, far };

    x: f32,
    y: f32,
    fall_speed: f32,
    layer: Layer,
};

const Ledge = struct {
    x: u31,
    bottom: u31, // First row below the ledge.
    snow: []u64,
    max_height: u31,
    base_depth: u64 = 0, // Eighths of a cell.
    catches: enum { near, far, both } = .both,
    resets_when_full: bool = false,

    fn landing(self: Ledge, x: usize, previous_y: f32, flake: Flake) ?Landing {
        const catches_flake = switch (self.catches) {
            .near => flake.layer == .near,
            .far => flake.layer == .far,
            .both => true,
        };
        if (!catches_flake or x < self.x or x - self.x >= self.snow.len) return null;

        const column = x - self.x;
        const bottom: f32 = @floatFromInt(self.bottom);
        const surface = bottom - @as(f32, @floatFromInt(self.snow[column])) / units_per_cell;
        if (previous_y >= bottom or flake.y < surface) return null;
        return .{ .ledge = self, .column = column, .surface = surface };
    }

    fn maxDepth(self: Ledge) u64 {
        return @as(u64, self.max_height) * units_per_cell;
    }

    fn lower(self: Ledge) bool {
        var snow_remaining = false;
        for (self.snow) |*snow_depth| {
            snow_depth.* = @max(self.base_depth, snow_depth.* -| half_cell);
            snow_remaining = snow_remaining or snow_depth.* > self.base_depth;
        }
        return snow_remaining;
    }
};

const Landing = struct {
    ledge: Ledge,
    column: usize,
    surface: f32,
};

allocator: std.mem.Allocator,
ramp: depth.Ramp = .half,
flakes: []Flake,
ground: []u64 = &.{},
// Piles follow collision rectangles by index and keep their clipped columns.
obstacle_snow: std.ArrayList(std.ArrayList(u64)) = .empty,
ledges: std.ArrayList(Ledge) = .empty,
lowering: bool = false,
random: std.Random,
wind: f32 = 0.0, // Columns per row dropped.
height: u31,

pub const Options = struct {
    flake_count: usize = 150,
    ramp: depth.Ramp = .half,
    wind: f32 = 0.0,
};

pub fn init(allocator: std.mem.Allocator, win: Rect, random: std.Random, opts: Options) !Snow {
    var self: Snow = .{
        .allocator = allocator,
        .flakes = try allocator.alloc(Flake, opts.flake_count),
        .random = random,
        .ramp = opts.ramp,
        .height = 0,
        .wind = opts.wind,
    };
    errdefer self.deinit();

    try self.resize(win);
    return self;
}

pub fn deinit(self: *Snow) void {
    self.ledges.deinit(self.allocator);
    for (self.obstacle_snow.items) |*pile| pile.deinit(self.allocator);
    self.obstacle_snow.deinit(self.allocator);
    self.allocator.free(self.ground);
    self.allocator.free(self.flakes);
    self.* = undefined;
}

fn prepareLedges(self: *Snow, win: Rect, collision: []const Rect) !void {
    const extra = collision.len -| self.obstacle_snow.items.len;
    try self.obstacle_snow.appendNTimes(self.allocator, .empty, extra);
    self.ledges.clearRetainingCapacity();

    for (collision, 0..) |rect, index| {
        if (rect.isEmpty()) continue;
        const pile = &self.obstacle_snow.items[index];
        try pile.appendNTimes(self.allocator, ledge_base_depth, rect.width -| pile.items.len);

        const end = rect.x + rect.width;
        var x = rect.x;
        while (x < end) {
            while (x < end and !isExposed(collision, index, x)) x += 1;
            if (x == end) break;

            const first = x;
            x += 1;
            while (x < end and isExposed(collision, index, x)) x += 1;
            try self.ledges.append(self.allocator, .{
                .x = first - win.x,
                .bottom = rect.y - win.y + 1,
                .snow = pile.items[first - rect.x .. x - rect.x],
                .max_height = 1,
                .base_depth = ledge_base_depth,
                .catches = .near,
            });
        }
    }
}

fn isExposed(collision: []const Rect, index: usize, x: u31) bool {
    const row = collision[index].y;
    for (collision, 0..) |other, i| {
        if (other.height == 0 or x < other.x or x - other.x >= other.width) continue;
        if (other.y == row and i < index) return false;
        if (other.y < row and row - other.y <= other.height) return false;
    }
    return true;
}

fn floorLedge(self: Snow) Ledge {
    return .{
        .x = 0,
        .bottom = self.height,
        .snow = self.ground,
        .max_height = self.height,
        .resets_when_full = true,
    };
}

pub fn update(self: *Snow, win: Rect, collision: []const Rect) !void {
    try self.prepareLedges(win, collision);
    const ledges = self.ledges.items;
    const floor = self.floorLedge();
    const width: f32 = @floatFromInt(win.width);
    const wind = std.math.clamp(self.wind, -1.0, 1.0);
    const was_lowering = self.lowering;
    for (self.flakes) |*flake| {
        const previous_y = flake.y;
        flake.y += flake.fall_speed;
        if (@floor(flake.y) != @floor(previous_y)) {
            flake.x = @mod(flake.x + wind, width);
        }

        const x = @min(@as(usize, @intFromFloat(flake.x)), self.ground.len - 1);
        var landing = floor.landing(x, previous_y, flake.*);
        for (ledges) |ledge| {
            const next = ledge.landing(x, previous_y, flake.*) orelse continue;
            if (landing == null or next.surface <= landing.?.surface) landing = next;
        }
        const hit = landing orelse continue;

        if (!self.lowering) {
            const full = settle(hit.ledge.snow, hit.column, hit.ledge.maxDepth());
            self.lowering = full and hit.ledge.resets_when_full;
        }
        flake.* = spawnFlake(self.random, width, 10);
    }

    if (was_lowering) {
        self.lowering = floor.lower();
        for (ledges) |ledge| {
            if (ledge.lower()) self.lowering = true;
        }
    }
}

fn settle(pile: []u64, x: usize, max_depth: u64) bool {
    var snow_depth = pile[x] + 1;
    // Compare both slopes before moving snow so neither side takes precedence.
    const spread_left = x > 0 and snow_depth -| pile[x - 1] >= units_per_cell;
    const spread_right = x + 1 < pile.len and snow_depth -| pile[x + 1] >= units_per_cell;

    if (spread_left) {
        pile[x - 1] += quarter_cell;
        snow_depth -= quarter_cell;
    }
    if (spread_right) {
        pile[x + 1] += quarter_cell;
        snow_depth -= quarter_cell;
    }
    pile[x] = @min(snow_depth, max_depth);
    return snow_depth >= max_depth;
}

pub fn draw(self: Snow, win: Rect) !void {
    const width: f32 = @floatFromInt(win.width);
    const height: f32 = @floatFromInt(win.height);
    for ([_]Flake.Layer{ .far, .near }) |layer| {
        const glyph: u21 = if (layer == .far) '.' else '\u{2022}';
        const attrs: tb.Attributes = if (layer == .far)
            .{ .fg = .init(.default, .{ .dim = true }) }
        else
            .{};
        for (self.flakes) |flake| {
            if (flake.layer != layer) continue;
            if (flake.x < 0 or flake.x >= width or flake.y < 0 or flake.y >= height) continue;
            try win.setCell(@intFromFloat(flake.x), @intFromFloat(flake.y), glyph, attrs);
        }
    }
    try self.drawLedge(win, self.floorLedge());
}

pub fn drawOverlay(self: *Snow, win: Rect, collision: []const Rect) !void {
    try self.prepareLedges(win, collision);
    for (self.ledges.items) |ledge| try self.drawLedge(win, ledge);
}

fn drawLedge(self: Snow, win: Rect, ledge: Ledge) !void {
    for (ledge.snow, 0..) |snow_depth, column| {
        const x = ledge.x + @as(u31, @intCast(column));
        try depth.drawColumn(win, x, ledge.bottom, snow_depth, .{ .ramp = self.ramp });
    }
}

pub fn resize(self: *Snow, win: Rect) !void {
    if (win.isEmpty()) return;

    const old_width = self.ground.len;
    const old_height = self.height;
    if (win.width != old_width) try self.resizeGround(win.width);
    self.height = win.height;

    const max_depth = self.floorLedge().maxDepth();
    for (self.ground) |*snow_depth| {
        snow_depth.* = @min(snow_depth.*, max_depth);
        self.lowering = self.lowering or snow_depth.* == max_depth;
    }

    const width: f32 = @floatFromInt(win.width);
    const height: f32 = @floatFromInt(win.height);
    if (old_width == 0) {
        for (self.flakes) |*flake| {
            flake.* = spawnFlake(self.random, width, 80);
            if (flake.layer == .far) flake.y = self.random.float(f32) * height;
        }
        return;
    }

    const x_scale = width / @as(f32, @floatFromInt(old_width));
    const y_scale = height / @as(f32, @floatFromInt(old_height));
    for (self.flakes) |*flake| {
        flake.x *= x_scale;
        if (flake.layer == .far and flake.y >= 0) flake.y *= y_scale;
        if (flake.y >= height) flake.* = spawnFlake(self.random, width, 10);
    }
}

fn resizeGround(self: *Snow, width: u31) !void {
    const old_ground = self.ground;
    const ground = try self.allocator.alloc(u64, width);
    if (old_ground.len == 0) {
        @memset(ground, 0);
    } else {
        const old_width: u64 = old_ground.len;
        const new_width: u64 = width;
        // Put both sets of columns on a common grid to weight each overlap.
        for (ground, 0..) |*snow_depth, x| {
            var start = @as(u64, x) * old_width;
            const end = start + old_width;
            var weighted_depth: u128 = 0;
            while (start < end) {
                const old_x: usize = @intCast(start / new_width);
                const next = @min(end, (@as(u64, old_x) + 1) * new_width);
                weighted_depth += @as(u128, old_ground[old_x]) * (next - start);
                start = next;
            }
            snow_depth.* = @intCast((weighted_depth + old_width / 2) / old_width);
        }
    }
    self.allocator.free(old_ground);
    self.ground = ground;
}

fn spawnFlake(random: std.Random, width: f32, max_delay_frames: u8) Flake {
    const layer: Flake.Layer = if (random.uintLessThan(u8, 3) == 0) .near else .far;
    const fall_speed = switch (layer) {
        .far => 0.05 + random.float(f32) * 0.10,
        .near => 0.20 + random.float(f32) * 0.15,
    };
    const delay_frames: f32 = @floatFromInt(1 + random.uintLessThan(u8, max_delay_frames));
    return .{
        .x = random.float(f32) * width,
        .y = -fall_speed * delay_frames,
        .fall_speed = fall_speed,
        .layer = layer,
    };
}
