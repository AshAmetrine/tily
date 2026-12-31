const std = @import("std");
const time = @import("../time.zig");
const zlua = @import("zlua");
const Config = @import("../Config.zig");
const Phase = @import("../Lua.zig").Phase;
const Ui = @import("../Ui.zig");
const Fields = @import("../Login.zig").Fields;
const terminal = @import("../terminal.zig");
const Rect = terminal.Rect;
const Greeter = @import("../Greeter.zig");
const Scope = @import("Scope.zig");
const stack = @import("stack.zig");
const input = @import("ui/input.zig");
const prompt = @import("ui/prompt.zig");
pub const key_hints = @import("ui/key_hints.zig");
const builtin_box = @import("ui/builtin_box.zig");
pub const canvas = @import("ui/canvas.zig");
const Lua = zlua.Lua;

pub const scope: Scope = .{
    .exports = &.{
        .{
            .name = "add",
            .callback = .withGreeter(add),
            .signature = .{ .function = .{
                .params = &.{
                    .{ .name = "component", .type = "tily.ui.Component" },
                    .{ .name = "opts", .type = "tily.ui.AddOptions", .optional = true },
                },
            } },
            .doc = "Appends a component to the current interface. " ++
                "Use ``opts.layer`` to specify the drawing layer.",
        },
        .{
            .name = "get",
            .callback = .withGreeter(get),
            .signature = .{ .function = .{ .returns = &.{"tily.ui.Interface"} } },
            .doc = "Returns the current interface.",
        },
        .{
            .name = "set",
            .callback = .withGreeter(set),
            .signature = .{ .function = .{
                .params = &.{.{
                    .name = "interface",
                    .type = "tily.ui.Component[]|tily.ui.Interface|nil",
                }},
            } },
            .doc = "Replaces the current interface. " ++
                "Pass ``nil`` to restore the built-in interface.",
        },
        .{
            .name = "text_width",
            .callback = .{ .plain = textWidth },
            .signature = .{ .function = .{
                .params = &.{.{ .name = "text", .type = "string" }},
                .returns = &.{"integer"},
            } },
            .doc = "Returns the width of the text in columns.",
        },
        .{
            .name = "collisions",
            .callback = .withGreeter(collisions),
            .signature = .{ .function = .{ .returns = &.{"Rect[]"} } },
            .doc = "Returns the collision rectangles in layout order.",
        },
        .{
            .name = "refresh_layout",
            .callback = .withGreeter(refreshLayout),
            .signature = .{ .function = .{} },
            .doc = "Recalculates the layout before the next draw.",
        },
        .{
            .name = "focus",
            .callback = .withGreeter(focus),
            .signature = .{ .function = .{
                .params = &.{.{ .name = "id", .type = "Field" }},
            } },
            .doc = "Focuses a login field during startup or from a callback.",
        },
        .{
            .name = "hide",
            .callback = .withGreeter(hide),
            .signature = .{ .function = .{} },
            .doc = "Hides the greeter UI and suspends login input while animations continue.",
        },
        .{
            .name = "show",
            .callback = .withGreeter(show),
            .signature = .{ .function = .{} },
            .doc = "Shows the greeter UI.",
        },
    },
    .data_types = &.{
        .{ .type = LoginState },
        .{ .type = Config.UsernameMode },
        .{ .type = Fields.Username },
        .{
            .type = Prompt,
            .doc = "``echo`` indicates whether PAM expects a visible response. " ++
                "Toggling the mask leaves it unchanged.",
        },
        .{ .type = Ui.View.Autologin },
        .{
            .type = Layout,
            .doc = "Set ``collision`` to ``true`` to enable collisions with animations.",
        },
        .{ .type = Rect },
        .{ .type = Fields.Field },
        .{ .type = canvas.Color },
    },
    .types = &.{
        .{
            .name = "Interface",
            .doc = "An immutable collection of UI components.",
            .definition = .{ .fields = &.{} },
        },
        .{ .name = "Colors", .definition = .{ .fields = &.{
            .{ .name = "fg", .signature = "Color|integer|string", .optional = true },
            .{ .name = "bg", .signature = "Color|integer|string", .optional = true },
        } } },
        .{
            .name = "SnapshotAttributes",
            .doc = "Opaque cell attributes that can be passed back to the canvas.",
            .definition = .{ .alias = "userdata" },
        },
        .{
            .name = "BlitCell",
            .doc = "A palette entry with a single-cell glyph and optional colours.",
            .definition = .{ .fields = &.{
                .{ .name = "glyph", .signature = "string" },
                .{ .name = "fg", .signature = "Color|integer|string", .optional = true },
                .{ .name = "bg", .signature = "Color|integer|string", .optional = true },
            } },
        },
        .{
            .name = "SnapshotCell",
            .doc = "A cell captured from the screen, including its position and attributes.",
            .definition = .{ .fields = &.{
                .{ .name = "x", .signature = "integer" },
                .{ .name = "y", .signature = "integer" },
                .{ .name = "width", .signature = "integer" },
                .{ .name = "glyph", .signature = "string" },
                .{ .name = "attrs", .signature = "tily.ui.SnapshotAttributes" },
            } },
        },
        .{
            .name = "Snapshot",
            .doc = "A copy of the screen after the login prompt has been cleared.",
            .definition = .{ .fields = &.{
                .{ .name = "width", .signature = "integer" },
                .{ .name = "height", .signature = "integer" },
                .{
                    .name = "cells",
                    .signature = "tily.ui.SnapshotCell[]",
                    .doc = "The cells in the snapshot, excluding blank cells with default attributes.",
                },
            } },
        },
        .{ .name = "Draw", .definition = .{ .function_alias = canvas.draw_signature } },
        .{ .name = "AddOptions", .definition = .{ .fields = &.{
            .{
                .name = "layer",
                .signature = "integer",
                .doc = "The component's drawing layer.",
                .optional = true,
            },
        } } },
        .{ .name = "Component", .definition = .{ .fields = &.{
            .{
                .name = "layout",
                .signature = "fun(screen: Rect, state: LoginState): Layout?",
                .doc = "Returns the component's layout. Return ``nil`` to hide it.",
            },
            .{
                .name = "refresh_interval_ms",
                .signature = "integer",
                .doc = "Redraw interval in milliseconds while the component is visible.",
                .optional = true,
            },
            .{
                .name = "update",
                .signature = "fun(screen: Rect, elapsed_ms: integer)",
                .doc = "Called on each tick while the component is visible.",
                .optional = true,
            },
            .{
                .name = "draw",
                .signature = "tily.ui.Draw",
                .doc = "Draws the component on its configured layer.",
                .optional = true,
            },
            .{
                .name = @tagName(canvas.Pass.draw_scene),
                .signature = "tily.ui.Draw",
                .doc = "Draws the component on the scene layer.",
                .optional = true,
            },
            .{
                .name = @tagName(canvas.Pass.draw_foreground),
                .signature = "tily.ui.Draw",
                .doc = "Draws the component on the foreground layer.",
                .optional = true,
            },
        } } },
        .{ .name = "Canvas", .definition = .{ .methods = &canvas.methods } },
    },
    .scopes = Scope.named(.{
        .prompt = prompt.scope,
        .input = input.scope,
        .navigation = navigation_scope,
        .builtin = @as(Scope, .{ .scopes = Scope.named(.{
            .login_box = builtin_box.scope,
            .key_hints = key_hints.scope,
        }) }),
    }),
};

