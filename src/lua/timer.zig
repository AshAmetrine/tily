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

const Timer = struct {
    delay_ms: u32,
    repeating: bool,
    deadline_ms: i64 = 0,
    reference: ?i32 = null,

    fn earlierThan(_: void, a: *Timer, b: *Timer) bool {
        return a.deadline_ms < b.deadline_ms;
    }

    fn fromUpvalue(lua: *Lua) *Timer {
        _ = lua.getIndexRaw(Lua.upvalueIndex(2), 1);
        defer lua.pop(1);
        return lua.toUserdata(Timer, -1) catch unreachable;
    }

    fn schedule(self: *Timer, lua: *Lua, context: *Context, pair: i32, delay_ms: u32) void {
        const state = &context.timers;
        if (self.reference == null) {
            state.timers.ensureUnusedCapacity(state.allocator, 1) catch
                lua.raiseErrorStr("unable to allocate timer", .{});
            self.reference = stack.refValue(lua, pair);
            state.timers.appendAssumeCapacity(self);
        }
        const now_ms = if (context.startup != null) 0 else time.nowMs(state.io);
        self.delay_ms = delay_ms;
        self.deadline_ms = now_ms + delay_ms;
    }

    fn cancel(self: *Timer, lua: *Lua, state: *State) void {
        const reference = self.reference orelse return;
        const index = std.mem.findScalar(*Timer, state.timers.items, self).?;
        _ = state.timers.orderedRemove(index);
        self.reference = null;
        lua.unref(zlua.registry_index, reference);
    }
};

pub const State = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    timers: std.ArrayList(*Timer) = .empty,

    pub fn deinit(self: *State) void {
        self.timers.deinit(self.allocator);
    }

    pub fn start(self: *State, start_ms: i64) void {
        // Timers registered in the init file start counting once the greeter is ready.
        for (self.timers.items) |timer| timer.deadline_ms += start_ms;
    }

    fn earliest(self: State) ?*Timer {
        return std.sort.min(*Timer, self.timers.items, {}, Timer.earlierThan);
    }

    pub fn nextDeadline(self: State) ?i64 {
        const timer = self.earliest() orelse return null;
        return timer.deadline_ms;
    }

    pub fn dispatch(self: *State, lua: *Lua) bool {
        if (self.timers.items.len == 0) return false;

        const due_ms = time.nowMs(self.io);
        var ran = false;
        while (self.earliest()) |timer| {
            if (timer.deadline_ms > due_ms) break;
            ran = true;

            // Keep the timer alive during the callback.
            const top = lua.getTop();
            defer lua.setTop(top);
            _ = lua.getIndexRaw(zlua.registry_index, timer.reference.?);
            _ = lua.getIndexRaw(-1, 2);
            if (!timer.repeating) timer.cancel(lua, self);

            var failed = false;
            lua.protectedCall(.{}) catch |err| {
                log.err("{s}", .{lua.toString(-1) catch @errorName(err)});
                failed = true;
            };

            // The callback may have stopped or restarted the timer.
            if (timer.reference == null or timer.deadline_ms > due_ms) continue;
            if (failed) {
                timer.cancel(lua, self);
                continue;
            }

            const now_ms = time.nowMs(self.io);
            const elapsed = now_ms - timer.deadline_ms;
            timer.deadline_ms = now_ms + timer.delay_ms - @mod(elapsed, timer.delay_ms);
        }
        return ran;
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

    lua.createTable(2, 0);
    const pair = lua.absIndex(-1);
    const timer = lua.newUserdata(Timer);
    timer.* = .{ .delay_ms = delay_ms, .repeating = repeating };
    lua.setIndexRaw(pair, 1);
    lua.pushValue(2);
    lua.setIndexRaw(pair, 2);

    lua.createTable(0, methods.len);
    inline for (methods) |method| {
        lua.pushLightUserdata(context);
        lua.pushValue(pair);
        lua.pushClosure(zlua.wrap(method.callback.contextual), 2);
        lua.setField(-2, method.name);
    }

    timer.schedule(lua, context, pair, delay_ms);
    return 1;
}

fn start(lua: *Lua, context: *Context) i32 {
    const timer = Timer.fromUpvalue(lua);
    if (timer.reference == null) timer.schedule(lua, context, Lua.upvalueIndex(2), timer.delay_ms);
    return 0;
}

fn stop(lua: *Lua, context: *Context) i32 {
    Timer.fromUpvalue(lua).cancel(lua, &context.timers);
    return 0;
}

fn restart(lua: *Lua, context: *Context) i32 {
    const delay_ms = if (lua.isNoneOrNil(2)) null else stack.readDuration(lua, 2, "timer duration");
    const timer = Timer.fromUpvalue(lua);
    timer.schedule(lua, context, Lua.upvalueIndex(2), delay_ms orelse timer.delay_ms);
    return 0;
}
