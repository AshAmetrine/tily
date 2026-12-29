const std = @import("std");
const terminal = @import("../../terminal.zig");
const Rect = terminal.Rect;
const Surfaces = @import("../Surfaces.zig");
const Surface = Surfaces.Surface;
const pile = @import("../pile.zig");

const Vines = @This();
const Point = struct { x: u31, y: u31 };

const bloom_age = 300;
const wilt_duration = 300;
const fragment_stack_limit = 3;
const growth_rate = 1;
const root_spacing = 3;
const landing_gap = 4;

const Root = struct {
    column: f64,
    surface: usize,

    fn at(surface: Surface, x: u31) Root {
        return .{
            .column = relative(x - surface.left, surface.width),
            .surface = surface.index,
        };
    }

    fn screenX(self: Root, surface: Surface) u31 {
        return surface.left + grid(self.column, surface.width);
    }
};

const Plant = struct {
    root: Root,
    variant: u32,
    age: u16 = 0,
    first_seed_age: u16,
    next_seed_age: u16,
    wilt_start: u16,
    seed: ?Seed = null,

    fn visible(self: Plant, age: u16, length: u31) u31 {
        if (age < bloom_age) {
            return 1 + @as(u31, @intCast(@as(u64, length - 1) * age / bloom_age));
        }
        if (age < self.wilt_start) return length;
        const remaining = self.wilt_start + wilt_duration -| age;
        return @intCast(@as(u64, length) * remaining / wilt_duration);
    }
};

const Seed = struct {
    from_x: f64,
    from_y: f64,
    target: Root,
    drift: f64,
    lift: f64,
    duration: u8,
    age: u8 = 0,

    fn currentPoint(self: Seed, win: Rect, target: Point) Point {
        return self.point(win, target, asFloat(self.age) / asFloat(self.duration));
    }

    fn point(self: Seed, win: Rect, target: Point, progress: f64) Point {
        const arc = 4 * progress * (1 - progress);
        const x = std.math.lerp(self.from_x, relative(target.x, win.width), progress);
        const y = std.math.lerp(self.from_y, relative(target.y, win.height), progress);
        return .{
            .x = grid(x + arc * self.drift / asFloat(win.width), win.width),
            .y = grid(y - arc * self.lift / asFloat(win.height), win.height),
        };
    }

    fn clears(self: Seed, surfaces: Surfaces, from: Point, target: Point) bool {
        const dx = absDiff(from.x, target.x);
        const dy = absDiff(from.y, target.y);
        // Check at finer than cell resolution so long flights also clear the edges.
        const samples = 2 * (@as(u64, dx) + dy + 16);
        for (0..samples + 1) |i| {
            const progress = @as(f64, @floatFromInt(i)) / @as(f64, @floatFromInt(samples));
            const pos = self.point(surfaces.win, target, progress);
            if (surfaces.collides(pos.x, pos.y)) return false;
        }
        return true;
    }
};

const Fragment = struct {
    x: f64,
    y: f64,
    drift: i2,
    glyph: u8,
    ticks: u8 = 0,
};

const Stack = struct {
    glyphs: [fragment_stack_limit]u8 = undefined,
    len: u8 = 0,
};

const Route = struct {
    root: Point,
    len: u31,
    left: u31,
    right: u31,
    leans_right: bool,

    fn point(self: Route, step: u31) Point {
        const phase = step % 12;
        const drift = @min(phase, 12 - phase) / 2;
        const x = if (self.leans_right)
            @min(self.right, self.root.x +| drift)
        else
            @max(self.left, self.root.x -| drift);
        return .{ .x = x, .y = self.root.y - step };
    }
};

plants: [48]?Plant = @splat(null),
fragments: [48]?Fragment = @splat(null),
piles: std.ArrayList(std.ArrayList(Stack)) = .empty,
landing_delay: u8 = 0,

