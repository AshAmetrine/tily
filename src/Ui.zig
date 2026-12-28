const std = @import("std");
const time = @import("time.zig");
const Animation = @import("Animation.zig");
const Login = @import("Login.zig");
const Fields = Login.Fields;
const Layer = @import("Layer.zig");
const Rect = @import("terminal.zig").Rect;
const Context = @import("lua/Context.zig");
const script = @import("lua/ui.zig");
const canvas = script.canvas;
const key_hints = @import("lua/ui/key_hints.zig");
const Keymaps = @import("lua/keymap.zig").State;
const log = std.log.scoped(.lua_ui);

const Ui = @This();
pub const Layout = @import("Ui/Layout.zig");
pub const View = @import("Ui/View.zig");
pub const LoginBox = @import("Ui/LoginBox.zig");

pub const Component = struct {
    kind: union(enum) { login_box, key_hints, script: script.Component },
    layer: u8 = Layer.foreground,
};

const defaults = [_]Component{ .{ .kind = .login_box }, .{ .kind = .key_hints } };

pub const Snapshot = struct {
    interface: Interface,
    hidden: bool,
    pending_focus: ?Fields.Field,
};

const Interface = union(enum) {
    default,
    stock,
    owned: []Component,
    borrowed: []const Component,
};

allocator: std.mem.Allocator,
login_box: LoginBox = .{},
style: View.Style = .{},
active: Interface = .default,
default: ?[]Component = null,
layout: Layout = .{},
hidden: bool = false,
layout_dirty: bool = true,
redraw_dirty: bool = false,
refresh: struct {
    layout: i64 = std.math.maxInt(i64),
    draw: i64 = std.math.maxInt(i64),
} = .{},
started_ms: ?i64 = null,
pending_focus: ?Fields.Field = null,

pub fn setHidden(self: *Ui, hidden: bool, during_layout: bool) void {
    if (self.hidden == hidden) return;
    self.hidden = hidden;
    if (hidden) self.refresh = .{};
    if (during_layout) return;
    if (hidden) self.requestRedraw() else self.requestLayout();
}

pub const Refresh = enum { layout, draw };

pub fn refreshAt(self: *Ui, phase: Refresh, deadline_ms: i64) void {
    const deadline = switch (phase) {
        .layout => &self.refresh.layout,
        .draw => &self.refresh.draw,
    };
    deadline.* = @min(deadline.*, deadline_ms);
}

pub fn requestLayout(self: *Ui) void {
    self.layout_dirty = true;
}

pub fn requestRedraw(self: *Ui) void {
    self.redraw_dirty = true;
}

pub fn drawDeadline(self: *const Ui, next_frame_ms: i64) i64 {
    if (self.layout_dirty or self.redraw_dirty) return 0;
    return @max(next_frame_ms, @min(self.refresh.layout, self.refresh.draw));
}

fn layoutDue(self: *const Ui, now_ms: i64) bool {
    return self.layout_dirty or now_ms >= self.refresh.layout;
}

/// A scheduled layout refresh must run before drawing the frame.
pub fn beginDraw(self: *Ui, now_ms: i64) bool {
    if (self.layoutDue(now_ms)) {
        self.requestLayout();
        return false;
    }
    self.redraw_dirty = false;
    self.refresh.draw = std.math.maxInt(i64);
    return true;
}

fn components(self: *const Ui) []const Component {
    return switch (self.active) {
        .default => self.default orelse &defaults,
        .stock => &defaults,
        .owned => |items| items,
        .borrowed => |items| items,
    };
}

pub fn usesBuiltinInterface(self: *const Ui) bool {
    const items = self.components();
    return items.len != 0 and items[0].kind == .login_box;
}

pub fn usesBuiltinLayout(self: *const Ui) bool {
    return self.usesBuiltinInterface() or self.layout.fallback;
}

pub fn append(self: *Ui, item: Component) !void {
    const previous = self.components();
    const items = if (self.active == .owned)
        try self.allocator.realloc(self.active.owned, previous.len + 1)
    else blk: {
        const copy = try self.allocator.alloc(Component, previous.len + 1);
        @memcpy(copy[0..previous.len], previous);
        for (copy[0..previous.len]) |*component| {
            if (component.kind == .script)
                component.kind.script = component.kind.script.clone();
        }
        break :blk copy;
    };
    items[previous.len] = item;
    // Appending keeps the running components' clock.
    self.active = .{ .owned = items };
    self.requestLayout();
}

