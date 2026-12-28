const std = @import("std");
const builtin = @import("builtin");
const c = @import("c");
const zlua = @import("zlua");
const tb = @import("termbox2");
const Greeter = @import("../Greeter.zig");
const Scope = @import("Scope.zig");
const pushValue = @import("stack.zig").pushValue;
const Lua = zlua.Lua;

pub const battery = @import("system/battery.zig");

const Keyboard = struct {
    capslock: bool,
    numlock: bool,
};

pub const scope: Scope = .{
    .data_types = &.{
        .{ .type = battery.Battery },
        .{ .type = battery.BatteryStatus },
        .{ .type = battery.NamedBattery },
        .{ .type = Keyboard },
    },
    .exports = &.{
        .{
            .name = "date",
            .callback = .withGreeter(date),
            .signature = .{ .function = .{
                .params = &.{.{ .name = "format", .type = "string" }},
                .returns = &.{"string?"},
            } },
            .doc = "Formats the current local date and time with strftime.",
        },
        .{
            .name = "hostname",
            .callback = .{ .plain = hostname },
            .signature = .{ .function = .{
                .returns = &.{"string"},
            } },
            .doc = "Returns the system hostname, or an empty string if unavailable.",
        },
        .{
            .name = "battery",
            .callback = .withGreeter(getBattery),
            .signature = .{ .function = .{
                .returns = &.{"Battery?"},
            } },
            .doc = "Returns the combined battery percentage and charging status, " ++
                "or ``nil`` if unavailable.",
        },
        .{
            .name = "batteries",
            .callback = .withGreeter(batteries),
            .signature = .{ .function = .{
                .returns = &.{"NamedBattery[]"},
            } },
            .doc = "Lists system batteries in device order. Returns an empty array if unavailable.",
        },
        .{
            .name = "keyboard",
            .callback = .withGreeter(keyboard),
            .signature = .{ .function = .{
                .returns = &.{"Keyboard?"},
            } },
            .doc = "Returns the state of Caps Lock and Num Lock, or ``nil`` if unavailable.",
        },
    },
};

fn date(lua: *Lua, greeter: *Greeter) i32 {
    if (lua.typeOf(1) != .string) {
        lua.raiseErrorStr("tily.system.date expects a format string", .{});
    }
    const format = lua.checkString(1);
    if (std.mem.findScalar(u8, format, 0) != null) {
        lua.raiseErrorStr("tily.system.date format contains a NUL byte", .{});
    }
    greeter.requestRefresh(std.time.ms_per_s);
    var buffer: [1024]u8 = undefined;
    pushValue(lua, formatDate(format, &buffer));
    return 1;
}

fn formatDate(format: [:0]const u8, buffer: []u8) ?[]const u8 {
    if (format.len == 0) return "";
    const now = c.time(null);
    if (now == -1) return null;
    var local: c.struct_tm = undefined;
    if (c.localtime_r(&now, &local) == null) return null;
    const len = c.strftime(buffer.ptr, buffer.len, format.ptr, &local);
    return if (len == 0) null else buffer[0..len];
}

fn hostname(lua: *Lua) i32 {
    var buffer: [std.posix.HOST_NAME_MAX]u8 = undefined;
    _ = lua.pushString(std.posix.gethostname(&buffer) catch "");
    return 1;
}

fn readBatteries(greeter: *Greeter) battery.Readings {
    greeter.requestRefresh(battery.Cache.interval_ms);
    return greeter.battery.get(greeter.io);
}

fn getBattery(lua: *Lua, greeter: *Greeter) i32 {
    pushValue(lua, readBatteries(greeter).combined);
    return 1;
}

fn batteries(lua: *Lua, greeter: *Greeter) i32 {
    pushValue(lua, readBatteries(greeter).items);
    return 1;
}

fn keyboard(lua: *Lua, greeter: *Greeter) i32 {
    const value = readKeyboard();
    if (value != null) greeter.requestRefresh(250);
    pushValue(lua, value);
    return 1;
}

fn readKeyboard() ?Keyboard {
    if (builtin.os.tag != .linux and builtin.os.tag != .freebsd) return null;
    const fds = tb.getFDs() catch return null;
    switch (builtin.os.tag) {
        .linux => {
            var flags: u8 = undefined;
            if (c.ioctl(fds.tty_fd, c.KDGKBLED, &flags) != 0) return null;
            return .{
                .capslock = flags & c.K_CAPSLOCK != 0,
                .numlock = flags & c.K_NUMLOCK != 0,
            };
        },
        .freebsd => {
            var flags: c_int = undefined;
            if (c.ioctl(fds.tty_fd, c.KDGKBSTATE, &flags) != 0) return null;
            return .{
                .capslock = flags & c.CLKED != 0,
                .numlock = flags & c.NLKED != 0,
            };
        },
        else => unreachable,
    }
}
