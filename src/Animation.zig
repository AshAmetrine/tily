const std = @import("std");
const Terminal = @import("terminal.zig");
const Rect = Terminal.Rect;
const Surfaces = @import("Animation/Surfaces.zig");
const Depth = @import("Animation/depth.zig");
const builtin = @import("Animation/builtin.zig");

const Animation = @This();

pub const Type = builtin.Type;

const Options = struct {
    dim_colors: bool = true,
    block_ramp: Depth.Ramp = .half,
    stars: builtin.Stars.Options = .{},
};

allocator: std.mem.Allocator,
win: Rect,
random: std.Random,
builtins: builtin.Instances = .{},
opts: Options = .{},

pub fn init(allocator: std.mem.Allocator, win: Rect, random: std.Random, opts: Options) Animation {
    return .{
        .allocator = allocator,
        .win = win,
        .random = random,
        .opts = opts,
    };
}

pub fn deinit(self: *Animation) void {
    if (self.builtins.snow) |*snow| snow.deinit();
    if (self.builtins.stars) |*stars| stars.deinit();
    if (self.builtins.rain) |*rain| rain.deinit();
    if (self.builtins.leaves) |*leaves| leaves.deinit();
    self.builtins.vines.deinit(self.allocator);
}

pub fn update(self: *Animation, mode: Type, collisions: []const Rect) !void {
    const surfaces: Surfaces = .{ .win = self.win, .collision = collisions };
    return switch (mode) {
        .snow => self.builtins.snow.?.update(self.win, collisions),
        .stars => self.builtins.stars.?.update(),
        .rain => self.builtins.rain.?.update(surfaces),
        .vines => self.builtins.vines.update(self.allocator, surfaces, self.random),
        .leaves => self.builtins.leaves.?.update(surfaces),
    };
}

pub fn draw(
    self: *const Animation,
    mode: Type,
    collisions: []const Rect,
    terminal_color: *const Terminal.Color,
) !void {
    const surfaces: Surfaces = .{ .win = self.win, .collision = collisions };
    return switch (mode) {
        .snow => self.builtins.snow.?.draw(self.win),
        .stars => self.builtins.stars.?.draw(self.win),
        .rain => self.builtins.rain.?.draw(self.win, self.opts.dim_colors, terminal_color),
        .vines => self.builtins.vines.draw(surfaces, self.opts.dim_colors, terminal_color),
        .leaves => self.builtins.leaves.?.draw(surfaces, self.opts.dim_colors, terminal_color),
    };
}

pub fn drawSnowOverlay(self: *Animation, collisions: []const Rect) !void {
    try self.builtins.snow.?.drawOverlay(self.win, collisions);
}

pub fn resize(self: *Animation, win: Rect) !void {
    if (self.builtins.leaves) |*leaves| try leaves.reserveColumns(win);
    if (self.builtins.rain) |*rain| try rain.reserveColumns(win);
    if (self.builtins.snow) |*snow| try snow.resize(win);
    if (self.builtins.rain) |*rain| rain.resize(win);
    if (self.builtins.leaves) |*leaves| leaves.resize(win);
    self.win = win;
    // Stars resize in `draw`.
}

pub fn prepare(self: *Animation, anim: Type) !void {
    switch (anim) {
        .snow => if (self.builtins.snow == null) {
            self.builtins.snow = try builtin.Snow.init(self.allocator, self.win, self.random, .{
                .ramp = self.opts.block_ramp,
            });
        },
        .stars => if (self.builtins.stars == null) {
            self.builtins.stars = try builtin.Stars.init(
                self.allocator,
                self.random,
                self.opts.stars,
            );
        },
        .rain => if (self.builtins.rain == null) {
            self.builtins.rain = try builtin.Rain.init(
                self.allocator,
                self.win,
                self.random,
                self.opts.block_ramp,
            );
        },
        .leaves => if (self.builtins.leaves == null) {
            self.builtins.leaves = try builtin.Leaves.init(self.allocator, self.win, self.random);
        },
        .vines => {},
    }
}
