const std = @import("std");
const zlua = @import("zlua");
const Animation = @import("../Animation.zig");
const Commands = @import("../Commands.zig");
const Terminal = @import("../terminal.zig");
const Config = @import("../Config.zig");
const anim = @import("animation.zig");
const LoginBox = @import("../LoginBox.zig");
const ui_bindings = @import("ui.zig");
const keymap = @import("keymap.zig");
const Lua = zlua.Lua;

const Context = @This();
pub const IdleState = @import("idle.zig").State;
pub const LoginHooks = @import("login.zig").State;

pub const Startup = struct {
    allocator: std.mem.Allocator,
    config: Config = .{},
};

io: std.Io,
terminal_color: *Terminal.Color,
battery: @import("system/battery.zig").Cache,
idle: IdleState,
timers: @import("timer.zig").State,
startup: ?Startup = null,
animations: anim.State,
animation: ?*Animation = null,
keymaps: keymap.State,
login_idle: bool = true,
login: LoginHooks = .{},
commands: ?*Commands = null,
ui: ui_bindings.State,
canvas: ?*const ui_bindings.canvas.Frame = null,
builtin_box: LoginBox.LayoutOptions = .{},
layout_frame: ?*const ui_bindings.canvas.LayoutFrame = null,
focus_box: ?*LoginBox = null,
login_box: ?*LoginBox = null,

pub fn init(
    allocator: std.mem.Allocator,
    io: std.Io,
    terminal_color: *Terminal.Color,
    commands: *Commands,
) Context {
    return .{
        .io = io,
        .terminal_color = terminal_color,
        .commands = commands,
        .battery = .init(allocator),
        .animations = .{ .allocator = allocator, .io = io },
        .keymaps = .{ .allocator = allocator },
        .ui = .{ .allocator = allocator },
        .idle = .{ .allocator = allocator },
        .timers = .{ .allocator = allocator, .io = io },
    };
}

pub fn requestRefresh(self: *Context, interval_ms: i64) void {
    if (self.layout_frame == null) {
        const frame = self.canvas orelse return;
        if (frame.view == null) return;
    }
    self.ui.refresh_interval_ms = @min(self.ui.refresh_interval_ms orelse interval_ms, interval_ms);
}

pub fn loginHasFocus(self: *const Context) bool {
    return !self.ui.hidden and
        self.animations.keyboard_focus == null and
        self.keymaps.exclusive == null;
}

pub fn hasExclusiveInput(self: *const Context) bool {
    return self.keymaps.exclusive != null or self.animations.hasExclusiveFocus();
}

pub fn allowsAnimationFocus(self: *const Context) bool {
    return self.login_idle or self.login.pending != null;
}

pub fn setAnimationFocus(self: *Context, focus: ?anim.Focus) void {
    if (std.meta.eql(self.animations.keyboard_focus, focus)) return;
    self.animations.keyboard_focus = focus;
    self.keymaps.pending = null;
    self.ui.dirty = true;
}

pub fn activeMode(self: *const Context, focus_box: ?*LoginBox) ?keymap.State.Mode {
    if (self.keymaps.exclusive) |index| return .{ .target = .exclusive, .index = index };
    if (self.animations.keyboard_focus) |focus| {
        return .{ .target = .animation, .index = focus.keymap orelse return null };
    }
    const box = focus_box orelse return null;
    const index = self.keymaps.loginMode(box.focusedInput()) orelse return null;
    return .{ .target = .login, .index = index };
}

pub fn activeKeymapIndex(self: *const Context) ?usize {
    const mode = self.activeMode(self.login_box) orelse return null;
    return mode.index;
}

pub fn activeKeymapLabel(self: *const Context) ?[]const u8 {
    const index = self.activeKeymapIndex() orelse return null;
    return self.keymaps.maps.values()[index].label;
}

pub fn callbackFailed(self: *Context) void {
    if (self.login.cancel()) return;
    if (!self.hasExclusiveInput()) return;

    if (self.animations.hasExclusiveFocus()) self.setAnimationFocus(null);
    self.keymaps.exclusive = null;
    self.ui.hidden = false;
}

pub fn requireStartup(self: *Context, lua: *Lua, comptime name: []const u8) *Startup {
    if (self.startup) |*startup| return startup;
    lua.raiseErrorStr(name ++ " can only be called during startup", .{});
}
