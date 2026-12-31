const std = @import("std");
const tb = @import("termbox2");
const Lua = @import("Lua.zig");
const Animation = @import("Animation.zig");
const Config = @import("Config.zig");
const terminal = @import("terminal.zig");
const Login = @import("Login.zig");
const Ui = @import("Ui.zig");

const Greeter = @This();
pub const Commands = @import("Greeter/Commands.zig");
pub const EventLoop = @import("Greeter/EventLoop.zig");

arena: std.heap.ArenaAllocator,
lua: Lua,
io: std.Io,
terminal_color: terminal.Color = .{},
battery: Lua.system.battery.Cache,
idle: Lua.idle.State = .{},
timers: Lua.timer.State,
animations: Lua.animation.State,
keymaps: Lua.keymap.State,
login: ?*const Login = null,
hooks: Lua.login.State = .{},
commands: Commands,
ui: Ui,

pub const PreviewMode = enum { password, autologin };

pub const Options = struct {
    prefix: []const u8,
    path: ?[]const u8,
    validate: bool,
    preview_mode: ?PreviewMode,
    default_session: ?[]const u8,
    watch: ?*Lua.Watcher = null,
};

pub fn init(allocator: std.mem.Allocator, io: std.Io) !Greeter {
    var lua = try Lua.init(allocator);
    errdefer lua.deinit();
    var keymaps = try Lua.keymap.State.init(allocator, lua.state);
    errdefer keymaps.deinit();

    return .{
        .arena = .init(allocator),
        .lua = lua,
        .io = io,
        .commands = .{ .allocator = allocator, .io = io },
        .battery = .init(allocator),
        .animations = .{ .io = io },
        .ui = try .init(allocator, lua.state),
        .keymaps = keymaps,
        .timers = .{ .allocator = allocator },
    };
}

pub fn deinit(self: *Greeter) void {
    self.hooks.deinit();
    self.ui.deinit();
    self.lua.deinit();
    self.keymaps.deinit();
    self.timers.deinit();
    self.battery.deinit();
    self.commands.deinit();
    self.arena.deinit();
}

/// Keep the greeter at a stable address until deinit.
pub fn loadConfig(self: *Greeter, options: Options) !Config {
    self.commands.dry_run = options.validate;
    const arena = self.arena.allocator();
    self.lua.install(self);
    try self.animations.registerBuiltins(self.lua.state, arena);
    return self.lua.runInitFile(self.io, arena, options);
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

fn keymapRoute(self: *const Greeter) Lua.keymap.State.Route {
    const login = if (self.ui.hidden) null else self.login;
    const fields = if (login) |active| active.fields else null;
    return self.keymaps.route(fields, self.animations.keyboard_focus);
}

pub fn inputRoute(self: *const Greeter) Lua.keymap.State.Route {
    const route = self.keymapRoute();
    if (route.fields == null) return route;
    const login = self.login.?;
    const fields = login.inputFields() orelse return .{};
    // Escape can still cancel authentication between prompts.
    if (login.isWaitingForPrompt()) return .{ .fields = fields };
    return route;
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
    const route = self.keymapRoute();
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
