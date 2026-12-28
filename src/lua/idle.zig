const std = @import("std");
const zlua = @import("zlua");
const time = @import("../time.zig");
const Animation = @import("../Animation.zig");
const Context = @import("Context.zig");
const Scope = @import("Scope.zig");
const stack = @import("stack.zig");
const Lua = zlua.Lua;

pub const scope: Scope = .{
    .exports = &.{.{
        .name = "timeout",
        .callback = .withContext(timeout),
        .signature = .{ .function = .{
            .params = &.{
                .{ .name = "timeout_ms", .type = "integer" },
                .{ .name = "callback", .type = "fun()" },
                .{ .name = "resume", .type = "fun()", .optional = true },
            },
        } },
        .doc = "Runs a callback once per period of inactivity. " ++
            "Register the timeout during startup.",
    }},
};

const Timeout = struct {
    delay_ms: u32,
    callback: i32,
    on_resume: ?i32,

    fn earlierThan(_: void, a: Timeout, b: Timeout) bool {
        return a.delay_ms < b.delay_ms;
    }
};

pub const State = struct {
    timeouts: std.ArrayList(Timeout) = .empty,
    last_activity_ms: i64 = 0,
    fired: usize = 0,

    pub fn start(self: *State, now_ms: i64) void {
        std.mem.sort(Timeout, self.timeouts.items, {}, Timeout.earlierThan);
        self.last_activity_ms = now_ms;
    }

    pub fn nextDeadline(self: *const State) ?i64 {
        if (self.fired == self.timeouts.items.len) return null;
        return self.last_activity_ms + self.timeouts.items[self.fired].delay_ms;
    }

    pub fn isDue(self: *const State, now_ms: i64) bool {
        const deadline = self.nextDeadline() orelse return false;
        return now_ms >= deadline;
    }

    pub fn dispatch(context: *Context, animation: *Animation, now_ms: i64) void {
        const state = &context.idle;
        while (state.isDue(now_ms)) {
            const entry = state.timeouts.items[state.fired];
            state.fired += 1;
            call(context, animation, entry.callback);
        }
    }

    pub fn onKey(context: *Context, animation: *Animation) void {
        if (context.idle.timeouts.items.len == 0) return;
        reset(context, animation, time.nowMs(context.io));
    }

    pub fn reset(context: *Context, animation: *Animation, now_ms: i64) void {
        const state = &context.idle;
        state.last_activity_ms = now_ms;
        while (state.fired > 0) {
            state.fired -= 1;
            if (state.timeouts.items[state.fired].on_resume) |on_resume| {
                call(context, animation, on_resume);
            }
        }
    }

    fn call(context: *Context, animation: *Animation, callback: i32) void {
        context.ui.requestRedraw();
        const lua = context.lua;
        _ = lua.getIndexRaw(zlua.registry_index, callback);
        _ = context.callEvent(.{ .animation = animation }, "idle");
    }
};

fn timeout(lua: *Lua, context: *Context) i32 {
    const startup = context.requireStartup(lua, "tily.idle.timeout");
    const delay_ms = stack.readDuration(lua, 1, "idle timeout");
    if (lua.typeOf(2) != .function)
        lua.raiseErrorStr("expected an idle callback", .{});
    if (!lua.isNoneOrNil(3) and lua.typeOf(3) != .function)
        lua.raiseErrorStr("expected a resume callback", .{});

    const state = &context.idle;
    state.timeouts.ensureUnusedCapacity(startup.allocator, 1) catch
        lua.raiseErrorStr("unable to allocate idle timeout", .{});
    state.timeouts.appendAssumeCapacity(.{
        .delay_ms = delay_ms,
        .callback = stack.refValue(lua, 2),
        .on_resume = if (lua.isNoneOrNil(3)) null else stack.refValue(lua, 3),
    });
    return 0;
}
