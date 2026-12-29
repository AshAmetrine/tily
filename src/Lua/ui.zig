const std = @import("std");
const time = @import("../time.zig");
const Layer = @import("../Layer.zig");
const zlua = @import("zlua");
const Phase = @import("../Lua.zig").Phase;
const Ui = @import("../Ui.zig");
const Fields = @import("../Login.zig").Fields;
const Terminal = @import("../terminal.zig");
const Rect = Terminal.Rect;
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
            .name = "set",
            .callback = .withGreeter(set),
            .signature = .{ .function = .{
                .params = &.{.{ .name = "components", .type = "tily.ui.Component[]|nil" }},
            } },
            .doc = "Replaces the current UI. Pass ``nil`` to restore the default UI.",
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
                .doc = "Advances the component on each tick while it is visible. " ++
                    "After adding an update callback to an inactive component, " ++
                    "call ``tily.ui.refresh_layout()``.",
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

pub const Component = struct {
    greeter: *Greeter,
    ref: i32,
    number: u32,

    pub fn clone(self: Component) Component {
        const lua = self.greeter.lua.state;
        _ = lua.getIndexRaw(zlua.registry_index, self.ref);
        var copy = self;
        copy.ref = lua.ref(zlua.registry_index);
        return copy;
    }

    pub fn deinit(self: Component) void {
        self.greeter.lua.state.unref(zlua.registry_index, self.ref);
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
        std.log.scoped(.lua_ui).err("component {d} {s}: {s}; using built-in layout", .{
            self.number, callback, message,
        });
        self.greeter.callbackFailed();
        return error.ComponentFailed;
    }

    pub fn hasUpdate(self: Component) bool {
        const lua = self.greeter.lua.state;
        _ = lua.getIndexRaw(zlua.registry_index, self.ref);
        defer lua.pop(1);
        return stack.rawFieldType(lua, -1, "update") != .nil;
    }

    pub fn update(self: Component, screen: Rect, elapsed_ms: i64) !bool {
        const lua = self.greeter.lua.state;
        const top = lua.getTop();
        defer lua.setTop(top);

        _ = lua.getIndexRaw(zlua.registry_index, self.ref);
        if (stack.getRawField(lua, -1, "update") == .nil) return false;
        stack.pushValue(lua, screen);
        lua.pushNumber(@floatFromInt(elapsed_ms));
        self.greeter.lua.call(.update, .{ .args = 2 }) catch |err|
            return self.reportFailure("update", err);
        // The callback can remove itself without requesting another layout.
        return stack.rawFieldType(lua, -1, "update") != .nil;
    }

    pub fn draw(
        self: Component,
        pass: canvas.Pass,
        layout: *const canvas.ResolvedLayout,
        view: canvas.View,
    ) !void {
        const callback = @tagName(pass);
        const lua = self.greeter.lua.state;
        const top = lua.getTop();
        defer lua.setTop(top);

        if (pushCallback(lua, self.ref, callback) == .nil) return;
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
            return self.reportFailure(callback, err);
    }
};

fn pushCallback(lua: *Lua, ref: i32, name: [:0]const u8) zlua.LuaType {
    if (lua.getIndexRaw(zlua.registry_index, ref) != .table) {
        return .nil;
    }
    const kind = stack.getRawField(lua, -1, name);
    lua.remove(-2);
    return kind;
}

fn hide(_: *Lua, greeter: *Greeter) i32 {
    greeter.setHidden(true);
    return 0;
}

fn show(_: *Lua, greeter: *Greeter) i32 {
    greeter.setHidden(false);
    return 0;
}

fn readRefreshInterval(lua: *Lua, index: i32) ?u32 {
    const kind = stack.getRawField(lua, index, "refresh_interval_ms");
    defer lua.pop(1);
    if (kind == .nil) return null;
    return stack.readDuration(lua, -1, "refresh_interval_ms");
}

fn validateComponent(lua: *Lua, index: i32, position: c_int) ?u32 {
    if (lua.typeOf(index) != .table) {
        lua.raiseErrorStr("UI component %d must be a table", .{position});
    }
    if (stack.rawFieldType(lua, index, "layout") != .function) {
        lua.raiseErrorStr("UI component %d: layout must be a function", .{position});
    }
    const optional = comptime [_][:0]const u8{"update"} ++ std.meta.fieldNames(canvas.Pass);
    for (optional) |name| {
        switch (stack.rawFieldType(lua, index, name)) {
            .nil, .function => {},
            else => lua.raiseErrorStr("UI component %d: %s must be a function", .{
                position, name.ptr,
            }),
        }
    }
    return readRefreshInterval(lua, index);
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
    const interval = validateComponent(lua, 1, 1);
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
    const item: Component = .{
        .greeter = greeter,
        .ref = stack.refValue(lua, 1),
        .number = @intCast(greeter.ui.scriptCount() + 1),
    };
    greeter.ui.append(.{
        .kind = .{ .script = item },
        .layer = layer,
        .refresh_interval_ms = interval,
    }) catch {
        item.deinit();
        lua.raiseErrorStr("tily.ui.add: out of memory", .{});
    };
    return 0;
}

fn set(lua: *Lua, greeter: *Greeter) i32 {
    requireMutable(lua, greeter.lua.phase, "tily.ui.set");
    const state = &greeter.ui;
    if (lua.typeOf(1) == .nil) {
        state.set(null);
        return 0;
    }
    const invalid_list = "tily.ui.set expects a list of components";
    if (lua.typeOf(1) != .table) lua.raiseErrorStr(invalid_list, .{});

    const count = lua.lenRaw(1);
    var seen: usize = 0;
    lua.pushNil();
    while (lua.next(1)) : (lua.pop(1)) {
        const index = stack.arrayIndex(u31, lua, -2, count) orelse
            lua.raiseErrorStr(invalid_list, .{});
        _ = validateComponent(lua, -1, index);
        seen += 1;
    }
    if (seen != count) lua.raiseErrorStr(invalid_list, .{});

    const components = state.allocator.alloc(Ui.Component, count) catch
        lua.raiseErrorStr("tily.ui.set: out of memory", .{});
    for (components, 1..) |*component, i| {
        _ = lua.getIndexRaw(1, @intCast(i));
        const interval = readRefreshInterval(lua, -1);
        const item: Component = .{
            .greeter = greeter,
            .ref = lua.ref(zlua.registry_index),
            .number = @intCast(i),
        };
        component.* = .{ .kind = .{ .script = item }, .refresh_interval_ms = interval };
    }
    state.set(components);
    return 0;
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
            const focus_before = inputs.focus;
            greeter.ui.focusVisibleField(inputs);
            inputs.navigate(&greeter.ui.layout.fields, direction);
            if (inputs.focus != focus_before) {
                inputs.selectKeymap(mode);
                greeter.ui.invalidate(.layout);
            }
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
    if (pushCallback(lua, item.ref, "layout") == .nil) return error.ExpectedLayoutFunction;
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
    prompt: ?Prompt,
    autologin: ?Ui.View.Autologin,
};

fn pushLoginState(lua: *Lua, view: canvas.View) void {
    const inputs = view.fields;
    stack.pushValue(lua, LoginState{
        .focus = inputs.focus,
        .prompt = if (inputs.prompt) |question| .{
            .label = question.label(),
            .echo = question.echo,
            .has_input = inputs.hasResponse(),
        } else null,
        .autologin = view.autologin,
    });
}
