const std = @import("std");
const zlua = @import("zlua");
const Animation = @import("../Animation.zig");
const Layer = @import("../Layer.zig");
const Terminal = @import("../terminal.zig");
const time = @import("../time.zig");
const Rect = Terminal.Rect;
const Scope = @import("Scope.zig");
const Context = @import("Context.zig");
const canvas = @import("ui/canvas.zig");
const stack = @import("stack.zig");

const Lua = zlua.Lua;
const log = std.log.scoped(.lua_animation);

pub const scope: Scope = .{
    .exports = &.{
        .{
            .name = "register",
            .callback = .withContext(register),
            .signature = .{ .function = .{
                .params = &.{
                    .{ .name = "name", .type = "string?" },
                    .{
                        .name = "definition",
                        .type = "tily.animation.Definition|tily.animation.Entry[]",
                    },
                },
                .returns = &.{"tily.animation.Handle"},
            } },
            .doc = "Registers an animation or combination. " ++
                "Pass ``nil`` as the name for an anonymous animation.",
        },
        .{
            .name = "select",
            .callback = .withContext(select),
            .signature = .{ .function = .{
                .params = &.{.{ .name = "anim", .type = "string|tily.animation.Handle|nil" }},
            } },
            .doc = "Selects an animation directly or by name. " ++
                "Pass ``nil`` to disable animations.",
        },
        .{
            .name = "get",
            .callback = .withContext(get),
            .signature = .{ .function = .{
                .returns = &.{"tily.animation.Handle?"},
            } },
            .doc = "Returns the selected animation, or ``nil`` if disabled.",
        },
        .{
            .name = "list",
            .callback = .withContext(list),
            .signature = .{ .function = .{ .returns = &.{"string[]"} } },
            .doc = "Returns the names of registered animations.",
        },
        .{
            .name = "pause",
            .callback = .withContext(pause),
            .signature = .{ .function = .{} },
            .doc = "Pauses updates for the selected animation or combination.",
        },
        .{
            .name = "resume",
            .callback = .withContext(resumeAnimation),
            .signature = .{ .function = .{} },
            .doc = "Resumes the paused animation or combination.",
        },
        .{
            .name = "is_paused",
            .callback = .withContext(isPaused),
            .signature = .{ .function = .{ .returns = &.{"boolean"} } },
            .doc = "Returns ``true`` if the selected animation or combination is paused.",
        },
        .{
            .name = "next",
            .callback = .withContext(cycle(.next)),
            .signature = .{ .function = .{} },
            .doc = "Cycles to the next animation.",
        },
        .{
            .name = "focus",
            .callback = .withContext(focus),
            .signature = .{ .function = .{
                .params = &.{
                    .{ .name = "anim", .type = "string|tily.animation.Handle|nil" },
                    .{ .name = "opts", .type = "{ exclusive?: boolean }", .optional = true },
                },
                .returns = &.{"boolean"},
            } },
            .doc = "Gives keyboard focus to an active animation or combination. " ++
                "Pass ``nil`` to release focus. Returns ``true`` on success.",
        },
        .{
            .name = "prev",
            .callback = .withContext(cycle(.prev)),
            .signature = .{ .function = .{} },
            .doc = "Cycles to the previous animation.",
        },
    },
    .types = &.{
        .{ .name = "Handle", .definition = .{ .fields = &.{
            .{
                .name = "name",
                .signature = "string?",
                .doc = "The registered name, or ``nil`` for an anonymous animation.",
            },
        } } },
        .{ .name = "Definition", .definition = .{ .fields = &.{
            .{
                .name = "draw",
                .signature = "fun(canvas: tily.ui.Canvas, screen: Rect)",
                .doc = "Draws the animation.",
            },
            .{
                .name = "update",
                .signature = "fun(screen: Rect, elapsed_ms: integer)",
                .optional = true,
                .doc = "Advances the animation.",
            },
            .{
                .name = "keymap",
                .signature = "string",
                .optional = true,
                .doc = "The keymap used while the animation has keyboard focus.",
            },
            .{
                .name = "draw_overlay",
                .signature = "fun(canvas: tily.ui.Canvas, screen: Rect)",
                .optional = true,
                .doc = "Draws the animation's overlay.",
            },
        } } },
        .{
            .name = "Placement",
            .doc = "Specifies which layers an animation draws on.",
            .definition = .{ .fields = &.{
                .{ .name = "name", .signature = "string" },
                .{
                    .name = "layer",
                    .signature = "integer",
                    .doc = "The animation's drawing layer.",
                    .optional = true,
                },
                .{
                    .name = "overlay_layer",
                    .signature = "integer",
                    .doc = "The animation's overlay layer.",
                    .optional = true,
                },
            } },
        },
        .{
            .name = "Entry",
            .doc = "An animation name, handle or placement.",
            .definition = .{ .alias = "string|tily.animation.Handle|tily.animation.Placement" },
        },
    },
};

