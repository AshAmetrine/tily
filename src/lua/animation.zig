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
const modes = std.enums.values(Animation.Type);

pub const scope: Scope = .{
    .exports = &.{
        .{
            .name = "register",
            .callback = .withContext(register),
            .signature = .{ .function = .{
                .params = &.{
                    .{ .name = "name", .type = "string" },
                    .{
                        .name = "definition",
                        .type = "tily.animation.Definition|tily.animation.Entry[]",
                    },
                    .{ .name = "opts", .type = "{ cycle?: boolean }", .optional = true },
                },
            } },
            .doc = "Registers a custom animation or combination.",
        },
        .{
            .name = "select",
            .callback = .withContext(select),
            .signature = .{ .function = .{
                .params = &.{.{ .name = "anim", .type = "string?" }},
            } },
            .doc = "Selects an animation. Pass ``nil`` to disable animations.",
        },
        .{
            .name = "get",
            .callback = .withContext(get),
            .signature = .{ .function = .{
                .returns = &.{"string?"},
            } },
            .doc = "Returns the selected animation or combination name, or ``nil`` if disabled.",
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
                    .{ .name = "name", .type = "string?" },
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
            .doc = "An animation name or a placement specifying its drawing layers.",
            .definition = .{ .alias = "string|tily.animation.Placement" },
        },
    },
};

const Member = struct {
    id: usize,
    layer: u8 = Layer.animation,
    overlay_layer: ?u8 = null,
};

const Members = union(enum) {
    single: [1]Member,
    combination: []const Member,

    fn items(self: *const Members) []const Member {
        return switch (self.*) {
            .single => |*single| single,
            .combination => |combination| combination,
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
    keymap: ?usize,
};

const Definition = struct {
    name: []const u8,
    cycle: bool,
    kind: union(enum) {
        custom: Callbacks,
        combination: []Member,
    },
};

pub const Focus = struct {
    keymap: ?usize,
    exclusive: bool,
};

pub const State = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    definitions: std.ArrayList(Definition) = .empty,
    selected: ?usize = null,
    layers: Layer.Set = .empty,
    keyboard_focus: ?Focus = null,
    started_ms: i64 = 0,
    paused_at_ms: ?i64 = null,

    pub fn deinit(self: *State) void {
        for (self.definitions.items) |definition| {
            self.allocator.free(definition.name);
            if (definition.kind == .combination) {
                self.allocator.free(definition.kind.combination);
            }
        }
        self.definitions.deinit(self.allocator);
    }

    fn find(self: *const State, name: []const u8) ?usize {
        if (std.meta.stringToEnum(Animation.Type, name)) |mode| return @backingInt(mode);
        for (self.definitions.items, modes.len..) |definition, id| {
            if (std.mem.eql(u8, definition.name, name)) return id;
        }
        return null;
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

    fn setSelection(self: *State, selection: ?usize) void {
        self.keyboard_focus = null;
        if (selection == self.selected) return;

        self.selected = selection;
        self.started_ms = time.nowMs(self.io);
        self.paused_at_ms = null;
        self.layers = .empty;
        const active = self.members(selection orelse return);
        for (active.items()) |member| {
            self.layers.set(member.layer);
            if (member.overlay_layer) |layer| self.layers.set(layer);
        }
    }

    fn members(self: *const State, id: usize) Members {
        const has_overlay = if (id < modes.len)
            modes[id] == .snow
        else switch (self.definitions.items[id - modes.len].kind) {
            .custom => |callbacks| callbacks.draw_overlay != null,
            .combination => |items| return .{ .combination = items },
        };
        return .{ .single = .{.{
            .id = id,
            .overlay_layer = if (has_overlay) Layer.overlay else null,
        }} };
    }

    pub fn prepare(self: *const State, native: *Animation, selection: ?usize) !void {
        const active = self.members(selection orelse return);
        for (active.items()) |member| {
            if (member.id < modes.len) try native.prepare(modes[member.id]);
        }
    }

    pub fn activate(self: *State, native: *Animation, selection: ?usize) !void {
        try self.prepare(native, selection);
        self.setSelection(selection);
    }

    fn cycle(self: *State, native: *Animation, direction: Direction) !void {
        const count = modes.len + self.definitions.items.len;
        var id = self.selected orelse if (direction == .next) count - 1 else 0;
        while (true) {
            id = switch (direction) {
                .next => (id + 1) % count,
                .prev => if (id == 0) count - 1 else id - 1,
            };
            if (id < modes.len or self.definitions.items[id - modes.len].cycle) break;
        }
        try self.activate(native, id);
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
        const active = self.members(selected);
        const elapsed_ms = now_ms - self.started_ms;
        context.animation = native;
        defer context.animation = null;
        for (active.items()) |member| {
            if (member.id < modes.len) {
                try native.update(modes[member.id], scene);
                continue;
            }
            const definition = &self.definitions.items[member.id - modes.len];
            const method: Callback = .{ .update = elapsed_ms };
            if (!self.call(lua, context, definition, method, screen)) return false;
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
        const active = self.members(self.selected.?);
        for (active.items()) |member| {
            const base = member.layer == layer;
            const overlay = member.overlay_layer == layer;
            if (!base and !overlay) continue;
            if (member.id < modes.len) {
                if (base) try native.draw(modes[member.id], scene, context.terminal_color);
                if (overlay) try native.drawSnowOverlay(scene);
                continue;
            }
            const definition = &self.definitions.items[member.id - modes.len];
            if (base and !self.call(lua, context, definition, .draw, native.win)) return false;
            if (overlay and !self.call(lua, context, definition, .draw_overlay, native.win)) {
                return false;
            }
        }
        return true;
    }

    fn call(
        self: *State,
        lua: *Lua,
        context: *Context,
        definition: *const Definition,
        method: Callback,
        screen: Rect,
    ) bool {
        const callbacks = definition.kind.custom;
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
                definition.name, @tagName(method), message,
            });
            context.callbackFailed();
            self.setSelection(null);
            return false;
        };
        return true;
    }
};