pub fn deinit(self: *Vines, allocator: std.mem.Allocator) void {
    for (self.piles.items) |*columns| columns.deinit(allocator);
    self.piles.deinit(allocator);
}

pub fn update(
    self: *Vines,
    allocator: std.mem.Allocator,
    surfaces: Surfaces,
    random: std.Random,
) !void {
    const win = surfaces.win;
    if (win.isEmpty()) return;
    // Keep clipped columns so shrinking the terminal does not erase piles.
    const count = surfaces.collision.len + 1;
    try self.piles.appendNTimes(allocator, .empty, count -| self.piles.items.len);
    for (self.piles.items[0..count], 0..) |*columns, i| {
        const surface = surfaces.get(i) orelse continue;
        try columns.appendNTimes(allocator, .{}, surface.width -| columns.items.len);
    }
    self.landing_delay -|= 1;
    self.updateFragments(surfaces);
    self.agePlants(surfaces, random);

    for (&self.plants) |*slot| {
        const plant = if (slot.*) |*value| value else continue;
        const seed = if (plant.seed) |*value| value else continue;
        if (seed.age < seed.duration) {
            seed.age += 1;
            if (self.landingPoint(surfaces, seed.target)) |target| {
                const pos = seed.currentPoint(win, target);
                if (surfaces.collides(pos.x, pos.y)) {
                    plant.seed = null;
                    plant.next_seed_age = plant.age + 40;
                }
            }
            continue;
        }

        const root = seed.target;
        plant.seed = null;
        plant.next_seed_age = plant.age + random.intRangeAtMost(u16, 80, 150);
        // The destination has been reserved since launch.
        self.sprout(surfaces, root, random);
    }

    var reserved: usize = 0;
    for (self.plants) |slot| {
        const plant = slot orelse continue;
        reserved += 1 + @as(usize, @intFromBool(plant.seed != null));
    }
    if (reserved == 0) {
        if (self.findGroundRoot(surfaces, random)) |root| {
            self.sprout(surfaces, root, random);
        }
        return;
    }

    for (&self.plants) |*slot| {
        if (reserved == self.plants.len) break;
        const plant = if (slot.*) |*value| value else continue;
        if (plant.seed != null or
            plant.age < plant.next_seed_age or
            plant.age >= plant.wilt_start)
        {
            continue;
        }
        const path = route(surfaces, plant.*) orelse continue;
        const from = path.point(path.len - 1);
        if (self.findSeed(surfaces, from, random)) |seed| {
            if (seed.duration >= self.landing_delay) {
                self.landing_delay = seed.duration + landing_gap;
                plant.seed = seed;
                reserved += 1;
                continue;
            }
        }
        plant.next_seed_age = plant.age + random.intRangeAtMost(u16, 30, 50);
    }
}

fn findSeed(
    self: *const Vines,
    surfaces: Surfaces,
    from: Point,
    random: std.Random,
) ?Seed {
    const win = surfaces.win;
    const drift = @as(f64, @floatFromInt(random.intRangeAtMost(i8, -5, 5)));
    const lift = asFloat(random.intRangeAtMost(u8, 1, 6));
    const from_x = relative(from.x, win.width);
    const from_y = relative(from.y, win.height);
    var selected: ?Seed = null;
    var choices: u32 = 0;
    for (0..surfaces.collision.len + 1) |i| {
        const surface = surfaces.get(i) orelse continue;
        if (surface.index != 0 and from.y > surface.row) continue;
        for (surface.left..surface.left + surface.width) |column| {
            const x: u31 = @intCast(column);
            if (!self.rootAvailable(surface, x)) continue;
            const root = Root.at(surface, x);
            const target = self.landingPoint(surfaces, root) orelse continue;
            const distance = absDiff(from.x, x);
            var seed: Seed = .{
                .from_x = from_x,
                .from_y = from_y,
                .target = root,
                .drift = drift,
                .lift = lift,
                .duration = @intCast(std.math.clamp(distance +| 12, 18, 50)),
            };
            if (surfaces.collision.len != 0 and !seed.clears(surfaces, from, target)) {
                // Seeds beneath an obstacle may only have room for a shallow flight.
                seed.drift = 0;
                seed.lift = 0.25;
                if (!seed.clears(surfaces, from, target)) continue;
            }

            choices += 1;
            if (random.uintLessThan(u32, choices) == 0) selected = seed;
        }
    }
    return selected;
}

