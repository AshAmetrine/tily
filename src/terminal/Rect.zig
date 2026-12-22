const std = @import("std");
const tb = @import("termbox2");

const Terminal = @import("../terminal.zig");
const Attributes = Terminal.Attributes;

const Rect = @This();

x: u31,
y: u31,
width: u31,
height: u31,

pub fn isEmpty(self: Rect) bool {
    return self.width == 0 or self.height == 0;
}

pub const BorderChars = struct {
    horizontal: u21 = '\u{2500}',
    vertical: u21 = '\u{2502}',
    top_left: u21 = '\u{250C}',
    top_right: u21 = '\u{2510}',
    bottom_left: u21 = '\u{2514}',
    bottom_right: u21 = '\u{2518}',
};

pub const BorderOpts = struct {
    chars: BorderChars = .{},
    attrs: Attributes = .{},
};

pub fn drawBorder(self: Rect, opts: BorderOpts) !void {
    if (self.width < 2 or self.height < 2) return;

    const attrs = opts.attrs;
    const chars = opts.chars;
    const end_y = self.height - 1;
    const end_x = self.width - 1;

    for (1..end_x) |x| {
        try self.setCell(@intCast(x), 0, chars.horizontal, attrs);
        try self.setCell(@intCast(x), end_y, chars.horizontal, attrs);
    }

    for (1..end_y) |y| {
        try self.setCell(0, @intCast(y), chars.vertical, attrs);
        try self.setCell(end_x, @intCast(y), chars.vertical, attrs);
    }

    try self.setCell(0, 0, chars.top_left, attrs);
    try self.setCell(end_x, 0, chars.top_right, attrs);

    try self.setCell(0, end_y, chars.bottom_left, attrs);
    try self.setCell(end_x, end_y, chars.bottom_right, attrs);
}

pub fn child(self: Rect, win: Rect) !Rect {
    const right = @as(u32, win.x) + win.width;
    const bottom = @as(u32, win.y) + win.height;
    if (right > self.width or bottom > self.height) return error.OutOfBounds;
    return .{
        .x = std.math.add(u31, self.x, win.x) catch return error.OutOfBounds,
        .y = std.math.add(u31, self.y, win.y) catch return error.OutOfBounds,
        .height = win.height,
        .width = win.width,
    };
}

pub fn row(self: Rect, x: u31, y: u31) !Rect {
    if (x > self.width) return error.OutOfBounds;
    return self.child(.{ .x = x, .y = y, .width = self.width - x, .height = 1 });
}

pub fn inset(self: Rect, cells: u31) Rect {
    return self.insetBy(.{
        .top = cells,
        .bottom = cells,
        .left = cells,
        .right = cells,
    });
}

pub const InsetByOptions = struct {
    top: u31 = 0,
    bottom: u31 = 0,
    left: u31 = 0,
    right: u31 = 0,
};

pub fn insetBy(self: Rect, opts: InsetByOptions) Rect {
    const left = @min(opts.left, self.width);
    const top = @min(opts.top, self.height);

    return .{
        .x = self.x + left,
        .y = self.y + top,
        .width = (self.width - left) -| opts.right,
        .height = (self.height - top) -| opts.bottom,
    };
}

pub fn setCell(self: Rect, x: u31, y: u31, c: u21, a: Attributes) !void {
    if (x >= self.width or y >= self.height) return error.OutOfBounds;
    return tb.setCell(self.x + x, self.y + y, c, a);
}

pub fn setCursor(self: Rect, x: u31, y: u31) !void {
    if (x >= self.width or y >= self.height) return error.OutOfBounds;
    return tb.setCursor(self.x + x, self.y + y);
}

pub fn print(self: Rect, x: u31, y: u31, a: Attributes, comptime fmt: []const u8, args: anytype) !void {
    if (x >= self.width or y >= self.height) return error.OutOfBounds;

    var buf: [Terminal.print_buffer_size]u8 = undefined;
    const text = try std.mem.printSentinel(&buf, fmt, args, 0);
    const line = try Terminal.clipLine(text, self.width - x);
    buf[line.text.len] = 0;
    _ = try tb.print(self.x + x, self.y + y, a, buf[0..line.text.len :0]);
}

/// Writes a UTF-8 line. The caller ensures it fits in the remaining columns.
pub fn write(self: Rect, x: u31, y: u31, a: Attributes, text: []const u8) !void {
    if (x >= self.width or y >= self.height) return error.OutOfBounds;
    if (text.len >= Terminal.print_buffer_size) return error.NoSpaceLeft;

    var buf: [Terminal.print_buffer_size]u8 = undefined;
    @memcpy(buf[0..text.len], text);
    buf[text.len] = 0;
    _ = try tb.print(self.x + x, self.y + y, a, buf[0..text.len :0]);
}

pub fn fill(self: Rect, c: u21, a: Attributes) !void {
    for (0..self.height) |y| {
        for (0..self.width) |x| {
            try self.setCell(@intCast(x), @intCast(y), c, a);
        }
    }
}
