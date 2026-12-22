const std = @import("std");
const Terminal = @import("../../terminal.zig");
const Rect = Terminal.Rect;
const BoxLedge = @import("../BoxLedge.zig");
const Pile = @import("../pile.zig");

const Leaves = @This();
const Surface = enum { floor, ledge };

const Leaf = struct {
    glyph: u2,
    ochre: bool,

    const Colors = struct {
        red: Terminal.Attributes.AttributeSet,
        yellow: Terminal.Attributes.AttributeSet,
    };

    fn rotate(self: *Leaf) void {
        self.glyph = (self.glyph + 1) % @as(u2, leaf_glyphs.len);
    }

    fn draw(self: Leaf, win: Rect, x: u31, y: u31, colors: Colors) !void {
        try win.setCell(x, y, leaf_glyphs[self.glyph], .{
            .fg = if (self.ochre) colors.yellow else colors.red,
        });
    }
};

const Column = struct {
    floor: std.ArrayList(Leaf) = .empty,
    ledge: [2]?Leaf = @splat(null),
};

const Particle = struct {
    relative_x: f64,
    y: f64,
    speed: f64,
    direction: i32,
    rows_until_drift: u8,
    leaf: Leaf,

    fn onScreen(self: Particle, height: f64) bool {
        return self.y >= 0 and self.y < height and
            self.relative_x >= 0 and self.relative_x < 1;
    }
};

const Gust = struct {
    direction: f64,
    row: u31 = 0,
    row_wait: u8 = 0,
};

const leaf_glyphs = [_]u21{ ',', '~', '\'' };
const max_floor_step = 2;
const max_falling_particles = 60;
const gust_row_interval = 8;

allocator: std.mem.Allocator,
random: std.Random,
particles: std.ArrayList(Particle) = .empty,
columns: std.ArrayList(Column) = .empty,
width: u31 = 0,
height: u31 = 0,
count: usize = 0,
gust: ?Gust = null,

pub fn init(
    allocator: std.mem.Allocator,
    win: Rect,
    random: std.Random,
) !Leaves {
    var self: Leaves = .{
        .allocator = allocator,
        .random = random,
    };
    errdefer self.deinit();
    try self.particles.resize(allocator, max_falling_particles);
    try self.reserveColumns(win);
    self.resize(win);
    return self;
}

pub fn deinit(self: *Leaves) void {
    for (self.columns.items) |*column| column.floor.deinit(self.allocator);
    self.columns.deinit(self.allocator);
    self.particles.deinit(self.allocator);
    self.* = undefined;
}

pub fn reserveColumns(self: *Leaves, win: Rect) !void {
    if (win.height == 0) return;
    // Keep columns hidden by a smaller window for when it grows again.
    try self.columns.appendNTimes(self.allocator, .{}, win.width -| self.columns.items.len);
}

pub fn resize(self: *Leaves, win: Rect) void {
    if (win.isEmpty()) return;
    const previous_height = self.height;
    self.width = win.width;
    self.height = win.height;

    if (previous_height == 0) {
        const height: f64 = @floatFromInt(win.height);
        for (self.particles.items) |*particle| {
            particle.* = self.spawn();
            particle.y = self.random.float(f64) * height;
        }
    } else if (previous_height != win.height) {
        const scale_y = @as(f64, @floatFromInt(win.height)) /
            @as(f64, @floatFromInt(previous_height));
        for (self.particles.items) |*particle| {
            particle.y *= scale_y;
        }
    }

    const cells = @as(u64, win.width) * win.height;
    self.count = @intCast(std.math.clamp(cells / 75, 1, max_falling_particles));
    if (self.gust) |*gust| {
        gust.row = @min(gust.row, self.height -| 2);
    } else {
        for (self.columns.items[0..self.width]) |column| {
            if (column.floor.items.len >= self.height) {
                self.startGust();
                break;
            }
        }
    }
}

pub fn update(self: *Leaves, ledge: ?BoxLedge) !void {
    if (self.gust) |*gust| {
        return self.updateGust(gust, ledge);
    }

    const height: f64 = @floatFromInt(self.height);
    const width: f64 = @floatFromInt(self.width);
    for (self.particles.items[0..self.count]) |*particle| {
        const x: u31 = @intFromFloat(particle.relative_x * width);
        const previous_y = particle.y;
        const previous_row = @floor(previous_y);
        particle.y += particle.speed;
        if (@floor(particle.y) == previous_row) continue;

        errdefer particle.y = previous_y;
        const landed = try self.settle(x, previous_row, particle.*, ledge);
        if (landed or particle.y >= height) {
            if (self.gust != null) {
                particle.relative_x = -1;
                return;
            }
            particle.* = self.spawn();
            continue;
        }
        particle.leaf.rotate();
        particle.rows_until_drift -= 1;
        if (particle.rows_until_drift != 0) continue;

        const next_x = @as(i32, x) + particle.direction;
        const in_bounds = next_x >= 0 and next_x < self.width;
        if (in_bounds) {
            particle.relative_x = (@as(f64, @floatFromInt(next_x)) + 0.5) / width;
        }
        if (!in_bounds or self.random.uintLessThan(u8, 4) == 0) {
            particle.direction = -particle.direction;
        }
        particle.rows_until_drift = self.random.intRangeAtMost(u8, 1, 2);
    }
}

