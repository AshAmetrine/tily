const std = @import("std");
const tb = @import("termbox2");
const root = @import("../lua.zig").root;
const log = std.log.scoped(.tily);
const time = @import("../time.zig");
const zlua = @import("zlua");
const Animation = @import("../Animation.zig");
const Commands = @import("../Commands.zig");
const Terminal = @import("../terminal.zig");
const Config = @import("../Config.zig");
const anim = @import("animation.zig");
const Login = @import("../Login.zig");
const Fields = Login.Fields;
const Ui = @import("../Ui.zig");
const canvas = @import("ui/canvas.zig");
const keymap = @import("keymap.zig");
const Lua = zlua.Lua;

const Context = @This();
pub const IdleState = @import("idle.zig").State;
pub const LoginHooks = @import("login.zig").State;

pub const Startup = struct {
    allocator: std.mem.Allocator,
    config: Config = .{},
};

pub const Event = struct {
    animation: *Animation,
    fields: ?*Fields = null,
};

pub const Phase = union(enum) {
    inactive,
    startup: *Startup,
    event: Event,
    layout: *const canvas.LayoutFrame,
    update,
    draw: *const canvas.Frame,
};

lua: *Lua,
io: std.Io,
terminal_color: *Terminal.Color,
battery: @import("system/battery.zig").Cache,
idle: IdleState = .{},
timers: @import("timer.zig").State,
phase: Phase = .inactive,
animations: anim.State,
keymaps: keymap.State,
login: ?*const Login = null,
hooks: LoginHooks = .{},
commands: ?*Commands = null,
ui: Ui,
canvas_ref: ?i32 = null,

/// Lua closures borrow self until deinit. Keep it at a stable address.
pub fn init(
    self: *Context,
    allocator: std.mem.Allocator,
    io: std.Io,
    terminal_color: *Terminal.Color,
    commands: *Commands,
) !void {
    const lua = try Lua.init(allocator);
    lua.openBase();
    lua.openPackage();
    lua.openString();
    lua.openMath();
    lua.openBit();
    lua.openTable();

    self.* = .{
        .lua = lua,
        .io = io,
        .terminal_color = terminal_color,
        .commands = commands,
        .battery = .init(allocator),
        .animations = .{ .io = io },
        .ui = .{ .allocator = allocator },
        .keymaps = .{ .allocator = allocator },
        .timers = .{ .allocator = allocator },
    };
    root.scope.push(lua, self);
    lua.setGlobal(root.name);
}

pub fn deinit(self: *Context) void {
    self.commands = null;
    if (self.hooks.pending) |pending| self.ui.discard(pending.presentation.ui);
    self.ui.deinit();
    self.lua.deinit();
    self.keymaps.deinit();
    self.timers.deinit();
    self.battery.deinit();
}

pub fn dispatchKey(
    self: *Context,
    key: tb.Event.Key,
    animation: *Animation,
) enum { handled, ignored, login } {
    const route = self.inputRoute();
    if (!route.exclusive and key.matches(tb.Event.Key.escape, .{}) and self.escape()) {
        return .handled;
    }
    switch (self.keymaps.match(route, key)) {
        .callback => |ref| {
            _ = self.lua.getIndexRaw(zlua.registry_index, ref);
            _ = self.callEvent(.{
                .animation = animation,
                .fields = route.fields,
            }, "keybind");
        },
        .consumed => {},
        .unbound => return if (route.fields != null) .login else .ignored,
    }
    return .handled;
}

pub fn call(self: *Context, phase: Phase, args: Lua.ProtectedCallArgs) !void {
    const previous = self.phase;
    self.phase = phase;
    defer self.phase = previous;
    try self.lua.protectedCall(args);
}

/// Consumes the callback on top of the stack. Returns false on a Lua error.
pub fn callEvent(self: *Context, event: Event, name: []const u8) bool {
    const lua = self.lua;
    const top = lua.getTop() - 1;
    defer lua.setTop(top);
    self.call(.{ .event = event }, .{}) catch |err| {
        log.err("{s}: {s}", .{ name, lua.toString(-1) catch @errorName(err) });
        self.callbackFailed();
        return false;
    };
    return true;
}

pub fn focusedFields(self: *const Context) ?*Fields {
    return if (self.phase == .event) self.phase.event.fields else null;
}

pub fn needsTick(self: *const Context) bool {
    return self.animations.isRunning() or self.ui.needsTick();
}

pub fn requestRefresh(self: *Context, interval_ms: i64) void {
    if (self.ui.hidden) return;
    const phase: Ui.Refresh = switch (self.phase) {
        .layout => .layout,
        .draw => |frame| if (frame.view != null) .draw else return,
        else => return,
    };
    self.ui.refreshAt(phase, time.nowMs(self.io) + interval_ms);
}

pub fn loginFields(self: *const Context) ?*Fields {
    const login = self.login orelse return null;
    return login.inputFields();
}

pub fn inputRoute(self: *const Context) keymap.State.Route {
    const fields = if (self.ui.hidden) null else self.loginFields();
    return self.keymaps.route(fields, self.animations.keyboard_focus);
}

pub fn escape(self: *Context) bool {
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

pub fn allowsAnimationFocus(self: *const Context) bool {
    const login = self.login orelse return true;
    return login.isIdle() or self.hooks.pending != null;
}

pub fn setHidden(self: *Context, hidden: bool) void {
    self.ui.setHidden(hidden, self.phase == .layout);
}

pub fn setAnimationFocus(self: *Context, focus: ?anim.Focus) void {
    if (std.meta.eql(self.animations.keyboard_focus, focus)) return;
    if (focus != null) {
        if (self.login) |login| login.fields.selectKeymap(null);
    }
    self.animations.keyboard_focus = focus;
    self.keymaps.resetPrefix();
    self.ui.requestRedraw();
}

pub fn activeKeymapIndex(self: *const Context) ?usize {
    const route = self.inputRoute();
    const mode = route.mode orelse return null;
    return mode.index;
}

pub fn activeKeymapLabel(self: *const Context) ?[]const u8 {
    const index = self.activeKeymapIndex() orelse return null;
    return self.keymaps.modeLabel(index);
}

pub fn callbackFailed(self: *Context) void {
    if (self.hooks.cancel()) return;
    if (!self.inputRoute().exclusive) return;

    if (self.animations.hasExclusiveFocus()) self.setAnimationFocus(null);
    self.keymaps.exclusive = null;
    self.keymaps.resetPrefix();
    self.setHidden(false);
}

pub fn requireStartup(self: *Context, lua: *Lua, comptime name: []const u8) *Startup {
    if (self.phase == .startup) return self.phase.startup;
    lua.raiseErrorStr(name ++ " can only be called during startup", .{});
}

pub fn requireLayout(
    self: *const Context,
    lua: *Lua,
    comptime name: []const u8,
) *const canvas.LayoutFrame {
    if (self.phase == .layout) return self.phase.layout;
    lua.raiseErrorStr(name ++ " needs a UI layout callback", .{});
}

pub fn requireDraw(
    self: *const Context,
    lua: *Lua,
    comptime name: []const u8,
) *const canvas.Frame {
    if (self.phase == .draw) return self.phase.draw;
    lua.raiseErrorStr(name ++ " needs a UI draw callback", .{});
}
