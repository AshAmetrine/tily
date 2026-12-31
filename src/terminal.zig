const std = @import("std");
const tb = @import("termbox2");

pub const Rect = @import("terminal/Rect.zig");
pub const Color = @import("terminal/Color.zig");
pub const Attributes = tb.Attributes;

pub const print_buffer_size = 4096;

pub fn setOutputMode(mode: tb.OutputMode) !void {
    if (try tb.OutputMode.get() == mode) return;
    try tb.OutputMode.set(mode);
    // The same colour value can mean different colours in different modes.
    try tb.invalidate();
}

pub fn isControl(codepoint: u21) bool {
    return codepoint < ' ' or (codepoint >= 0x7f and codepoint <= 0x9f);
}

pub fn isPrintable(codepoint: u21) bool {
    return !isControl(codepoint) and
        std.unicode.utf8ValidCodepoint(codepoint) and
        tb.wcwidth(codepoint) >= 0;
}

/// Decodes the first codepoint, returning null for empty or invalid input.
pub fn decodeUtf8(text: []const u8) ?struct { codepoint: u21, len: u3 } {
    if (text.len == 0) return null;
    const len = std.unicode.utf8ByteSequenceLength(text[0]) catch return null;
    if (text.len < len) return null;
    const codepoint: u21 = switch (len) {
        1 => text[0],
        2 => std.unicode.utf8Decode2(text[0..2].*) catch return null,
        3 => std.unicode.utf8Decode3(text[0..3].*) catch return null,
        4 => std.unicode.utf8Decode4(text[0..4].*) catch return null,
        else => unreachable,
    };
    return .{ .codepoint = codepoint, .len = len };
}

fn codepointWidth(ch: u21) u2 {
    const width = tb.wcwidth(ch);
    return if (width < 0) 1 else @intCast(width);
}

pub fn textWidth(text: []const u8) !usize {
    const view = try std.unicode.Utf8View.init(text);
    var iter = view.iterator();
    var cols: usize = 0;
    while (iter.nextCodepoint()) |ch| {
        if (ch == '\n' or ch == 0) break;
        cols += codepointWidth(ch);
    }
    return cols;
}

const ClippedLine = struct {
    text: []const u8,
    width: u31,
};

pub fn clipLine(text: []const u8, columns: u31) !ClippedLine {
    if (columns == 0) return .{ .text = "", .width = 0 };
    const view = try std.unicode.Utf8View.init(text);
    var iter = view.iterator();
    var cols: u31 = 0;
    var end: usize = 0;
    while (iter.nextCodepoint()) |ch| {
        if (ch == '\n' or ch == 0 or iter.i >= print_buffer_size) break;
        const cell_width = codepointWidth(ch);
        if (cell_width > columns - cols) break;
        cols += cell_width;
        end = iter.i;
    }
    return .{ .text = text[0..end], .width = cols };
}

pub const ListLineOptions = struct {
    alignment: enum { left, center } = .left,
    show_prev: bool = false,
    show_next: bool = false,
};

pub fn drawListLine(
    win: Rect,
    message: []const u8,
    attrs: Attributes,
    opts: ListLineOptions,
) !void {
    if (win.isEmpty()) return;
    const show_prev = opts.show_prev;
    const show_next = opts.show_next and (win.width > 1 or !show_prev);
    if (show_prev) try win.setCell(0, 0, '←', attrs);
    if (show_next) try win.setCell(win.width - 1, 0, '→', attrs);

    const left_arrow: u31 = @intFromBool(show_prev);
    const right: u31 = @intFromBool(show_next);
    const gap: u31 = @intFromBool(opts.alignment == .left and show_prev and win.width > right + 2);
    const left = left_arrow + gap;
    const available = win.width - left - right;
    if (available == 0) return;

    const clipped = try clipLine(message, available);
    const width = clipped.width;
    const x = switch (opts.alignment) {
        .left => left,
        .center => std.math.clamp((win.width - width) / 2, left, win.width - right - width),
    };
    try win.write(x, 0, attrs, clipped.text);
}