fn settle(self: *Leaves, x: u31, previous_row: f64, particle: Particle, ledge: ?BoxLedge) !bool {
    if (ledge) |box| if (box.contains(x) and self.settleLedge(box, x, previous_row, particle)) {
        return true;
    };

    const depth = pileDepth(self.columns.items[x], self.height, .floor);
    const surface: f64 = @floatFromInt(self.height - depth);
    if (previous_row >= surface or particle.y < surface) return false;

    const destination = self.pileDestination(.floor, self.width, self.height, x);
    const floor = &self.columns.items[destination].floor;
    if (floor.items.len < self.height) {
        try floor.append(self.allocator, particle.leaf);
        if (floor.items.len == self.height) self.startGust();
    }
    return true;
}

fn startGust(self: *Leaves) void {
    self.gust = .{ .direction = if (self.random.boolean()) 1 else -1 };
    self.particles.shrinkRetainingCapacity(self.count);
    for (self.particles.items) |*particle| particle.speed = self.gustSpeed();
}

fn updateGust(self: *Leaves, gust: *Gust, ledge: ?BoxLedge) !void {
    const height: f64 = @floatFromInt(self.height);
    const width: f64 = @floatFromInt(self.width);
    const wind = gust.direction / width;
    var i: usize = 0;
    while (i < self.particles.items.len) {
        const particle = &self.particles.items[i];
        if (particle.onScreen(height)) {
            particle.relative_x += wind * particle.speed;
            const vertical: f64 = @floatFromInt(particle.direction);
            const drift = vertical * self.random.float(f64) * 0.55 - 0.15;
            particle.y = std.math.clamp(particle.y + drift, 0, height - 0.5);
            particle.rows_until_drift -= 1;
            if (particle.rows_until_drift == 0) {
                particle.leaf.rotate();
                particle.direction = -particle.direction;
                particle.rows_until_drift = self.random.intRangeAtMost(u8, 2, 5);
            }
        }
        if (particle.onScreen(height)) {
            i += 1;
        } else {
            _ = self.particles.swapRemove(i);
        }
    }

    if (gust.row_wait != 0) {
        gust.row_wait -= 1;
        return;
    }
    try self.liftGustRow(gust.row, ledge);
    if (gust.row < self.height -| 2) {
        gust.row += 1;
        gust.row_wait = gust_row_interval - 1;
        return;
    }
    if (self.particles.items.len != 0) return;

    self.gust = null;
    const particles = self.particles.addManyAsSliceAssumeCapacity(max_falling_particles);
    for (particles) |*particle| particle.* = self.spawn();
}

fn liftGustRow(self: *Leaves, row: u31, ledge: ?BoxLedge) !void {
    const minimum: usize = @intFromBool(self.height > 1);
    // A column can contribute a leaf from the floor and another from the ledge.
    const capacity = @as(usize, self.width) + if (ledge) |box| box.width else 0;
    try self.particles.ensureUnusedCapacity(self.allocator, capacity);
    for (self.columns.items[0..self.width], 0..) |*column, index| {
        const x: u31 = @intCast(index);

        if (ledge) |box| self.liftLedgeLeaf(box, x, row);

        const floor = &column.floor;
        if (floor.items.len > minimum) {
            const y = self.height - pileDepth(column.*, self.height, .floor);
            if (y <= row) self.particles.appendAssumeCapacity(self.lifted(floor.pop().?, x, y));
        }
    }
}

fn liftLedgeLeaf(self: *Leaves, box: BoxLedge, x: u31, row: u31) void {
    if (!box.contains(x)) return;

    const slots = &self.columns.items[x - box.left].ledge;
    const slot: u31 = @intFromBool(box.row != 0 and slots[1] != null);
    const y = box.row - slot;
    if (y > row) return;

    const leaf = slots[slot] orelse return;
    slots[slot] = null;
    self.particles.appendAssumeCapacity(self.lifted(leaf, x, y));
}

