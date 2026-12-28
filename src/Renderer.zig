const std = @import("std");
const Config = @import("Config.zig");
const tb = @import("termbox2");
const Animation = @import("Animation.zig");
const Ui = @import("Ui.zig");
const Greeter = @import("Greeter.zig");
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

pub fn nextDeadline(self: *const Renderer, ui: *const Ui, ticking: bool) ?i64 {
    const draw_ms = ui.drawDeadline(self.next_draw_ms);
    const deadline = if (ticking) @min(draw_ms, self.next_tick_ms) else draw_ms;
    return if (deadline == std.math.maxInt(i64)) null else deadline;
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
        if (ui.layout_dirty) try ui.rebuild(&greeter.keymaps, screen, view, now_ms);
        if (screen.isEmpty()) return false;

        if (allow_updates and now_ms >= self.next_tick_ms and greeter.needsTick()) {
            self.next_tick_ms = now_ms + self.tick_ms;
            // Draw the final frame even if the animation stops.
            ui.refreshAt(.draw, 0);
            try update(greeter, anim, now_ms);
            if (ui.layout_dirty) continue;
        }

        if (now_ms < ui.drawDeadline(self.next_draw_ms)) return false;
        if (!ui.beginDraw(now_ms)) continue;
        if (!try draw(greeter, anim, view)) {
            ui.requestRedraw();
            continue;
        }
        self.next_draw_ms = now_ms + self.draw_ms;
        return true;
    }
}

fn update(greeter: *Greeter, anim: *Animation, now_ms: i64) !void {
    const animations = &greeter.animations;
    const ui = &greeter.ui;
    if (animations.isRunning() and
        !try animations.update(greeter, anim, ui.scene(), now_ms))
    {
        ui.requestRedraw();
    }
    if (ui.needsTick()) ui.update(anim.win, now_ms);
}

fn draw(greeter: *Greeter, anim: *Animation, view: Ui.View) !bool {
    const animations = &greeter.animations;
    const ui = &greeter.ui;
    const scene = ui.scene();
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
        if (!try animations.draw(greeter, anim, scene, layer)) return false;
        const label = greeter.activeKeymapLabel();
        if (!try ui.draw(&greeter.keymaps, label, view, layer)) return false;
    }

    if (animations.keyboard_focus != null or greeter.keymaps.exclusive != null) {
        try tb.hideCursor();
    }
    return true;
}
