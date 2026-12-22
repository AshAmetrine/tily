const std = @import("std");
const Terminal = @import("terminal.zig");
const Rect = Terminal.Rect;
const BoxLedge = @import("Animation/BoxLedge.zig");
const Depth = @import("Animation/depth.zig");
const builtin = @import("Animation/builtin.zig");

const Animation = @This();

pub const Type = builtin.Type;

const Options = struct {
    dim_colors: bool = true,
    block_ramp: Depth.Ramp = .half,
    stars: builtin.Stars.Options = .{},
};

pub const Scene = struct {
    /// Regions within the screen. Keep their order stable to retain piles.
    collision: []const Rect = &.{},

    fn firstLedge(self: Scene, win: Rect) ?BoxLedge {
        for (self.collision) |rect| {
            if (BoxLedge.fromWindow(win, rect)) |ledge| return ledge;
        }
        return null;
    }
};

allocator: std.mem.Allocator,
win: Rect,
random: std.Random,
builtins: builtin.Instances = .{},
opts: Options = .{},

pub fn init(allocator: std.mem.Allocator, win: Rect, random: std.Random, opts: Options) Animation {
    return .{ .allocator = allocator, .win = win, .random = random, .opts = opts };
}

pub fn deinit(self: *Animation) void {
    if (self.builtins.snow) |*snow| snow.deinit();
    if (self.builtins.stars) |*stars| stars.deinit();
    if (self.builtins.rain) |*rain| rain.deinit();
    if (self.builtins.leaves) |*leaves| leaves.deinit();
    self.builtins.vines.deinit(self.allocator);
}

pub fn update(self: *Animation, mode: Type, scene: Scene) !void {
    return switch (mode) {
        .snow => self.builtins.snow.?.update(self.win, scene.collision),
        .stars => self.builtins.stars.?.update(),
        .rain => self.builtins.rain.?.update(scene.firstLedge(self.win)),
        .vines => self.builtins.vines.update(
            self.allocator,
            self.win,
            scene.firstLedge(self.win),
            scene.collision,
            self.random,
        ),
        .leaves => self.builtins.leaves.?.update(scene.firstLedge(self.win)),
    };
}

pub fn draw(
    self: *const Animation,
    mode: Type,
    scene: Scene,
    terminal_color: *const Terminal.Color,
) !void {
    return switch (mode) {
        .snow => self.builtins.snow.?.draw(self.win),
        .stars => self.builtins.stars.?.draw(self.win),
        .rain => self.builtins.rain.?.draw(self.win, self.opts.dim_colors, terminal_color),
        .vines => self.builtins.vines.draw(
            self.win,
            scene.firstLedge(self.win),
            scene.collision,
            self.opts.dim_colors,
            terminal_color,
        ),
        .leaves => self.builtins.leaves.?.draw(
            self.win,
            scene.firstLedge(self.win),
            self.opts.dim_colors,
            terminal_color,
        ),
    };
}

pub fn drawSnowOverlay(self: *Animation, scene: Scene) !void {
    try self.builtins.snow.?.drawOverlay(self.win, scene.collision);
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
