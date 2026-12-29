const std = @import("std");
const zlua = @import("zlua");
const tb = @import("termbox2");
const SessionInfo = @import("zgsld").ipc.SessionInfo;
const Config = @import("../Config.zig");
const terminal = @import("../terminal.zig");
const Scope = @import("Scope.zig");
const stack = @import("stack.zig");
const Greeter = @import("../Greeter.zig");
const Lua = zlua.Lua;

pub const types: []const Scope.Type = &.{
    .{ .name = "Config", .definition = .{ .zig = Config } },
    .{ .name = "Session", .definition = .{ .zig = Config.Session } },
    .{
        .name = "ColorMode",
        .definition = .{ .alias = "\"8\"|\"256\"|\"truecolor\"|tily.TruecolorOptions" },
        .alias_type = Config.ColorMode,
    },
    .{ .name = "TruecolorOptions", .definition = .{ .fields = &.{
        .{ .name = "truecolor", .signature = "table<integer, string>" },
    } } },
};

pub const exports: []const Scope.Export = &.{
    .{
        .name = "setup",
        .callback = .withGreeter(apply),
        .signature = .{ .function = .{
            .params = &.{.{ .name = "config", .type = "tily.Config" }},
        } },
        .doc = "Configures Tily. Omitted fields use their default values.",
    },
    .{
        .name = "color_mode",
        .callback = .withGreeter(colorMode),
        .signature = .{ .function = .{
            .returns = &.{"\"8\"|\"256\"|\"truecolor\""},
        } },
        .doc = "Returns the configured colour mode.",
    },
};

fn colorMode(lua: *Lua, greeter: *Greeter) i32 {
    _ = lua.pushString(@tagName(greeter.terminal_color.mode));
    return 1;
}

fn apply(lua: *Lua, greeter: *Greeter) i32 {
    const startup = greeter.lua.requireStartup(lua, "tily.setup");
    const config = readValue(lua, startup.allocator, 1, "tily.setup", @as(Config, .{}));
    validateRate(lua, "tick_rate", config.animation.tick_rate);
    if (config.animation.max_fps) |fps| validateRate(lua, "max_fps", fps);
    validateSessions(lua, config.sessions);
    greeter.terminal_color = terminal.Color.init(&config.color_mode) catch
        lua.raiseErrorStr("tily.setup.color_mode: truecolor requires -Dtruecolor-support=true", .{});
    startup.config = config;
    return 0;
}

fn validateRate(lua: *Lua, comptime name: []const u8, rate: u16) void {
    if (rate == 0 or rate > std.time.ms_per_s) {
        lua.raiseErrorStr("tily.setup.animation." ++ name ++ " must be between 1 and 1000", .{});
    }
}

fn validateSessions(lua: *Lua, sessions: []const Config.Session) void {
    for (sessions, 0..) |session, i| {
        if (session.id.len == 0) {
            lua.raiseErrorStr("tily.setup.sessions: each session needs a nonempty id", .{});
        }
        SessionInfo.validateArgv(session.argv) catch
            lua.raiseErrorStr("tily.setup.sessions: invalid argv for '%s'", .{session.id.ptr});
        if (!std.unicode.utf8ValidateSlice(session.label orelse session.id)) {
            lua.raiseErrorStr("tily.setup.sessions: session labels must be valid UTF-8", .{});
        }
        for (sessions[0..i]) |other| {
            if (std.mem.eql(u8, session.id, other.id)) {
                lua.raiseErrorStr("tily.setup.sessions: duplicate id '%s'", .{session.id.ptr});
            }
        }
    }
}

