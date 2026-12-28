const std = @import("std");
const zlua = @import("zlua");
const tb = @import("termbox2");
const Context = @import("../Context.zig");
const Scope = @import("../Scope.zig");
const stack = @import("../stack.zig");
const LoginBox = @import("../../LoginBox.zig");
const Terminal = @import("../../terminal.zig");
const Rect = Terminal.Rect;
const Lua = zlua.Lua;
const snapshot_attributes = "tily.ui.SnapshotAttributes";

pub const View = struct {
    box: *LoginBox,
    username_locked: bool,
    notice: ?[]const u8,
    autologin: ?LoginBox.Autologin,

    pub fn stockFields(self: View, bounds: Rect) LoginBox.Fields {
        if (self.autologin != null) return .{};
        return self.box.stockFields(bounds, self.username_locked);
    }

    pub fn drawForeground(self: View, bounds: Rect, keymap_label: ?[]const u8) !void {
        try self.box.drawForeground(
            bounds,
            self.username_locked,
            self.notice,
            self.autologin,
            keymap_label,
        );
    }
};

pub const LayoutFrame = struct {
    screen: Rect,
    view: View,
};

pub const Pass = enum { draw_scene, draw_foreground, draw };

pub const ResolvedLayout = struct {
    bounds: Rect,
    fields: LoginBox.Fields = .{},
    collision: bool = false,
};

pub const Frame = struct {
    terminal_color: *Terminal.Color,
    layout: *const ResolvedLayout,
    pass: Pass = .draw,
    view: ?View = null,
};

const attrs_arg = "attrs?: tily.ui.Colors|tily.ui.SnapshotAttributes";

pub const layout_params: []const Scope.Function.Param = &.{
    .{ .name = "screen", .type = "Rect" },
    .{ .name = "state", .type = "LoginState" },
};

pub const draw_signature: Scope.Function = .{
    .params = &.{
        .{ .name = "ui", .type = "tily.ui.Canvas" },
        .{ .name = "state", .type = "LoginState" },
        .{ .name = "bounds", .type = "Rect" },
    },
};

pub const methods = [_]Scope.Export{
    method(
        "set_cell",
        setCell,
        "x: integer, y: integer, glyph: string, " ++ attrs_arg,
        "Draws a single character.",
    ),
    method(
        "text",
        text,
        "x: integer, y: integer, text: string, " ++ attrs_arg,
        "Draws a line of text.",
    ),
    method(
        "fill",
        fill,
        "glyph: string, " ++ attrs_arg,
        "Fills the canvas with a character.",
    ),
    method("border", border, attrs_arg, "Draws a border around the canvas."),
    method(
        "field",
        field,
        "id: Field, x: integer, y: integer, width: integer, " ++ attrs_arg,
        "Draws a login field declared in the component's layout.",
    ),
    method(
        "blit",
        blit,
        "x: integer, y: integer, width: integer, pixels: string, palette: tily.ui.BlitCell[]",
        "Draws a grid of cells using a palette.",
    ),
};

fn method(
    comptime name: [:0]const u8,
    comptime handler: anytype,
    comptime args: []const u8,
    comptime doc: []const u8,
) Scope.Export {
    const Callback = struct {
        fn call(lua: *Lua, context: *Context) i32 {
            if (context.phase != .draw) lua.raiseErrorStr("canvas is only available while drawing", .{});
            const frame = context.phase.draw;
            handler(lua, frame) catch |err| lua.raiseErrorStr("canvas: %s", .{@errorName(err).ptr});
            return 0;
        }
    };
    return .{
        .name = name,
        .callback = .withContext(Callback.call),
        .doc = doc,
        .signature = .{ .callable = "fun(self: tily.ui.Canvas, " ++ args ++ ")" },
    };
}

pub fn push(lua: *Lua, context: *Context) void {
    if (context.ui.canvas_ref) |ref| {
        _ = lua.getIndexRaw(zlua.registry_index, ref);
        return;
    }

    Scope.push(.{ .exports = &methods }, lua, context);
    context.ui.canvas_ref = stack.refValue(lua, -1);
}

pub fn fieldId(lua: *Lua, index: i32) ?LoginBox.Field {
    return std.meta.stringToEnum(LoginBox.Field, lua.toString(index) catch return null);
}

pub fn readLayer(lua: *Lua, index: i32, default: u8) !u8 {
    if (lua.isNoneOrNil(index)) return default;
    return stack.toInteger(u8, lua, index) orelse error.InvalidLayer;
}

