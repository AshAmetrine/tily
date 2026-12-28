const zlua = @import("zlua");
const Greeter = @import("../Greeter.zig");
const Lua = zlua.Lua;

const Scope = @This();

pub const Export = struct {
    name: [:0]const u8,
    callback: Callback,
    signature: union(enum) {
        function: Function,
        callable: []const u8,
    },
    doc: ?[]const u8 = null,
    deprecated: ?[]const u8 = null,
};

pub const Function = struct {
    params: []const Param = &.{},
    returns: []const []const u8 = &.{},
    overloads: []const Function = &.{},

    pub const Param = struct {
        name: []const u8,
        type: []const u8,
        optional: bool = false,
    };
};

pub const Callback = union(enum) {
    plain: fn (*Lua) i32,
    contextual: fn (*Lua) i32,

    pub fn withGreeter(comptime handler: fn (*Lua, *Greeter) i32) Callback {
        const Wrapper = struct {
            fn call(lua: *Lua) i32 {
                const greeter = lua.toUserdata(Greeter, Lua.upvalueIndex(1)) catch unreachable;
                return handler(lua, greeter);
            }
        };
        return .{ .contextual = Wrapper.call };
    }
};

pub const Named = struct {
    name: [:0]const u8,
    scope: Scope,
};

pub const Type = struct {
    name: []const u8,
    definition: union(enum) {
        zig: type,
        alias: []const u8,
        function_alias: Function,
        fields: []const Field,
        methods: []const Export,
    },
    alias_type: ?type = null,
    doc: ?[]const u8 = null,

    pub const Field = struct {
        name: []const u8,
        signature: []const u8,
        optional: bool = false,
        doc: ?[]const u8 = null,
    };
};

pub const DataType = struct {
    type: type,
    doc: ?[]const u8 = null,
};

data_types: []const DataType = &.{},
types: []const Type = &.{},
exports: []const Export = &.{},
scopes: []const Named = &.{},

pub fn named(comptime definitions: anytype) []const Named {
    const names = @typeInfo(@TypeOf(definitions)).@"struct".field_names;
    const scopes = blk: {
        var entries: [names.len]Named = undefined;
        for (names, &entries) |name, *entry| {
            entry.* = .{ .name = name, .scope = @field(definitions, name) };
        }
        break :blk entries;
    };
    return &scopes;
}

pub fn push(comptime self: Scope, lua: *Lua, greeter: *Greeter) void {
    lua.createTable(0, @intCast(self.exports.len + self.scopes.len));
    inline for (self.exports) |binding| {
        switch (binding.callback) {
            .plain => |callback| lua.pushFunction(zlua.wrap(callback)),
            .contextual => |callback| {
                lua.pushLightUserdata(greeter);
                lua.pushClosure(zlua.wrap(callback), 1);
            },
        }
        lua.setField(-2, binding.name);
    }
    inline for (self.scopes) |child| {
        child.scope.push(lua, greeter);
        lua.setField(-2, child.name);
    }
}
