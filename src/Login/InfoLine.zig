const std = @import("std");
const locale = @import("../locale.zig");
const ListCursor = @import("list_cursor.zig").ListCursor;
const terminal = @import("../terminal.zig");
const Rect = terminal.Rect;

const InfoLine = @This();

messages: ListCursor(Message) = .{},
// PAM messages form a removable suffix of the visible history.
pam: ?struct { first: usize, previous_index: usize } = null,

const Message = struct {
    err: bool,
    message: union(enum) {
        literal: []const u8,
        owned: []u8,
        msgid: [:0]const u8,
    },
};

pub fn append(self: *InfoLine, allocator: std.mem.Allocator, msg: Message) !void {
    try self.messages.append(allocator, msg);
    self.messages.idx = self.messages.list.items.len - 1;
}

pub fn deinit(self: *InfoLine, allocator: std.mem.Allocator) void {
    freeMessages(self.messages.list.items, allocator);
    self.messages.deinit(allocator);
}

pub fn beginPam(self: *InfoLine, allocator: std.mem.Allocator) void {
    self.clearPam(allocator);
    self.pam = .{
        .first = self.messages.list.items.len,
        .previous_index = self.messages.idx,
    };
}

pub fn clearPam(self: *InfoLine, allocator: std.mem.Allocator) void {
    const pam = self.pam orelse return;
    freeMessages(self.messages.list.items[pam.first..], allocator);
    self.messages.list.shrinkRetainingCapacity(pam.first);
    if (self.messages.idx >= pam.first) self.messages.idx = pam.previous_index;
    self.pam = null;
}

fn freeMessages(messages: []const Message, allocator: std.mem.Allocator) void {
    for (messages) |msg| {
        if (msg.message == .owned) allocator.free(msg.message.owned);
    }
}

pub fn selectLastError(self: *InfoLine) bool {
    const first = if (self.pam) |pam| pam.first else 0;
    var index = self.messages.list.items.len;
    while (index > first) {
        index -= 1;
        if (!self.messages.list.items[index].err) continue;
        self.messages.idx = index;
        return true;
    }
    return false;
}

pub fn isEmpty(self: InfoLine) bool {
    return self.messages.list.items.len == 0;
}

pub fn draw(
    self: InfoLine,
    win: Rect,
    attrs: terminal.Attributes,
    focused: bool,
    error_fg: terminal.Attributes.AttributeSet,
) !void {
    const msg = self.messages.current() orelse return;
    var text_attrs = attrs;
    if (msg.err) text_attrs.fg = error_fg;
    if (focused) text_attrs.fg = text_attrs.fg.addStyle(.bold);

    const text = switch (msg.message) {
        .literal, .owned => |value| value,
        .msgid => |value| locale.gettext(value),
    };
    try terminal.drawListLine(win, text, text_attrs, .{
        .alignment = .center,
        .show_prev = self.messages.hasPrev(),
        .show_next = self.messages.hasNext(),
    });
}
