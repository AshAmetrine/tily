const std = @import("std");
const Terminal = @import("../../terminal.zig");
const Rect = Terminal.Rect;

const Stars = @This();

const Star = struct {
    // Fixed-point fractions of the window dimensions.
    relative_x: u31,
    relative_y: u31,
    phase: f32,
    phase_step: f32,
    sparkles: bool,
};

pub const Options = struct {
    star_count: usize = 100,
};

allocator: std.mem.Allocator,
stars: []Star,

pub fn init(allocator: std.mem.Allocator, random: std.Random, opts: Options) !Stars {
    const stars = try allocator.alloc(Star, opts.star_count);
    for (stars) |*star| star.* = initStar(random);
    return .{
        .allocator = allocator,
        .stars = stars,
    };
}

pub fn deinit(self: *Stars) void {
    self.allocator.free(self.stars);
    self.* = undefined;
}

pub fn update(self: *Stars) void {
    for (self.stars) |*star| {
        star.phase += star.phase_step;
        if (star.phase >= 1.0) star.phase -= 1.0;
    }
}

pub fn draw(self: Stars, win: Rect) !void {
    if (win.isEmpty()) return;

    for (self.stars) |star| {
        const x: u31 = @intCast((@as(u64, star.relative_x) * win.width) >> 31);
        const y: u31 = @intCast((@as(u64, star.relative_y) * win.height) >> 31);
        const dim = star.phase < 0.8;
        const sparkle = star.sparkles and star.phase >= 0.88 and star.phase < 0.92;
        const glyph: u21 = if (sparkle) '+' else '.';
        try win.setCell(x, y, glyph, .{ .fg = .init(.default, .{ .dim = dim }) });
    }
}

fn initStar(random: std.Random) Star {
    const cycle_frames = 50.0 + random.float(f32) * 70.0;
    return .{
        .relative_x = random.int(u31),
        .relative_y = random.int(u31),
        .phase = random.float(f32),
        .phase_step = 1.0 / cycle_frames,
        .sparkles = random.uintLessThan(u8, 16) == 0,
    };
}
