const std = @import("std");
const builtin = @import("builtin");
const c = @import("c");
const time = @import("../../time.zig");

pub const BatteryStatus = enum { charging, discharging, full, not_charging, unknown };

pub const Battery = struct {
    percent: u8,
    status: BatteryStatus,
};

pub const NamedBattery = struct {
    name: []const u8,
    percent: u8,
    status: BatteryStatus,

    fn lessThan(_: void, a: NamedBattery, b: NamedBattery) bool {
        return std.mem.lessThan(u8, a.name, b.name);
    }
};

pub const Readings = struct {
    combined: ?Battery = null,
    items: []const NamedBattery = &.{},
};

pub const Cache = struct {
    pub const interval_ms = std.time.ms_per_s;

    arena: std.heap.ArenaAllocator,
    expires_ms: ?i64 = null,
    readings: Readings = .{},

    pub fn init(allocator: std.mem.Allocator) Cache {
        return .{ .arena = .init(allocator) };
    }

    pub fn deinit(self: *Cache) void {
        self.arena.deinit();
    }

    pub fn get(self: *Cache, io: std.Io) Readings {
        const now = time.nowMs(io);
        if (self.expires_ms) |expires_ms| {
            if (now < expires_ms) return self.readings;
        }

        _ = self.arena.reset(.retain_capacity);
        self.readings = read(io, self.arena.allocator());
        self.expires_ms = now + interval_ms;
        return self.readings;
    }
};

fn read(io: std.Io, arena: std.mem.Allocator) Readings {
    return switch (builtin.os.tag) {
        .linux => readLinux(io, arena) catch .{},
        .freebsd => .{
            .combined = freeBsdBattery(
                sysctlInt("hw.acpi.battery.life"),
                sysctlInt("hw.acpi.battery.state"),
            ),
            .items = readFreeBsdUnits(io, arena) catch &.{},
        },
        else => .{},
    };
}

const Average = struct {
    sum: u64 = 0,
    weight: u64 = 0,

    fn add(self: *Average, value: u8, weight: u32) void {
        self.sum += @as(u64, value) * weight;
        self.weight += weight;
    }

    fn percent(self: Average) u8 {
        return @intCast((self.sum + self.weight / 2) / self.weight);
    }
};

const linux_status_map = std.StaticStringMap(BatteryStatus).initComptime(.{
    .{ "Charging", .charging },
    .{ "Discharging", .discharging },
    .{ "Full", .full },
    .{ "Not charging", .not_charging },
});

fn readLinux(io: std.Io, arena: std.mem.Allocator) !Readings {
    const path = "/sys/class/power_supply";
    const power_supplies = try std.Io.Dir.openDirAbsolute(io, path, .{ .iterate = true });
    defer power_supplies.close(io);
    var iter = power_supplies.iterate();
    var batteries: std.ArrayList(NamedBattery) = .empty;
    var statuses: std.EnumSet(BatteryStatus) = .empty;
    var mean: Average = .{};
    var energy: ?Average = .{};
    var charge: ?Average = .{};
    while (try iter.next(io)) |entry| {
        const dir = power_supplies.openDir(io, entry.name, .{}) catch continue;
        defer dir.close(io);
        var buffer: [64]u8 = undefined;
        const kind = readAttribute(dir, io, "type", &buffer);
        if (!std.mem.eql(u8, kind, "Battery")) continue;
        const scope = readAttribute(dir, io, "scope", &buffer);
        if (std.mem.eql(u8, scope, "Device")) continue;
        const present = readAttribute(dir, io, "present", &buffer);
        if (std.mem.eql(u8, present, "0")) continue;
        const capacity = readAttribute(dir, io, "capacity", &buffer);
        const percent = std.fmt.parseUnsigned(u8, capacity, 10) catch continue;
        if (percent > 100) continue;
        const raw_status = readAttribute(dir, io, "status", &buffer);
        const status = linux_status_map.get(raw_status) orelse .unknown;
        try batteries.append(arena, .{
            .name = try arena.dupe(u8, entry.name),
            .percent = percent,
            .status = status,
        });
        statuses.insert(status);
        mean.add(percent, 1);
        // Only combine weights when every battery reports the same unit.
        energy = addWeight(energy, percent, dir, io, "energy_full");
        charge = addWeight(charge, percent, dir, io, "charge_full");
    }
    if (batteries.items.len == 0) return .{};
    std.mem.sort(NamedBattery, batteries.items, {}, NamedBattery.lessThan);
    const average = energy orelse charge orelse mean;
    return .{
        .combined = .{ .percent = average.percent(), .status = combinedStatus(statuses) },
        .items = batteries.items,
    };
}

