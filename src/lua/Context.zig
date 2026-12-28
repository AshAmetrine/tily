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
const LoginBox = @import("../LoginBox.zig");
const Ui = @import("ui.zig").State;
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
    box: ?*LoginBox = null,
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
login_idle: bool = true,
login: LoginHooks = .{},
login_box: ?*LoginBox = null,
builtin_box: LoginBox.LayoutOptions = .{},
buffered_event: ?tb.Event = null,
commands: ?*Commands = null,
ui: Ui,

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

pub fn focusBox(self: *const Context) ?*LoginBox {
    return if (self.phase == .event) self.phase.event.box else null;
}

pub fn requestRefresh(self: *Context, interval_ms: i64) void {
    switch (self.phase) {
        .layout => {},
        .draw => |frame| if (frame.view == null) return,
        else => return,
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

pub fn syncEditor(self: *Context, box: *LoginBox) void {
    const keymaps = &self.keymaps;
    const editor = if (self.animations.keyboard_focus == null)
        box.focusedInput()
    else
        null;
    if (keymaps.editor == editor) return;

    keymaps.pending = null;
    if (keymaps.editor) |input| input.keymap = null;
    keymaps.editor = editor;
}

pub fn nextEvent(self: *Context, timeout_ms: u31) !?tb.Event {
    const io = self.io;
    const event = self.buffered_event orelse
        try tb.Event.peek(io, timeout_ms) orelse return null;
    self.buffered_event = null;
    if (event != .key or !event.key.matches(tb.Event.Key.escape, .{})) return event;

    // Alt characters arrive as Esc followed by a character. Never wait for a
    // second key or consume it unless the active map accepts the combination.
    const focus_box = if (self.loginHasFocus()) self.login_box else null;
    const mode = self.activeMode(focus_box) orelse return event;
    const keymaps = &self.keymaps;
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

pub fn dispatchKey(
    self: *Context,
    key: tb.Event.Key,
    animation: *Animation,
    focus_box: ?*LoginBox,
) bool {
    const keymaps = &self.keymaps;
    const exclusive = self.hasExclusiveInput();

    // Every key consumes a pending prefix, including global and unbound keys.
    const pending = keymaps.pending;
    keymaps.pending = null;
    if (!exclusive) {
        if (key.matches(tb.Event.Key.escape, .{})) {
            if (self.login.cancel()) return true;
            if (self.ui.hidden) {
                self.ui.hidden = false;
                return true;
            }
            if (self.animations.keyboard_focus != null) {
                self.setAnimationFocus(null);
                return true;
            }
        }
        if (keymaps.globalCallback(key)) |callback| {
            _ = self.lua.getIndexRaw(zlua.registry_index, callback);
            _ = self.callEvent(.{ .animation = animation, .box = focus_box }, "keybind");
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
        _ = self.callEvent(.{ .animation = animation, .box = focus_box }, "keybind");
        return true;
    }
    if (mode.target != .login) return true;
    const printable = !key.mods.ctrl and !key.mods.alt and Terminal.isPrintable(key.codepoint);
    return !map.text_input and printable and focus_box.?.focusedInput() != null;
}