fn register(lua: *Lua, context: *Context) i32 {
    _ = context.requireStartup(lua, "tily.animation.register");
    if (lua.typeOf(1) != .string or lua.typeOf(2) != .table) {
        lua.raiseErrorStr("tily.animation.register expects a name and a definition table", .{});
    }
    const name = lua.toString(1) catch unreachable;
    registerDefinition(lua, context, name) catch |err|
        lua.raiseErrorStr("tily.animation.register %s: %s", .{ name.ptr, @errorName(err).ptr });
    return 0;
}

fn registerDefinition(lua: *Lua, context: *Context, name: []const u8) !void {
    const state = &context.animations;
    const top = lua.getTop();
    defer lua.setTop(top);
    if (name.len == 0 or std.mem.findScalar(u8, name, 0) != null) return error.InvalidName;
    if (state.find(name) != null) return error.DuplicateName;
    const cycle_enabled = switch (lua.typeOf(3)) {
        .none, .nil => true,
        .table => enabled: {
            const kind = stack.getRawField(lua, 3, "cycle");
            defer lua.pop(1);
            break :enabled switch (kind) {
                .nil => true,
                .boolean => lua.toBoolean(-1),
                else => return error.ExpectedCycleBoolean,
            };
        },
        else => return error.ExpectedOptionsTable,
    };
    const owned_name = try state.allocator.dupe(u8, name);
    errdefer state.allocator.free(owned_name);
    try state.definitions.ensureUnusedCapacity(state.allocator, 1);

    const draw_type = stack.rawFieldType(lua, 2, "draw");
    const kind: @FieldType(Definition, "kind") = if (draw_type == .nil) blk: {
        const count = lua.lenRaw(2);
        if (count == 0) return error.ExpectedDrawOrCombination;
        lua.pushNil();
        while (lua.next(2)) : (lua.pop(1)) {
            _ = stack.arrayIndex(u31, lua, -2, count) orelse return error.ExpectedCombinationList;
        }

        const items = try state.allocator.alloc(Member, count);
        errdefer state.allocator.free(items);
        for (items, 0..) |*item, index| {
            _ = lua.getIndexRaw(2, @intCast(index + 1));
            item.* = try readMember(lua, state, lua.absIndex(-1));
            lua.pop(1);
            for (items[0..index]) |previous| {
                if (previous.id == item.id) return error.DuplicateMember;
            }
        }
        break :blk .{ .combination = items };
    } else blk: {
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
        break :blk .{ .custom = .{
            .draw = callbackRef(lua, "draw").?,
            .update = callbackRef(lua, "update"),
            .draw_overlay = callbackRef(lua, "draw_overlay"),
            .keymap = mode,
        } };
    };
    state.definitions.appendAssumeCapacity(.{
        .name = owned_name,
        .cycle = cycle_enabled,
        .kind = kind,
    });
}