const Member = struct {
    handle: *Handle,
    kind: union(enum) { native: Animation.Type, custom: Callbacks },
    layer: u8 = Layer.animation,
    overlay_layer: ?u8 = null,
};

const Definition = struct {
    keymap: ?usize = null,
    members: union(enum) { single: [1]Member, combination: []const Member },
};

pub const Handle = struct {
    const metatable = "tily.animation.Handle";

    name: ?[]const u8,
    reference: i32,
    definition: Definition,

    fn index(lua: *Lua) i32 {
        const handle = lua.checkUserdata(Handle, 1, metatable);
        if (lua.typeOf(2) != .string) return 0;
        const key = lua.toString(2) catch unreachable;
        if (!std.mem.eql(u8, key, "name")) return 0;
        stack.pushValue(lua, handle.name);
        return 1;
    }

    pub fn prepare(self: *const Handle, native: *Animation) !void {
        for (self.members()) |member| {
            if (member.kind == .native) try native.prepare(member.kind.native);
        }
    }

    fn members(self: *const Handle) []const Member {
        return switch (self.definition.members) {
            .single => |*single| single,
            .combination => |items| items,
        };
    }
};

const Direction = enum { next, prev };

const Callback = union(enum) {
    update: i64,
    draw,
    draw_overlay,
};

const Callbacks = struct {
    draw: i32,
    update: ?i32,
    draw_overlay: ?i32,
};

pub const Focus = struct {
    keymap: ?usize,
    exclusive: bool,
};

