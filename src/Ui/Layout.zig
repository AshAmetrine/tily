const std = @import("std");
const layer = @import("../layers.zig");
const Rect = @import("../terminal.zig").Rect;
const Fields = @import("../Login.zig").Fields;
const Ui = @import("../Ui.zig");
const Layout = @This();

pub const Item = struct {
    bounds: Rect,
    fields: Fields.FieldList = .{},
    collision: bool = false,
};

pub const Entry = struct {
    component: Ui.Component,
    layout: Item,
};

entries: std.ArrayList(Entry) = .empty,
collisions: std.ArrayList(Rect) = .empty,
layers: layer.Set = .empty,
fields: Fields.FieldList = .{},
animated: bool = false,
refresh_interval_ms: ?u32 = null,
fallback: bool = false,

pub fn deinit(self: *Layout, allocator: std.mem.Allocator) void {
    self.entries.deinit(allocator);
    self.collisions.deinit(allocator);
}

pub fn clear(self: *Layout) void {
    self.entries.clearRetainingCapacity();
    self.collisions.clearRetainingCapacity();
    self.layers = .empty;
    self.fields = .{};
    self.animated = false;
    self.refresh_interval_ms = null;
    self.fallback = false;
}

pub fn append(
    self: *Layout,
    allocator: std.mem.Allocator,
    view: Ui.View,
    entry: Entry,
) !void {
    try self.entries.append(allocator, entry);
    if (entry.component.kind == .script and entry.component.kind.script.callbacks.update != null) {
        self.animated = true;
    }
    if (entry.component.refresh_interval_ms) |ms| {
        self.refresh_interval_ms = @min(self.refresh_interval_ms orelse ms, ms);
    }
    self.layers.set(layer.scene);
    self.layers.set(layer.foreground);
    self.layers.set(entry.component.layer);
    if (entry.layout.collision) try self.collisions.append(allocator, entry.layout.bounds);
    if (view.autologin != null) return;
    for (entry.layout.fields.items()) |id| {
        if (view.fieldAvailable(id)) self.fields.append(id);
    }
}