fn lifted(self: *const Leaves, leaf: Leaf, x: u31, y: u31) Particle {
    const width: f64 = @floatFromInt(self.width);
    return .{
        .relative_x = (@as(f64, @floatFromInt(x)) + self.random.float(f64)) / width,
        .y = @max(0, @as(f64, @floatFromInt(y)) - self.random.float(f64)),
        .speed = self.gustSpeed(),
        .direction = if (self.random.boolean()) 1 else -1,
        .rows_until_drift = self.random.intRangeAtMost(u8, 1, 5),
        .leaf = leaf,
    };
}

fn gustSpeed(self: *const Leaves) f64 {
    return 1 + 2 * self.random.float(f64);
}

fn settleLedge(self: Leaves, box: BoxLedge, x: u31, previous_row: f64, particle: Particle) bool {
    const column = x - box.left;
    const capacity = @min(box.row + 1, 2);
    const depth = pileDepth(self.columns.items[column], capacity, .ledge);
    const surface: f64 = @floatFromInt(box.row + 1 - depth);
    if (previous_row >= surface or particle.y < surface) return false;

    const destination = self.pileDestination(.ledge, box.width, capacity, column);
    const target = &self.columns.items[destination];
    const layer = pileDepth(target.*, capacity, .ledge);
    if (layer < capacity) target.ledge[layer] = particle.leaf;
    return true;
}

fn pileDepth(column: Column, cap: u31, surface: Surface) u31 {
    if (surface == .floor) return @intCast(@min(cap, column.floor.items.len));
    if (column.ledge[0] == null) return 0;
    return if (cap == 2 and column.ledge[1] != null) 2 else 1;
}

fn pileDestination(self: Leaves, surface: Surface, width: u31, cap: u31, start: u31) usize {
    const columns = self.columns.items[0..width];
    const max_step: usize = if (surface == .floor) max_floor_step else 1;
    var x: usize = start;
    while (true) {
        const depth = pileDepth(columns[x], cap, surface);
        const left = if (x > 0) pileDepth(columns[x - 1], cap, surface) else depth;
        const right = if (x + 1 < columns.len) pileDepth(columns[x + 1], cap, surface) else depth;
        const next = Pile.downhill(x, depth, left, right, max_step, .{ .random = self.random });
        if (next == x) return x;
        x = next;
    }
}

pub fn draw(
    self: Leaves,
    win: Rect,
    ledge: ?BoxLedge,
    dim: bool,
    terminal_color: *const Terminal.Color,
) !void {
    if (win.isEmpty()) return;
    const width: f64 = @floatFromInt(win.width);
    const height: f64 = @floatFromInt(win.height);
    const colors: Leaf.Colors = .{
        .red = terminal_color.namedColor(.red, .{ .dim = dim }),
        .yellow = terminal_color.namedColor(.yellow, .{ .dim = dim }),
    };
    const active_count = if (self.gust != null) self.particles.items.len else self.count;
    for (self.particles.items[0..active_count]) |particle| {
        if (!particle.onScreen(height)) continue;
        const x: u31 = @intFromFloat(particle.relative_x * width);
        const y: u31 = @intFromFloat(particle.y);
        try particle.leaf.draw(win, x, y, colors);
    }

    for (self.columns.items[0..win.width], 0..) |column, x| {
        const depth = pileDepth(column, win.height, .floor);
        for (column.floor.items[0..depth], 0..) |leaf, level| {
            try leaf.draw(win, @intCast(x), @intCast(win.height - 1 - level), colors);
        }
    }
    if (ledge) |box| {
        for (self.columns.items[0..box.width], 0..) |column, x| {
            const screen_x = box.left + @as(u31, @intCast(x));
            if (column.ledge[0]) |leaf| try leaf.draw(win, screen_x, box.row, colors);
            if (box.row == 0) continue;
            if (column.ledge[1]) |leaf| {
                try leaf.draw(win, screen_x, box.row - 1, colors);
            }
        }
    }
}

fn spawn(self: Leaves) Particle {
    const uniform = self.random.float(f64);
    const speed = 0.28 + uniform * 0.27;
    return .{
        .relative_x = self.random.float(f64),
        .y = -speed * @as(f64, @floatFromInt(self.random.intRangeAtMost(u8, 1, 18))),
        .speed = speed,
        .direction = if (self.random.boolean()) 1 else -1,
        .rows_until_drift = self.random.intRangeAtMost(u8, 1, 2),
        .leaf = .{
            .glyph = self.random.uintLessThan(u2, leaf_glyphs.len),
            .ochre = self.random.boolean(),
        },
    };
}
