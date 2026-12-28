const std = @import("std");
const zlua = @import("zlua");
const Lua = zlua.Lua;

pub fn refValue(lua: *Lua, index: i32) i32 {
    lua.pushValue(index);
    return lua.ref(zlua.registry_index);
}

pub fn getRawField(lua: *Lua, index: i32, name: [:0]const u8) zlua.LuaType {
    const table = lua.absIndex(index);
    _ = lua.pushString(name);
    return lua.getTableRaw(table);
}

pub fn rawFieldType(lua: *Lua, index: i32, name: [:0]const u8) zlua.LuaType {
    const kind = getRawField(lua, index, name);
    lua.pop(1);
    return kind;
}

pub fn boolField(lua: *Lua, index: i32, comptime name: [:0]const u8) bool {
    const kind = getRawField(lua, index, name);
    defer lua.pop(1);
    return switch (kind) {
        .nil => false,
        .boolean => lua.toBoolean(-1),
        else => lua.raiseErrorStr(name ++ " must be a boolean", .{}),
    };
}

pub fn toInteger(comptime T: type, lua: *Lua, index: i32) ?T {
    if (lua.typeOf(index) != .number) return null;
    const number = lua.toNumber(index) catch return null;
    if (number != @trunc(number)) return null;
    const min: zlua.Number = @floatFromInt(std.math.minInt(T));
    const limit: zlua.Number = @floatFromInt(std.math.maxInt(T) + 1);
    if (number < min or number >= limit) return null;
    return @intFromFloat(number);
}

pub fn readDuration(lua: *Lua, index: i32, comptime name: []const u8) u32 {
    const duration = toInteger(u32, lua, index) orelse 0;
    if (duration == 0) {
        lua.raiseErrorStr(name ++ " must be a positive integer in milliseconds", .{});
    }
    return duration;
}

pub fn arrayIndex(comptime T: type, lua: *Lua, index: i32, len: usize) ?T {
    const key = toInteger(T, lua, index) orelse return null;
    if (key < 1 or key > len) return null;
    return key;
}

pub fn pushValue(lua: *Lua, value: anytype) void {
    const T = @TypeOf(value);
    switch (@typeInfo(T)) {
        .int => lua.pushInteger(value),
        .bool => lua.pushBoolean(value),
        .@"enum" => _ = lua.pushString(@tagName(value)),
        .optional => if (value) |item| pushValue(lua, item) else lua.pushNil(),
        .pointer => |ptr| {
            if (ptr.size != .slice) @compileError("unsupported Lua value: " ++ @typeName(T));
            if (ptr.child == u8) {
                _ = lua.pushString(value);
                return;
            }

            lua.createTable(@intCast(value.len), 0);
            for (value, 1..) |item, i| {
                pushValue(lua, item);
                lua.setIndexRaw(-2, @intCast(i));
            }
        },
        .@"struct" => |info| {
            lua.createTable(0, @intCast(info.field_names.len));
            inline for (info.field_names) |name| {
                pushValue(lua, @field(value, name));
                lua.setField(-2, name);
            }
        },
        else => @compileError("unsupported Lua value: " ++ @typeName(T)),
    }
}
