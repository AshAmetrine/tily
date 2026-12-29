const Rect = @import("../terminal.zig").Rect;
const Surfaces = @This();

win: Rect,
collision: []const Rect,

// Index zero is the floor. Other indices follow the layout's collision order.
pub const Surface = struct {
    index: usize,
    left: u31,
    width: u31,
    row: u31,

    pub fn contains(self: Surface, x: u31) bool {
        return x >= self.left and x - self.left < self.width;
    }
};

pub fn floor(self: Surfaces) Surface {
    return .{ .index = 0, .left = 0, .width = self.win.width, .row = self.win.height - 1 };
}

pub fn get(self: Surfaces, index: usize) ?Surface {
    if (index == 0) return self.floor();
    if (index > self.collision.len) return null;
    const rect = self.collision[index - 1];
    if (rect.isEmpty() or rect.y <= self.win.y) return null;
    return .{
        .index = index,
        .left = rect.x - self.win.x,
        .width = rect.width,
        .row = rect.y - self.win.y - 1,
    };
}

pub fn below(self: Surfaces, x: u31, row: u31) Surface {
    var nearest = self.floor();
    for (1..self.collision.len + 1) |i| {
        const surface = self.get(i) orelse continue;
        if (surface.row >= row and surface.row < nearest.row and surface.contains(x)) {
            nearest = surface;
        }
    }
    return nearest;
}

/// Number of free cells above the surface, including its landing row.
pub fn room(self: Surfaces, surface: Surface, x: u31) u31 {
    const column = self.win.x + x;
    var top: u31 = 0;
    for (self.collision, 1..) |rect, i| {
        if (rect.isEmpty() or column < rect.x or column - rect.x >= rect.width) continue;
        const y = rect.y - self.win.y;
        // Only one pile can occupy a shared edge.
        if (y == surface.row + 1 and i < surface.index) return 0;
        if (y <= surface.row) top = @max(top, y + rect.height);
    }
    return surface.row + 1 -| top;
}

pub fn collides(self: Surfaces, x: u31, y: u31) bool {
    const column = self.win.x + x;
    const row = self.win.y + y;
    for (self.collision) |rect| {
        if (column < rect.x or column - rect.x >= rect.width) continue;
        if (row >= rect.y and row - rect.y < rect.height) return true;
    }
    return false;
}
