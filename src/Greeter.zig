const std = @import("std");
const tb = @import("termbox2");
const zgsld = @import("zgsld");
const time = @import("time.zig");
const Animation = @import("Animation.zig");
const Login = @import("Login.zig");
const LoginBox = @import("LoginBox.zig");
const Layer = @import("Layer.zig");
const key_hints = @import("lua/ui/key_hints.zig");
const LoginState = @import("LoginState.zig");
const lua = @import("lua.zig");
const Hooks = lua.Context.LoginHooks;
const Idle = lua.Context.IdleState;

const Greeter = @This();

context: *lua.Context,
login: *Login,
anim: *Animation,
login_box: *LoginBox,
options: lua.Config.AnimationOptions,
preview: bool,
state_dir: ?std.Io.Dir,
next_poll_ms: i64,
vt: ?struct { fd: std.posix.fd_t, number: u8 },
vt_active: bool = true,
buffered_event: ?tb.Event = null,

pub fn run(self: *Greeter) !void {
    const context = self.context;
    const login = self.login;
    const login_box = self.login_box;
    const anim = self.anim;
    var screen = anim.win;
    const idle = &context.idle;
    const animations = &context.animations;
    const start_ms = self.next_poll_ms;
    const tick_rate = self.options.tick_rate;
    const draw_rate = @min(tick_rate, self.options.max_fps orelse tick_rate);
    const tick_delay_ms: i64 = @divCeil(std.time.ms_per_s, tick_rate);
    const draw_delay_ms: i64 = @divCeil(std.time.ms_per_s, draw_rate);
    var next_tick_ms = start_ms + tick_delay_ms;
    var next_draw_ms = start_ms;
    var last_system_refresh_ms = start_ms;
    var animation_pending: bool = false;
    var failure_pending: bool = false;
    var refresh = false;

    const ui = &context.ui;

    while (true) {
        const login_now_ms = time.nowMs(context.io);
        const was_cancelling = login.state == .cancelling;
        const login_update = try login.update(login_box, login_now_ms);
        if (login_update != .unchanged) {
            if (was_cancelling and login.state == .idle) {
                if (login_box.focusedInput()) |input| input.keymap = context.keymaps.navigation;
            }
            ui.dirty = true;
        }
        switch (login_update) {
            .auth_failed => failure_pending = context.login.reject(),
            .authenticated => {
                if (!Hooks.authenticate(context, anim)) {
                    try login.startSession(login_box);
                }
            },
            .accepted => {
                if (login.autologin == .active) return;
                if (self.state_dir) |dir| {
                    const username = login.username.?;
                    const session = login_box.sessions.current().?;
                    LoginState.save(dir, context.io, login.allocator, username, session.id) catch |err| {
                        std.log.warn("Unable to save login state ({t})", .{err});
                    };
                }
                return;
            },
            else => {},
        }
        if (try login.advanceAutologin(login_box, login_now_ms)) ui.dirty = true;
        if (try Hooks.poll(
            context,
            anim,
            login.state == .awaiting_session,
        )) |action| {
            switch (action) {
                .start => try login.startSession(login_box),
                .cancel => try login.cancel(login_box),
            }
            ui.dirty = true;
        }
        context.login_idle = login.state == .idle;
        if (!context.allowsAnimationFocus()) context.setAnimationFocus(null);
        try self.poll();
        const now_ms = time.nowMs(context.io);
        const drawable = !screen.isEmpty();
        const can_render = self.vt_active and drawable;
        if (ui.nextRefresh(last_system_refresh_ms, next_draw_ms)) |refresh_ms| {
            if (can_render and now_ms >= refresh_ms) {
                last_system_refresh_ms = now_ms;
                // A system reading can change a component's layout or visibility.
                ui.dirty = true;
            }
        }
        var autologin_buffer: [512]u8 = undefined;
        const view: lua.UiCanvas.View = .{
            .box = login_box,
            .username_locked = login.usernameLocked(),
            .notice = login.notice(),
            .autologin = login.autologinView(&autologin_buffer),
        };
        context.login_box = switch (login.state) {
            .awaiting_session, .cancelling, .starting => null,
            else => login_box,
        };
        // Failure hooks can snapshot the back buffer even on an inactive VT.
        const render = self.vt_active or failure_pending;
        if (render and ui.dirty) {
            const required = login.requiredField(login_box);
            try ui.rebuild(context.lua, context, screen, view, required);
            refresh = true;
        }
        context.syncEditor(login_box);
        const scene: Animation.Scene = .{
            .collision = if (ui.hidden) &.{} else ui.collisions.items,
        };

        if (can_render and animations.isRunning() and now_ms >= next_tick_ms) {
            if (!try animations.update(context, anim, scene, now_ms)) {
                refresh = true;
                continue;
            }
            animation_pending = true;
            next_tick_ms = now_ms + tick_delay_ms;
        }

        if (render and (refresh or (animation_pending and now_ms >= next_draw_ms))) {
            if (drawable) {
                login_box.hide_fields = login.autologin == .requested or
                    login.autologin == .active;
                if (!try drawFrame(context, anim, scene, view)) {
                    refresh = true;
                    continue;
                }
                if (self.vt_active) try tb.present();
                if (animation_pending or ui.refresh_interval_ms != null) {
                    next_draw_ms = now_ms + draw_delay_ms;
                }
            }
            animation_pending = false;
            refresh = false;
        }

        if (failure_pending) {
            failure_pending = false;
            try Hooks.notifyFailure(context, anim, screen);
            refresh = true;
            continue;
        }
        if (context.login.pending) |pending| {
            if (pending.action != null) continue;
        }

        const wait_ms = wait: {
            const now = time.nowMs(context.io);
            var deadline = self.next_poll_ms;
            if (can_render) {
                if (animations.isRunning()) deadline = @min(deadline, next_tick_ms);
                if (animation_pending) deadline = @min(deadline, next_draw_ms);
                if (ui.nextRefresh(last_system_refresh_ms, next_draw_ms)) |refresh_ms| {
                    deadline = @min(deadline, refresh_ms);
                }
            }
            if (self.vt_active) {
                if (idle.nextDeadline()) |idle_ms| deadline = @min(deadline, idle_ms);
            }
            if (context.timers.nextDeadline()) |timer_ms| deadline = @min(deadline, timer_ms);
            break :wait @max(deadline - now, 0);
        };
        const event = try self.nextEvent(@intCast(wait_ms)) orelse continue;
        switch (event) {
            .key => |k| key: {
                if (self.preview and k.matches('c', .{ .ctrl = true })) return;
                const was_hidden = ui.hidden;
                Idle.onKey(context, anim);
                if (try login.cancelAutologinOnKey(login_box)) break :key;
                if (was_hidden and !ui.hidden) break :key;

                const focus_box = if (context.loginHasFocus()) context.login_box else null;
                if (context.dispatchKey(k, anim, focus_box)) break :key;

                const box = focus_box orelse continue;
                try login.handle(box, ui.fields.items(), k);
            },
            .resize => |r| {
                screen.height = r.h;
                screen.width = r.w;
                try anim.resize(screen);
            },
            else => continue,
        }
        ui.dirty = true;
    }
}

