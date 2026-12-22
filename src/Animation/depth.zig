const Terminal = @import("../terminal.zig");
const Rect = Terminal.Rect;

pub const units_per_cell = 8;
pub const Ramp = enum {
    half,
    eighth,

    pub fn glyph(self: Ramp, depth: u8) u21 {
        return switch (self) {
            .half => if (depth <= units_per_cell / 2) '\u{2584}' else '\u{2588}',
            // Unicode orders the lower block elements from one eighth to full.
            .eighth => @as(u21, '\u{2581}') + (depth - 1),
        };
    }
};

pub const Style = struct {
    ramp: Ramp,
    attrs: Terminal.Attributes = .{},
};

pub fn drawColumn(win: Rect, x: u31, bottom: u31, depth: u64, style: Style) !void {
    const top = bottom - @as(u31, @intCast(depth / units_per_cell));
    const full = style.ramp.glyph(units_per_cell);
    for (top..bottom) |y| try win.setCell(x, @intCast(y), full, style.attrs);

    const partial: u8 = @intCast(depth % units_per_cell);
    if (partial == 0) return;
    try win.setCell(x, top - 1, style.ramp.glyph(partial), style.attrs);
}