pub fn readValue(
    lua: *Lua,
    allocator: std.mem.Allocator,
    index: i32,
    comptime path: []const u8,
    default: anytype,
) @TypeOf(default) {
    const T = @TypeOf(default);
    if (T == Config.ColorMode) return readColorMode(lua, index, path);
    if (T == []const u8 or T == [:0]const u8 or T == ?u21) {
        const string = readString(lua, index, path);
        if (std.mem.findScalar(u8, string, 0) != null) {
            lua.raiseErrorStr(path ++ " must not contain a zero byte", .{});
        }
        if (T == ?u21) {
            if (string.len == 0) return null;
            return singleCell(string) orelse
                lua.raiseErrorStr(path ++ " must be empty or one single-cell character", .{});
        }
        return allocator.dupeSentinel(u8, string, 0) catch
            lua.raiseErrorStr(path ++ ": out of memory", .{});
    }

    switch (@typeInfo(T)) {
        .pointer => |ptr| {
            if (ptr.size != .slice or ptr.sentinel_ptr != null) {
                @compileError("Unsupported Lua config field type: " ++ @typeName(T));
            }
            if (lua.typeOf(index) != .table) lua.raiseErrorStr(path ++ " must be an array", .{});
            const table = lua.absIndex(index);
            const len = lua.lenRaw(table);
            const items = allocator.alloc(ptr.child, len) catch
                lua.raiseErrorStr(path ++ ": out of memory", .{});
            const item_default = if (@typeInfo(ptr.child) == .@"struct")
                std.mem.zeroInit(ptr.child, .{})
            else
                std.mem.zeroes(ptr.child);

            var initialized: usize = 0;
            lua.pushNil();
            while (lua.next(table)) : (lua.pop(1)) {
                const key = stack.arrayIndex(u32, lua, -2, len) orelse
                    lua.raiseErrorStr(path ++ " must be a dense array", .{});
                items[key - 1] = readValue(lua, allocator, -1, path ++ "[]", item_default);
                initialized += 1;
            }
            if (initialized != len) lua.raiseErrorStr(path ++ " must be a dense array", .{});
            return items;
        },
        .optional => |optional| {
            const fallback = default orelse std.mem.zeroes(optional.child);
            return readValue(lua, allocator, index, path, fallback);
        },
        .@"struct" => |info| {
            if (lua.typeOf(index) != .table) lua.raiseErrorStr(path ++ " must be a table", .{});
            const table = lua.absIndex(index);
            var value = default;
            lua.pushNil();
            while (lua.next(table)) : (lua.pop(1)) {
                const key = readString(lua, -2, path ++ " option name");
                inline for (info.field_names) |name| {
                    if (std.mem.eql(u8, key, name)) {
                        const field = &@field(value, name);
                        field.* = readValue(lua, allocator, -1, path ++ "." ++ name, field.*);
                        break;
                    }
                } else lua.raiseErrorStr(path ++ ": unknown option '%s'", .{key.ptr});
            }
            return value;
        },
        .bool => {
            if (lua.typeOf(index) != .boolean) lua.raiseErrorStr(path ++ " must be a boolean", .{});
            return lua.toBoolean(index);
        },
        .int => return readInteger(T, lua, index, path),
        .@"enum" => return readEnum(T, lua, index, path),
        else => @compileError("Unsupported Lua config field type: " ++ @typeName(T)),
    }
}

fn singleCell(string: []const u8) ?u21 {
    const ch = terminal.decodeUtf8(string) orelse return null;
    if (ch.len != string.len or tb.wcwidth(ch.codepoint) != 1) return null;
    return ch.codepoint;
}

fn readColorMode(lua: *Lua, index: i32, comptime path: []const u8) Config.ColorMode {
    if (lua.typeOf(index) == .string) {
        const tag = readEnum(std.meta.Tag(Config.ColorMode), lua, index, path);
        return switch (tag) {
            .@"8" => .@"8",
            .@"256" => .@"256",
            .truecolor => .{ .truecolor = null },
        };
    }
    if (lua.typeOf(index) != .table) {
        lua.raiseErrorStr(path ++ " must be a mode string or a truecolor palette table", .{});
    }

    const table = lua.absIndex(index);
    lua.pushNil();
    if (!lua.next(table) or lua.typeOf(-2) != .string or
        !std.mem.eql(u8, lua.toString(-2) catch unreachable, "truecolor") or
        lua.typeOf(-1) != .table)
    {
        lua.raiseErrorStr(path ++ " must contain a truecolor palette", .{});
    }

    var colors: Config.ColorMap = @splat(null);
    const palette = lua.absIndex(-1);
    lua.pushNil();
    while (lua.next(palette)) : (lua.pop(1)) {
        const key = readInteger(u8, lua, -2, path ++ ".truecolor palette index");
        const rgb = readString(lua, -1, path ++ ".truecolor palette value");
        colors[key] = terminal.Color.parseRgb(rgb) catch
            lua.raiseErrorStr(path ++ ": expected a palette value of the form #RRGGBB", .{});
    }
    lua.pop(1);
    if (lua.next(table)) lua.raiseErrorStr(path ++ " accepts only the truecolor key", .{});
    return .{ .truecolor = colors };
}

fn readEnum(comptime T: type, lua: *Lua, index: i32, comptime path: []const u8) T {
    const name = readString(lua, index, path);
    return std.meta.stringToEnum(T, name) orelse
        lua.raiseErrorStr(path ++ ": invalid value '%s'", .{name.ptr});
}

fn readInteger(comptime T: type, lua: *Lua, index: i32, comptime path: []const u8) T {
    return stack.toInteger(T, lua, index) orelse
        lua.raiseErrorStr(path ++ " must be an integer in range", .{});
}

fn readString(lua: *Lua, index: i32, comptime path: []const u8) [:0]const u8 {
    if (lua.typeOf(index) != .string) lua.raiseErrorStr(path ++ " must be a string", .{});
    return lua.toString(index) catch unreachable;
}
