const std = @import("std");

const Tie = union(enum) { prefer_left: bool, random: std.Random };

pub fn downhill(x: usize, depth: usize, left: usize, right: usize, max_step: usize, tie: Tie) usize {
    // Adding one piece increases the step by one.
    if (depth -| @min(left, right) < max_step) return x;
    if (left < right) return x - 1;
    if (right < left) return x + 1;
    const go_left = switch (tie) {
        .prefer_left => |leftward| leftward,
        .random => |random| random.boolean(),
    };
    return if (go_left) x - 1 else x + 1;
}