fn agePlants(self: *Vines, surfaces: Surfaces, random: std.Random) void {
    for (&self.plants) |*slot| {
        const plant = if (slot.*) |*value| value else continue;
        const previous_age = plant.age;
        const death_age = plant.wilt_start + wilt_duration;
        plant.age = @min(death_age, plant.age + growth_rate);
        if (plant.age >= plant.wilt_start) {
            if (route(surfaces, plant.*)) |path| {
                const before = plant.visible(previous_age, path.len);
                const after = plant.visible(plant.age, path.len);
                for (after..before) |step| {
                    const pos = path.point(@intCast(step));
                    self.dropFragment(pos, surfaces.win, random);
                }
            }
        }
        if (plant.age == death_age and plant.seed == null) slot.* = null;
    }
}

fn sprout(self: *Vines, surfaces: Surfaces, root: Root, random: std.Random) void {
    if (self.landingPoint(surfaces, root) == null) return;
    for (&self.plants) |*slot| {
        if (slot.* != null) continue;
        const first_seed_age = random.intRangeAtMost(u16, 450, 650);
        slot.* = .{
            .root = root,
            .variant = random.int(u32),
            .first_seed_age = first_seed_age,
            .next_seed_age = first_seed_age,
            .wilt_start = random.intRangeAtMost(u16, 1200, 1500),
        };
        return;
    }
    unreachable; // A first shoot or a landing always owns a plant slot.
}

fn findGroundRoot(
    self: *const Vines,
    surfaces: Surfaces,
    random: std.Random,
) ?Root {
    var selected: ?Root = null;
    var choices: u32 = 0;
    const ground = surfaces.floor();
    for (0..ground.width) |column| {
        const root = Root.at(ground, @intCast(column));
        if (self.landingPoint(surfaces, root) == null) continue;
        choices += 1;
        if (random.uintLessThan(u32, choices) == 0) selected = root;
    }
    return selected;
}

fn rootAvailable(self: *const Vines, surface: Surface, x: u31) bool {
    for (self.plants) |slot| {
        const plant = slot orelse continue;
        if (nearRoot(plant.root, surface, x)) return false;
        if (plant.seed) |seed| {
            if (nearRoot(seed.target, surface, x)) return false;
        }
    }
    return true;
}

fn nearRoot(root: Root, surface: Surface, x: u31) bool {
    return root.surface == surface.index and absDiff(root.screenX(surface), x) < root_spacing;
}

fn dropFragment(self: *Vines, pos: Point, win: Rect, random: std.Random) void {
    for (&self.fragments) |*slot| {
        if (slot.* != null) continue;
        const glyphs = [_]u8{ ',', '\'', '-', '/', '\\' };
        slot.* = .{
            .x = relative(pos.x, win.width),
            .y = relative(pos.y, win.height),
            .drift = random.intRangeAtMost(i2, -1, 1),
            .glyph = glyphs[random.uintLessThan(usize, glyphs.len)],
        };
        return;
    }
}

