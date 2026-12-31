const std = @import("std");
const tb = @import("termbox2");
const terminal = @import("../terminal.zig");
const build_options = @import("build_options");
const Config = @import("../Config.zig");

const AttributeSet = tb.Attributes.AttributeSet;

pub const Color = enum(u4) {
    default = 8,
    black = 0,
    red = 1,
    green = 2,
    yellow = 3,
    blue = 4,
    magenta = 5,
    cyan = 6,
    white = 7,
};

const TerminalColor = @This();
const default_palette = xtermPalette();

mode: std.meta.Tag(Config.ColorMode) = .@"8",
palette: [256]u24 = default_palette,
rgb_cache: [256]?struct { rgb: u24, index: u8 } = @splat(null),

pub fn init(mode: *const Config.ColorMode) error{UnsupportedColorMode}!TerminalColor {
    var self: TerminalColor = .{ .mode = mode.* };
    if (mode.* == .truecolor) {
        if (comptime !build_options.truecolor_support) return error.UnsupportedColorMode;
        if (mode.truecolor) |*colors| {
            for (colors, &self.palette) |override, *color| {
                if (override) |rgb| color.* = rgb;
            }
        }
    }
    return self;
}

pub fn apply(self: *const TerminalColor) !void {
    return terminal.setOutputMode(switch (self.mode) {
        .@"8" => .normal,
        .@"256" => .m256,
        .truecolor => if (build_options.truecolor_support) .truecolor else unreachable,
    });
}

pub fn namedColor(
    self: *const TerminalColor,
    color: Color,
    styles: AttributeSet.StyleOptions,
) AttributeSet {
    if (color == .default) return .init(.default, styles);

    const index = @backingInt(color);
    if (self.paletteColor(index)) |encoded| return .init(encoded, styles);
    return switch (color) {
        inline else => |tag| .init(@unionInit(AttributeSet.Color, @tagName(tag), {}), styles),
    };
}

pub fn indexedColor(self: *const TerminalColor, index: u8) !AttributeSet {
    const color = self.paletteColor(index) orelse return error.IndexedColorRequiresExtendedMode;
    return .init(color, .{});
}

pub fn parseRgb(hex: []const u8) error{InvalidRgb}!u24 {
    if (hex.len != 7 or hex[0] != '#') return error.InvalidRgb;

    var bytes: [3]u8 = undefined;
    _ = std.fmt.hexToBytes(&bytes, hex[1..]) catch return error.InvalidRgb;
    return std.mem.readInt(u24, &bytes, .big);
}

pub fn rgbColor(self: *TerminalColor, rgb: u24) AttributeSet {
    if (comptime build_options.truecolor_support) {
        if (self.mode == .truecolor) return .init(.{ .rgb = rgb }, .{});
    }

    const hash: u8 = @truncate(rgb ^ (rgb >> 8) ^ (rgb >> 16));
    const slot = &self.rgb_cache[hash];
    const indexed = self.mode == .@"256";
    if (slot.* == null or slot.*.?.rgb != rgb) {
        const colors: []const u24 = if (indexed) &default_palette else default_palette[0..8];
        slot.* = .{ .rgb = rgb, .index = nearestIndex(rgb, colors) };
    }

    const index = slot.*.?.index;
    if (indexed) return .init(.{ .indexed = index }, .{});
    return self.namedColor(@fromBackingInt(@intCast(index)), .{});
}

fn nearestIndex(rgb: u24, colors: []const u24) u8 {
    const target = rgbChannels(rgb);
    var nearest: u8 = 0;
    var best_distance: i32 = std.math.maxInt(i32);
    for (colors, 0..) |candidate, index| {
        const delta = target - rgbChannels(candidate);
        const distance = @reduce(.Add, delta * delta);
        if (distance < best_distance) {
            nearest = @intCast(index);
            best_distance = distance;
            if (distance == 0) break;
        }
    }
    return nearest;
}

fn rgbChannels(rgb: u24) @Vector(3, i32) {
    return .{ rgb >> 16, (rgb >> 8) & 0xff, rgb & 0xff };
}

fn paletteColor(self: *const TerminalColor, index: u8) ?AttributeSet.Color {
    if (self.mode == .@"256") return .{ .indexed = index };
    if (comptime build_options.truecolor_support) {
        if (self.mode == .truecolor) return .{ .rgb = self.palette[index] };
    }
    return null;
}

fn xtermPalette() [256]u24 {
    var colors: [256]u24 = undefined;
    colors[0..16].* = .{
        0x000000, 0xcd0000, 0x00cd00, 0xcdcd00, 0x0000ee, 0xcd00cd, 0x00cdcd, 0xe5e5e5,
        0x7f7f7f, 0xff0000, 0x00ff00, 0xffff00, 0x5c5cff, 0xff00ff, 0x00ffff, 0xffffff,
    };
    const levels = [_]u24{ 0, 95, 135, 175, 215, 255 };
    for (colors[16..232], 0..) |*color, i| {
        color.* = (levels[i / 36] << 16) | (levels[i / 6 % 6] << 8) | levels[i % 6];
    }
    for (colors[232..], 0..) |*color, i| {
        const gray: u24 = @intCast(8 + 10 * i);
        color.* = gray * 0x010101;
    }
    return colors;
}
