const std = @import("std");
const Login = @import("../Login.zig");
const Fields = Login.Fields;
const Field = Fields.Field;
const locale = @import("../Locale.zig");
const Terminal = @import("../terminal.zig");
const Rect = Terminal.Rect;

const View = @This();

pub const Style = struct {
    prompt_mask: ?u21 = null,
    error_fg: Terminal.Attributes.AttributeSet = .{},
};

style: Style,
fields: *Fields,
required: ?Field,
hide_fields: bool,
username_locked: bool,
notice: ?[]const u8,
autologin: ?Autologin,

pub const Autologin = struct {
    user: []const u8,
    seconds: u16,
    message: []const u8,
    cancel_hint: []const u8,
};

pub const Buffer = [512]u8;

/// The buffer must outlive the view.
pub fn init(login: *const Login, style: Style, buffer: []u8) View {
    return .{
        .fields = login.fields,
        .style = style,
        .hide_fields = switch (login.state) {
            .requesting_autologin => true,
            .authenticating, .awaiting_session, .starting => |attempt| attempt == .autologin,
            else => false,
        },
        .required = requiredField(login),
        .username_locked = !login.isIdle() and login.state != .disconnected,
        // TRANSLATORS: Status while waiting for the daemon to accept a session launch.
        .notice = if (login.state == .starting) locale.gettext("Starting session...") else null,
        .autologin = autologinView(login, buffer),
    };
}

fn autologinView(login: *const Login, buffer: []u8) ?Autologin {
    if (login.state != .countdown) return null;
    const countdown = login.state.countdown;
    const message = locale.ngettext(
        // TRANSLATORS: %1$s is the username and %2$u is the number of seconds.
        "Signing in as %1$s in %2$u second",
        "Signing in as %1$s in %2$u seconds",
        countdown.seconds,
    );
    const text = formatAutologin(buffer, message, countdown.user, countdown.seconds) catch
        std.mem.print(buffer, "{d}s", .{countdown.seconds}) catch "";
    return .{
        .user = countdown.user,
        .seconds = countdown.seconds,
        .message = text,
        .cancel_hint = locale.gettext("Press any key to cancel"),
    };
}

fn formatAutologin(
    buffer: []u8,
    message: []const u8,
    username: []const u8,
    seconds: u16,
) ![]const u8 {
    var writer: std.Io.Writer = .fixed(buffer);
    var rest = message;
    // Expand only the two supported arguments in the translated string.
    while (std.mem.cutScalar(u8, rest, '%')) |parts| {
        const literal, const suffix = parts;
        try writer.writeAll(literal);
        if (std.mem.cutPrefix(u8, suffix, "1$s")) |remaining| {
            try writer.writeAll(username);
            rest = remaining;
        } else if (std.mem.cutPrefix(u8, suffix, "2$u")) |remaining| {
            try writer.print("{d}", .{seconds});
            rest = remaining;
        } else {
            try writer.writeByte('%');
            rest = std.mem.cutPrefix(u8, suffix, "%") orelse suffix;
        }
    }
    try writer.writeAll(rest);
    return writer.buffered();
}

fn requiredField(login: *const Login) ?Field {
    return switch (login.state) {
        .idle, .requesting_autologin, .countdown, .disconnected => .username,
        .authenticating => if (login.fields.prompt != null) .prompt else null,
        .retry_session => if (login.fields.sessions.hasNext()) .session else null,
        .awaiting_session, .cancelling, .starting => null,
    };
}

pub fn fieldAvailable(view: View, field: Field) bool {
    return switch (field) {
        .info_line => !view.fields.info_line.isEmpty(),
        .session => view.fields.sessions.current() != null,
        .username => !view.username_locked,
        .prompt => view.fields.prompt != null,
    };
}

pub fn drawUsername(
    view: View,
    row: Rect,
    attrs: Terminal.Attributes,
    arrows: bool,
    focused: bool,
) !bool {
    if (view.fields.userChoice()) |choice| {
        try drawPicker(row, choice.text(), attrs, focused, arrows);
        return false;
    }
    try view.fields.username.draw(row, attrs, .ascii, focused);
    return focused;
}

fn drawPicker(
    row: Rect,
    text: []const u8,
    attrs: Terminal.Attributes,
    focused: bool,
    arrows: bool,
) !void {
    var style = attrs;
    if (focused) style.fg = style.fg.addStyle(.bold);
    try Terminal.drawListLine(row, text, style, .{
        .show_prev = arrows,
        .show_next = arrows,
    });
}

/// Draw a native control without its label.
pub fn drawField(
    view: View,
    field: Field,
    row: Rect,
    attrs: Terminal.Attributes,
) !void {
    if (view.hide_fields) return;
    const fields = view.fields;
    const focused = fields.focus == field;
    switch (field) {
        .username => _ = try view.drawUsername(
            row,
            attrs,
            !view.username_locked and fields.users.hasNext(),
            focused and !view.username_locked,
        ),
        .prompt => if (fields.prompt) |prompt| {
            if (prompt.echo or fields.prompt_revealed) {
                try fields.response.draw(row, attrs, .utf8, focused);
            } else if (view.style.prompt_mask) |mask| {
                try fields.response.drawMasked(row, attrs, mask, focused);
            } else if (focused) {
                try row.setCursor(0, 0);
            }
        },
        .session => {
            const session = fields.sessions.current() orelse return;
            try drawPicker(row, session.text(), attrs, focused, fields.sessions.hasNext());
        },
        .info_line => if (view.notice) |text|
            try Terminal.drawListLine(row, text, attrs, .{ .alignment = .center })
        else
            try fields.info_line.draw(row, attrs, focused, view.style.error_fg),
    }
}
