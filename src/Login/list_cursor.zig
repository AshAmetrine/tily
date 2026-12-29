const std = @import("std");

pub fn ListCursor(comptime T: type) type {
    return struct {
        const Self = @This();

        idx: usize = 0,
        list: std.ArrayList(T) = .empty,
        wrap: bool = false,

        pub fn deinit(self: *Self, allocator: std.mem.Allocator) void {
            self.list.deinit(allocator);
        }

        pub fn append(self: *Self, allocator: std.mem.Allocator, item: T) !void {
            return self.list.append(allocator, item);
        }

        pub fn hasNext(self: Self) bool {
            const len = self.list.items.len;
            return len > 1 and (self.wrap or self.idx < len - 1);
        }

        pub fn hasPrev(self: Self) bool {
            return self.list.items.len > 1 and (self.wrap or self.idx > 0);
        }

        pub fn next(self: *Self) bool {
            if (!self.hasNext()) return false;
            self.idx = if (self.idx == self.list.items.len - 1) 0 else self.idx + 1;
            return true;
        }

        pub fn prev(self: *Self) bool {
            if (!self.hasPrev()) return false;
            self.idx = if (self.idx == 0) self.list.items.len - 1 else self.idx - 1;
            return true;
        }

        pub fn current(self: Self) ?T {
            const items = self.list.items;
            if (self.idx >= items.len) return null;
            return items[self.idx];
        }
    };
}
