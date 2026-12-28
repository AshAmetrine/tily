const zlua = @import("zlua");
const Lua = zlua.Lua;
const Scope = @import("../Scope.zig");
const Context = @import("../Context.zig");

pub const scope: Scope = .{
    .exports = &.{
        .{
            .name = "toggle_mask",
            .callback = .withContext(toggleMask),
            .signature = .{ .function = .{} },
            .doc = "Toggles masking for the focused hidden PAM prompt.",
        },
    },
};

fn toggleMask(_: *Lua, context: *Context) i32 {
    const box = context.focusBox() orelse return 0;
    if (box.focus != .prompt) return 0;
    const prompt = box.prompt orelse return 0;
    if (!prompt.echo) box.prompt_revealed = !box.prompt_revealed;
    return 0;
}