fn poll(self: *Greeter) !void {
    const context = self.context;
    context.timers.dispatch(context, self.anim);
    const now_ms = time.nowMs(context.io);
    const idle_due = self.vt_active and context.idle.isDue(now_ms);
    if (now_ms < self.next_poll_ms and !idle_due) return;

    context.commands.?.poll() catch |err| {
        std.log.err("Lost ownership of a command child: {t}", .{err});
    };
    if (self.vt) |tty| {
        const active = zgsld.vt.active(context.io, tty.fd) catch tty.number;
        const was_active = self.vt_active;
        self.vt_active = active == tty.number;
        if (!was_active and self.vt_active) {
            Idle.reset(context, self.anim, now_ms);
            try tb.invalidate();
            context.ui.dirty = true;
        }
    }
    self.next_poll_ms = now_ms + 100;
    if (idle_due and self.vt_active) Idle.dispatch(context, self.anim, now_ms);
}

fn nextEvent(self: *Greeter, timeout_ms: u31) !?tb.Event {
    const context = self.context;
    const io = context.io;
    const event = self.buffered_event orelse
        try tb.Event.peek(io, timeout_ms) orelse return null;
    self.buffered_event = null;
    if (event != .key or !event.key.matches(tb.Event.Key.escape, .{})) return event;

    // Alt characters arrive as Esc followed by a character. Never wait for a
    // second key or consume it unless the active map accepts the combination.
    const focus_box = if (context.loginHasFocus()) context.login_box else null;
    const mode = context.activeMode(focus_box) orelse return event;
    const keymaps = &context.keymaps;
    if (!keymaps.maps.values()[mode.index].has_alt) return event;
    const next = try tb.Event.peek(io, 0) orelse return event;
    if (next == .key and !next.key.mods.alt) {
        var alt = next.key;
        alt.mods.alt = true;
        if (keymaps.findNode(mode, alt, keymaps.pending) != null) {
            return .{ .key = alt };
        }
    }
    self.buffered_event = next;
    return event;
}

fn drawFrame(
    context: *lua.Context,
    anim: *Animation,
    scene: Animation.Scene,
    view: lua.UiCanvas.View,
) !bool {
    const animations = &context.animations;
    const ui = &context.ui;
    try tb.clear();

    const layers = if (ui.hidden)
        animations.layers
    else
        animations.layers.unionWith(ui.layers);
    const stock = !ui.hidden and ui.showStock();
    if (!stock) try tb.hideCursor();

    var ordered = layers.iterator(.{});
    while (ordered.next()) |index| {
        const layer: u8 = @intCast(index);
        if (!try animations.draw(context, anim, scene, layer)) return false;
        if (stock and layer == Layer.scene) try view.box.drawScene(ui.stock_box);
        if (stock and layer == Layer.foreground) {
            try view.drawForeground(ui.stock_box, context.activeKeymapLabel());
            if (ui.stock) try key_hints.drawStock(context, anim.win);
        }
        if (!ui.draw(context.lua, context, view, layer)) return false;
    }

    if (animations.keyboard_focus != null or context.keymaps.exclusive != null) {
        try tb.hideCursor();
    }
    return true;
}
