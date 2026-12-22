const std = @import("std");
const tb = @import("termbox2");
const Key = tb.Event.Key;
const Terminal = @import("terminal.zig");

const Input = @This();

input: std.ArrayList(u8) = .empty,
cursor: usize = 0,
offset: usize = 0,
keymap: ?usize = null,

pub fn handleKey(self: *Input, key: Key) ?u21 {
    if (key.matches(Key.backspace, .{})) {
        self.backspace();
    } else if (key.matches(Key.left, .{})) {
        self.left();
    } else if (key.matches(Key.right, .{})) {
        self.right();
    } else if (!key.mods.ctrl and !key.mods.alt) {
        return key.codepoint;
    }
    return null;
}

pub fn insert(self: *Input, allocator: std.mem.Allocator, c: u8) !void {
    if (!std.ascii.isPrint(c)) return;
    try self.input.insert(allocator, self.cursor, c);
    self.cursor += 1;
}

pub fn insertCodepointBounded(self: *Input, codepoint: u21) void {
    if (!Terminal.isPrintable(codepoint)) return;
    const len = std.unicode.utf8CodepointSequenceLength(codepoint) catch unreachable;
    const dest = self.input.addManyAtBounded(self.cursor, len) catch return;
    self.cursor += std.unicode.utf8Encode(codepoint, dest) catch unreachable;
}

pub fn backspace(self: *Input) void {
    self.erase(prevUtf8Boundary(self.input.items, self.cursor), self.cursor);
}

pub fn left(self: *Input) void {
    self.cursor = prevUtf8Boundary(self.input.items, self.cursor);
}

pub fn right(self: *Input) void {
    self.cursor = nextUtf8Boundary(self.input.items, self.cursor);
}

pub fn moveStart(self: *Input) void {
    self.cursor = 0;
}

pub fn moveEnd(self: *Input) void {
    self.cursor = self.input.items.len;
}

pub fn moveFirstNonblank(self: *Input) void {
    const text = self.input.items;
    self.cursor = std.mem.findNone(u8, text, " \t") orelse text.len;
}

pub fn deleteForward(self: *Input) void {
    self.erase(self.cursor, nextUtf8Boundary(self.input.items, self.cursor));
}

pub fn deleteToStart(self: *Input) void {
    self.erase(0, self.cursor);
}

pub fn deleteToEnd(self: *Input) void {
    self.erase(self.cursor, self.input.items.len);
}

fn erase(self: *Input, start: usize, end: usize) void {
    if (start == end) return;
    const len = end - start;
    self.input.replaceRangeAssumeCapacity(start, len, &.{});
    std.crypto.secureZero(u8, self.input.unusedCapacitySlice()[0..len]);
    self.cursor = start;
}

fn prevUtf8Boundary(text: []const u8, index: usize) usize {
    if (index == 0) return index;
    var start = index - 1;
    while (text[start] & 0xc0 == 0x80) start -= 1;
    return start;
}

fn nextUtf8Boundary(text: []const u8, index: usize) usize {
    if (index == text.len) return index;
    const len = std.unicode.utf8ByteSequenceLength(text[index]) catch unreachable;
    return index + len;
}

pub fn clear(self: *Input) void {
    self.clearText();
    self.keymap = null;
}

pub fn clearText(self: *Input) void {
    self.input.clearRetainingCapacity();
    std.crypto.secureZero(u8, self.input.allocatedSlice());
    self.cursor = 0;
    self.offset = 0;
}

const Encoding = enum { ascii, utf8 };

const View = struct {
    text: []const u8,
    cursor_x: u31,
};

fn cellWidth(codepoint: u21) u31 {
    return @intCast(@max(0, tb.wcwidth(codepoint)));
}

fn layout(self: *Input, width: u31, encoding: Encoding) View {
    if (width == 0) return .{ .text = &.{}, .cursor_x = 0 };
    const text = self.input.items;

    if (encoding == .ascii) {
        const before_cursor = width - 1;
        const min_offset = self.cursor -| before_cursor;
        const max_offset = @min(self.cursor, text.len -| before_cursor);
        self.offset = std.math.clamp(self.offset, min_offset, max_offset);
        return .{ .text = text[self.offset..], .cursor_x = @intCast(self.cursor - self.offset) };
    }

    var start = self.cursor;
    var cursor_x: u31 = 0;
    while (start != 0) {
        const prev = prevUtf8Boundary(text, start);
        const ch = Terminal.decodeUtf8(text[prev..start]) orelse unreachable;
        const cell_width = cellWidth(ch.codepoint);
        if (cell_width >= width - cursor_x) break;
        cursor_x += cell_width;
        start = prev;
    }

    return .{ .text = text[start..], .cursor_x = cursor_x };
}

pub fn draw(
    self: *Input,
    row: Terminal.Rect,
    attrs: Terminal.Attributes,
    encoding: Encoding,
    focused: bool,
) !void {
    const view = self.layout(row.width, encoding);
    var iter = std.unicode.Utf8View.initUnchecked(view.text).iterator();
    var x: u31 = 0;
    while (iter.nextCodepoint()) |ch| {
        const width = cellWidth(ch);
        if (width > row.width - x) break;
        if (width == 0) continue;
        try row.setCell(x, 0, ch, attrs);
        x += width;
    }
    if (focused) try row.setCursor(view.cursor_x, 0);
}

pub fn drawMasked(
    self: *const Input,
    row: Terminal.Rect,
    attrs: Terminal.Attributes,
    mask: u21,
    focused: bool,
) !void {
    const text = self.input.items;
    const before = std.unicode.utf8CountCodepoints(text[0..self.cursor]) catch unreachable;
    const after = std.unicode.utf8CountCodepoints(text[self.cursor..]) catch unreachable;
    const cursor_x = @min(before, row.width -| 1);
    const count = @min(row.width, cursor_x + after);
    for (0..count) |x| try row.setCell(@intCast(x), 0, mask, attrs);
    if (focused) try row.setCursor(cursor_x, 0);
}

pub fn deinit(self: *Input, allocator: std.mem.Allocator) void {
    self.input.deinit(allocator);
}
