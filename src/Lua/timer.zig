const std = @import("std");
const zlua = @import("zlua");
const time = @import("../time.zig");
const Animation = @import("../Animation.zig");
const Greeter = @import("../Greeter.zig");
const Scope = @import("Scope.zig");
const stack = @import("stack.zig");
const Lua = zlua.Lua;

const methods = [_]Scope.Export{
    .{
        .name = "start",
        .callback = .withGreeter(start),
        .signature = .{ .callable = "fun(self: tily.timer.Handle)" },
        .doc = "Starts the timer if it is stopped.",
    },
    .{
        .name = "stop",
        .callback = .withGreeter(stop),
        .signature = .{ .callable = "fun(self: tily.timer.Handle)" },
        .doc = "Stops the timer.",
    },
    .{
        .name = "restart",
        .callback = .withGreeter(restart),
        .signature = .{ .callable = "fun(self: tily.timer.Handle, delay_ms?: integer)" },
        .doc = "Restarts the timer, optionally changing its delay or interval.",
    },
};

pub const scope: Scope = .{
    .types = &.{.{ .name = "Handle", .definition = .{ .methods = &methods } }},
    .exports = &.{
        .{
            .name = "once",
            .callback = .withGreeter(once),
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
            .callback = .withGreeter(interval),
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

    fn schedule(self: *Timer, lua: *Lua, greeter: *Greeter, pair: i32, delay_ms: u32) void {
        const state = &greeter.timers;
        if (self.reference == null) {
            state.timers.ensureUnusedCapacity(state.allocator, 1) catch
                lua.raiseErrorStr("unable to allocate timer", .{});
            self.reference = stack.refValue(lua, pair);
            state.timers.appendAssumeCapacity(self);
        }
        const now_ms = if (greeter.lua.phase == .startup) 0 else time.nowMs(greeter.io);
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

    pub fn dispatch(self: *State, greeter: *Greeter, animation: *Animation) void {
        const lua = greeter.lua.state;
        if (self.timers.items.len == 0) return;

        const due_ms = time.nowMs(greeter.io);
        while (self.earliest()) |timer| {
            if (timer.deadline_ms > due_ms) break;
            greeter.ui.requestRedraw();

            // Keep the timer alive during the callback.
            _ = lua.getIndexRaw(zlua.registry_index, timer.reference.?);
            defer lua.pop(1);
            _ = lua.getIndexRaw(-1, 2);
            if (!timer.repeating) timer.cancel(lua, self);

            const ok = greeter.lua.callEvent(.{ .animation = animation }, "timer");
            if (!ok) greeter.callbackFailed();

            // The callback may have stopped or restarted the timer.
            if (timer.reference == null or timer.deadline_ms > due_ms) continue;
            if (!ok) {
                timer.cancel(lua, self);
                continue;
            }

            const now_ms = time.nowMs(greeter.io);
            const elapsed = now_ms - timer.deadline_ms;
            timer.deadline_ms = now_ms + timer.delay_ms - @mod(elapsed, timer.delay_ms);
        }
    }
};

fn once(lua: *Lua, greeter: *Greeter) i32 {
    return create(lua, greeter, false);
}

fn interval(lua: *Lua, greeter: *Greeter) i32 {
    return create(lua, greeter, true);
}

fn create(lua: *Lua, greeter: *Greeter, repeating: bool) i32 {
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
        lua.pushLightUserdata(greeter);
        lua.pushValue(pair);
        lua.pushClosure(zlua.wrap(method.callback.contextual), 2);
        lua.setField(-2, method.name);
    }

    timer.schedule(lua, greeter, pair, delay_ms);
    return 1;
}

fn start(lua: *Lua, greeter: *Greeter) i32 {
    const timer = Timer.fromUpvalue(lua);
    if (timer.reference == null) timer.schedule(lua, greeter, Lua.upvalueIndex(2), timer.delay_ms);
    return 0;
}

fn stop(lua: *Lua, greeter: *Greeter) i32 {
    Timer.fromUpvalue(lua).cancel(lua, &greeter.timers);
    return 0;
}

fn restart(lua: *Lua, greeter: *Greeter) i32 {
    const delay_ms = if (lua.isNoneOrNil(2)) null else stack.readDuration(lua, 2, "timer duration");
    const timer = Timer.fromUpvalue(lua);
    timer.schedule(lua, greeter, Lua.upvalueIndex(2), delay_ms orelse timer.delay_ms);
    return 0;
}