fn updateFragments(self: *Vines, surfaces: Surfaces) void {
    const win = surfaces.win;
    for (&self.fragments) |*slot| {
        const fall = if (slot.*) |*value| value else continue;
        fall.ticks +%= 1;
        if (fall.ticks % 2 != 0) continue;
        const old_y = grid(fall.y, win.height);
        const y = @min(old_y + 1, win.height - 1);
        const wind = if (fall.ticks % 4 == 0) fall.drift else 0;
        const offset = @as(f64, @floatFromInt(wind)) / asFloat(win.width);
        const x = grid(fall.x + offset, win.width);
        const surface = surfaces.below(x, old_y);
        const limit = @min(fragment_stack_limit, surfaces.room(surface, x));
        const columns = self.piles.items[surface.index].items;
        const stack = &columns[x - surface.left];
        if (y >= surface.row - @min(stack.len, limit -| 1)) {
            const next = downhill(surfaces, surface, columns, x, fall.drift);
            if (next != x) {
                // Leave the fragment airborne until it reaches the lower surface.
                fall.x = relative(next, win.width);
                fall.drift = 0;
                continue;
            }
            if (stack.len < limit) {
                stack.glyphs[stack.len] = fall.glyph;
                stack.len += 1;
            }
            slot.* = null;
            continue;
        }
        fall.x = relative(x, win.width);
        fall.y = relative(y, win.height);
    }
}

fn downhill(surfaces: Surfaces, surface: Surface, columns: []const Stack, x: u31, drift: i2) u31 {
    const column = x - surface.left;
    const height = columns[column].len;
    const left = if (column > 0 and surfaces.room(surface, x - 1) > 0)
        columns[column - 1].len
    else
        height;
    const right = if (column + 1 < surface.width and surfaces.room(surface, x + 1) > 0)
        columns[column + 1].len
    else
        height;
    return @intCast(pile.downhill(x, height, left, right, 1, .{ .prefer_left = drift < 0 }));
}

const Colors = struct {
    stem: terminal.Attributes,
    dry: terminal.Attributes,
    flowers: [3]terminal.Attributes,
};

pub fn draw(
    self: *const Vines,
    surfaces: Surfaces,
    dim: bool,
    terminal_color: *const terminal.Color,
) !void {
    const win = surfaces.win;
    if (win.isEmpty()) return;
    const seed_attrs: terminal.Attributes = .{ .fg = terminal_color.namedColor(.white, .{}) };
    const colors: Colors = .{
        .stem = .{ .fg = terminal_color.namedColor(.green, .{}) },
        .dry = .{ .fg = terminal_color.namedColor(.yellow, .{ .dim = dim }) },
        .flowers = .{
            .{ .fg = terminal_color.namedColor(.magenta, .{}) },
            seed_attrs,
            .{ .fg = terminal_color.namedColor(.yellow, .{}) },
        },
    };

    for (self.fragments) |slot| {
        const fall = slot orelse continue;
        try win.setCell(grid(fall.x, win.width), grid(fall.y, win.height), fall.glyph, colors.dry);
    }
    for (self.plants) |slot| {
        const plant = slot orelse continue;
        try drawPlant(plant, surfaces, &colors);
    }
    for (0..surfaces.collision.len + 1) |i| {
        const surface = surfaces.get(i) orelse continue;
        if (i >= self.piles.items.len) break;
        const columns = self.piles.items[i].items;
        const width = @min(surface.width, columns.len);
        for (columns[0..width], surface.left..) |stack, column| {
            const x: u31 = @intCast(column);
            const visible = @min(stack.len, surfaces.room(surface, x));
            for (stack.glyphs[0..visible], 0..) |glyph, layer| {
                try win.setCell(x, surface.row - @as(u31, @intCast(layer)), glyph, colors.dry);
            }
        }
    }
    for (self.plants) |slot| {
        const plant = slot orelse continue;
        const seed = plant.seed orelse continue;
        const target = self.landingPoint(surfaces, seed.target) orelse continue;
        const pos = seed.currentPoint(win, target);
        if (surfaces.collides(pos.x, pos.y)) continue;
        try win.setCell(pos.x, pos.y, '.', seed_attrs);
    }
}

