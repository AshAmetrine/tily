const std = @import("std");
const tb = @import("termbox2");
const Layer = @import("../Layer.zig");
const zlua = @import("zlua");
const LoginBox = @import("../LoginBox.zig");
const Terminal = @import("../terminal.zig");
const Rect = Terminal.Rect;
const Context = @import("Context.zig");
const Scope = @import("Scope.zig");
const stack = @import("stack.zig");
const prompt = @import("ui/prompt.zig");
const builtin_box = @import("ui/builtin_box.zig");
pub const canvas = @import("ui/canvas.zig");
const Lua = zlua.Lua;
const log = std.log.scoped(.lua_ui);

pub const scope: Scope = .{
    .exports = &.{
        .{
            .name = "add",
            .callback = .withContext(add),
            .signature = .{ .function = .{
                .params = &.{
                    .{ .name = "component", .type = "tily.ui.Component" },
                    .{ .name = "opts", .type = "tily.ui.AddOptions", .optional = true },
                },
            } },
            .doc = "Appends a UI component. Set opts.layer to place its draw callback.",
        },
        .{
            .name = "set",
            .callback = .withContext(set),
            .signature = .{ .function = .{
                .params = &.{.{ .name = "components", .type = "tily.ui.Component[]" }},
            } },
            .doc = "Replaces the stock UI with an ordered list of components.",
        },
        .{
            .name = "focus",
            .callback = .withContext(focus),
            .signature = .{ .function = .{
                .params = &.{.{ .name = "id", .type = "Field" }},
            } },
            .doc = "Focuses a login field during startup or from a callback.",
        },
        .{
            .name = "hide",
            .callback = .withContext(hide),
            .signature = .{ .function = .{} },
            .doc = "Hides the greeter UI and suspends login input while animations continue.",
        },
        .{
            .name = "show",
            .callback = .withContext(show),
            .signature = .{ .function = .{} },
            .doc = "Shows the greeter UI.",
        },
    },
    .data_types = &.{
        .{ .type = LoginState },
        .{
            .type = Prompt,
            .doc = "``echo`` indicates whether PAM expects a visible response. " ++
                "Toggling the mask leaves it unchanged.",
        },
        .{ .type = LoginBox.Autologin },
        .{
            .type = Layout,
            .doc = "Set ``collision`` to ``true`` to enable collisions with animations.",
        },
        .{ .type = Rect },
        .{ .type = LoginBox.Field },
        .{ .type = canvas.Color },
    },
    .types = &.{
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
        .input = @import("ui/input.zig").scope,
        .navigation = navigation_scope,
        .builtin = @as(Scope, .{ .scopes = Scope.named(.{
            .login_box = builtin_box.scope,
            .key_hints = @import("ui/key_hints.zig").scope,
        }) }),
    }),
};

const navigation_scope: Scope = .{
    .exports = &.{ navigation(.left), navigation(.right), navigation(.up), navigation(.down) },
};

const Component = struct {
    reference: i32,
    layer: u8 = Layer.foreground,
    layout: ?canvas.ResolvedLayout = null,

    fn pushCallback(self: Component, lua: *Lua, name: [:0]const u8) zlua.LuaType {
        if (lua.getIndexRaw(zlua.registry_index, self.reference) != .table) {
            return .nil;
        }
        const kind = stack.getRawField(lua, -1, name);
        lua.remove(-2);
        return kind;
    }
};

