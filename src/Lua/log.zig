const std = @import("std");
const zlua = @import("zlua");
const Lua = zlua.Lua;
const Scope = @import("Scope.zig");

const log = std.log.scoped(.lua);

pub const scope: Scope = .{
    .exports = &.{
        entry(.info, "Logs an informational message about the state of the greeter."),
        entry(.warn, "Logs a warning about a potential problem."),
        entry(.err, "Logs an error when something has gone wrong."),
        entry(.debug, "Logs a message for debugging. Only printed in debug builds."),
    },
};

fn entry(comptime level: std.log.Level, doc: []const u8) Scope.Export {
    const name = @tagName(level);
    const Callback = struct {
        fn call(state: *Lua) i32 {
            @field(log, name)("{s}", .{state.checkString(1)});
            return 0;
        }
    };
    return .{
        .name = name,
        .doc = doc,
        .callback = .{ .plain = Callback.call },
        .signature = .{ .function = .{
            .params = &.{.{ .name = "message", .type = "string" }},
        } },
    };
}
