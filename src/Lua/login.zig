const std = @import("std");
const zlua = @import("zlua");
const Handle = @import("animation.zig").Handle;
const Animation = @import("../Animation.zig");
const Rect = @import("../terminal.zig").Rect;
const Ui = @import("../Ui.zig");
const Greeter = @import("../Greeter.zig");
const Scope = @import("Scope.zig");
const canvas = @import("ui.zig").canvas;
const stack = @import("stack.zig");
const Lua = zlua.Lua;
const log = std.log.scoped(.lua_login);

pub const scope: Scope = .{ .exports = &.{
    .{
        .name = "on_failure",
        .callback = .withGreeter(onFailure),
        .signature = .{ .function = .{
            .params = &.{.{
                .name = "callback",
                .type = "fun(attempts: integer, snapshot: fun(): tily.ui.Snapshot?)",
            }},
        } },
        .doc = "Runs a callback after each failed login attempt.",
    },
    .{
        .name = "before_session",
        .callback = .withGreeter(beforeSession),
        .signature = .{ .function = .{
            .params = &.{
                .{ .name = "callback", .type = "fun(start_session: fun(), cancel: fun())" },
            },
        } },
        .doc = "Runs a callback after authentication succeeds, before the session starts.",
    },
} };

const Action = enum { start, cancel };

const Presentation = struct {
    ui: Ui.Snapshot,
    animation: ?*Handle,
    paused: bool,
    exclusive_keymap: ?usize,

    fn save(greeter: *Greeter) Presentation {
        return .{
            .ui = greeter.ui.save(),
            .animation = greeter.animations.selected,
            .paused = greeter.animations.paused_at_ms != null,
            .exclusive_keymap = greeter.keymaps.exclusive,
        };
    }

    fn restore(self: Presentation, greeter: *Greeter, animation: *Animation) !void {
        greeter.setAnimationFocus(null);
        greeter.ui.restore(self.ui);
        greeter.keymaps.exclusive = self.exclusive_keymap;
        try greeter.animations.activate(animation, self.animation);
        greeter.animations.setPaused(self.paused);
    }
};

const Pending = struct {
    presentation: Presentation,
    action: ?Action = null,
};

pub const State = struct {
    failure_hook: ?i32 = null,
    session_hook: ?i32 = null,
    failures: u32 = 0,
    generation: u32 = 0,
    pending: ?Pending = null,

    pub fn deinit(self: *State) void {
        if (self.pending) |pending| pending.presentation.ui.deinit();
    }

    pub fn reject(self: *State) bool {
        self.failures +|= 1;
        return self.failure_hook != null;
    }

    pub fn notifyFailure(greeter: *Greeter, animation: *Animation) !void {
        const state = &greeter.hooks;
        const hook = state.failure_hook orelse return;
        const fields = greeter.login.?.fields;
        const focus = fields.focus;
        const keymap = fields.keymap;
        const presentation: Presentation = .save(greeter);
        const lua = greeter.lua.state;
        const top = lua.getTop();
        defer lua.setTop(top);

        // Keep the closure's upvalue on the stack until we invalidate it.
        const frame = lua.newUserdata(?Rect);
        frame.* = animation.win;
        defer frame.* = null;
        greeter.lua.pushRef(hook);
        lua.pushNumber(@floatFromInt(state.failures));
        lua.pushValue(top + 1);
        lua.pushClosure(zlua.wrap(snapshot), 1);
        greeter.lua.call(.{ .event = .{ .animation = animation } }, .{ .args = 2 }) catch |err| {
            log.err("on_failure: {s}", .{lua.toString(-1) catch @errorName(err)});
            fields.setFocus(focus);
            fields.selectKeymap(keymap);
            return presentation.restore(greeter, animation);
        };
        presentation.ui.deinit();
    }

    pub fn authenticate(greeter: *Greeter, animation: *Animation) bool {
        const state = &greeter.hooks;
        state.failures = 0;
        const hook = state.session_hook orelse return false;
        state.generation += 1;
        state.pending = .{ .presentation = .save(greeter) };

        const lua = greeter.lua.state;
        const top = lua.getTop();
        defer lua.setTop(top);

        greeter.lua.pushRef(hook);
        inline for (.{ Action.start, Action.cancel }) |action| {
            lua.pushLightUserdata(state);
            lua.pushNumber(@floatFromInt(state.generation));
            lua.pushClosure(resolve(action), 2);
        }
        greeter.lua.call(.{ .event = .{ .animation = animation } }, .{ .args = 2 }) catch |err| {
            log.err("before_session: {s}", .{lua.toString(-1) catch @errorName(err)});
            _ = state.cancel();
        };
        return true;
    }

    pub fn hasAction(self: *const State) bool {
        const pending = self.pending orelse return false;
        return pending.action != null;
    }

    pub fn cancel(self: *State) bool {
        const pending = if (self.pending) |*pending| pending else return false;
        pending.action = .cancel;
        return true;
    }

    pub fn poll(
        greeter: *Greeter,
        animation: *Animation,
        awaiting_session: bool,
    ) !?Action {
        const pending = greeter.hooks.pending orelse return null;
        if (awaiting_session and pending.action == null) return null;

        greeter.hooks.pending = null;
        try pending.presentation.restore(greeter, animation);
        return if (awaiting_session) pending.action else null;
    }
};

fn snapshot(lua: *Lua) i32 {
    const frame = lua.toUserdata(?Rect, Lua.upvalueIndex(1)) catch unreachable;
    const screen = frame.* orelse
        lua.raiseErrorStr("snapshot is only available during its on_failure callback", .{});
    return canvas.snapshot(lua, screen);
}

fn resolve(comptime action: Action) zlua.CFn {
    const Handler = struct {
        fn call(lua: *Lua) i32 {
            const state = lua.toUserdata(State, Lua.upvalueIndex(1)) catch unreachable;
            const id = lua.toNumber(Lua.upvalueIndex(2)) catch unreachable;
            if (id != @as(zlua.Number, @floatFromInt(state.generation))) return 0;
            const pending = if (state.pending) |*pending| pending else return 0;
            if (pending.action == null) pending.action = action;
            return 0;
        }
    };
    return zlua.wrap(Handler.call);
}

fn onFailure(lua: *Lua, greeter: *Greeter) i32 {
    register(lua, greeter, "tily.login.on_failure", &greeter.hooks.failure_hook);
    return 0;
}

fn beforeSession(lua: *Lua, greeter: *Greeter) i32 {
    register(lua, greeter, "tily.login.before_session", &greeter.hooks.session_hook);
    return 0;
}

fn register(lua: *Lua, greeter: *Greeter, comptime name: [:0]const u8, ref: *?i32) void {
    _ = greeter.lua.requireStartup(lua, name);
    if (lua.typeOf(1) != .function) lua.raiseErrorStr(name ++ " expects a callback", .{});
    const previous = ref.*;
    ref.* = stack.refValue(lua, 1);
    if (previous) |old| lua.unref(zlua.registry_index, old);
}