pub const State = struct {
    const base_layers: Layer.Set = blk: {
        var layers: Layer.Set = .empty;
        layers.set(Layer.scene);
        layers.set(Layer.foreground);
        break :blk layers;
    };

    allocator: std.mem.Allocator,
    components: std.ArrayList(Component) = .empty,
    layers: Layer.Set = .empty,
    collisions: std.ArrayList(Rect) = .empty,
    stock: bool = true,
    fallback: bool = false,
    hidden: bool = false,
    dirty: bool = true,
    refresh_interval_ms: ?i64 = null,
    fields: LoginBox.Fields = .{},
    pending_focus: ?LoginBox.Field = null,
    stock_box: Rect = .{ .x = 0, .y = 0, .width = 0, .height = 0 },
    canvas_ref: ?i32 = null,

    pub fn deinit(self: *State) void {
        self.components.deinit(self.allocator);
        self.collisions.deinit(self.allocator);
    }

    pub fn showStock(self: *const State) bool {
        return self.stock or self.fallback;
    }

    pub fn nextRefresh(self: *const State, last_refresh_ms: i64, next_draw_ms: i64) ?i64 {
        if (self.hidden) return null;
        const interval = self.refresh_interval_ms orelse return null;
        return @max(last_refresh_ms + interval, next_draw_ms);
    }

    fn resetLayout(self: *State, view: canvas.View) !void {
        self.layers = .empty;
        self.fields = .{};
        self.collisions.clearRetainingCapacity();
        if (!self.showStock()) return;

        self.layers = base_layers;
        const bounds = self.stock_box;
        self.fields = view.stockFields(bounds);
        if (LoginBox.hasCollision(bounds)) {
            try self.collisions.append(self.allocator, bounds);
        }
    }

    fn clearComponents(self: *State, lua: *Lua) void {
        for (self.components.items) |component| lua.unref(zlua.registry_index, component.reference);
        self.components.clearRetainingCapacity();
    }

    fn disable(self: *State, lua: *Lua, callback: []const u8, index: usize, err: anyerror) void {
        const message = if (err == error.LuaRuntime)
            lua.toString(-1) catch @errorName(err)
        else
            @errorName(err);
        log.err("component {d} {s}: {s}; using stock layout", .{ index + 1, callback, message });
        self.clearComponents(lua);
        self.stock = true;
    }

    fn resolveFocus(self: *State, context: *Context, box: *LoginBox) void {
        const fields = self.fields.items();
        if (self.pending_focus) |id| {
            if (fields.len == 0) return;
            box.focus = if (self.fields.contains(id)) id else fields[0];
            self.pending_focus = null;
        } else {
            const id = box.focus orelse return;
            if (self.showStock() or self.fields.contains(id)) return;
            box.focus = if (fields.len != 0) fields[0] else null;
        }
        context.keymaps.pending = null;
    }

    pub fn rebuild(
        self: *State,
        lua: *Lua,
        context: *Context,
        screen: Rect,
        view: canvas.View,
        required: ?LoginBox.Field,
    ) !void {
        defer if (view.autologin == null) self.resolveFocus(context, view.box);
        self.dirty = false;
        self.refresh_interval_ms = null;
        const was_fallback = self.fallback;
        self.fallback = false;
        self.stock_box = view.box.layout(screen);
        try self.resetLayout(view);

        const layout_frame: canvas.LayoutFrame = .{ .screen = screen, .view = view };
        context.layout_frame = &layout_frame;
        defer context.layout_frame = null;

        for (self.components.items, 0..) |*component, index| {
            const top = lua.getTop();
            defer lua.setTop(top);
            component.layout = resolve(lua, component.*, layout_frame) catch |err| {
                self.disable(lua, "layout", index, err);
                context.callbackFailed();
                return self.resetLayout(view);
            };
            const layout = component.layout orelse continue;
            self.layers.setUnion(base_layers);
            self.layers.set(component.layer);
            if (layout.collision) {
                try self.collisions.append(self.allocator, layout.bounds);
            }
            if (view.autologin != null) continue;
            for (layout.fields.items()) |id| {
                if (view.box.fieldAvailable(id, view.username_locked)) self.fields.append(id);
            }
        }

        if (self.stock or view.autologin != null) return;
        const id = required orelse return;
        if (self.fields.contains(id)) return;

        self.fallback = true;
        if (!was_fallback) {
            log.warn("custom UI omitted {s}; using stock layout", .{@tagName(id)});
        }
        return self.resetLayout(view);
    }

    pub fn draw(
        self: *State,
        lua: *Lua,
        context: *Context,
        view: canvas.View,
        layer: u8,
    ) bool {
        if (self.hidden or self.fallback or !self.layers.isSet(layer)) return true;
        for (self.components.items, 0..) |*component, index| {
            const layout = if (component.layout) |*layout| layout else continue;
            for (std.enums.values(canvas.Pass)) |pass| {
                const pass_layer = switch (pass) {
                    .draw_scene => Layer.scene,
                    .draw_foreground => Layer.foreground,
                    .draw => component.layer,
                };
                if (layer != pass_layer) continue;

                const callback = @tagName(pass);
                const top = lua.getTop();
                defer lua.setTop(top);
                if (component.pushCallback(lua, callback) == .nil) continue;
                canvas.push(lua, context);
                pushLoginState(lua, view);
                stack.pushValue(lua, layout.bounds);

                const frame: canvas.Frame = .{
                    .terminal_color = context.terminal_color,
                    .layout = layout,
                    .pass = pass,
                    .view = view,
                };
                context.canvas = &frame;
                defer context.canvas = null;
                lua.protectedCall(.{ .args = 3 }) catch |err| {
                    self.disable(lua, callback, index, err);
                    self.dirty = true;
                    context.callbackFailed();
                    return false;
                };
            }
        }
        return true;
    }
};

fn hide(_: *Lua, context: *Context) i32 {
    context.ui.hidden = true;
    return 0;
}

fn show(_: *Lua, context: *Context) i32 {
    context.ui.hidden = false;
    return 0;
}

fn validateComponent(lua: *Lua, index: i32, position: c_int) void {
    if (lua.typeOf(index) != .table) {
        lua.raiseErrorStr("UI component %d must be a table", .{position});
    }
    if (stack.rawFieldType(lua, index, "layout") != .function) {
        lua.raiseErrorStr("UI component %d: layout must be a function", .{position});
    }
    for (std.enums.values(canvas.Pass)) |pass| {
        const name = @tagName(pass);
        switch (stack.rawFieldType(lua, index, name)) {
            .nil, .function => {},
            else => lua.raiseErrorStr("UI component %d: %s must be a function", .{
                position, name.ptr,
            }),
        }
    }
}

