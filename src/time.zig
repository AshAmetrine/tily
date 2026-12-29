const std = @import("std");

pub fn nowMs(io: std.Io) i64 {
    return std.Io.Timestamp.now(io, .awake).toMilliseconds();
}

pub fn earliest(a: ?i64, b: ?i64) ?i64 {
    const first = a orelse return b;
    const second = b orelse return first;
    return @min(first, second);
}