pub fn setDefaultFromStartup(self: *Ui) void {
    if (self.active != .owned) return;
    self.default = self.active.owned;
    self.active = .default;
}

/// Takes ownership of items. Null selects the startup UI.
pub fn set(self: *Ui, items: ?[]Component) void {
    self.replace(if (items) |list| .{ .owned = list } else .default);
}

/// Login hooks cannot overlap. If the UI owns a list, transfer it to the
/// snapshot and borrow it until the hook appends or replaces components.
pub fn save(self: *Ui) Snapshot {
    const interface = self.active;
    std.debug.assert(interface != .borrowed);
    if (interface == .owned) self.active = .{ .borrowed = interface.owned };
    return .{
        .interface = interface,
        .hidden = self.hidden,
        .pending_focus = self.pending_focus,
    };
}

pub fn restore(self: *Ui, snapshot: Snapshot) void {
    self.pending_focus = snapshot.pending_focus;
    self.setHidden(snapshot.hidden, false);
    self.replace(snapshot.interface);
}

pub fn discard(self: *Ui, snapshot: Snapshot) void {
    if (self.active == .borrowed) {
        self.active = snapshot.interface;
    } else if (snapshot.interface == .owned) {
        self.freeComponents(snapshot.interface.owned);
    }
}

fn replace(self: *Ui, interface: Interface) void {
    const previous = self.active;
    const old_items = self.components();
    self.active = interface;
    if (old_items.ptr != self.components().ptr) self.started_ms = null;
    if (previous == .owned) self.freeComponents(previous.owned);
    self.requestLayout();
}

fn freeComponents(self: *Ui, items: []Component) void {
    for (items) |component| {
        if (component.kind == .script) component.kind.script.deinit();
    }
    self.allocator.free(items);
}

pub fn deinit(self: *Ui) void {
    if (self.active == .owned) self.freeComponents(self.active.owned);
    if (self.default) |items| self.freeComponents(items);
    self.layout.deinit(self.allocator);
}

pub fn scriptCount(self: *const Ui) usize {
    const count = self.components().len;
    return if (self.usesBuiltinInterface()) count - defaults.len else count;
}

fn disable(self: *Ui) void {
    const failed_default = self.active == .default;
    self.replace(.stock);
    if (failed_default) {
        if (self.default) |items| self.freeComponents(items);
        self.default = null;
    }
}

// Preserve focus until a key requires a visible field.
pub fn focusVisibleField(self: *Ui, inputs: *Fields) void {
    const current = inputs.focus orelse return;
    const order = &self.layout.fields;
    if (order.len == 0 or order.contains(current)) return;
    inputs.setFocus(order.items()[order.len - 1]);
    self.requestLayout();
}

pub fn requestFocus(self: *Ui, context: *Context, id: Fields.Field) void {
    self.pending_focus = id;
    const inputs = context.loginFields() orelse return;
    if (self.layoutDue(time.nowMs(context.io))) return;
    if (self.resolveFocus(&context.keymaps, inputs)) self.requestLayout();
}

fn resolveFocus(self: *Ui, keymaps: *Keymaps, inputs: *Fields) bool {
    const fields = self.layout.fields.items();
    var target: ?Fields.Field = if (fields.len != 0) fields[0] else null;
    if (self.pending_focus) |id| {
        if (fields.len == 0) return false;
        self.pending_focus = null;
        if (self.layout.fields.contains(id)) target = id;
    } else {
        const current = inputs.focus orelse return false;
        if (self.usesBuiltinLayout() or self.layout.fields.contains(current)) return false;
    }
    keymaps.resetPrefix();
    if (inputs.focus == target) return false;
    inputs.setFocus(target);
    return true;
}

// Callbacks can change the field order before the next draw.
pub fn prepareInput(self: *Ui, context: *Context, screen: Rect) !void {
    const now_ms = time.nowMs(context.io);
    if (!self.layoutDue(now_ms)) return;

    var buffer: View.Buffer = undefined;
    const view: View = .init(context.login.?, self.style, &buffer);
    try self.rebuild(context, screen, view, now_ms);
}

