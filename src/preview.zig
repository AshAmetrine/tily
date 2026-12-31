const std = @import("std");
const tb = @import("termbox2");
const main = @import("main.zig");
const Greeter = @import("Greeter.zig");
const Watcher = @import("Lua.zig").Watcher;
const terminal = @import("terminal.zig");

pub fn run(init: std.process.Init, opts: Greeter.Options) !void {
    while (true) {
        var watch: Watcher = .{ .arena = .init(init.gpa), .io = init.io };
        defer watch.arena.deinit();

        var options = opts;
        options.watch = &watch;
        main.runLogin(init, options) catch |err| {
            if (watch.message == null) return err;
        };
        if (watch.message) |message| try showConfigError(&watch, message);
        if (!watch.changed) return;
    }
}

fn showConfigError(watch: *Watcher, message: []const u8) !void {
    try terminal.setOutputMode(.normal);
    try tb.hideCursor();
    const text = if (message.len > 0 and std.unicode.utf8ValidateSlice(message))
        message
    else
        "Invalid Lua configuration";
    try drawConfigError(text);
    while (!watch.poll()) {
        const event = try tb.Event.peek(watch.io, 100) orelse continue;
        switch (event) {
            .resize => try drawConfigError(text),
            .key => |key| if (key.matches('c', .{ .ctrl = true })) return,
            else => {},
        }
    }
}

fn drawConfigError(message: []const u8) !void {
    const width = try tb.width();
    const height = try tb.height();
    if (width == 0 or height == 0) return;
    try tb.clear();
    var body: terminal.Rect = .{ .x = 0, .y = 0, .width = width, .height = height };
    if (height >= 5) {
        const title: terminal.Attributes = .{ .fg = .init(.red, .{ .bold = true }) };
        _ = try tb.print(0, 0, title, "Configuration error");
        const hint = "Waiting for configuration changes...   Ctrl+C to exit";
        _ = try tb.print(0, height - 1, .{}, hint);
        body = body.insetBy(.{ .top = 2, .bottom = 2 });
    }

    var lines = std.mem.splitScalar(u8, message, '\n');
    var text: []const u8 = "";
    for (0..body.height) |row| {
        if (text.len == 0) text = std.mem.trim(u8, lines.next() orelse break, "\t\r");
        const line = (try terminal.clipLine(text, width)).text;
        try body.write(0, @intCast(row), .{}, line);
        text = if (line.len == 0) "" else text[line.len..];
    }
    try tb.present();
}