fn add(lua: *Lua, context: *Context) i32 {
    _ = context.requireStartup(lua, "tily.ui.add");
    validateComponent(lua, 1, 1);
    const layer = switch (lua.typeOf(2)) {
        .none, .nil => Layer.foreground,
        .table => blk: {
            _ = stack.getRawField(lua, 2, "layer");
            const layer = canvas.readLayer(lua, -1, Layer.foreground) catch
                lua.raiseErrorStr("tily.ui.add: layer must be an integer from 0 to 255", .{});
            lua.pop(1);
            break :blk layer;
        },
        else => lua.raiseErrorStr("tily.ui.add expects an options table", .{}),
    };
    const state = &context.ui;
    state.components.ensureUnusedCapacity(state.allocator, 1) catch
        lua.raiseErrorStr("tily.ui.add: out of memory", .{});
    state.components.appendAssumeCapacity(.{
        .reference = stack.refValue(lua, 1),
        .layer = layer,
    });
    return 0;
}

fn set(lua: *Lua, context: *Context) i32 {
    _ = context.requireStartup(lua, "tily.ui.set");
    const invalid_list = "tily.ui.set expects a list of components";
    if (lua.typeOf(1) != .table) lua.raiseErrorStr(invalid_list, .{});

    const count = lua.lenRaw(1);
    var seen: usize = 0;
    lua.pushNil();
    while (lua.next(1)) : (lua.pop(1)) {
        const index = stack.arrayIndex(u31, lua, -2, count) orelse
            lua.raiseErrorStr(invalid_list, .{});
        validateComponent(lua, -1, index);
        seen += 1;
    }
    if (seen != count) lua.raiseErrorStr(invalid_list, .{});

    const state = &context.ui;
    state.components.ensureTotalCapacity(state.allocator, count) catch
        lua.raiseErrorStr("tily.ui.set: out of memory", .{});
    state.clearComponents(lua);
    for (0..count) |i| {
        _ = lua.getIndexRaw(1, @intCast(i + 1));
        state.components.appendAssumeCapacity(.{ .reference = lua.ref(zlua.registry_index) });
    }
    state.stock = false;
    return 0;
}

fn focus(lua: *Lua, context: *Context) i32 {
    if (context.layout_frame != null or context.canvas != null)
        lua.raiseErrorStr("tily.ui.focus is unavailable during layout or drawing", .{});
    const id = canvas.fieldId(lua, 1) orelse lua.raiseErrorStr("unknown login field", .{});
    const ui = &context.ui;
    ui.pending_focus = id;
    if (context.login_box) |box| {
        if (!ui.dirty) ui.resolveFocus(context, box);
    }
    ui.dirty = true;
    return 0;
}

fn navigation(comptime direction: enum { up, down, left, right }) Scope.Export {
    const name = @tagName(direction);
    const Callback = struct {
        fn call(lua: *Lua, context: *Context) i32 {
            const box = context.focus_box orelse return 0;
            const key: tb.Event.Key = .{ .codepoint = @field(tb.Event.Key, name) };
            const previous = box.focus;
            const mode = context.keymaps.loginMode(box.focusedInput());
            _ = box.handle(context.ui.fields.items(), key) catch |err|
                lua.raiseErrorStr("tily.ui.navigation." ++ name ++ ": %s", .{@errorName(err).ptr});
            if (box.focus != previous) {
                if (box.focusedInput()) |input| input.keymap = mode;
            }
            return 0;
        }
    };
    return .{
        .name = name,
        .callback = .withContext(Callback.call),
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
    fields: []const LoginBox.Field = &.{},
};

fn resolve(
    lua: *Lua,
    component: Component,
    frame: canvas.LayoutFrame,
) !?canvas.ResolvedLayout {
    if (component.pushCallback(lua, "layout") == .nil) return error.ExpectedLayoutFunction;
    const screen = frame.screen;
    stack.pushValue(lua, screen);
    pushLoginState(lua, frame.view);
    try lua.protectedCall(.{ .args = 2, .results = 1 });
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

    var fields: LoginBox.Fields = .{};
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
    focus: ?LoginBox.Field,
    prompt: ?Prompt,
    autologin: ?LoginBox.Autologin,
};

fn pushLoginState(lua: *Lua, view: canvas.View) void {
    const box = view.box;
    stack.pushValue(lua, LoginState{
        .focus = box.focus,
        .prompt = if (box.prompt) |question| .{
            .label = question.label(),
            .echo = question.echo,
            .has_input = box.response.input.items.len != 0,
        } else null,
        .autologin = view.autologin,
    });
}
