const std = @import("std");
const zlua = @import("zlua");
const time = @import("../time.zig");
const Context = @import("Context.zig");
const Scope = @import("Scope.zig");
const stack = @import("stack.zig");
const Lua = zlua.Lua;
const log = std.log.scoped(.lua_timer);

const methods = [_]Scope.Export{
    .{
        .name = "start",
        .callback = .withContext(start),
        .signature = .{ .callable = "fun(self: tily.timer.Handle)" },
        .doc = "Starts the timer if it is stopped.",
    },
    .{
        .name = "stop",
        .callback = .withContext(stop),
        .signature = .{ .callable = "fun(self: tily.timer.Handle)" },
        .doc = "Stops the timer.",
    },
    .{
        .name = "restart",
        .callback = .withContext(restart),
        .signature = .{ .callable = "fun(self: tily.timer.Handle, delay_ms?: integer)" },
        .doc = "Restarts the timer, optionally changing its delay or interval.",
    },
};

pub const scope: Scope = .{
    .types = &.{.{ .name = "Handle", .definition = .{ .methods = &methods } }},
    .exports = &.{
        .{
            .name = "once",
            .callback = .withContext(once),
            .signature = .{ .function = .{
                .params = &.{
                    .{ .name = "delay_ms", .type = "integer" },
                    .{ .name = "callback", .type = "fun()" },
                },
                .returns = &.{"tily.timer.Handle"},
            } },
            .doc = "Calls a function once after the specified delay.",
        },
        .{
            .name = "interval",
            .callback = .withContext(interval),
            .signature = .{ .function = .{
                .params = &.{
                    .{ .name = "period_ms", .type = "integer" },
                    .{ .name = "callback", .type = "fun()" },
                },
                .returns = &.{"tily.timer.Handle"},
            } },
            .doc = "Calls a function repeatedly at the specified interval.",
        },
    },
};

const Handle = struct {
    id: u32,
    delay_ms: u32,
    repeating: bool,

    fn fromUpvalue(lua: *Lua) *Handle {
        return lua.toUserdata(Handle, Lua.upvalueIndex(2)) catch unreachable;
    }
};

const Timer = struct {
    handle_id: u32,
    activation_id: u32,
    callback: i32,
    deadline_ms: i64,
    period_ms: ?u32,

    fn earlierThan(_: void, a: Timer, b: Timer) bool {
        return a.deadline_ms < b.deadline_ms;
    }
};

pub const State = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    timers: std.ArrayList(Timer) = .empty,
    last_id: u32 = 0,

    pub fn deinit(self: *State) void {
        self.timers.deinit(self.allocator);
    }

    pub fn start(self: *State, start_ms: i64) void {
        // Timers registered in the init file start counting once the greeter is ready.
        for (self.timers.items) |*timer| timer.deadline_ms += start_ms;
    }

    pub fn nextDeadline(self: State) ?i64 {
        const index = self.earliest() orelse return null;
        return self.timers.items[index].deadline_ms;
    }

    pub fn dispatch(self: *State, lua: *Lua) bool {
        if (self.timers.items.len == 0) return false;

        const due_ms = time.nowMs(self.io);
        var ran = false;
        while (self.earliest()) |index| {
            const timer = self.timers.items[index];
            if (timer.deadline_ms > due_ms) break;
            ran = true;

            const top = lua.getTop();
            defer lua.setTop(top);
            _ = lua.getIndexRaw(zlua.registry_index, timer.callback);
            if (timer.period_ms == null) self.remove(lua, index);

            var failed = false;
            lua.protectedCall(.{}) catch |err| {
                log.err("{s}", .{lua.toString(-1) catch @errorName(err)});
                failed = true;
            };

            const period = timer.period_ms orelse continue;
            // The callback may have replaced this activation.
            const current = self.find(timer.handle_id) orelse continue;
            if (self.timers.items[current].activation_id != timer.activation_id) continue;
            if (failed) {
                self.remove(lua, current);
                continue;
            }

            const now_ms = time.nowMs(self.io);
            const elapsed = now_ms - timer.deadline_ms;
            self.timers.items[current].deadline_ms = now_ms + period - @mod(elapsed, period);
        }
        return ran;
    }

    fn earliest(self: State) ?usize {
        return std.sort.argMin(Timer, self.timers.items, {}, Timer.earlierThan);
    }

    fn find(self: State, id: u32) ?usize {
        for (self.timers.items, 0..) |timer, i| {
            if (timer.handle_id == id) return i;
        }
        return null;
    }

    fn nextId(self: *State, lua: *Lua) u32 {
        self.last_id = std.math.add(u32, self.last_id, 1) catch
            lua.raiseErrorStr("timer IDs exhausted", .{});
        return self.last_id;
    }

    fn remove(self: *State, lua: *Lua, index: usize) void {
        const timer = self.timers.orderedRemove(index);
        lua.unref(zlua.registry_index, timer.callback);
    }
};

