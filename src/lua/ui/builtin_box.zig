const zlua = @import("zlua");
const LoginBox = @import("../../LoginBox.zig");
const Terminal = @import("../../terminal.zig");
const Context = @import("../Context.zig");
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
            .callback = .withContext(setup),
            .signature = .{ .function = .{
                .params = &.{.{ .name = "opts", .type = namespace ++ ".Options" }},
            } },
            .doc = "Configures the built-in login box.",
        },
        .{
            .name = "layout",
            .callback = .withContext(layout),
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

fn setup(lua: *Lua, context: *Context) i32 {
    const startup = context.requireStartup(lua, namespace ++ ".setup");
    context.builtin_box = config.readValue(
        lua,
        startup.allocator,
        1,
        namespace ++ ".setup",
        LoginBox.LayoutOptions{},
    );
    return 0;
}

fn layout(lua: *Lua, context: *Context) i32 {
    if (context.phase != .layout) lua.raiseErrorStr(namespace ++ ".layout needs a UI layout callback", .{});
    const frame = context.phase.layout;
    const bounds = context.ui.stock_box;
    const fields = frame.view.stockFields(bounds);
    pushValue(lua, .{
        .bounds = Rect{
            .x = bounds.x - frame.screen.x,
            .y = bounds.y - frame.screen.y,
            .width = bounds.width,
            .height = bounds.height,
        },
        .collision = LoginBox.hasCollision(bounds),
        .fields = fields.items(),
    });
    return 1;
}

const Pass = enum { draw_scene, draw_foreground, draw_background, draw_content };

fn draw(comptime pass: Pass, comptime doc: []const u8) Scope.Export {
    const name = @tagName(pass);
    const Callback = struct {
        fn call(lua: *Lua, context: *Context) i32 {
            if (context.phase != .draw) lua.raiseErrorStr(namespace ++ "." ++ name ++ " needs a UI draw callback", .{});
            const frame = context.phase.draw;
            const view = frame.view orelse
                lua.raiseErrorStr(namespace ++ "." ++ name ++ " needs a UI component", .{});
            if ((pass == .draw_content or pass == .draw_foreground) and frame.pass == .draw_scene) {
                lua.raiseErrorStr(namespace ++ "." ++ name ++ " needs a foreground pass", .{});
            }
            paint(pass, view, frame.layout.bounds, context) catch |err|
                lua.raiseErrorStr(namespace ++ "." ++ name ++ ": %s", .{@errorName(err).ptr});
            return 0;
        }
    };
    return .{
        .name = name,
        .callback = .withContext(Callback.call),
        .signature = .{ .function = canvas.draw_signature },
        .doc = doc,
    };
}

fn paint(comptime pass: Pass, view: canvas.View, bounds: Rect, context: *const Context) !void {
    switch (pass) {
        .draw_scene => try view.box.drawScene(bounds),
        .draw_background => try view.box.drawBackground(bounds),
        .draw_foreground => try view.drawForeground(bounds, context.activeKeymapLabel()),
        .draw_content => try view.box.drawContent(
            bounds,
            view.username_locked,
            view.notice,
            view.autologin,
        ),
    }
}
