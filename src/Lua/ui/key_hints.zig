const std = @import("std");
const zlua = @import("zlua");
const terminal = @import("../../terminal.zig");
const Greeter = @import("../../Greeter.zig");
const Scope = @import("../Scope.zig");
const keymap = @import("../keymap.zig");
const canvas = @import("canvas.zig");
const pushValue = @import("../stack.zig").pushValue;

const Lua = zlua.Lua;
const Rect = terminal.Rect;
const name = "tily.ui.builtin.key_hints";

pub const scope: Scope = .{
    .exports = &.{
        .{
            .name = "layout",
            .callback = .withGreeter(layout),
            .signature = .{ .function = .{
                .params = canvas.layout_params,
                .returns = &.{"Layout?"},
            } },
            .doc = "Returns a single row at the top of the screen, or ``nil`` " ++
                "if no hints can be displayed.",
        },
        .{
            .name = "draw_foreground",
            .callback = .withGreeter(drawForeground),
            .signature = .{ .function = canvas.draw_signature },
            .doc = "Draws function keys and their descriptions, skipping hints that don't fit.",
        },
    },
};

pub fn hintRow(builtin: bool, frame: canvas.LayoutFrame) ?Rect {
    const screen = frame.screen;
    if (screen.height == 0) return null;
    if (builtin and frame.box.y == screen.y) return null;
    return .{ .x = screen.x, .y = screen.y, .width = screen.width, .height = 1 };
}

fn layout(lua: *Lua, greeter: *Greeter) i32 {
    const frame = greeter.lua.requireLayout(lua, name ++ ".layout");
    if (hintRow(greeter.ui.usesBuiltinInterface(), frame.*)) |row| {
        if (drawHints(&greeter.keymaps, row, false) catch unreachable) {
            pushValue(lua, .{ .bounds = row });
            return 1;
        }
    }
    lua.pushNil();
    return 1;
}

fn drawForeground(lua: *Lua, greeter: *Greeter) i32 {
    const frame = greeter.lua.requireDraw(lua, name ++ ".draw_foreground");
    _ = drawHints(&greeter.keymaps, frame.layout.bounds, true) catch |err|
        lua.raiseErrorStr(name ++ ".draw_foreground: %s", .{@errorName(err).ptr});
    return 0;
}

pub fn drawHints(keymaps: *const keymap.State, row: Rect, render: bool) !bool {
    if (row.height == 0) return false;

    var x: u31 = 0;
    for (std.enums.values(keymap.Key)) |id| {
        const binding = keymaps.global.get(id) orelse continue;
        const desc = binding.desc orelse continue;
        const key = @tagName(id);
        const gap: u31 = if (x == 0) 0 else 2;
        const prefix = gap + @as(u31, @intCast(key.len)) + 1;
        if (prefix >= row.width - x) continue;
        const line = terminal.clipLine(desc, row.width - x - prefix) catch continue;
        if (line.width == 0 or line.text.len != desc.len) continue;
        if (!render) return true;

        const attrs: terminal.Attributes = .{};
        if (gap != 0) try row.write(x, 0, attrs, "  ");
        x += gap;
        try row.write(x, 0, attrs, key);
        x += @intCast(key.len);
        try row.setCell(x, 0, ' ', attrs);
        x += 1;
        try row.write(x, 0, attrs, line.text);
        x += line.width;
    }
    return x != 0;
}