const navigation_scope: Scope = .{
    .exports = &.{ navigation(.left), navigation(.right), navigation(.up), navigation(.down) },
};

pub const Interface = struct {
    const metatable = "tily.ui.Interface";

    lua: *Lua,
    registry_ref: i32,
    items: []const Ui.Component,

    pub fn initBuiltin(lua: *Lua, defaults: []const Ui.Component) !Interface {
        try lua.newMetatable(metatable);
        lua.pushBoolean(false);
        lua.setField(-2, "__metatable");
        lua.pop(1);

        const items = begin(lua, defaults.len);
        @memcpy(items, defaults);
        return finish(lua, lua, items);
    }

    // Store callbacks with the interface so Lua can free unused interfaces.
    fn begin(lua: *Lua, count: usize) []Ui.Component {
        const items = lua.newUserdataSlice(Ui.Component, count);
        _ = lua.getMetatableRegistry(metatable);
        lua.setMetatable(-2);
        lua.newTable();
        return items;
    }

    fn finish(lua: *Lua, main: *Lua, items: []const Ui.Component) Interface {
        lua.setFnEnvironment(-2) catch unreachable;
        return .{ .lua = main, .registry_ref = lua.ref(zlua.registry_index), .items = items };
    }

    pub fn ref(self: Interface) Interface {
        _ = self.lua.getIndexRaw(zlua.registry_index, self.registry_ref);
        return .{
            .lua = self.lua,
            .registry_ref = self.lua.ref(zlua.registry_index),
            .items = self.items,
        };
    }

    pub fn unref(self: Interface) void {
        self.lua.unref(zlua.registry_index, self.registry_ref);
    }

    fn pushCallbacks(self: Interface, lua: *Lua) void {
        _ = lua.getIndexRaw(zlua.registry_index, self.registry_ref);
        lua.getFnEnvironment(-1);
        lua.remove(-2);
    }
};