fn xy(lua: *Lua, index: i32) u31 {
    return stack.toInteger(u31, lua, index) orelse
        lua.raiseErrorStr("canvas coordinate must be a nonnegative integer in range", .{});
}

fn glyph(lua: *Lua, index: i32) struct { ch: u21, cols: u31 } {
    const value = lua.checkString(index);
    const ch = Terminal.decodeUtf8(value) orelse
        lua.raiseErrorStr("canvas glyph must be a UTF-8 character", .{});
    const cols = tb.wcwidth(ch.codepoint);
    if (ch.len != value.len or cols < 1) {
        lua.raiseErrorStr("canvas glyph must be one printable character", .{});
    }
    return .{ .ch = ch.codepoint, .cols = @intCast(cols) };
}

fn singleColumnGlyph(lua: *Lua, index: i32) !u21 {
    const cell = glyph(lua, index);
    if (cell.cols != 1) return error.ExpectedSingleColumnGlyph;
    return cell.ch;
}

pub const Color = Terminal.Color.Color;

fn colors(lua: *Lua, index: i32, terminal_color: *Terminal.Color) Terminal.Attributes {
    switch (lua.typeOf(index)) {
        .none, .nil => return .{},
        .table => {},
        .userdata => return lua.checkUserdata(Terminal.Attributes, index, snapshot_attributes).*,
        else => lua.raiseErrorStr("canvas colors must be a table", .{}),
    }
    var attrs: Terminal.Attributes = .{};
    inline for (.{ "fg", "bg" }) |name| {
        switch (stack.getRawField(lua, index, name)) {
            .nil => {},
            .string => {
                const color = lua.toString(-1) catch unreachable;
                if (std.mem.startsWith(u8, color, "#")) {
                    const rgb = Terminal.Color.parseRgb(color) catch
                        lua.raiseErrorStr("canvas RGB color must be #RRGGBB", .{});
                    @field(attrs, name) = terminal_color.rgbColor(rgb);
                } else {
                    const value = std.meta.stringToEnum(Color, color) orelse
                        lua.raiseErrorStr("unknown canvas color", .{});
                    @field(attrs, name) = terminal_color.namedColor(value, .{});
                }
            },
            .number => {
                const color = stack.toInteger(u8, lua, -1) orelse
                    lua.raiseErrorStr("canvas color index must be an integer from 0 to 255", .{});
                @field(attrs, name) = terminal_color.indexedColor(color) catch
                    lua.raiseErrorStr("canvas indexed colors require 256 or truecolor mode", .{});
            },
            else => lua.raiseErrorStr("expected a color name, palette index, or #RRGGBB", .{}),
        }
        lua.pop(1);
    }
    return attrs;
}

pub fn snapshot(lua: *Lua, screen: Rect) i32 {
    if (screen.isEmpty()) {
        lua.pushNil();
        return 1;
    }
    if (lua.newMetatable(snapshot_attributes)) |_| {
        lua.pushBoolean(false);
        lua.setField(-2, "__metatable");
    } else |_| {}
    const metatable = lua.getTop();

    lua.createTable(0, 3);
    lua.pushInteger(screen.width);
    lua.setField(-2, "width");
    lua.pushInteger(screen.height);
    lua.setField(-2, "height");
    lua.createTable(0, 0);
    var index: i32 = 1;
    for (0..screen.height) |row| {
        var x: u31 = 0;
        while (x < screen.width) {
            const cell = tb.getCell(x, @intCast(row), .back) catch |err|
                lua.raiseErrorStr("snapshot: %s", .{@errorName(err).ptr});
            if ((cell.ch == 0 or cell.ch == ' ') and cell.fg == 0 and cell.bg == 0) {
                x += 1;
                continue;
            }

            const ch = std.math.cast(u21, if (cell.ch == 0) ' ' else cell.ch) orelse '?';
            const width: u31 = @intCast(@max(tb.wcwidth(ch), 1));
            if (width > screen.width - x) break;
            defer x += width;

            var bytes: [4]u8 = undefined;
            const len = std.unicode.utf8Encode(ch, &bytes) catch continue;
            lua.createTable(0, 5);
            lua.pushInteger(x);
            lua.setField(-2, "x");
            lua.pushInteger(@intCast(row));
            lua.setField(-2, "y");
            lua.pushInteger(width);
            lua.setField(-2, "width");
            _ = lua.pushString(bytes[0..len]);
            lua.setField(-2, "glyph");
            lua.newUserdata(Terminal.Attributes).* = .{
                .fg = .initRaw(cell.fg),
                .bg = .initRaw(cell.bg),
            };
            lua.pushValue(metatable);
            lua.setMetatable(-2);
            lua.setField(-2, "attrs");
            lua.setIndexRaw(-2, index);
            index += 1;
        }
    }
    lua.setField(-2, "cells");
    return 1;
}

