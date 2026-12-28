const Rect = @import("../terminal.zig").Rect;
const Fields = @import("../Login.zig").Fields;
pub const Item = struct {
    bounds: Rect,
    fields: Fields.FieldList = .{},
    collision: bool = false,
};