pub fn rebuild(
    self: *Ui,
    context: *Context,
    screen: Rect,
    view: View,
    now_ms: i64,
) !void {
    self.redraw_dirty = true;
    const was_fallback = self.layout.fallback;
    const frame: canvas.LayoutFrame = .{
        .screen = screen,
        .view = view,
        .box = self.login_box.layout(screen),
    };
    // Retry once if focus changes during layout.
    for (0..2) |_| {
        // Fall back to the built-in UI if layout fails.
        while (true) {
            self.layout_dirty = false;
            self.refresh = .{};
            if (self.started_ms == null) self.started_ms = now_ms;
            try self.resolveAll(frame, self.components());
            if (!self.layout_dirty) break;
        }
        if (view.autologin != null) return;
        if (view.required) |id| {
            if (!self.usesBuiltinInterface() and !self.layout.fields.contains(id)) {
                if (!was_fallback) {
                    log.warn("custom UI omitted {s}; using built-in layout", .{@tagName(id)});
                }
                break;
            }
        }
        if (!self.resolveFocus(&context.keymaps, view.fields)) return;
    } else {
        if (!was_fallback) log.warn("unstable UI focus; using built-in layout", .{});
    }

    try self.resolveAll(frame, defaults[0..1]);
    self.layout.fallback = true;
    _ = self.resolveFocus(&context.keymaps, view.fields);
}

fn resolveAll(
    self: *Ui,
    frame: canvas.LayoutFrame,
    items: []const Component,
) !void {
    self.layout.clear();
    for (items) |component| {
        const resolved: ?canvas.ResolvedLayout = switch (component.kind) {
            .login_box => self.login_box.resolve(frame.view, frame.box),
            .key_hints => if (key_hints.hintRow(self.usesBuiltinInterface(), frame)) |row|
                .{ .bounds = row }
            else
                null,
            .script => |item| item.resolve(frame) catch return self.disable(),
        };
        const layout = resolved orelse continue;
        const animated = component.kind == .script and component.kind.script.hasUpdate();
        try self.layout.append(self.allocator, frame.view, .{
            .component = component,
            .layout = layout,
        }, animated);
    }
}

pub fn scene(self: *const Ui) Animation.Scene {
    return .{ .collision = if (self.hidden) &.{} else self.layout.collisions.items };
}

pub fn needsTick(self: *const Ui) bool {
    return !self.hidden and !self.layout_dirty and self.layout.animated;
}

pub fn update(self: *Ui, screen: Rect, now_ms: i64) void {
    const elapsed_ms = now_ms - self.started_ms.?;
    self.layout.animated = false;
    for (self.layout.entries.items) |entry| {
        if (self.hidden) break;
        if (entry.component.kind != .script) continue;
        const item = entry.component.kind.script;
        const animated = item.update(screen, elapsed_ms) catch
            return self.disable();
        if (animated) self.layout.animated = true;
    }
}

pub fn draw(
    self: *Ui,
    context: *Context,
    view: View,
    layer: u8,
) !bool {
    if (self.hidden or !self.layout.layers.isSet(layer)) return true;
    for (self.layout.entries.items) |*entry| {
        const component = entry.component;
        const layout = &entry.layout;
        switch (component.kind) {
            .login_box => {
                if (layer == Layer.scene) {
                    try self.login_box.drawScene(layout.bounds);
                }
                if (layer == Layer.foreground) {
                    const label = context.activeKeymapLabel();
                    try self.login_box.drawForeground(view, layout.bounds, label);
                }
                continue;
            },
            .key_hints => {
                if (layer == Layer.foreground) {
                    _ = try key_hints.drawHints(&context.keymaps, layout.bounds, true);
                }
                continue;
            },
            .script => {},
        }
        for (std.enums.values(canvas.Pass)) |pass| {
            const pass_layer = switch (pass) {
                .draw_scene => Layer.scene,
                .draw_foreground => Layer.foreground,
                .draw => component.layer,
            };
            if (layer != pass_layer) continue;

            const frame: canvas.Frame = .{
                .terminal_color = context.terminal_color,
                .layout = layout,
                .pass = pass,
                .view = view,
            };
            component.kind.script.draw(frame) catch {
                self.disable();
                return false;
            };
        }
    }
    return true;
}
