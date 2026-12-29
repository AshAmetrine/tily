const std = @import("std");
const tb = @import("termbox2");
const Lua = @import("Lua.zig");
const time = @import("time.zig");
const Animation = @import("Animation.zig");
const Config = @import("Config.zig");
const Commands = @import("Commands.zig");
const Terminal = @import("terminal.zig");
const Login = @import("Login.zig");
const Ui = @import("Ui.zig");

const Greeter = @This();
pub const EventLoop = @import("Greeter/EventLoop.zig");

lua: Lua,
io: std.Io,
terminal_color: Terminal.Color = .{},
battery: Lua.system.battery.Cache,
idle: Lua.idle.State = .{},
timers: Lua.timer.State,
animations: Lua.animation.State,
keymaps: Lua.keymap.State,
login: ?*const Login = null,
hooks: Lua.login.State = .{},
commands: Commands,
ui: Ui,

pub const Options = struct {
    dry_run: bool = false,
};

pub fn init(
    allocator: std.mem.Allocator,
    io: std.Io,
    options: Options,
) !Greeter {
    return .{
        .lua = try .init(allocator),
        .io = io,
        .commands = .{ .allocator = allocator, .io = io, .dry_run = options.dry_run },
        .battery = .init(allocator),
        .animations = .{ .io = io },
        .ui = .{ .allocator = allocator },
        .keymaps = .{ .allocator = allocator },
        .timers = .{ .allocator = allocator },
    };
}

pub fn deinit(self: *Greeter) void {
    if (self.hooks.pending) |pending| self.ui.discard(pending.presentation.ui);
    self.ui.deinit();
    self.lua.deinit();
    self.keymaps.deinit();
    self.timers.deinit();
    self.battery.deinit();
    self.commands.deinit();
}

/// Keep the greeter and configuration arena alive until deinit.
pub fn loadConfig(
    self: *Greeter,
    arena: std.mem.Allocator,
    prefix: []const u8,
    path: ?[]const u8,
    validate: bool,
) !Config {
    self.lua.install(self);
    try self.animations.registerBuiltins(self.lua.state, arena);
    const config = try self.lua.runInitFile(self.io, arena, prefix, path, validate);
    self.ui.setDefaultFromStartup();
    return config;
}

pub fn dispatchKey(
    self: *Greeter,
    key: tb.Event.Key,
    animation: *Animation,
) enum { handled, ignored, login } {
    const route = self.inputRoute();
    if (!route.exclusive and key.matches(tb.Event.Key.escape, .{}) and self.escape()) {
        return .handled;
    }
    switch (self.keymaps.match(route, key)) {
        .callback => |ref| {
            self.lua.pushRef(ref);
            if (!self.lua.callEvent(.{
                .animation = animation,
                .fields = route.fields,
            }, "keybind")) self.callbackFailed();
        },
        .consumed => {},
        .unbound => return if (route.fields != null) .login else .ignored,
    }
    return .handled;
}

pub fn needsTick(self: *const Greeter) bool {
    return self.animations.isRunning() or self.ui.needsTick();
}

pub fn requestRefresh(self: *Greeter, interval_ms: i64) void {
    if (self.ui.hidden) return;
    const phase: Ui.Refresh = switch (self.lua.phase) {
        .layout => .layout,
        .draw => |frame| if (frame.view != null) .draw else return,
        else => return,
    };
    self.ui.refreshAt(phase, time.nowMs(self.io) + interval_ms);
}

pub fn inputRoute(self: *const Greeter) Lua.keymap.State.Route {
    const login = if (self.ui.hidden) null else self.login;
    const fields = if (login) |active| active.inputFields() else null;
    return self.keymaps.route(fields, self.animations.keyboard_focus);
}

fn escape(self: *Greeter) bool {
    if (!self.hooks.cancel()) {
        if (self.ui.hidden) {
            self.setHidden(false);
        } else if (self.animations.keyboard_focus != null) {
            self.setAnimationFocus(null);
        } else return false;
    }
    self.keymaps.resetPrefix();
    return true;
}

pub fn allowsAnimationFocus(self: *const Greeter) bool {
    const login = self.login orelse return true;
    return login.isIdle() or self.hooks.pending != null;
}

pub fn setHidden(self: *Greeter, hidden: bool) void {
    self.ui.setHidden(hidden, self.lua.phase == .layout);
}

pub fn setAnimationFocus(self: *Greeter, focus: ?Lua.animation.Focus) void {
    if (std.meta.eql(self.animations.keyboard_focus, focus)) return;
    if (focus != null) {
        if (self.login) |login| login.fields.selectKeymap(null);
    }
    self.animations.keyboard_focus = focus;
    self.keymaps.resetPrefix();
    self.ui.invalidate(.draw);
}

pub fn activeKeymapIndex(self: *const Greeter) ?usize {
    const route = self.inputRoute();
    const mode = route.mode orelse return null;
    return mode.index;
}

pub fn activeKeymapLabel(self: *const Greeter) ?[]const u8 {
    const index = self.activeKeymapIndex() orelse return null;
    return self.keymaps.modeLabel(index);
}

pub fn callbackFailed(self: *Greeter) void {
    if (self.hooks.cancel()) return;
    if (!self.inputRoute().exclusive) return;

    if (self.animations.hasExclusiveFocus()) self.setAnimationFocus(null);
    self.keymaps.exclusive = null;
    self.keymaps.resetPrefix();
    self.setHidden(false);
}
