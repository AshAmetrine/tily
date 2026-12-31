const std = @import("std");
const zlua = @import("zlua");
const Animation = @import("Animation.zig");
const Fields = @import("Login.zig").Fields;
const canvas = ui.canvas;
const log = std.log.scoped(.tily);
const lua_log = @import("Lua/log.zig");
const cmd = @import("Lua/cmd.zig");
const setup = @import("Lua/setup.zig");
const Config = @import("Config.zig");
const Greeter = @import("Greeter.zig");

const Lua = @This();
pub const Scope = @import("Lua/Scope.zig");
pub const Watcher = @import("Lua/Watcher.zig");
pub const animation = @import("Lua/animation.zig");
pub const idle = @import("Lua/idle.zig");
pub const keymap = @import("Lua/keymap.zig");
pub const login = @import("Lua/login.zig");
pub const system = @import("Lua/system.zig");
pub const timer = @import("Lua/timer.zig");
pub const ui = @import("Lua/ui.zig");

const Startup = struct {
    allocator: std.mem.Allocator,
    config: Config = .{},
};

const Event = struct {
    animation: *Animation,
    fields: ?*Fields = null,
};

pub const Phase = union(enum) {
    inactive,
    startup: *Startup,
    event: Event,
    layout: *const canvas.LayoutFrame,
    update,
    draw: *const canvas.Frame,
};

state: *zlua.Lua,
watch: ?*Watcher = null,
phase: Phase = .inactive,
canvas_ref: ?i32 = null,

pub fn init(allocator: std.mem.Allocator) !Lua {
    const lua = try zlua.Lua.init(allocator);
    lua.openBase();
    lua.openPackage();
    lua.openString();
    lua.openMath();
    lua.openBit();
    lua.openTable();

    return .{ .state = lua };
}

pub fn deinit(self: *Lua) void {
    self.state.deinit();
}

pub fn install(self: *Lua, greeter: *Greeter) void {
    root.scope.push(self.state, greeter);
    self.state.setGlobal(root.name);
}

pub fn pushRef(self: *Lua, ref: i32) void {
    _ = self.state.getIndexRaw(zlua.registry_index, ref);
}

pub fn call(self: *Lua, phase: Phase, args: zlua.Lua.ProtectedCallArgs) !void {
    // Several callbacks can be due before control returns to the event loop.
    if (self.hasPreviewError()) return error.CallbackFailed;
    const previous = self.phase;
    self.phase = phase;
    defer self.phase = previous;
    try self.state.protectedCall(args);
}

pub fn hasPreviewError(self: *const Lua) bool {
    const watch = self.watch orelse return false;
    return watch.message != null;
}

pub fn reportEventError(self: *Lua, comptime logger: type, name: []const u8, err: anyerror) void {
    const message = self.state.toString(-1) catch @errorName(err);
    if (self.watch) |watch| return watch.reportError("{s}: {s}", .{ name, message });
    logger.err("{s}: {s}", .{ name, message });
}

/// Consumes the callback on top of the stack. Returns false on a Lua error.
pub fn callEvent(self: *Lua, event: Event, name: []const u8) bool {
    const lua = self.state;
    const top = lua.getTop() - 1;
    defer lua.setTop(top);
    self.call(.{ .event = event }, .{}) catch |err| {
        self.reportEventError(log, name, err);
        return false;
    };
    return true;
}

pub fn focusedFields(self: *const Lua) ?*Fields {
    return if (self.phase == .event) self.phase.event.fields else null;
}

pub fn requireStartup(self: *const Lua, lua: *zlua.Lua, comptime name: []const u8) *Startup {
    if (self.phase == .startup) return self.phase.startup;
    lua.raiseErrorStr(name ++ " can only be called during startup", .{});
}

pub fn requireLayout(
    self: *const Lua,
    lua: *zlua.Lua,
    comptime name: []const u8,
) *const canvas.LayoutFrame {
    if (self.phase == .layout) return self.phase.layout;
    lua.raiseErrorStr(name ++ " needs a UI layout callback", .{});
}

pub fn requireDraw(
    self: *const Lua,
    lua: *zlua.Lua,
    comptime name: []const u8,
) *const canvas.Frame {
    if (self.phase == .draw) return self.phase.draw;
    lua.raiseErrorStr(name ++ " needs a UI draw callback", .{});
}

pub const root: Scope.Named = .{
    .name = "tily",
    .scope = .{
        .exports = setup.exports,
        .types = setup.types,
        .scopes = Scope.named(.{
            .log = lua_log.scope,
            .animation = animation.scope,
            .keymap = keymap.scope,
            .login = login.scope,
            .cmd = cmd.scope,
            .ui = ui.scope,
            .system = system.scope,
            .idle = idle.scope,
            .timer = timer.scope,
        }),
    },
};

pub fn runInitFile(
    self: *Lua,
    io: std.Io,
    arena: std.mem.Allocator,
    options: Greeter.Options,
) !Config {
    const lua = self.state;
    var startup: Startup = .{ .allocator = arena };
    self.phase = .{ .startup = &startup };
    defer self.phase = .inactive;

    const top = lua.getTop();
    defer lua.setTop(top);
    const path = if (options.path) |override|
        try arena.dupeSentinel(u8, override, 0)
    else
        "/etc/tily/init.lua";
    try setModulePath(lua, arena, options.prefix, path);
    self.watch = options.watch;
    if (self.watch) |watch| try watch.install(lua, path);
    lua.doFile(path) catch |err| {
        const message = lua.toString(-1) catch @errorName(err);
        if (err == error.LuaFile and options.path == null) {
            std.Io.Dir.accessAbsolute(io, path, .{}) catch |access_err| {
                if (access_err == error.FileNotFound) return .{};
            };
            if (!options.validate and self.watch == null) {
                log.warn("{s}", .{message});
                return startup.config;
            }
        }
        if (self.watch) |watch| {
            watch.reportError("{s}", .{message});
        } else {
            log.err("{s}", .{message});
        }
        return err;
    };
    return startup.config;
}

fn setModulePath(
    lua: *zlua.Lua,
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
