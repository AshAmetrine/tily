const std = @import("std");
const Terminal = @import("../../terminal.zig");
const Rect = Terminal.Rect;
const BoxLedge = @import("../BoxLedge.zig");
const Pile = @import("../pile.zig");

const Vines = @This();
const Point = struct { x: u31, y: u31 };

const Surface = enum {
    ground,
    roof,

    const Bounds = struct { left: u31, width: u31, row: u31 };

    fn bounds(self: Surface, win: Rect, box: ?BoxLedge) ?Bounds {
        return switch (self) {
            .ground => .{ .left = 0, .width = win.width, .row = win.height - 1 },
            .roof => if (box) |ledge|
                .{ .left = ledge.left, .width = ledge.width, .row = ledge.row }
            else
                null,
        };
    }
};

const bloom_age = 300;
const wilt_duration = 300;
const fragment_stack_limit = 3;
const growth_rate = 1;
const root_spacing = 3;
const landing_gap = 4;

const Root = struct {
    column: f64,
    surface: Surface,

    fn at(surface: Surface, bounds: Surface.Bounds, x: u31) Root {
        return .{
            .column = relative(x - bounds.left, bounds.width),
            .surface = surface,
        };
    }

    fn screenX(self: Root, bounds: Surface.Bounds) u31 {
        return bounds.left + grid(self.column, bounds.width);
    }

    fn point(self: Root, win: Rect, box: ?BoxLedge) ?Point {
        const bounds = self.surface.bounds(win, box) orelse return null;
        return .{ .x = self.screenX(bounds), .y = bounds.row };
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

    fn clears(self: Seed, win: Rect, from: Point, target: Point, collision: []const Rect) bool {
        const dx = absDiff(from.x, target.x);
        const dy = absDiff(from.y, target.y);
        // Check at finer than cell resolution so long flights also clear the edges.
        const samples = 2 * (@as(u64, dx) + dy + 16);
        for (0..samples + 1) |i| {
            const progress = @as(f64, @floatFromInt(i)) / @as(f64, @floatFromInt(samples));
            if (collides(win, collision, self.point(win, target, progress))) return false;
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
columns: std.ArrayList(std.EnumArray(Surface, Stack)) = .empty,
landing_delay: u8 = 0,

pub fn deinit(self: *Vines, allocator: std.mem.Allocator) void {
    self.columns.deinit(allocator);
}

pub fn update(
    self: *Vines,
    allocator: std.mem.Allocator,
    win: Rect,
    box: ?BoxLedge,
    collision: []const Rect,
    random: std.Random,
) !void {
    if (win.isEmpty()) return;
    // Keep clipped columns so shrinking the terminal does not erase piles.
    try self.columns.appendNTimes(allocator, .initFill(.{}), win.width -| self.columns.items.len);
    self.landing_delay -|= 1;
    self.updateFragments(win, box);
    self.agePlants(win, box, random);

    for (&self.plants) |*slot| {
        const plant = if (slot.*) |*value| value else continue;
        const seed = if (plant.seed) |*value| value else continue;
        if (seed.age < seed.duration) {
            seed.age += 1;
            if (self.landingPoint(win, box, seed.target)) |target| {
                if (collides(win, collision, seed.currentPoint(win, target))) {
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
        self.sprout(win, box, root, random);
    }

    var reserved: usize = 0;
    for (self.plants) |slot| {
        const plant = slot orelse continue;
        reserved += 1 + @as(usize, @intFromBool(plant.seed != null));
    }
    if (reserved == 0) {
        if (self.findGroundRoot(win, box, random)) |root| {
            self.sprout(win, box, root, random);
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
        const path = route(win, box, plant.*) orelse continue;
        const from = path.point(path.len - 1);
        if (self.findSeed(win, box, collision, from, random)) |seed| {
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
    win: Rect,
    box: ?BoxLedge,
    collision: []const Rect,
    from: Point,
    random: std.Random,
) ?Seed {
    const drift = @as(f64, @floatFromInt(random.intRangeAtMost(i8, -5, 5)));
    const lift = asFloat(random.intRangeAtMost(u8, 1, 6));
    const from_x = relative(from.x, win.width);
    const from_y = relative(from.y, win.height);
    var selected: ?Seed = null;
    var choices: u32 = 0;
    for (std.enums.values(Surface)) |surface| {
        const bounds = surface.bounds(win, box) orelse continue;
        if (surface == .roof and from.y > bounds.row) continue;
        for (bounds.left..bounds.left + bounds.width) |column| {
            const x: u31 = @intCast(column);
            if (!self.rootAvailable(surface, bounds, x)) continue;
            const root = Root.at(surface, bounds, x);
            const target = self.landingPoint(win, box, root) orelse continue;
            const distance = absDiff(from.x, x);
            var seed: Seed = .{
                .from_x = from_x,
                .from_y = from_y,
                .target = root,
                .drift = drift,
                .lift = lift,
                .duration = @intCast(std.math.clamp(distance +| 12, 18, 50)),
            };
            if (collision.len != 0 and !seed.clears(win, from, target, collision)) {
                // Seeds beneath an obstacle may only have room for a shallow flight.
                seed.drift = 0;
                seed.lift = 0.25;
                if (!seed.clears(win, from, target, collision)) continue;
            }

            choices += 1;
            if (random.uintLessThan(u32, choices) == 0) selected = seed;
        }
    }
    return selected;
}

fn agePlants(self: *Vines, win: Rect, box: ?BoxLedge, random: std.Random) void {
    for (&self.plants) |*slot| {
        const plant = if (slot.*) |*value| value else continue;
        const previous_age = plant.age;
        const death_age = plant.wilt_start + wilt_duration;
        plant.age = @min(death_age, plant.age + growth_rate);
        if (plant.age >= plant.wilt_start) {
            if (route(win, box, plant.*)) |path| {
                const before = plant.visible(previous_age, path.len);
                const after = plant.visible(plant.age, path.len);
                for (after..before) |step| {
                    const pos = path.point(@intCast(step));
                    self.dropFragment(pos, win, random);
                }
            }
        }
        if (plant.age == death_age and plant.seed == null) slot.* = null;
    }
}

fn sprout(self: *Vines, win: Rect, box: ?BoxLedge, root: Root, random: std.Random) void {
    if (self.landingPoint(win, box, root) == null) return;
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
    win: Rect,
    box: ?BoxLedge,
    random: std.Random,
) ?Root {
    var selected: ?Root = null;
    var choices: u32 = 0;
    const bounds = Surface.ground.bounds(win, box).?;
    for (0..bounds.width) |column| {
        const root = Root.at(.ground, bounds, @intCast(column));
        if (self.landingPoint(win, box, root) == null) continue;
        choices += 1;
        if (random.uintLessThan(u32, choices) == 0) selected = root;
    }
    return selected;
}

fn rootAvailable(self: *const Vines, surface: Surface, bounds: Surface.Bounds, x: u31) bool {
    for (self.plants) |slot| {
        const plant = slot orelse continue;
        if (nearRoot(plant.root, surface, bounds, x)) return false;
        if (plant.seed) |seed| {
            if (nearRoot(seed.target, surface, bounds, x)) return false;
        }
    }
    return true;
}

fn nearRoot(root: Root, surface: Surface, bounds: Surface.Bounds, x: u31) bool {
    return root.surface == surface and absDiff(root.screenX(bounds), x) < root_spacing;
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

fn updateFragments(self: *Vines, win: Rect, box: ?BoxLedge) void {
    for (&self.fragments) |*slot| {
        const fall = if (slot.*) |*value| value else continue;
        fall.ticks +%= 1;
        if (fall.ticks % 2 != 0) continue;
        const old_y = grid(fall.y, win.height);
        const y = @min(old_y + 1, win.height - 1);
        const wind = if (fall.ticks % 4 == 0) fall.drift else 0;
        const offset = @as(f64, @floatFromInt(wind)) / asFloat(win.width);
        const x = grid(fall.x + offset, win.width);
        const surface: Surface = if (box) |ledge|
            if (old_y <= ledge.row and ledge.contains(x)) .roof else .ground
        else
            .ground;
        const bounds = surface.bounds(win, box).?;
        const base: Point = .{ .x = x, .y = bounds.row };
        const limit = stackLimit(box, surface, base);
        const index = columnIndex(box, surface, x);
        const stack = self.columns.items[index].getPtr(surface);
        if (y >= base.y - @min(stack.len, limit -| 1)) {
            const next = self.downhill(win, box, surface, base, stack.len, fall.drift);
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

fn downhill(
    self: *const Vines,
    win: Rect,
    box: ?BoxLedge,
    surface: Surface,
    base: Point,
    height: u31,
    drift: i2,
) u31 {
    var depths: [2]u31 = @splat(height);
    for ([_]i2{ -1, 1 }, &depths) |direction, *depth| {
        const neighbor = @as(i64, base.x) + direction;
        if (neighbor < 0 or neighbor >= win.width) continue;
        const next: u31 = @intCast(neighbor);
        if (surface == .roof and !box.?.contains(next)) continue;
        if (surfaceRoom(box, surface, .{ .x = next, .y = base.y }) == 0) continue;
        depth.* = self.stackHeight(box, surface, next);
    }
    return @intCast(Pile.downhill(base.x, height, depths[0], depths[1], 1, .{
        .prefer_left = drift < 0,
    }));
}

fn stackLimit(box: ?BoxLedge, surface: Surface, base: Point) u31 {
    return @min(fragment_stack_limit, surfaceRoom(box, surface, base));
}

fn surfaceRoom(box: ?BoxLedge, surface: Surface, base: Point) u31 {
    const height = base.y + 1;
    if (box) |ledge| {
        if (surface == .ground and ledge.contains(base.x)) return height -| ledge.below;
    }
    return height;
}

fn columnIndex(box: ?BoxLedge, surface: Surface, x: u31) u31 {
    return if (surface == .roof) x - box.?.left else x;
}

fn stackHeight(self: *const Vines, box: ?BoxLedge, surface: Surface, x: u31) u31 {
    const index = columnIndex(box, surface, x);
    if (index >= self.columns.items.len) return 0;
    return self.columns.items[index].get(surface).len;
}

const Colors = struct {
    stem: Terminal.Attributes,
    dry: Terminal.Attributes,
    flowers: [3]Terminal.Attributes,
};

pub fn draw(
    self: *const Vines,
    win: Rect,
    box: ?BoxLedge,
    collision: []const Rect,
    dim: bool,
    terminal_color: *const Terminal.Color,
) !void {
    if (win.isEmpty()) return;
    const seed_attrs: Terminal.Attributes = .{ .fg = terminal_color.namedColor(.white, .{}) };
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
        try drawPlant(plant, win, box, &colors);
    }
    for (std.enums.values(Surface)) |surface| {
        const bounds = surface.bounds(win, box) orelse continue;
        const y = bounds.row;
        const width = @min(bounds.width, self.columns.items.len);
        for (self.columns.items[0..width], bounds.left..) |column, i| {
            const stack = column.get(surface);
            const x: u31 = @intCast(i);
            const visible = @min(stack.len, stackLimit(box, surface, .{ .x = x, .y = y }));
            for (stack.glyphs[0..visible], 0..) |glyph, layer| {
                try win.setCell(x, y - @as(u31, @intCast(layer)), glyph, colors.dry);
            }
        }
    }
    for (self.plants) |slot| {
        const plant = slot orelse continue;
        const seed = plant.seed orelse continue;
        const target = self.landingPoint(win, box, seed.target) orelse continue;
        const pos = seed.currentPoint(win, target);
        if (collides(win, collision, pos)) continue;
        try win.setCell(pos.x, pos.y, '.', seed_attrs);
    }
}

fn drawPlant(
    plant: Plant,
    win: Rect,
    box: ?BoxLedge,
    colors: *const Colors,
) !void {
    const path = route(win, box, plant) orelse return;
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
                if (box) |ledge| {
                    if (ledge.contains(x) and y > ledge.row and y < ledge.below) break;
                }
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

fn landingPoint(self: *const Vines, win: Rect, box: ?BoxLedge, root: Root) ?Point {
    const base = root.point(win, box) orelse return null;
    const stack = self.stackHeight(box, root.surface, base.x);
    if (stack >= surfaceRoom(box, root.surface, base)) return null;
    return .{ .x = base.x, .y = base.y - stack };
}

fn route(win: Rect, box: ?BoxLedge, plant: Plant) ?Route {
    const root = plant.root.point(win, box) orelse return null;
    const room = surfaceRoom(box, plant.root.surface, root);
    if (room == 0) return null;

    var left: u31 = 0;
    var right = win.width - 1;
    if (plant.root.surface == .ground) {
        if (box) |ledge| {
            const end = ledge.left + ledge.width;
            if (root.x < ledge.left) {
                right = ledge.left - 1;
            } else if (root.x >= end) {
                left = end;
            }
        }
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

fn collides(win: Rect, collision: []const Rect, pos: Point) bool {
    const x = win.x + pos.x;
    const y = win.y + pos.y;
    for (collision) |rect| {
        if (x >= rect.x and x - rect.x < rect.width and
            y >= rect.y and y - rect.y < rect.height) return true;
    }
    return false;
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
