const zlua = @import("zlua");
const Lua = zlua.Lua;
const Scope = @import("../Scope.zig");
const Greeter = @import("../../Greeter.zig");

pub const scope: Scope = .{
    .exports = &.{
        .{
            .name = "toggle_mask",
            .callback = .withGreeter(toggleMask),
            .signature = .{ .function = .{} },
            .doc = "Toggles masking for the focused hidden PAM prompt.",
        },
    },
};

fn toggleMask(_: *Lua, greeter: *Greeter) i32 {
    const fields = greeter.lua.focusedFields() orelse return 0;
    if (fields.focus != .prompt) return 0;
    const prompt = fields.prompt orelse return 0;
    if (!prompt.echo) fields.prompt_revealed = !fields.prompt_revealed;
    return 0;
}
