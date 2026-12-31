const std = @import("std");
const tb = @import("termbox2");
const zgsld = @import("zgsld");
const time = @import("../time.zig");
const Animation = @import("../Animation.zig");
const Login = @import("../Login.zig");
const Renderer = @import("Renderer.zig");
const Greeter = @import("../Greeter.zig");
const Lua = @import("../Lua.zig");
const Hooks = Lua.login.State;
const Idle = Lua.idle.State;

const EventLoop = @This();

greeter: *Greeter,
login: *Login,
anim: *Animation,
renderer: Renderer,
state_dir: ?std.Io.Dir,
next_poll_ms: i64,
vt: ?struct { fd: std.posix.fd_t, number: u8 },
vt_active: bool = true,
buffered_event: ?tb.Event = null,

pub fn run(self: *EventLoop) !void {
    const greeter = self.greeter;
    const login = self.login;
    const watch = greeter.lua.watch;
    greeter.login = login;
    defer greeter.login = null;

    while (!greeter.lua.hasPreviewError()) {
        const update = try login.update(time.nowMs(login.io));
        if (update != .unchanged) greeter.ui.invalidate(.layout);

        var notify_failure = false;
        switch (update) {
            .unchanged, .changed => {},
            .cancelled => login.fields.selectKeymap(greeter.keymaps.navigation),
            .auth_failed => notify_failure = greeter.hooks.reject(),
            .authenticated => {
                if (!Hooks.authenticate(greeter, self.anim)) try login.startSession();
                if (greeter.lua.hasPreviewError()) return;
            },
            .accepted => |selection| {
                if (selection) |ids| self.saveSelection(ids.user, ids.session);
                return;
            },
        }

        try self.pollSessionHook();
        if (!greeter.allowsAnimationFocus()) greeter.setAnimationFocus(null);
        if (try self.poll()) return;
        const drawn = try self.render(notify_failure);
        if (greeter.lua.hasPreviewError()) return;
        if (drawn and self.vt_active) try tb.present();

        if (notify_failure) {
            try Hooks.notifyFailure(greeter, self.anim);
            greeter.ui.invalidate(.draw);
            continue;
        }
        if (greeter.hooks.hasAction()) continue;

        const event = try self.wait() orelse continue;
        if (watch != null and event == .key and event.key.matches('c', .{ .ctrl = true })) return;
        try self.handleEvent(event);
    }
}

fn saveSelection(self: *EventLoop, user: []const u8, session: Login.Session.Id) void {
    const dir = self.state_dir orelse return;
    const login = self.login;
    Login.Cache.save(dir, login.io, login.allocator, user, session) catch |err| {
        std.log.warn("Unable to save login state ({t})", .{err});
    };
}

fn pollSessionHook(self: *EventLoop) !void {
    const login = self.login;
    const awaiting = login.state == .awaiting_session;
    const action = try Hooks.poll(self.greeter, self.anim, awaiting) orelse return;
    switch (action) {
        .start => try login.startSession(),
        .cancel => try login.cancel(),
    }
    self.greeter.ui.invalidate(.layout);
}

fn poll(self: *EventLoop) !bool {
    const greeter = self.greeter;
    greeter.timers.poll(greeter, self.anim);
    if (greeter.lua.hasPreviewError()) return true;
    const now_ms = time.nowMs(greeter.io);
    if (now_ms < self.next_poll_ms) {
        if (!self.vt_active or !greeter.idle.isDue(now_ms)) return false;
    }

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
            greeter.ui.invalidate(.layout);
        }
    }
    self.next_poll_ms = now_ms + 100;
    if (self.vt_active) Idle.poll(greeter, self.anim, now_ms);
    const watch = greeter.lua.watch orelse return false;
    return watch.message != null or watch.poll();
}

fn shouldRender(self: *const EventLoop) bool {
    return self.login.state != .starting or self.greeter.hooks.session_hook == null;
}

fn render(self: *EventLoop, failure_pending: bool) !bool {
    if (!self.shouldRender()) return false;
    // Failure hooks can snapshot the back buffer even on an inactive VT.
    if (!self.vt_active and !failure_pending) return false;
    const greeter = self.greeter;
    return self.renderer.render(
        greeter,
        self.anim,
        time.nowMs(greeter.io),
        self.vt_active,
    );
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
    const now_ms = time.nowMs(greeter.io);
    var deadline = self.next_poll_ms;
    if (self.vt_active) {
        if (self.shouldRender() and !self.anim.win.isEmpty()) {
            if (self.renderer.pollAt(&greeter.ui, greeter.needsTick(), now_ms)) |ms| {
                deadline = @min(deadline, ms);
            }
        }
        if (greeter.idle.pollAt()) |idle_ms| deadline = @min(deadline, idle_ms);
    }
    if (greeter.timers.pollAt()) |timer_ms| deadline = @min(deadline, timer_ms);
    return @intCast(@max(deadline - now_ms, 0));
}

fn handleEvent(self: *EventLoop, event: tb.Event) !void {
    const greeter = self.greeter;
    const ui = &greeter.ui;
    const key = switch (event) {
        .key => |key| key,
        .resize => |r| {
            try self.anim.resize(.{ .x = 0, .y = 0, .width = r.w, .height = r.h });
            ui.invalidate(.layout);
            return;
        },
        else => return,
    };

    const was_hidden = ui.hidden;
    Idle.onKey(greeter, self.anim);
    const login = self.login;
    if (try login.cancelAutologinOnKey()) {
        ui.invalidate(.layout);
        return;
    }
    if (was_hidden and !ui.hidden) {
        greeter.keymaps.resetPrefix();
        return;
    }

    try ui.prepareInput(login, &greeter.keymaps, self.anim.win);
    switch (greeter.dispatchKey(key, self.anim)) {
        .ignored => return,
        .handled => {},
        .login => {
            ui.focusVisibleField(login.fields);
            if (try login.handle(&ui.layout.fields, key)) ui.invalidate(.layout);
        },
    }
    ui.invalidate(.draw);
}
