const std = @import("std");
const zlua = @import("zlua");
const time = @import("../time.zig");
const Animation = @import("../Animation.zig");
const Context = @import("Context.zig");
const Scope = @import("Scope.zig");
const stack = @import("stack.zig");
const Lua = zlua.Lua;
const log = std.log.scoped(.lua_idle);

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
    allocator: std.mem.Allocator,
    timeouts: std.ArrayList(Timeout) = .empty,
    last_activity_ms: i64 = 0,
    fired: usize = 0,

    pub fn deinit(self: *State) void {
        self.timeouts.deinit(self.allocator);
    }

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

    pub fn dispatch(lua: *Lua, context: *Context, animation: *Animation, now_ms: i64) void {
        const state = &context.idle;
        while (state.isDue(now_ms)) {
            const entry = state.timeouts.items[state.fired];
            state.fired += 1;
            call(lua, context, animation, entry.callback);
        }
    }

    pub fn onKey(lua: *Lua, context: *Context, animation: *Animation) void {
        if (context.idle.timeouts.items.len == 0) return;
        reset(lua, context, animation, time.nowMs(context.io));
    }

    pub fn reset(lua: *Lua, context: *Context, animation: *Animation, now_ms: i64) void {
        const state = &context.idle;
        state.last_activity_ms = now_ms;
        while (state.fired > 0) {
            state.fired -= 1;
            if (state.timeouts.items[state.fired].on_resume) |on_resume| {
                call(lua, context, animation, on_resume);
            }
        }
    }

    fn call(lua: *Lua, context: *Context, animation: *Animation, callback: i32) void {
        context.animation = animation;
        defer context.animation = null;
        context.ui.dirty = true;
        const top = lua.getTop();
        defer lua.setTop(top);
        _ = lua.getIndexRaw(zlua.registry_index, callback);
        lua.protectedCall(.{}) catch |err| {
            log.err("{s}", .{lua.toString(-1) catch @errorName(err)});
        };
    }
};

fn timeout(lua: *Lua, context: *Context) i32 {
    _ = context.requireStartup(lua, "tily.idle.timeout");
    const delay_ms = stack.readDuration(lua, 1, "idle timeout");
    if (lua.typeOf(2) != .function)
        lua.raiseErrorStr("expected an idle callback", .{});
    if (!lua.isNoneOrNil(3) and lua.typeOf(3) != .function)
        lua.raiseErrorStr("expected a resume callback", .{});

    const state = &context.idle;
    state.timeouts.ensureUnusedCapacity(state.allocator, 1) catch
        lua.raiseErrorStr("unable to allocate idle timeout", .{});
    state.timeouts.appendAssumeCapacity(.{
        .delay_ms = delay_ms,
        .callback = stack.refValue(lua, 2),
        .on_resume = if (lua.isNoneOrNil(3)) null else stack.refValue(lua, 3),
    });
    return 0;
}
