const std = @import("std");
const tb = @import("termbox2");
const zgsld = @import("zgsld");
const time = @import("time.zig");
const Animation = @import("Animation.zig");
const Login = @import("Login.zig");
const Renderer = @import("Renderer.zig");
const LoginState = @import("LoginState.zig");
const lua = @import("lua.zig");
const Hooks = lua.Context.LoginHooks;
const Idle = lua.Context.IdleState;

const Greeter = @This();

context: *lua.Context,
login: *Login,
anim: *Animation,
renderer: Renderer,
preview: bool,
state_dir: ?std.Io.Dir,
next_poll_ms: i64,
vt: ?struct { fd: std.posix.fd_t, number: u8 },
vt_active: bool = true,
buffered_event: ?tb.Event = null,

pub fn run(self: *Greeter) !void {
    const context = self.context;
    context.login = self.login;
    defer context.login = null;

    while (true) {
        const update = try self.updateLogin();
        if (update == .accepted) return;
        try self.poll();
        try self.render(update == .notify_failure);

        if (update == .notify_failure) {
            try Hooks.notifyFailure(context, self.anim, self.anim.win);
            context.ui.requestRedraw();
            continue;
        }
        if (context.hooks.hasAction()) continue;

        const event = try self.wait() orelse continue;
        if (self.preview and event == .key and event.key.matches('c', .{ .ctrl = true })) return;
        try self.handleEvent(event);
    }
}

fn updateLogin(self: *Greeter) !enum { pending, notify_failure, accepted } {
    const context = self.context;
    const login = self.login;
    const update = try login.update(time.nowMs(login.io));
    if (update != .unchanged) context.ui.requestLayout();
    var notify_failure = false;
    switch (update) {
        .cancelled => login.fields.selectKeymap(context.keymaps.navigation),
        .auth_failed => notify_failure = context.hooks.reject(),
        .authenticated => {
            if (!Hooks.authenticate(context, self.anim)) try login.startSession();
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
    if (try Hooks.poll(context, self.anim, awaiting)) |action| {
        switch (action) {
            .start => try login.startSession(),
            .cancel => try login.cancel(),
        }
        context.ui.requestLayout();
    }
    if (!context.allowsAnimationFocus()) context.setAnimationFocus(null);
    return if (notify_failure) .notify_failure else .pending;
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
            context.ui.requestLayout();
        }
    }
    self.next_poll_ms = now_ms + 100;
    if (idle_due and self.vt_active) Idle.dispatch(context, self.anim, now_ms);
}

fn render(self: *Greeter, failure_pending: bool) !void {
    // Failure hooks can snapshot the back buffer even on an inactive VT.
    if (!self.vt_active and !failure_pending) return;
    const context = self.context;
    const drawn = try self.renderer.render(
        context,
        self.anim,
        time.nowMs(context.io),
        self.vt_active,
    );
    if (drawn and self.vt_active) try tb.present();
}

fn wait(self: *Greeter) !?tb.Event {
    const context = self.context;
    const event = self.buffered_event orelse
        try tb.Event.peek(context.io, self.waitTimeout()) orelse return null;
    self.buffered_event = null;
    if (event != .key or !event.key.matches(tb.Event.Key.escape, .{})) return event;

    // Alt can arrive as Escape followed by a key. Only consume the second
    // event if it is already available and the active map accepts the chord.
    const focus_box = if (context.loginHasFocus()) context.loginFields() else null;
    const mode = context.activeMode(focus_box) orelse return event;
    const keymaps = &context.keymaps;
    if (!keymaps.maps.values()[mode.index].has_alt) return event;
    const next = try tb.Event.peek(context.io, 0) orelse return event;
    if (next == .key and !next.key.mods.alt) {
        var alt = next.key;
        alt.mods.alt = true;
        if (keymaps.findNode(mode, alt, keymaps.pending) != null) return .{ .key = alt };
    }
    self.buffered_event = next;
    return event;
}

fn waitTimeout(self: *const Greeter) u31 {
    const context = self.context;
    var deadline = self.next_poll_ms;
    if (self.vt_active) {
        if (!self.anim.win.isEmpty()) {
            if (self.renderer.nextDeadline(context)) |ms| deadline = @min(deadline, ms);
        }
        if (context.idle.nextDeadline()) |idle_ms| deadline = @min(deadline, idle_ms);
    }
    if (context.timers.nextDeadline()) |timer_ms| deadline = @min(deadline, timer_ms);
    return @intCast(@max(deadline - time.nowMs(context.io), 0));
}

fn handleEvent(self: *Greeter, event: tb.Event) !void {
    const context = self.context;
    const ui = &context.ui;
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
    Idle.onKey(context, self.anim);
    const login = self.login;
    if (try login.cancelAutologinOnKey()) {
        ui.requestLayout();
        return;
    }
    if (was_hidden and !ui.hidden) return;

    try ui.prepareInput(context, self.anim.win);
    const fields = if (context.loginHasFocus()) context.loginFields() else null;
    if (!context.dispatchKey(key, self.anim, fields)) {
        const inputs = fields orelse return;
        ui.focusVisibleField(inputs);
        if (try login.handle(&ui.layout.fields, key)) ui.requestLayout();
    }
    ui.requestRedraw();
}
