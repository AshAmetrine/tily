const std = @import("std");
const zlua = @import("zlua");
const Handle = @import("animation.zig").Handle;
const Animation = @import("../Animation.zig");
const Rect = @import("../terminal.zig").Rect;
const Ui = @import("../Ui.zig");
const Context = @import("Context.zig");
const Scope = @import("Scope.zig");
const canvas = @import("ui.zig").canvas;
const stack = @import("stack.zig");
const Lua = zlua.Lua;
const log = std.log.scoped(.lua_login);

pub const scope: Scope = .{ .exports = &.{
    .{
        .name = "on_failure",
        .callback = .withContext(onFailure),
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
        .callback = .withContext(beforeSession),
        .signature = .{ .function = .{
            .params = &.{
                .{ .name = "callback", .type = "fun(start_session: fun(), cancel: fun())" },
            },
        } },
        .doc = "Runs a callback after authentication succeeds, before the session starts.",
    },
} };

pub const Action = enum { start, cancel };

const Presentation = struct {
    ui: Ui.Snapshot,
    animation: ?*Handle,
    paused: bool,
    exclusive_keymap: ?usize,

    fn save(context: *Context) Presentation {
        return .{
            .ui = context.ui.save(),
            .animation = context.animations.selected,
            .paused = context.animations.paused_at_ms != null,
            .exclusive_keymap = context.keymaps.exclusive,
        };
    }

    fn restore(self: Presentation, context: *Context, animation: *Animation) !void {
        context.setAnimationFocus(null);
        context.ui.restore(self.ui);
        context.keymaps.exclusive = self.exclusive_keymap;
        try context.animations.activate(animation, self.animation);
        context.animations.setPaused(self.paused);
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

    pub fn reject(self: *State) bool {
        self.failures +|= 1;
        return self.failure_hook != null;
    }

    pub fn notifyFailure(context: *Context, animation: *Animation, screen: Rect) !void {
        const state = &context.hooks;
        const hook = state.failure_hook orelse return;
        const fields = context.login.?.fields;
        const focus = fields.focus;
        const keymap = fields.keymap;
        const presentation: Presentation = .save(context);
        const lua = context.lua;
        const top = lua.getTop();
        defer lua.setTop(top);

        // Keep the closure's upvalue on the stack until we invalidate it.
        const frame = lua.newUserdata(?Rect);
        frame.* = screen;
        defer frame.* = null;
        _ = lua.getIndexRaw(zlua.registry_index, hook);
        lua.pushNumber(@floatFromInt(state.failures));
        lua.pushValue(top + 1);
        lua.pushClosure(zlua.wrap(snapshot), 1);
        context.call(.{ .event = .{ .animation = animation } }, .{ .args = 2 }) catch |err| {
            log.err("on_failure: {s}", .{lua.toString(-1) catch @errorName(err)});
            fields.setFocus(focus);
            fields.selectKeymap(keymap);
            return presentation.restore(context, animation);
        };
        context.ui.discard(presentation.ui);
    }

    pub fn authenticate(context: *Context, animation: *Animation) bool {
        const state = &context.hooks;
        state.failures = 0;
        const hook = state.session_hook orelse return false;
        state.generation += 1;
        state.pending = .{ .presentation = .save(context) };

        const lua = context.lua;
        const top = lua.getTop();
        defer lua.setTop(top);

        _ = lua.getIndexRaw(zlua.registry_index, hook);
        inline for (.{ Action.start, Action.cancel }) |action| {
            lua.pushLightUserdata(context);
            lua.pushNumber(@floatFromInt(state.generation));
            lua.pushClosure(resolve(action), 2);
        }
        context.call(.{ .event = .{ .animation = animation } }, .{ .args = 2 }) catch |err| {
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
        context: *Context,
        animation: *Animation,
        awaiting_session: bool,
    ) !?Action {
        const pending = context.hooks.pending orelse return null;
        if (awaiting_session and pending.action == null) return null;

        context.hooks.pending = null;
        try pending.presentation.restore(context, animation);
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
            const context = lua.toUserdata(Context, Lua.upvalueIndex(1)) catch unreachable;
            const id = lua.toNumber(Lua.upvalueIndex(2)) catch unreachable;
            const state = &context.hooks;
            if (id != @as(zlua.Number, @floatFromInt(state.generation))) return 0;
            const pending = if (state.pending) |*pending| pending else return 0;
            if (pending.action == null) pending.action = action;
            return 0;
        }
    };
    return zlua.wrap(Handler.call);
}

fn onFailure(lua: *Lua, context: *Context) i32 {
    register(lua, context, "tily.login.on_failure", &context.hooks.failure_hook);
    return 0;
}

fn beforeSession(lua: *Lua, context: *Context) i32 {
    register(lua, context, "tily.login.before_session", &context.hooks.session_hook);
    return 0;
}

fn register(lua: *Lua, context: *Context, comptime name: [:0]const u8, ref: *?i32) void {
    _ = context.requireStartup(lua, name);
    if (lua.typeOf(1) != .function) lua.raiseErrorStr(name ++ " expects a callback", .{});
    const previous = ref.*;
    ref.* = stack.refValue(lua, 1);
    if (previous) |old| lua.unref(zlua.registry_index, old);
}
