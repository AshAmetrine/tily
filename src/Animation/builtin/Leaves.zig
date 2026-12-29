const std = @import("std");
const terminal = @import("../../terminal.zig");
const Rect = terminal.Rect;
const Surfaces = @import("../Surfaces.zig");
const pile = @import("../pile.zig");

const Leaves = @This();
const Surface = Surfaces.Surface;

const Leaf = struct {
    glyph: u2,
    ochre: bool,

    const Colors = struct {
        red: terminal.Attributes.AttributeSet,
        yellow: terminal.Attributes.AttributeSet,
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

const Stack = struct {
    leaves: [2]Leaf = undefined,
    len: u2 = 0,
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
floor: std.ArrayList(std.ArrayList(Leaf)) = .empty,
ledges: std.ArrayList(std.ArrayList(Stack)) = .empty,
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
    for (self.ledges.items) |*ledge| ledge.deinit(self.allocator);
    self.ledges.deinit(self.allocator);
    for (self.floor.items) |*column| column.deinit(self.allocator);
    self.floor.deinit(self.allocator);
    self.particles.deinit(self.allocator);
    self.* = undefined;
}

pub fn reserveColumns(self: *Leaves, win: Rect) !void {
    if (win.height == 0) return;
    // Keep columns hidden by a smaller window for when it grows again.
    try self.floor.appendNTimes(self.allocator, .empty, win.width -| self.floor.items.len);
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
        for (self.floor.items[0..self.width]) |column| {
            if (column.items.len >= self.height) {
                self.startGust();
                break;
            }
        }
    }
}

pub fn update(self: *Leaves, surfaces: Surfaces) !void {
    const extra = surfaces.collision.len -| self.ledges.items.len;
    try self.ledges.appendNTimes(self.allocator, .empty, extra);
    for (surfaces.collision, self.ledges.items[0..surfaces.collision.len]) |rect, *ledge| {
        try ledge.appendNTimes(self.allocator, .{}, rect.width -| ledge.items.len);
    }
    if (self.gust) |*gust| return self.updateGust(gust, surfaces);

    const height: f64 = @floatFromInt(self.height);
    const width: f64 = @floatFromInt(self.width);
    for (self.particles.items[0..self.count]) |*particle| {
        const x: u31 = @intFromFloat(particle.relative_x * width);
        const previous_y = particle.y;
        const previous_row = @floor(previous_y);
        particle.y += particle.speed;
        if (@floor(particle.y) == previous_row) continue;

        errdefer particle.y = previous_y;
        const landed = try self.settle(x, previous_row, particle.*, surfaces);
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

fn settle(self: *Leaves, x: u31, previous_row: f64, particle: Particle, surfaces: Surfaces) !bool {
    const row: u31 = @intFromFloat(@max(0, previous_row));
    const surface = surfaces.below(x, row);
    const depth = self.pileDepth(surface, x);
    const landing: f64 = @floatFromInt(surface.row + 1 -| depth);
    if (previous_row >= landing or particle.y < landing) return false;

    const destination = self.pileDestination(surfaces, surface, x);
    if (surface.index == 0) {
        const floor = &self.floor.items[destination];
        if (floor.items.len < self.height) {
            try floor.append(self.allocator, particle.leaf);
            if (floor.items.len == self.height) self.startGust();
        }
    } else {
        const stack = &self.ledges.items[surface.index - 1].items[destination - surface.left];
        if (stack.len < @min(stack.leaves.len, surfaces.room(surface, destination))) {
            stack.leaves[stack.len] = particle.leaf;
            stack.len += 1;
        }
    }
    return true;
}

fn startGust(self: *Leaves) void {
    self.gust = .{ .direction = if (self.random.boolean()) 1 else -1 };
    self.particles.shrinkRetainingCapacity(self.count);
    for (self.particles.items) |*particle| particle.speed = self.gustSpeed();
}

fn updateGust(self: *Leaves, gust: *Gust, surfaces: Surfaces) !void {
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
    try self.liftGustRow(gust.row, surfaces);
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

fn liftGustRow(self: *Leaves, row: u31, surfaces: Surfaces) !void {
    const minimum: usize = @intFromBool(self.height > 1);
    try self.particles.ensureUnusedCapacity(self.allocator, self.width);
    for (self.floor.items[0..self.width], 0..) |*floor, index| {
        if (floor.items.len <= minimum) continue;
        const y = self.height -| @as(u31, @intCast(floor.items.len));
        if (y <= row) {
            self.particles.appendAssumeCapacity(self.lifted(floor.pop().?, @intCast(index), y));
        }
    }

    for (1..surfaces.collision.len + 1) |i| {
        const surface = surfaces.get(i) orelse continue;
        if (surface.row > row + 1) continue;
        const columns = self.ledges.items[i - 1].items[0..surface.width];
        try self.particles.ensureUnusedCapacity(self.allocator, columns.len);
        for (columns, surface.left..) |*stack, column| {
            if (stack.len == 0) continue;
            const y = surface.row -| (stack.len - 1);
            if (y > row) continue;
            stack.len -= 1;
            const leaf = stack.leaves[stack.len];
            self.particles.appendAssumeCapacity(self.lifted(leaf, @intCast(column), y));
        }
    }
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

fn pileDepth(self: *const Leaves, surface: Surface, x: u31) u31 {
    if (surface.index == 0) return @intCast(self.floor.items[x].items.len);
    return self.ledges.items[surface.index - 1].items[x - surface.left].len;
}

fn pileDestination(self: *const Leaves, surfaces: Surfaces, surface: Surface, start: u31) u31 {
    const max_step: usize = if (surface.index == 0) max_floor_step else 1;
    const end = surface.left + surface.width;
    var x = start;
    while (true) {
        const depth = self.pileDepth(surface, x);
        const left = if (x > surface.left and surfaces.room(surface, x - 1) > 0)
            self.pileDepth(surface, x - 1)
        else
            depth;
        const right = if (x + 1 < end and surfaces.room(surface, x + 1) > 0)
            self.pileDepth(surface, x + 1)
        else
            depth;
        const next = pile.downhill(x, depth, left, right, max_step, .{ .random = self.random });
        if (next == x) return x;
        x = @intCast(next);
    }
}

pub fn draw(
    self: Leaves,
    surfaces: Surfaces,
    dim: bool,
    terminal_color: *const terminal.Color,
) !void {
    const win = surfaces.win;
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

    for (self.floor.items[0..win.width], 0..) |column, x| {
        const depth = @min(win.height, column.items.len);
        for (column.items[0..depth], 0..) |leaf, level| {
            try leaf.draw(win, @intCast(x), @intCast(win.height - 1 - level), colors);
        }
    }
    for (1..surfaces.collision.len + 1) |i| {
        if (i > self.ledges.items.len) break;
        const surface = surfaces.get(i) orelse continue;
        const columns = self.ledges.items[i - 1].items;
        const width_cells = @min(surface.width, columns.len);
        for (columns[0..width_cells], surface.left..) |stack, column| {
            if (stack.len == 0) continue;
            const x: u31 = @intCast(column);
            const visible = @min(stack.len, surfaces.room(surface, x));
            for (stack.leaves[0..visible], 0..) |leaf, layer| {
                try leaf.draw(win, x, surface.row - @as(u31, @intCast(layer)), colors);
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
