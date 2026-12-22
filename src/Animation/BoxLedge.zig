const Terminal = @import("../terminal.zig");
const Rect = Terminal.Rect;
const BoxLedge = @This();

left: u31,
width: u31,
row: u31,
below: u31,

pub fn fromWindow(screen: Rect, box: Rect) ?BoxLedge {
    if (box.isEmpty() or box.y <= screen.y) return null;
    const y = box.y - screen.y;
    return .{
        .left = box.x - screen.x,
        .width = box.width,
        .row = y - 1,
        .below = y + box.height,
    };
}

pub fn contains(self: BoxLedge, x: u31) bool {
    return x >= self.left and x - self.left < self.width;
}