fn combinedStatus(statuses: std.EnumSet(BatteryStatus)) BatteryStatus {
    const charging = statuses.contains(.charging);
    const discharging = statuses.contains(.discharging);
    if (charging and discharging) return .unknown;
    if (charging) return .charging;
    if (discharging) return .discharging;
    if (statuses.contains(.unknown)) return .unknown;
    if (statuses.contains(.not_charging)) return .not_charging;
    return .full;
}

fn addWeight(
    average: ?Average,
    percent: u8,
    dir: std.Io.Dir,
    io: std.Io,
    name: []const u8,
) ?Average {
    var current = average orelse return null;
    var buffer: [64]u8 = undefined;
    const value = readAttribute(dir, io, name, &buffer);
    const weight = std.fmt.parseUnsigned(u32, value, 10) catch return null;
    if (weight == 0) return null;
    current.add(percent, weight);
    return current;
}

fn readAttribute(dir: std.Io.Dir, io: std.Io, name: []const u8, buffer: []u8) []const u8 {
    const contents = dir.readFile(io, name, buffer) catch return "";
    return std.mem.trim(u8, contents, " \r\n\t");
}

fn readFreeBsdUnits(io: std.Io, arena: std.mem.Allocator) ![]const NamedBattery {
    const acpi = try std.Io.Dir.openFileAbsolute(io, "/dev/acpi", .{});
    defer acpi.close(io);
    var count: c_int = 0;
    if (c.ioctl(acpi.handle, c.ACPIIO_BATT_GET_UNITS, &count) != 0 or count <= 0) return &.{};

    const units: usize = @intCast(count);
    var batteries = try std.ArrayList(NamedBattery).initCapacity(arena, units);
    for (0..units) |unit| {
        var arg: c.union_acpi_battery_ioctl_arg = .{ .unit = @intCast(unit) };
        if (c.ioctl(acpi.handle, c.ACPIIO_BATT_GET_BATTINFO, &arg) != 0) continue;
        const value = freeBsdBattery(arg.battinfo.cap, arg.battinfo.state) orelse continue;
        batteries.appendAssumeCapacity(.{
            .name = try arena.print("battery{d}", .{unit}),
            .percent = value.percent,
            .status = value.status,
        });
    }
    return batteries.items;
}

fn freeBsdBattery(capacity: ?c_int, flags: ?c_int) ?Battery {
    const percent = capacity orelse return null;
    if (percent < 0 or percent > 100) return null;
    if (flags == c.ACPI_BATT_STAT_NOT_PRESENT) return null;
    const mask = c.ACPI_BATT_STAT_CHARGING | c.ACPI_BATT_STAT_DISCHARG;
    const status: BatteryStatus = if (flags) |value| switch (value & mask) {
        c.ACPI_BATT_STAT_CHARGING => .charging,
        c.ACPI_BATT_STAT_DISCHARG => .discharging,
        0 => if (percent == 100) .full else .not_charging,
        else => .unknown,
    } else .unknown;
    return .{ .percent = @intCast(percent), .status = status };
}

fn sysctlInt(name: [:0]const u8) ?c_int {
    var value: c_int = undefined;
    var len: usize = @sizeOf(c_int);
    if (std.c.sysctlbyname(name, &value, &len, null, 0) != 0 or len != @sizeOf(c_int)) {
        return null;
    }
    return value;
}
