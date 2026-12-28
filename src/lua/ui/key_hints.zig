const std = @import("std");
const zlua = @import("zlua");
const Terminal = @import("../../terminal.zig");
const Context = @import("../Context.zig");
const Scope = @import("../Scope.zig");
const Keymap = @import("../keymap.zig");
const canvas = @import("canvas.zig");
const pushValue = @import("../stack.zig").pushValue;

const Lua = zlua.Lua;
const Rect = Terminal.Rect;
const name = "tily.ui.builtin.key_hints";

pub const scope: Scope = .{
    .exports = &.{
        .{
            .name = "layout",
            .callback = .withContext(layout),
            .signature = .{ .function = .{
                .params = canvas.layout_params,
                .returns = &.{"Layout?"},
            } },
            .doc = "Returns a single row at the top of the screen, or ``nil`` " ++
                "if no hints can be displayed.",
        },
        .{
            .name = "draw_foreground",
            .callback = .withContext(drawForeground),
            .signature = .{ .function = canvas.draw_signature },
            .doc = "Draws function keys and their descriptions, skipping hints that don't fit.",
        },
    },
};

fn hintRow(context: *const Context, screen: Rect) ?Rect {
    if (screen.height == 0) return null;
    if (context.ui.stock and context.ui.stock_box.y == screen.y) return null;
    return .{ .x = screen.x, .y = screen.y, .width = screen.width, .height = 1 };
}

pub fn drawStock(context: *const Context, screen: Rect) !void {
    const row = hintRow(context, screen) orelse return;
    _ = try drawHints(&context.keymaps, row, true);
}

fn layout(lua: *Lua, context: *Context) i32 {
    if (context.phase != .layout) lua.raiseErrorStr(name ++ ".layout needs a UI layout callback", .{});
    const frame = context.phase.layout;
    if (hintRow(context, frame.screen)) |row| {
        if (drawHints(&context.keymaps, row, false) catch unreachable) {
            pushValue(lua, .{ .bounds = row });
            return 1;
        }
    }
    lua.pushNil();
    return 1;
}

fn drawForeground(lua: *Lua, context: *Context) i32 {
    if (context.phase != .draw) lua.raiseErrorStr(name ++ ".draw_foreground needs a UI draw callback", .{});
    const frame = context.phase.draw;
    _ = drawHints(&context.keymaps, frame.layout.bounds, true) catch |err|
        lua.raiseErrorStr(name ++ ".draw_foreground: %s", .{@errorName(err).ptr});
    return 0;
}

fn drawHints(keymaps: *const Keymap.State, row: Rect, render: bool) !bool {
    if (row.height == 0) return false;

    var x: u31 = 0;
    for (std.enums.values(Keymap.Key)) |id| {
        const binding = keymaps.global.get(id) orelse continue;
        const desc = binding.desc orelse continue;
        const key = @tagName(id);
        const gap: u31 = if (x == 0) 0 else 2;
        const prefix = gap + @as(u31, @intCast(key.len)) + 1;
        if (prefix >= row.width - x) continue;
        const line = Terminal.clipLine(desc, row.width - x - prefix) catch continue;
        if (line.width == 0 or line.text.len != desc.len) continue;
        if (!render) return true;

        const attrs: Terminal.Attributes = .{};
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
