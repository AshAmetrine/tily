pub const Snow = @import("builtin/Snow.zig");
pub const Stars = @import("builtin/Stars.zig");
pub const Leaves = @import("builtin/Leaves.zig");
pub const Rain = @import("builtin/Rain.zig");
pub const Vines = @import("builtin/Vines.zig");

pub const Type = enum {
    snow,
    stars,
    rain,
    vines,
    leaves,
};

pub const Instances = struct {
    snow: ?Snow = null,
    stars: ?Stars = null,
    rain: ?Rain = null,
    vines: Vines = .{},
    leaves: ?Leaves = null,
};