fn once(lua: *Lua, context: *Context) i32 {
    return create(lua, context, false);
}

fn interval(lua: *Lua, context: *Context) i32 {
    return create(lua, context, true);
}

fn create(lua: *Lua, context: *Context, repeating: bool) i32 {
    const delay_ms = stack.readDuration(lua, 1, "timer duration");
    if (lua.typeOf(2) != .function) lua.raiseErrorStr("expected a timer callback", .{});

    const handle = lua.newUserdata(Handle);
    handle.* = .{
        .id = context.timers.nextId(lua),
        .delay_ms = delay_ms,
        .repeating = repeating,
    };
    const handle_index = lua.absIndex(-1);

    lua.createTable(0, methods.len);
    inline for (methods) |method| {
        lua.pushLightUserdata(context);
        lua.pushValue(handle_index);
        lua.pushValue(2);
        lua.pushClosure(zlua.wrap(method.callback.contextual), 3);
        lua.setField(-2, method.name);
    }

    schedule(lua, context, handle.*, 2, .start);
    return 1;
}

fn schedule(
    lua: *Lua,
    context: *Context,
    handle: Handle,
    callback_index: i32,
    mode: enum { start, restart },
) void {
    const state = &context.timers;
    const existing = state.find(handle.id);
    if (existing != null and mode == .start) return;

    const start_ms = if (context.startup != null) 0 else time.nowMs(state.io);
    const deadline_ms = start_ms + handle.delay_ms;
    const period_ms = if (handle.repeating) handle.delay_ms else null;

    if (existing) |index| {
        const timer = &state.timers.items[index];
        timer.activation_id = state.nextId(lua);
        timer.deadline_ms = deadline_ms;
        timer.period_ms = period_ms;
        return;
    }

    state.timers.ensureUnusedCapacity(state.allocator, 1) catch
        lua.raiseErrorStr("unable to allocate timer", .{});

    const activation_id = state.nextId(lua);
    state.timers.appendAssumeCapacity(.{
        .handle_id = handle.id,
        .activation_id = activation_id,
        .callback = stack.refValue(lua, callback_index),
        .deadline_ms = deadline_ms,
        .period_ms = period_ms,
    });
}

fn start(lua: *Lua, context: *Context) i32 {
    const handle = Handle.fromUpvalue(lua);
    schedule(lua, context, handle.*, Lua.upvalueIndex(3), .start);
    return 0;
}

fn stop(lua: *Lua, context: *Context) i32 {
    const handle = Handle.fromUpvalue(lua);
    const index = context.timers.find(handle.id) orelse return 0;
    context.timers.remove(lua, index);
    return 0;
}

fn restart(lua: *Lua, context: *Context) i32 {
    const handle = Handle.fromUpvalue(lua);
    var updated = handle.*;
    if (!lua.isNoneOrNil(2)) updated.delay_ms = stack.readDuration(lua, 2, "timer duration");
    schedule(lua, context, updated, Lua.upvalueIndex(3), .restart);
    handle.delay_ms = updated.delay_ms;
    return 0;
}
