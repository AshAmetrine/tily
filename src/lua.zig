const std = @import("std");
const Lua = @import("zlua").Lua;
const log = std.log.scoped(.tily);
const setup = @import("lua/setup.zig");
pub const UiCanvas = @import("lua/ui.zig").canvas;
pub const Config = @import("Config.zig");
pub const Context = @import("lua/Context.zig");
pub const Scope = @import("lua/Scope.zig");

pub const root: Scope.Named = .{
    .name = "tily",
    .scope = .{
        .exports = &.{setup.binding},
        .types = setup.types,
        .scopes = Scope.named(.{
            .log = @import("lua/log.zig").scope,
            .animation = @import("lua/animation.zig").scope,
            .keymap = @import("lua/keymap.zig").scope,
            .login = @import("lua/login.zig").scope,
            .cmd = @import("lua/cmd.zig").scope,
            .ui = @import("lua/ui.zig").scope,
            .system = @import("lua/system.zig").scope,
            .idle = @import("lua/idle.zig").scope,
            .timer = @import("lua/timer.zig").scope,
        }),
    },
};

/// The configuration arena must outlive the Lua runtime.
pub fn runInitFile(
    context: *Context,
    arena: std.mem.Allocator,
    prefix: []const u8,
    path_override: ?[]const u8,
    validate: bool,
) !Config {
    const config_path = if (path_override) |path|
        try arena.dupeSentinel(u8, path, 0)
    else
        null;
    defer if (config_path) |p| arena.free(p);

    const lua = context.lua;
    try context.animations.registerBuiltins(lua, arena);
    var startup: Context.Startup = .{ .allocator = arena };
    context.phase = .{ .startup = &startup };
    defer context.phase = .inactive;

    const top = lua.getTop();
    defer lua.setTop(top);
    const path = config_path orelse "/etc/tily/init.lua";
    try setModulePath(lua, arena, prefix, path);
    lua.doFile(path) catch |err| load: {
        const message = lua.toString(-1) catch @errorName(err);
        if (err == error.LuaFile and config_path == null) {
            std.Io.Dir.accessAbsolute(context.io, path, .{}) catch |access_err| {
                if (access_err == error.FileNotFound) return .{};
            };
            if (!validate) {
                log.warn("{s}", .{message});
                break :load;
            }
        }
        log.err("{s}", .{message});
        return err;
    };
    return startup.config;
}

fn setModulePath(
    lua: *Lua,
    allocator: std.mem.Allocator,
    prefix: []const u8,
    config: []const u8,
) !void {
    const top = lua.getTop();
    defer lua.setTop(top);
    _ = lua.getGlobal("package");
    _ = lua.getField(-1, "path");
    const existing = try lua.toString(-1);
    const dir = std.Io.Dir.path.dirname(config) orelse ".";
    const path = try allocator.print(
        "{s}/lua/?.lua;{s}/lua/?/init.lua;{s}/share/tily/lua/?.lua;" ++
            "{s}/share/tily/lua/?/init.lua;{s}",
        .{ dir, dir, prefix, prefix, existing },
    );
    defer allocator.free(path);
    lua.pop(1);
    _ = lua.pushString(path);
    lua.setField(-2, "path");
}