fn drawPlant(
    plant: Plant,
    surfaces: Surfaces,
    colors: *const Colors,
) !void {
    const win = surfaces.win;
    const path = route(surfaces, plant) orelse return;
    const wilting = plant.age >= plant.wilt_start;
    const flowering = plant.age >= bloom_age and !wilting;
    const head: u21 = if (flowering) '*' else if (wilting) 'o' else '+';
    const seeding = plant.age >= plant.first_seed_age;
    const head_attrs = if (flowering)
        colors.flowers[plant.variant % colors.flowers.len]
    else
        colors.dry;
    const stem_attrs = if (wilting) colors.dry else colors.stem;
    const visible = plant.visible(plant.age, path.len);
    var previous = path.root;

    for (0..visible) |index| {
        const step: u31 = @intCast(index);
        const pos = path.point(step);
        if (step > 0 and step % 3 == 0) {
            const branch = step / 3 +% plant.variant;
            const right = branch % 2 == 0;
            const length = 2 + branch % 3;
            for (1..length + 1) |offset| {
                const dx: u31 = @intCast(offset);
                const rise: u31 = @divCeil(dx, 2);
                if (rise > pos.y) break;
                if (right and dx >= win.width - pos.x) break;
                if (!right and dx > pos.x) break;
                const x = if (right) pos.x + dx else pos.x - dx;
                const y = pos.y - rise;
                if (surfaces.collides(x, y)) break;
                const tip = dx == length and plant.age >= bloom_age;
                const glyph: u21 = if (tip) head else if (right) '/' else '\\';
                try win.setCell(x, y, glyph, if (tip) head_attrs else stem_attrs);
            }
        }
        const tip = step > 0 and step == visible - 1;
        const glyph: u21 = if (tip)
            if (seeding) 'o' else head
        else if (pos.x < previous.x)
            '\\'
        else if (pos.x > previous.x)
            '/'
        else
            '|';
        const attrs = if (!tip) stem_attrs else if (seeding) colors.dry else head_attrs;
        try win.setCell(pos.x, pos.y, glyph, attrs);
        previous = pos;
    }
}

fn landingPoint(self: *const Vines, surfaces: Surfaces, root: Root) ?Point {
    const surface = surfaces.get(root.surface) orelse return null;
    const x = root.screenX(surface);
    if (root.surface >= self.piles.items.len) return null;
    const columns = self.piles.items[root.surface].items;
    const column = x - surface.left;
    const stack = if (column < columns.len) columns[column].len else 0;
    if (stack >= surfaces.room(surface, x)) return null;
    return .{ .x = x, .y = surface.row - stack };
}

fn route(surfaces: Surfaces, plant: Plant) ?Route {
    const win = surfaces.win;
    const surface = surfaces.get(plant.root.surface) orelse return null;
    const root: Point = .{ .x = plant.root.screenX(surface), .y = surface.row };
    const room = surfaces.room(surface, root.x);
    if (room == 0) return null;

    var left: u31 = 0;
    var right = win.width - 1;
    for (surfaces.collision) |rect| {
        if (rect.isEmpty() or rect.y > win.y + root.y) continue;
        const start = rect.x - win.x;
        const end = start + rect.width;
        if (root.x < start) right = @min(right, start - 1);
        if (root.x >= end) left = @max(left, end);
    }

    const clearance = room - 1;
    const height = clearance - clearance / 5 * @as(u31, @intCast(plant.variant % 3));
    return .{
        .root = root,
        .len = height + 1,
        .left = left,
        .right = right,
        .leans_right = plant.variant % 2 == 0,
    };
}

fn absDiff(a: u31, b: u31) u31 {
    return @max(a, b) - @min(a, b);
}

fn relative(cell: u31, extent: u31) f64 {
    return (asFloat(cell) + 0.5) / asFloat(extent);
}

fn grid(position: f64, extent: u31) u31 {
    return @intFromFloat(std.math.clamp(position * asFloat(extent), 0, asFloat(extent - 1)));
}

fn asFloat(value: u31) f64 {
    return @floatFromInt(value);
}
