const std = @import("std");
const terminal = @import("terminal.zig");
const Rect = terminal.Rect;
const Surfaces = @import("Animation/Surfaces.zig");
const depth = @import("Animation/depth.zig");
const builtin = @import("Animation/builtin.zig");

const Animation = @This();

pub const Type = builtin.Type;

const Options = struct {
    dim_colors: bool = true,
    block_ramp: depth.Ramp = .half,
    stars: builtin.Stars.Options = .{},
};

allocator: std.mem.Allocator,
win: Rect,
random: std.Random,
opts: Options = .{},

snow: ?builtin.Snow = null,
stars: ?builtin.Stars = null,
rain: ?builtin.Rain = null,
vines: builtin.Vines = .{},
leaves: ?builtin.Leaves = null,

pub fn init(allocator: std.mem.Allocator, win: Rect, random: std.Random, opts: Options) Animation {
    return .{
        .allocator = allocator,
        .win = win,
        .random = random,
        .opts = opts,
    };
}

pub fn deinit(self: *Animation) void {
    if (self.snow) |*snow| snow.deinit();
    if (self.stars) |*stars| stars.deinit();
    if (self.rain) |*rain| rain.deinit();
    if (self.leaves) |*leaves| leaves.deinit();
    self.vines.deinit(self.allocator);
}

pub fn update(self: *Animation, mode: Type, collisions: []const Rect) !void {
    const surfaces: Surfaces = .{ .win = self.win, .collision = collisions };
    return switch (mode) {
        .snow => self.snow.?.update(self.win, collisions),
        .stars => self.stars.?.update(),
        .rain => self.rain.?.update(surfaces),
        .vines => self.vines.update(self.allocator, surfaces, self.random),
        .leaves => self.leaves.?.update(surfaces),
    };
}

pub fn draw(
    self: *const Animation,
    mode: Type,
    collisions: []const Rect,
    terminal_color: *const terminal.Color,
) !void {
    const surfaces: Surfaces = .{ .win = self.win, .collision = collisions };
    return switch (mode) {
        .snow => self.snow.?.draw(self.win),
        .stars => self.stars.?.draw(self.win),
        .rain => self.rain.?.draw(self.win, self.opts.dim_colors, terminal_color),
        .vines => self.vines.draw(surfaces, self.opts.dim_colors, terminal_color),
        .leaves => self.leaves.?.draw(surfaces, self.opts.dim_colors, terminal_color),
    };
}

pub fn drawSnowOverlay(self: *Animation, collisions: []const Rect) !void {
    try self.snow.?.drawOverlay(self.win, collisions);
}

pub fn resize(self: *Animation, win: Rect) !void {
    if (self.leaves) |*leaves| try leaves.reserveColumns(win);
    if (self.rain) |*rain| try rain.reserveColumns(win);
    if (self.snow) |*snow| try snow.resize(win);
    if (self.rain) |*rain| rain.resize(win);
    if (self.leaves) |*leaves| leaves.resize(win);
    self.win = win;
    // Stars resize in `draw`.
}

pub fn prepare(self: *Animation, anim: Type) !void {
    switch (anim) {
        .snow => if (self.snow == null) {
            self.snow = try builtin.Snow.init(self.allocator, self.win, self.random, .{
                .ramp = self.opts.block_ramp,
            });
        },
        .stars => if (self.stars == null) {
            self.stars = try builtin.Stars.init(
                self.allocator,
                self.random,
                self.opts.stars,
            );
        },
        .rain => if (self.rain == null) {
            self.rain = try builtin.Rain.init(
                self.allocator,
                self.win,
                self.random,
                self.opts.block_ramp,
            );
        },
        .leaves => if (self.leaves == null) {
            self.leaves = try builtin.Leaves.init(self.allocator, self.win, self.random);
        },
        .vines => {},
    }
}
