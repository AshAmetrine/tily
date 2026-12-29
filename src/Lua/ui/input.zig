const zlua = @import("zlua");
const Scope = @import("../Scope.zig");
const Greeter = @import("../../Greeter.zig");
const Input = @import("../../Input.zig");

pub const scope: Scope = .{
    .exports = &.{
        action("move_left", Input.left, "Moves the cursor one character to the left."),
        action("move_right", Input.right, "Moves the cursor one character to the right."),
        action("move_start", Input.moveStart, "Moves the cursor to the start of the field."),
        action("move_end", Input.moveEnd, "Moves the cursor to the end of the field."),
        action(
            "move_first_nonblank",
            Input.moveFirstNonblank,
            "Moves the cursor to the first non-blank character.",
        ),
        action("delete_forward", Input.deleteForward, "Deletes the character under the cursor."),
        action("delete_backward", Input.backspace, "Deletes the character before the cursor."),
        action("delete_to_start", Input.deleteToStart, "Deletes everything before the cursor."),
        action(
            "delete_to_end",
            Input.deleteToEnd,
            "Deletes everything from the cursor to the end of the field.",
        ),
        action("clear", Input.clear, "Clears the field."),
    },
};

fn action(
    comptime name: [:0]const u8,
    comptime method: fn (*Input) void,
    doc: []const u8,
) Scope.Export {
    const Callback = struct {
        fn call(_: *zlua.Lua, greeter: *Greeter) i32 {
            const fields = greeter.lua.focusedFields() orelse return 0;
            const input = fields.focusedInput() orelse return 0;
            const had_input = fields.hasResponse();
            method(input);
            if (fields.hasResponse() != had_input) greeter.ui.invalidate(.layout);
            return 0;
        }
    };
    return .{
        .name = name,
        .callback = .withGreeter(Callback.call),
        .signature = .{ .function = .{} },
        .doc = doc,
    };
}
