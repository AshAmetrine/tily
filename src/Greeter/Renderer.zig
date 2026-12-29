const std = @import("std");
const time = @import("../time.zig");
const Config = @import("../Config.zig");
const tb = @import("termbox2");
const Animation = @import("../Animation.zig");
const Ui = @import("../Ui.zig");
const Greeter = @import("../Greeter.zig");
const Renderer = @This();

tick_ms: i64,
draw_ms: i64,
next_tick_ms: i64,
next_draw_ms: i64,

pub fn init(options: Config.AnimationOptions, now: i64) Renderer {
    const fps = @min(options.tick_rate, options.max_fps orelse options.tick_rate);
    const tick_ms = @divCeil(std.time.ms_per_s, options.tick_rate);
    return .{
        .tick_ms = tick_ms,
        .draw_ms = @divCeil(std.time.ms_per_s, fps),
        .next_tick_ms = now + tick_ms,
        .next_draw_ms = now,
    };
}

fn nextDraw(self: *const Renderer, ui: *const Ui, now_ms: i64) ?i64 {
    if (ui.dirty != null) return now_ms;
    const refresh_ms = time.earliest(ui.refresh.layout, ui.refresh.draw) orelse return null;
    return @max(self.next_draw_ms, refresh_ms);
}

pub fn pollAt(self: *const Renderer, ui: *const Ui, ticking: bool, now_ms: i64) ?i64 {
    const draw_ms = self.nextDraw(ui, now_ms);
    return if (ticking) time.earliest(draw_ms, self.next_tick_ms) else draw_ms;
}

/// Returns true if a new frame is ready to present.
pub fn render(
    self: *Renderer,
    greeter: *Greeter,
    anim: *Animation,
    now_ms: i64,
    allow_updates: bool,
) !bool {
    const ui = &greeter.ui;
    const screen = anim.win;
    var buffer: Ui.View.Buffer = undefined;
    const view: Ui.View = .init(greeter.login.?, ui.style, &buffer);

    // Reuse the timestamp to avoid advancing the animation twice.
    while (true) {
        if (ui.dirty == .layout) try ui.rebuild(&greeter.keymaps, screen, view, now_ms);
        if (screen.isEmpty()) return false;

        if (allow_updates and now_ms >= self.next_tick_ms and greeter.needsTick()) {
            self.next_tick_ms = now_ms + self.tick_ms;
            // Draw the final frame even if the animation stops.
            ui.refreshAt(.draw, now_ms);
            try update(greeter, anim, now_ms);
            if (ui.dirty == .layout) continue;
        }

        const frame_ms = time.nowMs(greeter.io);
        const draw_ms = self.nextDraw(ui, frame_ms) orelse return false;
        if (frame_ms < draw_ms) return false;
        if (ui.layoutDue(frame_ms)) try ui.rebuild(&greeter.keymaps, screen, view, now_ms);

        ui.dirty = null;
        ui.refresh.draw = null;

        if (!try draw(greeter, anim, view)) {
            ui.invalidate(.draw);
            continue;
        }
        if (!ui.hidden) {
            if (ui.layout.refresh_interval_ms) |ms| ui.refreshAt(.draw, frame_ms + ms);
        }
        self.next_draw_ms = frame_ms + self.draw_ms;
        return true;
    }
}

fn update(greeter: *Greeter, anim: *Animation, now_ms: i64) !void {
    const animations = &greeter.animations;
    const ui = &greeter.ui;
    if (animations.isRunning() and
        !try animations.update(greeter, anim, ui.collisions(), now_ms))
    {
        ui.invalidate(.draw);
    }
    if (ui.needsTick()) ui.update(anim.win, now_ms);
}

fn draw(greeter: *Greeter, anim: *Animation, view: Ui.View) !bool {
    const animations = &greeter.animations;
    const ui = &greeter.ui;
    const collisions = ui.collisions();
    try tb.clear();

    const layers = if (ui.hidden)
        animations.layers
    else
        animations.layers.unionWith(ui.layout.layers);
    const builtin = !ui.hidden and ui.usesBuiltinLayout();
    if (!builtin) try tb.hideCursor();

    var ordered = layers.iterator(.{});
    while (ordered.next()) |index| {
        const layer: u8 = @intCast(index);
        if (!try animations.draw(greeter, anim, collisions, layer)) return false;
        const label = greeter.activeKeymapLabel();
        if (!try ui.draw(&greeter.keymaps, label, view, layer)) return false;
    }

    if (animations.keyboard_focus != null or greeter.keymaps.exclusive != null) {
        try tb.hideCursor();
    }
    return true;
}
