const std = @import("std");
const tb = @import("termbox2");
const zgsld = @import("zgsld");
const time = @import("../time.zig");
const Animation = @import("../Animation.zig");
const Login = @import("../Login.zig");
const Renderer = @import("../Renderer.zig");
const LoginState = @import("../LoginState.zig");
const Greeter = @import("../Greeter.zig");
const Lua = @import("../Lua.zig");
const Hooks = Lua.login.State;
const Idle = Lua.idle.State;

const EventLoop = @This();

greeter: *Greeter,
login: *Login,
anim: *Animation,
renderer: Renderer,
preview: bool,
state_dir: ?std.Io.Dir,
next_poll_ms: i64,
vt: ?struct { fd: std.posix.fd_t, number: u8 },
vt_active: bool = true,
buffered_event: ?tb.Event = null,

pub fn run(self: *EventLoop) !void {
    const greeter = self.greeter;
    greeter.login = self.login;
    defer greeter.login = null;

    while (true) {
        const update = try self.updateLogin();
        if (update == .accepted) return;
        try self.poll();
        try self.render(update == .notify_failure);

        if (update == .notify_failure) {
            try Hooks.notifyFailure(greeter, self.anim);
            greeter.ui.requestRedraw();
            continue;
        }
        if (greeter.hooks.hasAction()) continue;

        const event = try self.wait() orelse continue;
        if (self.preview and event == .key and event.key.matches('c', .{ .ctrl = true })) return;
        try self.handleEvent(event);
    }
}

fn updateLogin(self: *EventLoop) !enum { pending, notify_failure, accepted } {
    const greeter = self.greeter;
    const login = self.login;
    const update = try login.update(time.nowMs(login.io));
    if (update != .unchanged) greeter.ui.requestLayout();
    var notify_failure = false;
    switch (update) {
        .cancelled => login.fields.selectKeymap(greeter.keymaps.navigation),
        .auth_failed => notify_failure = greeter.hooks.reject(),
        .authenticated => {
            if (!Hooks.authenticate(greeter, self.anim)) try login.startSession();
        },
        .accepted => |selection| {
            const ids = selection orelse return .accepted;
            const dir = self.state_dir orelse return .accepted;
            LoginState.save(dir, login.io, login.allocator, ids.user, ids.session) catch |err| {
                std.log.warn("Unable to save login state ({t})", .{err});
            };
            return .accepted;
        },
        .unchanged, .changed => {},
    }
    const awaiting = login.state == .awaiting_session;
    if (try Hooks.poll(greeter, self.anim, awaiting)) |action| {
        switch (action) {
            .start => try login.startSession(),
            .cancel => try login.cancel(),
        }
        greeter.ui.requestLayout();
    }
    if (!greeter.allowsAnimationFocus()) greeter.setAnimationFocus(null);
    return if (notify_failure) .notify_failure else .pending;
}

fn poll(self: *EventLoop) !void {
    const greeter = self.greeter;
    greeter.timers.dispatch(greeter, self.anim);
    const now_ms = time.nowMs(greeter.io);
    const idle_due = self.vt_active and greeter.idle.isDue(now_ms);
    if (now_ms < self.next_poll_ms and !idle_due) return;

    greeter.commands.poll() catch |err| {
        std.log.err("Lost ownership of a command child: {t}", .{err});
    };
    if (self.vt) |tty| {
        const active = zgsld.vt.active(greeter.io, tty.fd) catch tty.number;
        const was_active = self.vt_active;
        self.vt_active = active == tty.number;
        if (!was_active and self.vt_active) {
            Idle.reset(greeter, self.anim, now_ms);
            try tb.invalidate();
            greeter.ui.requestLayout();
        }
    }
    self.next_poll_ms = now_ms + 100;
    if (idle_due and self.vt_active) Idle.dispatch(greeter, self.anim, now_ms);
}

fn render(self: *EventLoop, failure_pending: bool) !void {
    // Failure hooks can snapshot the back buffer even on an inactive VT.
    if (!self.vt_active and !failure_pending) return;
    const greeter = self.greeter;
    const drawn = try self.renderer.render(
        greeter,
        self.anim,
        time.nowMs(greeter.io),
        self.vt_active,
    );
    if (drawn and self.vt_active) try tb.present();
}

fn wait(self: *EventLoop) !?tb.Event {
    const greeter = self.greeter;
    const event = self.buffered_event orelse
        try tb.Event.peek(greeter.io, self.waitTimeout()) orelse return null;
    self.buffered_event = null;
    if (event != .key or !event.key.matches(tb.Event.Key.escape, .{})) return event;

    // Some terminals send Alt+key as Escape followed by the key.
    const mode = greeter.inputRoute().mode orelse return event;
    if (!greeter.keymaps.hasAlt(mode)) return event;
    const next = try tb.Event.peek(greeter.io, 0) orelse return event;
    if (next == .key and !next.key.mods.alt) {
        var alt = next.key;
        alt.mods.alt = true;
        if (greeter.keymaps.accepts(mode, alt)) return .{ .key = alt };
    }
    self.buffered_event = next;
    return event;
}

fn waitTimeout(self: *const EventLoop) u31 {
    const greeter = self.greeter;
    var deadline = self.next_poll_ms;
    if (self.vt_active) {
        if (!self.anim.win.isEmpty()) {
            if (self.renderer.nextDeadline(&greeter.ui, greeter.needsTick())) |ms| {
                deadline = @min(deadline, ms);
            }
        }
        if (greeter.idle.nextDeadline()) |idle_ms| deadline = @min(deadline, idle_ms);
    }
    if (greeter.timers.nextDeadline()) |timer_ms| deadline = @min(deadline, timer_ms);
    return @intCast(@max(deadline - time.nowMs(greeter.io), 0));
}

fn handleEvent(self: *EventLoop, event: tb.Event) !void {
    const greeter = self.greeter;
    const ui = &greeter.ui;
    const key = switch (event) {
        .key => |key| key,
        .resize => |r| {
            try self.anim.resize(.{ .x = 0, .y = 0, .width = r.w, .height = r.h });
            ui.requestLayout();
            return;
        },
        else => return,
    };

    const was_hidden = ui.hidden;
    Idle.onKey(greeter, self.anim);
    const login = self.login;
    if (try login.cancelAutologinOnKey()) {
        ui.requestLayout();
        return;
    }
    if (was_hidden and !ui.hidden) return;

    try ui.prepareInput(login, &greeter.keymaps, self.anim.win);
    switch (greeter.dispatchKey(key, self.anim)) {
        .ignored => return,
        .handled => {},
        .login => {
            ui.focusVisibleField(login.fields);
            if (try login.handle(&ui.layout.fields, key)) ui.requestLayout();
        },
    }
    ui.requestRedraw();
}