pub const State = struct {
    io: std.Io,
    names: std.array_hash_map.String(*Handle) = .empty,
    selected: ?*Handle = null,
    layers: Layer.Set = .empty,
    keyboard_focus: ?Focus = null,
    started_ms: i64 = 0,
    paused_at_ms: ?i64 = null,

    pub fn registerBuiltins(self: *State, lua: *Lua, arena: std.mem.Allocator) !void {
        try lua.newMetatable(Handle.metatable);
        lua.pushFunction(zlua.wrap(Handle.index));
        lua.setField(-2, "__index");
        lua.pushBoolean(false);
        lua.setField(-2, "__metatable");
        lua.pop(1);

        const modes = std.enums.values(Animation.Type);
        try self.names.ensureUnusedCapacity(arena, modes.len);
        for (modes) |mode| {
            const handle = lua.newUserdata(Handle);
            const member: Member = .{
                .handle = handle,
                .kind = .{ .native = mode },
                .overlay_layer = if (mode == .snow) Layer.overlay else null,
            };
            self.store(lua, handle, @tagName(mode), .{ .members = .{ .single = .{member} } });
            lua.pop(1);
        }
    }

    fn store(self: *State, lua: *Lua, handle: *Handle, name: ?[]const u8, def: Definition) void {
        _ = lua.getMetatableRegistry(Handle.metatable);
        lua.setMetatable(-2);
        handle.* = .{
            .name = name,
            .reference = stack.refValue(lua, -1),
            .definition = def,
        };
        if (name) |key| self.names.putAssumeCapacityNoClobber(key, handle);
    }

    fn lookup(self: *const State, lua: *Lua, index: i32) ?*Handle {
        return switch (lua.typeOf(index)) {
            .string => self.names.get(lua.toString(index) catch unreachable),
            .userdata => lua.checkUserdata(Handle, index, Handle.metatable),
            else => lua.raiseErrorStr("expected an animation name or handle", .{}),
        };
    }

    pub fn hasExclusiveFocus(self: *const State) bool {
        const current = self.keyboard_focus orelse return false;
        return current.exclusive;
    }

    pub fn isRunning(self: *const State) bool {
        return self.selected != null and self.paused_at_ms == null;
    }

    pub fn setPaused(self: *State, paused: bool) void {
        if (self.hasExclusiveFocus()) return;
        if (paused) {
            if (!self.isRunning()) return;
            self.paused_at_ms = time.nowMs(self.io);
            return;
        }
        const paused_at = self.paused_at_ms orelse return;
        self.started_ms += time.nowMs(self.io) - paused_at;
        self.paused_at_ms = null;
    }

    fn setSelection(self: *State, selection: ?*Handle) void {
        self.keyboard_focus = null;
        if (selection == self.selected) return;

        self.selected = selection;
        self.started_ms = time.nowMs(self.io);
        self.paused_at_ms = null;
        self.layers = .empty;
        const handle = selection orelse return;
        for (handle.members()) |member| {
            self.layers.set(member.layer);
            if (member.overlay_layer) |layer| self.layers.set(layer);
        }
    }

    pub fn activate(self: *State, native: *Animation, selection: ?*Handle) !void {
        if (selection) |handle| try handle.prepare(native);
        self.setSelection(selection);
    }

    fn cycle(self: *State, native: *Animation, direction: Direction) !void {
        const count = self.names.count();
        const name = if (self.selected) |handle| handle.name else null;
        const current = if (name) |key| self.names.getIndex(key) else null;
        const index = switch (direction) {
            .next => if (current) |i| (i + 1) % count else 0,
            .prev => if (current) |i| (i + count - 1) % count else count - 1,
        };
        try self.activate(native, self.names.values()[index]);
    }

    pub fn update(
        self: *State,
        lua: *Lua,
        context: *Context,
        native: *Animation,
        scene: Animation.Scene,
        now_ms: i64,
    ) !bool {
        const screen = native.win;
        const selected = self.selected orelse return true;
        const elapsed_ms = now_ms - self.started_ms;
        context.animation = native;
        defer context.animation = null;
        for (selected.members()) |member| {
            if (member.kind == .native) {
                try native.update(member.kind.native, scene);
                continue;
            }
            const method: Callback = .{ .update = elapsed_ms };
            if (!self.call(lua, context, member, method, screen)) return false;
            if (selected != self.selected or self.paused_at_ms != null) break;
        }
        return true;
    }

    pub fn draw(
        self: *State,
        lua: *Lua,
        context: *Context,
        native: *Animation,
        scene: Animation.Scene,
        layer: u8,
    ) !bool {
        if (!self.layers.isSet(layer)) return true;
        for (self.selected.?.members()) |member| {
            const base = member.layer == layer;
            const overlay = member.overlay_layer == layer;
            if (!base and !overlay) continue;
            if (member.kind == .native) {
                if (base) try native.draw(member.kind.native, scene, context.terminal_color);
                if (overlay) try native.drawSnowOverlay(scene);
                continue;
            }
            if (base and !self.call(lua, context, member, .draw, native.win)) return false;
            if (overlay and !self.call(lua, context, member, .draw_overlay, native.win)) {
                return false;
            }
        }
        return true;
    }

    fn call(
        self: *State,
        lua: *Lua,
        context: *Context,
        member: Member,
        method: Callback,
        screen: Rect,
    ) bool {
        const callbacks = member.kind.custom;
        const callback = switch (method) {
            .update => callbacks.update orelse return true,
            .draw => callbacks.draw,
            .draw_overlay => callbacks.draw_overlay orelse return true,
        };
        const top = lua.getTop();
        defer lua.setTop(top);
        _ = lua.getIndexRaw(zlua.registry_index, callback);
        const layout: canvas.ResolvedLayout = .{ .bounds = screen };
        const frame: canvas.Frame = .{
            .terminal_color = context.terminal_color,
            .layout = &layout,
        };
        switch (method) {
            .update => |elapsed_ms| {
                stack.pushValue(lua, screen);
                lua.pushNumber(@floatFromInt(elapsed_ms));
            },
            .draw, .draw_overlay => {
                canvas.push(lua, context);
                context.canvas = &frame;
                stack.pushValue(lua, screen);
            },
        }
        defer if (method != .update) {
            context.canvas = null;
        };
        lua.protectedCall(.{ .args = 2 }) catch |err| {
            const message = lua.toString(-1) catch @errorName(err);
            log.err("{s}.{s}: {s}; disabling animations", .{
                member.handle.name orelse "<anonymous>", @tagName(method), message,
            });
            context.callbackFailed();
            self.setSelection(null);
            return false;
        };
        return true;
    }
};