fn focus(lua: *Lua, context: *Context) i32 {
    if (context.layout_frame != null or context.canvas != null)
        lua.raiseErrorStr("tily.animation.focus is unavailable during layout or drawing", .{});

    if (lua.typeOf(1) == .nil) {
        context.setAnimationFocus(null);
        lua.pushBoolean(true);
        return 1;
    }
    if (lua.typeOf(1) != .string) lua.raiseErrorStr("expected an animation name or nil", .{});
    const name = lua.toString(1) catch unreachable;
    const exclusive = switch (lua.typeOf(2)) {
        .none, .nil => false,
        .table => stack.boolField(lua, 2, "exclusive"),
        else => lua.raiseErrorStr("expected animation focus options", .{}),
    };
    lua.pushBoolean(focusActive(context, name, exclusive));
    return 1;
}

fn focusActive(context: *Context, name: []const u8, exclusive: bool) bool {
    if (!context.allowsAnimationFocus() or context.hasExclusiveInput()) return false;

    const state = &context.animations;
    const id = state.find(name) orelse return false;
    const selected = state.selected orelse return false;
    if (id != selected) {
        const active = state.members(selected);
        for (active.items()) |member| {
            if (member.id == id) break;
        } else return false;
    }

    const mode = if (id < modes.len)
        null
    else switch (state.definitions.items[id - modes.len].kind) {
        .custom => |callbacks| callbacks.keymap,
        .combination => null,
    };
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
    const name = switch (kind) {
        .string => lua.toString(index) catch unreachable,
        .table => blk: {
            if (stack.getRawField(lua, index, "name") != .string) return error.ExpectedMemberName;
            break :blk lua.toString(-1) catch unreachable;
        },
        else => return error.ExpectedMember,
    };
    const id = state.find(name) orelse return error.UnknownMember;
    var member = switch (state.members(id)) {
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
    const id: ?usize = switch (lua.typeOf(1)) {
        .nil => null,
        .string => blk: {
            const name = lua.toString(1) catch unreachable;
            break :blk state.find(name) orelse
                lua.raiseErrorStr("tily.animation.select: unknown animation '%s'", .{name.ptr});
        },
        else => lua.raiseErrorStr("tily.animation.select expects an animation name or nil", .{}),
    };
    if (context.startup != null) {
        state.setSelection(id);
    } else if (context.animation) |animation| {
        state.activate(animation, id) catch |err|
            lua.raiseErrorStr("tily.animation.select: %s", .{@errorName(err).ptr});
    } else {
        lua.raiseErrorStr("tily.animation.select is unavailable in this context", .{});
    }
    return 0;
}

fn get(lua: *Lua, context: *Context) i32 {
    const state = &context.animations;
    const id = state.selected orelse {
        lua.pushNil();
        return 1;
    };
    const name = if (id < modes.len)
        @tagName(modes[id])
    else
        state.definitions.items[id - modes.len].name;
    _ = lua.pushString(name);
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
