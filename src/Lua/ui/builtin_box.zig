const zlua = @import("zlua");
const LoginBox = @import("../../Ui.zig").LoginBox;
const Terminal = @import("../../terminal.zig");
const Greeter = @import("../../Greeter.zig");
const Scope = @import("../Scope.zig");
const config = @import("../setup.zig");
const canvas = @import("canvas.zig");
const pushValue = @import("../stack.zig").pushValue;

const Lua = zlua.Lua;
const Rect = Terminal.Rect;
const namespace = "tily.ui.builtin.login_box";

pub const scope: Scope = .{
    .exports = &.{
        .{
            .name = "setup",
            .callback = .withGreeter(setup),
            .signature = .{ .function = .{
                .params = &.{.{ .name = "opts", .type = namespace ++ ".Options" }},
            } },
            .doc = "Configures the built-in login box.",
        },
        .{
            .name = "layout",
            .callback = .withGreeter(layout),
            .signature = .{ .function = .{
                .params = canvas.layout_params,
                .returns = &.{"Layout"},
            } },
            .doc = "Returns the built-in login box bounds, fields and animation " ++
                "collision settings.",
        },
        draw(.draw_scene, "Draws the built-in border and background."),
        draw(.draw_foreground, "Draws the login box contents and configured border titles."),
        draw(.draw_background, "Fills the interior of the box."),
        draw(.draw_content, "Draws the login fields and their labels, or the autologin countdown."),
    },
    .types = &.{.{
        .name = "Options",
        .definition = .{ .zig = LoginBox.LayoutOptions },
    }},
};

fn setup(lua: *Lua, greeter: *Greeter) i32 {
    const startup = greeter.lua.requireStartup(lua, namespace ++ ".setup");
    greeter.ui.login_box.options = config.readValue(
        lua,
        startup.allocator,
        1,
        namespace ++ ".setup",
        LoginBox.LayoutOptions{},
    );
    return 0;
}

fn layout(lua: *Lua, greeter: *Greeter) i32 {
    const frame = greeter.lua.requireLayout(lua, namespace ++ ".layout");
    const bounds = frame.box;
    const box = greeter.ui.login_box.resolve(frame.view, bounds);
    pushValue(lua, .{
        .bounds = Rect{
            .x = bounds.x - frame.screen.x,
            .y = bounds.y - frame.screen.y,
            .width = bounds.width,
            .height = bounds.height,
        },
        .collision = box.collision,
        .fields = box.fields.items(),
    });
    return 1;
}

const Pass = enum { draw_scene, draw_foreground, draw_background, draw_content };

fn draw(comptime pass: Pass, comptime doc: []const u8) Scope.Export {
    const name = @tagName(pass);
    const Callback = struct {
        fn call(lua: *Lua, greeter: *Greeter) i32 {
            const frame = greeter.lua.requireDraw(lua, namespace ++ "." ++ name);
            const view = frame.view orelse
                lua.raiseErrorStr(namespace ++ "." ++ name ++ " needs a UI component", .{});
            if ((pass == .draw_content or pass == .draw_foreground) and frame.pass == .draw_scene) {
                lua.raiseErrorStr(namespace ++ "." ++ name ++ " needs a foreground pass", .{});
            }
            const box = &greeter.ui.login_box;
            const bounds = frame.layout.bounds;
            const result = switch (pass) {
                .draw_scene => box.drawScene(bounds),
                .draw_background => box.drawBackground(bounds),
                .draw_foreground => box.drawForeground(view, bounds, greeter.activeKeymapLabel()),
                .draw_content => box.drawContent(view, bounds),
            };
            result catch |err|
                lua.raiseErrorStr(namespace ++ "." ++ name ++ ": %s", .{@errorName(err).ptr});
            return 0;
        }
    };
    return .{
        .name = name,
        .callback = .withGreeter(Callback.call),
        .signature = .{ .function = canvas.draw_signature },
        .doc = doc,
    };
}