fn register(lua: *Lua, context: *Context) i32 {
    const startup = context.requireStartup(lua, "tily.animation.register");
    if (lua.getTop() != 2 or !lua.isTable(2)) {
        lua.raiseErrorStr("tily.animation.register expects a name or nil and a definition", .{});
    }
    const name = switch (lua.typeOf(1)) {
        .nil => null,
        .string => lua.toString(1) catch unreachable,
        else => lua.raiseErrorStr("expected an animation name or nil", .{}),
    };
    registerDefinition(lua, context, startup.allocator, name) catch |err| {
        const label = name orelse "<anonymous>";
        lua.raiseErrorStr("tily.animation.register %s: %s", .{ label.ptr, @errorName(err).ptr });
    };
    return 1;
}

fn registerDefinition(
    lua: *Lua,
    context: *Context,
    arena: std.mem.Allocator,
    name: ?[]const u8,
) !void {
    const state = &context.animations;
    const owned_name = if (name) |key| blk: {
        if (key.len == 0 or std.mem.findScalar(u8, key, 0) != null) return error.InvalidName;
        if (state.names.contains(key)) return error.DuplicateName;
        try state.names.ensureUnusedCapacity(arena, 1);
        break :blk try arena.dupe(u8, key);
    } else null;
    errdefer if (owned_name) |key| arena.free(key);

    const handle = lua.newUserdata(Handle);
    const definition = try readDefinition(lua, context, arena, handle);
    state.store(lua, handle, owned_name, definition);
}

fn readDefinition(
    lua: *Lua,
    context: *Context,
    arena: std.mem.Allocator,
    handle: *Handle,
) !Definition {
    const top = lua.getTop();
    defer lua.setTop(top);
    const draw_type = stack.rawFieldType(lua, 2, "draw");
    if (draw_type == .nil) {
        const count = lua.lenRaw(2);
        if (count == 0) return error.ExpectedDrawOrCombination;
        lua.pushNil();
        while (lua.next(2)) : (lua.pop(1)) {
            _ = stack.arrayIndex(u31, lua, -2, count) orelse return error.ExpectedCombinationList;
        }

        const items = try arena.alloc(Member, count);
        errdefer arena.free(items);
        for (items, 0..) |*item, index| {
            _ = lua.getIndexRaw(2, @intCast(index + 1));
            item.* = try readMember(lua, &context.animations, lua.absIndex(-1));
            lua.pop(1);
            for (items[0..index]) |previous| {
                if (previous.handle == item.handle) return error.DuplicateMember;
            }
        }
        return .{ .members = .{ .combination = items } };
    }

    if (lua.lenRaw(2) != 0 or draw_type != .function) return error.ExpectedDrawFunction;
    for ([_][:0]const u8{ "update", "draw_overlay" }) |field| {
        const field_type = stack.rawFieldType(lua, 2, field);
        if (field_type != .nil and field_type != .function) return error.ExpectedCallback;
    }
    const keymap_kind = stack.getRawField(lua, 2, "keymap");
    const mode = switch (keymap_kind) {
        .nil => null,
        .string => context.keymaps.getIndex(lua.toString(-1) catch unreachable) orelse
            return error.UnknownKeymap,
        else => return error.ExpectedKeymapName,
    };
    lua.pop(1);
    const callbacks: Callbacks = .{
        .draw = callbackRef(lua, "draw").?,
        .update = callbackRef(lua, "update"),
        .draw_overlay = callbackRef(lua, "draw_overlay"),
    };
    const member: Member = .{
        .handle = handle,
        .kind = .{ .custom = callbacks },
        .overlay_layer = if (callbacks.draw_overlay != null) Layer.overlay else null,
    };
    return .{ .keymap = mode, .members = .{ .single = .{member} } };
}

fn focus(lua: *Lua, context: *Context) i32 {
    if (context.layout_frame != null or context.canvas != null)
        lua.raiseErrorStr("tily.animation.focus is unavailable during layout or drawing", .{});

    if (lua.typeOf(1) == .nil) {
        context.setAnimationFocus(null);
        lua.pushBoolean(true);
        return 1;
    }
    const handle = context.animations.lookup(lua, 1);
    const exclusive = switch (lua.typeOf(2)) {
        .none, .nil => false,
        .table => stack.boolField(lua, 2, "exclusive"),
        else => lua.raiseErrorStr("expected animation focus options", .{}),
    };
    lua.pushBoolean(if (handle) |h| focusActive(context, h, exclusive) else false);
    return 1;
}