pub const Component = struct {
    greeter: *Greeter,
    number: u32,
    callbacks: Callbacks = .{},

    const Callbacks = struct {
        layout: ?i32 = null,
        update: ?i32 = null,
        draw: ?i32 = null,
        draw_scene: ?i32 = null,
        draw_foreground: ?i32 = null,
    };

    fn pushCallback(self: Component, ref: i32) void {
        const lua = self.greeter.lua.state;
        self.greeter.ui.active.pushCallbacks(lua);
        _ = lua.getIndexRaw(-1, ref);
        lua.remove(-2);
    }

    pub fn resolve(self: Component, frame: canvas.LayoutFrame) !?canvas.ResolvedLayout {
        const lua = self.greeter.lua.state;
        const top = lua.getTop();
        defer lua.setTop(top);
        return resolveLayout(self, frame) catch |err|
            self.reportFailure("layout", err);
    }

    fn reportFailure(
        self: Component,
        callback: []const u8,
        err: anyerror,
    ) error{ComponentFailed} {
        const message = if (err == error.LuaRuntime)
            self.greeter.lua.state.toString(-1) catch @errorName(err)
        else
            @errorName(err);
        const args = .{ self.number, callback, message };
        if (self.greeter.lua.watch) |watch| {
            watch.reportError("component {d} {s}: {s}", args);
        } else {
            std.log.scoped(.lua_ui).err("component {d} {s}: {s}; using built-in layout", args);
        }
        self.greeter.callbackFailed();
        return error.ComponentFailed;
    }

    pub fn update(self: Component, screen: Rect, elapsed_ms: i64) !void {
        const ref = self.callbacks.update orelse return;
        const lua = self.greeter.lua.state;
        const top = lua.getTop();
        defer lua.setTop(top);

        self.pushCallback(ref);
        stack.pushValue(lua, screen);
        lua.pushNumber(@floatFromInt(elapsed_ms));
        self.greeter.lua.call(.update, .{ .args = 2 }) catch |err|
            return self.reportFailure("update", err);
    }

    pub fn draw(
        self: Component,
        pass: canvas.Pass,
        layout: *const canvas.ResolvedLayout,
        view: canvas.View,
    ) !void {
        const ref = switch (pass) {
            inline else => |p| @field(self.callbacks, @tagName(p)),
        } orelse return;
        const lua = self.greeter.lua.state;
        const top = lua.getTop();
        defer lua.setTop(top);

        self.pushCallback(ref);
        canvas.push(lua, self.greeter);
        pushLoginState(lua, view);
        stack.pushValue(lua, layout.bounds);
        const frame: canvas.Frame = .{
            .terminal_color = &self.greeter.terminal_color,
            .layout = layout,
            .pass = pass,
            .view = view,
        };
        self.greeter.lua.call(.{ .draw = &frame }, .{ .args = 3 }) catch |err|
            return self.reportFailure(@tagName(pass), err);
    }
};

fn hide(_: *Lua, greeter: *Greeter) i32 {
    greeter.setHidden(true);
    return 0;
}

fn show(_: *Lua, greeter: *Greeter) i32 {
    greeter.setHidden(false);
    return 0;
}

fn readComponent(
    lua: *Lua,
    greeter: *Greeter,
    index: i32,
    number: u32,
    callbacks: i32,
) Ui.Component {
    if (lua.typeOf(index) != .table) {
        lua.raiseErrorStr("UI component %d must be a table", .{number});
    }
    var item: Component = .{ .greeter = greeter, .number = number };
    inline for (comptime std.meta.fieldNames(Component.Callbacks)) |name| {
        const required = comptime std.mem.eql(u8, name, "layout");
        const kind = stack.getRawField(lua, index, name);
        if (kind == .function) {
            @field(item.callbacks, name) = lua.ref(callbacks);
        } else if (kind == .nil and !required) {
            lua.pop(1);
        } else {
            lua.raiseErrorStr("UI component %d: %s must be a function", .{ number, name.ptr });
        }
    }

    var component: Ui.Component = .{ .kind = .{ .script = item } };
    if (stack.getRawField(lua, index, "refresh_interval_ms") != .nil) {
        component.refresh_interval_ms = stack.readDuration(lua, -1, "refresh_interval_ms");
    }
    lua.pop(1);
    return component;
}

