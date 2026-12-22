const std = @import("std");
const zlua = @import("zlua");
const Commands = @import("../Commands.zig");
const Context = @import("Context.zig");
const Scope = @import("Scope.zig");
const stack = @import("stack.zig");
const Lua = zlua.Lua;

pub const scope: Scope = .{
    .exports = &.{.{
        .name = "spawn",
        .callback = .withContext(spawn),
        .signature = .{ .function = .{
            .params = &.{.{ .name = "argv", .type = "string[]" }},
        } },
        .doc = "Launches a command without waiting for it to finish.",
    }},
};

fn spawn(lua: *Lua, context: *Context) i32 {
    const commands = context.commands orelse
        lua.raiseErrorStr("tily.cmd.spawn is unavailable outside the greeter", .{});
    if (context.startup == null and context.animation == null) {
        lua.raiseErrorStr("tily.cmd.spawn is unavailable in this context", .{});
    }
    spawnCommand(lua, commands) catch |err| switch (err) {
        error.InvalidArgv => lua.raiseErrorStr(
            "tily.cmd.spawn expects an array of strings with a nonempty executable name",
            .{},
        ),
        else => lua.raiseErrorStr("tily.cmd.spawn: %s", .{@errorName(err).ptr}),
    };
    return 0;
}

fn spawnCommand(lua: *Lua, commands: *Commands) !void {
    if (lua.typeOf(1) != .table) return error.InvalidArgv;
    const len = lua.lenRaw(1);
    if (len == 0) return error.InvalidArgv;

    const argv = try commands.allocator.alloc([]const u8, len);
    defer commands.allocator.free(argv);
    const top = lua.getTop();
    defer lua.setTop(top);

    var count: usize = 0;
    lua.pushNil();
    while (lua.next(1)) : (lua.pop(1)) {
        if (lua.typeOf(-1) != .string) return error.InvalidArgv;
        const index = stack.arrayIndex(usize, lua, -2, len) orelse return error.InvalidArgv;
        const arg = lua.toString(-1) catch unreachable;
        if (std.mem.findScalar(u8, arg, 0) != null) return error.InvalidArgv;
        argv[index - 1] = arg;
        count += 1;
    }
    if (count != argv.len or argv[0].len == 0) return error.InvalidArgv;
    try commands.spawn(argv);
}