fn focusActive(context: *Context, handle: *Handle, exclusive: bool) bool {
    if (!context.allowsAnimationFocus() or context.hasExclusiveInput()) return false;

    const state = &context.animations;
    const selected = state.selected orelse return false;
    if (handle != selected) {
        for (selected.members()) |member| {
            if (member.handle == handle) break;
        } else return false;
    }

    const mode = handle.definition.keymap;
    if (!exclusive and mode == null) return false;
    if (exclusive) state.setPaused(false);
    context.setAnimationFocus(.{ .keymap = mode, .exclusive = exclusive });
    return true;
}

fn callbackRef(lua: *Lua, field: [:0]const u8) ?i32 {
    if (stack.getRawField(lua, 2, field) == .nil) {
        lua.pop(1);
        return null;
    }
    return lua.ref(zlua.registry_index);
}

fn readMember(lua: *Lua, state: *State, index: i32) !Member {
    const top = lua.getTop();
    defer lua.setTop(top);
    const kind = lua.typeOf(index);
    const handle = switch (kind) {
        .string, .userdata => state.lookup(lua, index),
        .table => blk: {
            if (stack.getRawField(lua, index, "name") != .string) return error.ExpectedMemberName;
            break :blk state.lookup(lua, -1);
        },
        else => return error.ExpectedMember,
    } orelse return error.UnknownMember;
    var member = switch (handle.definition.members) {
        .single => |single| single[0],
        .combination => return error.NestedCombination,
    };
    if (kind == .table) {
        _ = stack.getRawField(lua, index, "layer");
        member.layer = try canvas.readLayer(lua, -1, member.layer);
        if (stack.getRawField(lua, index, "overlay_layer") != .nil) {
            const default = member.overlay_layer orelse return error.AnimationHasNoOverlay;
            member.overlay_layer = try canvas.readLayer(lua, -1, default);
        }
    }
    return member;
}

fn select(lua: *Lua, context: *Context) i32 {
    const state = &context.animations;
    if (state.keyboard_focus != null) return 0;
    const handle = if (lua.typeOf(1) == .nil) null else state.lookup(lua, 1) orelse
        lua.raiseErrorStr("tily.animation.select: unknown animation '%s'", .{
            (lua.toString(1) catch unreachable).ptr,
        });
    if (context.startup != null) {
        state.setSelection(handle);
    } else if (context.animation) |animation| {
        state.activate(animation, handle) catch |err|
            lua.raiseErrorStr("tily.animation.select: %s", .{@errorName(err).ptr});
    } else {
        lua.raiseErrorStr("tily.animation.select is unavailable in this context", .{});
    }
    return 0;
}

fn get(lua: *Lua, context: *Context) i32 {
    const handle = context.animations.selected orelse {
        lua.pushNil();
        return 1;
    };
    _ = lua.getIndexRaw(zlua.registry_index, handle.reference);
    return 1;
}

fn list(lua: *Lua, context: *Context) i32 {
    stack.pushValue(lua, context.animations.names.keys());
    return 1;
}

fn pause(_: *Lua, context: *Context) i32 {
    context.animations.setPaused(true);
    return 0;
}

fn resumeAnimation(_: *Lua, context: *Context) i32 {
    context.animations.setPaused(false);
    return 0;
}

fn isPaused(lua: *Lua, context: *Context) i32 {
    lua.pushBoolean(context.animations.paused_at_ms != null);
    return 1;
}

fn cycle(comptime direction: Direction) fn (*Lua, *Context) i32 {
    return struct {
        fn call(lua: *Lua, context: *Context) i32 {
            if (context.animations.keyboard_focus != null) return 0;
            const name = "tily.animation." ++ @tagName(direction);
            const animation = context.animation orelse
                lua.raiseErrorStr(name ++ " is unavailable in this context", .{});
            context.animations.cycle(animation, direction) catch |err|
                lua.raiseErrorStr(name ++ ": %s", .{@errorName(err).ptr});
            return 0;
        }
    }.call;
}
