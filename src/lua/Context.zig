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

pub fn loginHasFocus(self: *const Context) bool {
    return !self.ui.hidden and
        self.animations.keyboard_focus == null and
        self.keymaps.exclusive == null;
}

pub fn hasExclusiveInput(self: *const Context) bool {
    return self.keymaps.exclusive != null or self.animations.hasExclusiveFocus();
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
    self.keymaps.pending = null;
    self.ui.requestRedraw();
}

pub fn activeMode(self: *const Context, focus_box: ?*Fields) ?keymap.State.Mode {
    if (self.keymaps.exclusive) |index| return .{ .target = .exclusive, .index = index };
    if (self.animations.keyboard_focus) |focus| {
        return .{ .target = .animation, .index = focus.keymap orelse return null };
    }
    const box = focus_box orelse return null;
    const index = self.keymaps.loginMode(box) orelse return null;
    return .{ .target = .login, .index = index };
}

pub fn activeKeymapIndex(self: *const Context) ?usize {
    const mode = self.activeMode(self.loginFields()) orelse return null;
    return mode.index;
}

pub fn activeKeymapLabel(self: *const Context) ?[]const u8 {
    const index = self.activeKeymapIndex() orelse return null;
    return self.keymaps.maps.values()[index].label;
}

pub fn callbackFailed(self: *Context) void {
    if (self.hooks.cancel()) return;
    if (!self.hasExclusiveInput()) return;

    if (self.animations.hasExclusiveFocus()) self.setAnimationFocus(null);
    self.keymaps.exclusive = null;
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

pub fn dispatchKey(
    self: *Context,
    key: tb.Event.Key,
    animation: *Animation,
    focus_box: ?*Fields,
) bool {
    const keymaps = &self.keymaps;
    const exclusive = self.hasExclusiveInput();

    // Every key consumes a pending prefix, including global and unbound keys.
    const pending = keymaps.pending;
    keymaps.pending = null;
    if (!exclusive) {
        if (key.matches(tb.Event.Key.escape, .{})) {
            if (self.hooks.cancel()) return true;
            if (self.ui.hidden) {
                self.setHidden(false);
                return true;
            }
            if (self.animations.keyboard_focus != null) {
                self.setAnimationFocus(null);
                return true;
            }
        }
        if (keymaps.globalCallback(key)) |callback| {
            _ = self.lua.getIndexRaw(zlua.registry_index, callback);
            _ = self.callEvent(.{ .animation = animation, .fields = focus_box }, "keybind");
            return true;
        }
    }

    const mode = self.activeMode(focus_box) orelse return exclusive;
    const map = &keymaps.maps.values()[mode.index];
    if (keymaps.findNode(mode, key, pending)) |node| {
        const binding = map.bindings.values()[node] orelse {
            keymaps.pending = .{ .mode = mode, .node = node };
            return true;
        };

        _ = self.lua.getIndexRaw(zlua.registry_index, binding.callback);
        _ = self.callEvent(.{ .animation = animation, .fields = focus_box }, "keybind");
        return true;
    }
    if (mode.target != .login) return true;
    const printable = !key.mods.ctrl and !key.mods.alt and Terminal.isPrintable(key.codepoint);
    return !map.text_input and printable and focus_box.?.focusedInput() != null;
}