fn requireMutable(lua: *Lua, phase: Phase, comptime name: []const u8) void {
    switch (phase) {
        .layout, .draw, .update => lua.raiseErrorStr(
            name ++ " is unavailable during layout, update or drawing",
            .{},
        ),
        else => {},
    }
}

fn add(lua: *Lua, greeter: *Greeter) i32 {
    requireMutable(lua, greeter.lua.phase, "tily.ui.add");
    const layer = switch (lua.typeOf(2)) {
        .none, .nil => Ui.layers.foreground,
        .table => blk: {
            _ = stack.getRawField(lua, 2, "layer");
            const layer = canvas.readLayer(lua, -1, Ui.layers.foreground) catch
                lua.raiseErrorStr("tily.ui.add: layer must be an integer from 0 to 255", .{});
            lua.pop(1);
            break :blk layer;
        },
        else => lua.raiseErrorStr("tily.ui.add expects an options table", .{}),
    };
    const ui = &greeter.ui;
    const previous = ui.active;
    const items = Interface.begin(lua, previous.items.len + 1);
    const callbacks = lua.getTop();
    @memcpy(items[0..previous.items.len], previous.items);
    previous.pushCallbacks(lua);
    for (1..lua.lenRaw(-1) + 1) |i| {
        _ = lua.getIndexRaw(-1, @intCast(i));
        lua.setIndexRaw(callbacks, @intCast(i));
    }
    lua.pop(1);

    const number: u32 = @intCast(ui.scriptCount() + 1);
    var item = readComponent(lua, greeter, 1, number, callbacks);
    item.layer = layer;
    items[previous.items.len] = item;
    ui.set(Interface.finish(lua, greeter.lua.state, items), .append);
    return 0;
}

fn get(lua: *Lua, greeter: *Greeter) i32 {
    _ = lua.getIndexRaw(zlua.registry_index, greeter.ui.active.registry_ref);
    return 1;
}

fn set(lua: *Lua, greeter: *Greeter) i32 {
    requireMutable(lua, greeter.lua.phase, "tily.ui.set");
    const state = &greeter.ui;
    const invalid_list = "tily.ui.set expects a list of components";
    switch (lua.typeOf(1)) {
        .nil => {
            state.set(state.builtin.ref(), .replace);
            return 0;
        },
        .userdata => {
            const items = lua.checkUserdataSlice(Ui.Component, 1, Interface.metatable);
            state.set(.{
                .lua = greeter.lua.state,
                .registry_ref = stack.refValue(lua, 1),
                .items = items,
            }, .replace);
            return 0;
        },
        .table => {},
        else => lua.raiseErrorStr("tily.ui.set expects components, an interface or nil", .{}),
    }

    const count = lua.lenRaw(1);
    var seen: usize = 0;
    lua.pushNil();
    while (lua.next(1)) : (lua.pop(1)) {
        _ = stack.arrayIndex(u31, lua, -2, count) orelse
            lua.raiseErrorStr(invalid_list, .{});
        seen += 1;
    }
    if (seen != count) lua.raiseErrorStr(invalid_list, .{});

    const components = Interface.begin(lua, count);
    const callbacks = lua.getTop();
    for (components, 1..) |*component, i| {
        _ = lua.getIndexRaw(1, @intCast(i));
        component.* = readComponent(lua, greeter, -1, @intCast(i), callbacks);
        lua.pop(1);
    }
    state.set(Interface.finish(lua, greeter.lua.state, components), .replace);
    return 0;
}

fn textWidth(lua: *Lua) i32 {
    const width = terminal.textWidth(lua.checkString(1)) catch
        lua.raiseErrorStr("tily.ui.text_width: invalid UTF-8", .{});
    lua.pushInteger(@intCast(width));
    return 1;
}

fn collisions(lua: *Lua, greeter: *Greeter) i32 {
    stack.pushValue(lua, greeter.ui.collisions());
    return 1;
}

fn refreshLayout(lua: *Lua, greeter: *Greeter) i32 {
    if (greeter.lua.phase == .layout or greeter.lua.phase == .draw)
        lua.raiseErrorStr("tily.ui.refresh_layout is unavailable during layout or drawing", .{});
    // Defer layout changes until the next frame.
    greeter.ui.refreshAt(.layout, time.nowMs(greeter.io));
    return 0;
}

fn focus(lua: *Lua, greeter: *Greeter) i32 {
    if (greeter.lua.phase == .layout or greeter.lua.phase == .draw)
        lua.raiseErrorStr("tily.ui.focus is unavailable during layout or drawing", .{});
    const id = canvas.fieldId(lua, 1) orelse lua.raiseErrorStr("unknown login field", .{});
    greeter.ui.requestFocus(id, greeter.login, &greeter.keymaps);
    return 0;
}