fn setCell(lua: *Lua, frame: *const Frame) !void {
    const bounds = frame.layout.bounds;
    const x = xy(lua, 2);
    const y = xy(lua, 3);
    if (x >= bounds.width or y >= bounds.height) return;
    const cell = glyph(lua, 4);
    if (cell.cols <= bounds.width - x) {
        try bounds.setCell(x, y, cell.ch, colors(lua, 5, frame.terminal_color));
    }
}

fn blit(lua: *Lua, frame: *const Frame) !void {
    const bounds = frame.layout.bounds;
    const x = xy(lua, 2);
    const y = xy(lua, 3);
    const width = xy(lua, 4);
    if (lua.typeOf(5) != .string) return error.ExpectedBlitPixels;
    const pixels = lua.checkString(5);
    if (width == 0 or pixels.len % width != 0) return error.InvalidBlitDimensions;
    if (pixels.len == 0 or x >= bounds.width or y >= bounds.height) return;

    if (lua.typeOf(6) != .table) return error.ExpectedBlitPalette;
    const count = lua.lenRaw(6);
    if (count > 255) return error.BlitPaletteTooLarge;
    if (std.mem.max(u8, pixels) > count) return error.InvalidBlitPaletteIndex;
    const Cell = struct { ch: u21, attrs: Terminal.Attributes };
    var palette: [256]Cell = undefined;
    for (palette[1..][0..count], 1..) |*entry, index| {
        if (lua.getIndexRaw(6, @intCast(index)) != .table) return error.InvalidBlitPaletteEntry;
        _ = stack.getRawField(lua, -1, "glyph");
        const ch = try singleColumnGlyph(lua, -1);
        lua.pop(1);
        entry.* = .{ .ch = ch, .attrs = colors(lua, -1, frame.terminal_color) };
        lua.pop(1);
    }

    const columns = @min(width, bounds.width - x);
    const rows = @min(pixels.len / width, bounds.height - y);
    const origin_x = bounds.x + x;
    const origin_y = bounds.y + y;
    for (0..rows) |row| {
        const row_y: u31 = origin_y + @as(u31, @intCast(row));
        for (pixels[row * width ..][0..columns], 0..) |index, col| {
            // Zero leaves the cell from a lower layer in place.
            if (index == 0) continue;
            const cell = palette[index];
            try tb.setCell(origin_x + @as(u31, @intCast(col)), row_y, cell.ch, cell.attrs);
        }
    }
}

fn text(lua: *Lua, frame: *const Frame) !void {
    const bounds = frame.layout.bounds;
    const x = xy(lua, 2);
    const y = xy(lua, 3);
    if (x >= bounds.width or y >= bounds.height) return;
    const attrs = colors(lua, 5, frame.terminal_color);
    const value = lua.checkString(4);
    if (value.len >= Terminal.print_buffer_size) return error.NoSpaceLeft;
    const line = try Terminal.clipLine(value, bounds.width - x);
    try bounds.write(x, y, attrs, line.text);
}

fn fill(lua: *Lua, frame: *const Frame) !void {
    const ch = try singleColumnGlyph(lua, 2);
    try frame.layout.bounds.fill(ch, colors(lua, 3, frame.terminal_color));
}

fn border(lua: *Lua, frame: *const Frame) !void {
    try frame.layout.bounds.drawBorder(.{ .attrs = colors(lua, 2, frame.terminal_color) });
}

fn field(lua: *Lua, frame: *const Frame) !void {
    if (frame.pass == .draw_scene) return error.ExpectedForegroundPass;
    const id = fieldId(lua, 2) orelse return error.UnknownField;
    if (!frame.layout.fields.contains(id)) return error.UndeclaredField;
    const bounds = frame.layout.bounds;
    const x = xy(lua, 3);
    const y = xy(lua, 4);
    const width = @min(xy(lua, 5), bounds.width -| x);
    if (width == 0 or y >= bounds.height) return;
    const row: Rect = .{ .x = bounds.x + x, .y = bounds.y + y, .width = width, .height = 1 };
    const view = frame.view orelse return error.ExpectedUiComponent;
    const attrs = colors(lua, 6, frame.terminal_color);
    try view.box.drawField(id, row, attrs, view.username_locked, view.notice);
}