fn navigation(comptime direction: Fields.Direction) Scope.Export {
    const name = @tagName(direction);
    const Callback = struct {
        fn call(lua: *Lua, greeter: *Greeter) i32 {
            const inputs = greeter.lua.focusedFields() orelse return 0;
            greeter.ui.prepareInput(
                greeter.login.?,
                &greeter.keymaps,
                greeter.lua.phase.event.animation.win,
            ) catch |err|
                lua.raiseErrorStr("tily.ui.navigation." ++ name ++ ": %s", .{@errorName(err).ptr});
            const mode = greeter.keymaps.loginMode(inputs);
            const before = inputs.inputState();
            greeter.ui.focusVisibleField(inputs);
            inputs.navigate(&greeter.ui.layout.fields, direction);
            if (inputs.focus != before.focus) inputs.selectKeymap(mode);
            if (inputs.inputChanged(before)) greeter.ui.invalidate(.layout);
            return 0;
        }
    };
    return .{
        .name = name,
        .callback = .withGreeter(Callback.call),
        .signature = .{ .function = .{} },
        .doc = switch (direction) {
            .left => "Moves the cursor left or selects the previous item.",
            .right => "Moves the cursor right or selects the next item.",
            .up => "Moves focus to the previous field.",
            .down => "Moves focus to the next field.",
        },
    };
}

const Layout = struct {
    bounds: Rect,
    collision: bool = false,
    fields: []const Fields.Field = &.{},
};

fn resolveLayout(item: Component, frame: canvas.LayoutFrame) !?canvas.ResolvedLayout {
    const lua = item.greeter.lua.state;
    item.pushCallback(item.callbacks.layout.?);
    const screen = frame.screen;
    stack.pushValue(lua, screen);
    pushLoginState(lua, frame.view);
    try item.greeter.lua.call(.{ .layout = &frame }, .{ .args = 2, .results = 1 });
    switch (lua.typeOf(-1)) {
        .nil => return null,
        .table => {},
        else => return error.ExpectedLayoutTable,
    }
    const layout = lua.absIndex(-1);
    if (stack.getRawField(lua, layout, "bounds") != .table) return error.ExpectedBounds;
    const bounds = lua.absIndex(-1);
    const x = @min(try coordField(lua, bounds, "x"), screen.width);
    const y = @min(try coordField(lua, bounds, "y"), screen.height);
    const width = @min(try coordField(lua, bounds, "width"), screen.width - x);
    const height = @min(try coordField(lua, bounds, "height"), screen.height - y);
    lua.pop(1);

    const collision = switch (stack.getRawField(lua, layout, "collision")) {
        .nil => false,
        .boolean => lua.toBoolean(-1),
        else => return error.InvalidCollision,
    };
    lua.pop(1);

    var fields: Fields.FieldList = .{};
    switch (stack.getRawField(lua, layout, "fields")) {
        .nil => {},
        .table => {
            const table = lua.absIndex(-1);
            const len = lua.lenRaw(table);
            for (0..len) |i| {
                _ = lua.getIndexRaw(table, @intCast(i + 1));
                fields.append(canvas.fieldId(lua, -1) orelse return error.UnknownField);
                lua.pop(1);
            }
        },
        else => return error.ExpectedFieldList,
    }

    const rect: Rect = .{ .x = screen.x + x, .y = screen.y + y, .width = width, .height = height };
    if (rect.isEmpty()) return null;
    return .{
        .bounds = rect,
        .fields = fields,
        .collision = collision,
    };
}

fn coordField(lua: *Lua, index: i32, name: [:0]const u8) !u31 {
    _ = stack.getRawField(lua, index, name);
    defer lua.pop(1);
    return stack.toInteger(u31, lua, -1) orelse error.InvalidCoordinate;
}

const Prompt = struct {
    label: []const u8,
    echo: bool,
    has_input: bool,
};

const LoginState = struct {
    focus: ?Fields.Field,
    username: Fields.Username,
    prompt: ?Prompt,
    autologin: ?Ui.View.Autologin,
};

fn pushLoginState(lua: *Lua, view: canvas.View) void {
    const inputs = view.fields;
    const state = inputs.inputState();
    stack.pushValue(lua, LoginState{
        .focus = state.focus,
        .username = state.username,
        .prompt = if (inputs.prompt) |question| .{
            .label = question.label(),
            .echo = question.echo,
            .has_input = state.has_response,
        } else null,
        .autologin = view.autologin,
    });
}
