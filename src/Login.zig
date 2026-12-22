const std = @import("std");
const tb = @import("termbox2");
const Key = tb.Event.Key;
const ipc = @import("zgsld").ipc;
const locale = @import("Locale.zig");
const LoginBox = @import("LoginBox.zig");
const Terminal = @import("terminal.zig");

const Login = @This();

io: std.Io,
allocator: std.mem.Allocator,
connection: *ipc.Connection,
pam_locale: ?[:0]const u8,
username: ?[:0]u8 = null,
reader: ipc.EventReader,
autologin: union(enum) {
    unavailable,
    requested,
    countdown: struct {
        user: []u8,
        deadline_ms: i64,
        seconds: u16,
    },
    active,
} = .unavailable,
state: enum {
    idle,
    authenticating,
    awaiting_session,
    cancelling,
    starting,
    retry_session,
    disconnected,
} = .idle,

const event_capacity = 8;
pub const EventBuffer = [event_capacity]ipc.EventReader.OwnedEvent;

pub fn deinit(self: *Login) void {
    self.reader.deinit();
    self.clearAutologin();
    if (self.username) |username| self.allocator.free(username);
}

fn clearAutologin(self: *Login) void {
    if (self.autologin == .countdown) self.allocator.free(self.autologin.countdown.user);
    self.autologin = .unavailable;
}

pub fn requestAutologin(self: *Login, box: *LoginBox) !void {
    if (self.connection.capabilities.autologin and try self.send(box, .get_autologin)) {
        self.autologin = .requested;
    }
}

pub fn cancelAutologinOnKey(self: *Login, box: *LoginBox) !bool {
    switch (self.autologin) {
        .requested => {
            self.clearAutologin();
            return false;
        },
        .countdown => try self.cancel(box),
        else => return false,
    }
    return true;
}

pub fn advanceAutologin(self: *Login, box: *LoginBox, now_ms: i64) !bool {
    if (self.autologin != .countdown) return false;
    const countdown = &self.autologin.countdown;
    const remaining = countdown.deadline_ms - now_ms;
    if (remaining > 0) {
        const seconds = @divCeil(remaining, std.time.ms_per_s);
        if (seconds == countdown.seconds) return false;
        countdown.seconds = @intCast(seconds);
        return true;
    }

    self.clearAutologin();
    if (try self.send(box, .{ .start_auth = .autologin })) {
        self.autologin = .active;
        self.beginAuthentication(box);
    }
    return true;
}

pub fn usernameLocked(self: Login) bool {
    return switch (self.state) {
        .idle, .disconnected => false,
        else => true,
    };
}

pub fn notice(self: Login) ?[]const u8 {
    // TRANSLATORS: Status while waiting for the daemon to accept a session launch.
    return if (self.state == .starting) locale.gettext("Starting session...") else null;
}

pub fn autologinView(self: Login, buffer: []u8) ?LoginBox.Autologin {
    if (self.autologin != .countdown) return null;
    const countdown = self.autologin.countdown;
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

pub fn requiredField(self: Login, box: *const LoginBox) ?LoginBox.Field {
    return switch (self.state) {
        .idle, .disconnected => .username,
        .authenticating => if (box.prompt != null) .prompt else null,
        .retry_session => if (box.sessions.hasNext()) .session else null,
        .awaiting_session, .cancelling, .starting => null,
    };
}

pub const Update = enum { unchanged, redraw, auth_failed, authenticated, accepted };

pub fn update(self: *Login, box: *LoginBox, now_ms: i64) !Update {
    if (self.state == .disconnected) return .unchanged;
    var redraw: Update = .unchanged;
    for (0..event_capacity) |_| {
        var incoming = (self.reader.poll() catch {
            try self.disconnected(box);
            return .redraw;
        }) orelse break;
        defer incoming.deinit();
        switch (try self.handleEvent(box, incoming.event, now_ms)) {
            .unchanged => {},
            .redraw => redraw = .redraw,
            else => |result| return result,
        }
    }
    return redraw;
}

pub fn handle(self: *Login, box: *LoginBox, fields: []const LoginBox.Field, key: Key) !void {
    switch (self.state) {
        .starting, .awaiting_session => return,
        .authenticating, .retry_session => {
            if (key.matches(Key.escape, .{})) return self.cancel(box);
            if (self.state == .retry_session and key.matches(Key.enter, .{})) {
                return self.startSession(box);
            }
        },
        else => {},
    }
    const text = (try box.handle(fields, key)) orelse return;
    switch (self.state) {
        .idle => {
            if (box.sessions.current() == null) {
                return box.addError(locale.mark("No sessions available"));
            }
            const user = try self.allocator.dupeSentinel(u8, text, 0);
            if (self.username) |previous| self.allocator.free(previous);
            self.username = user;

            const request: ipc.Event = .{ .start_auth = .{ .user = .{
                .user = user,
                .locale = self.pam_locale,
            } } };
            if (!try self.send(box, request)) return;
            self.beginAuthentication(box);
        },
        .authenticating => {
            const sent = try self.send(box, .{ .auth_response = text });
            if (sent) {
                box.clearPrompt();
            } else {
                box.clearResponse();
            }
        },
        else => {},
    }
}

fn beginAuthentication(self: *Login, box: *LoginBox) void {
    self.state = .authenticating;
    box.info_line.beginPam(box.allocator);
    box.focus = null;
}

fn handleEvent(self: *Login, box: *LoginBox, event: ipc.Event, now_ms: i64) !Update {
    switch (event) {
        .autologin => |offer| {
            if (self.autologin != .requested) return .unchanged;
            if (offer) |settings| {
                self.autologin = .{ .countdown = .{
                    .user = try displayText(self.allocator, settings.user),
                    .deadline_ms = now_ms + @as(i64, settings.timeout_seconds) * std.time.ms_per_s,
                    .seconds = settings.timeout_seconds,
                } };
                box.focus = null;
            } else {
                self.clearAutologin();
            }
        },
        .auth_message => |msg| if (self.state == .authenticating) {
            const text = try displayText(box.allocator, msg.message);
            errdefer box.allocator.free(text);
            if (std.mem.allEqual(u8, text, ' ')) {
                box.allocator.free(text);
                return .unchanged;
            }
            try box.info_line.append(box.allocator, .{
                .err = msg.is_error,
                .message = .{ .owned = text },
            });
        },
        .auth_prompt => |prompt| if (self.state == .authenticating) {
            box.showPrompt(try displayText(box.allocator, prompt.message), prompt.echo);
        },
        .auth_result => |result| {
            // A result can race with Escape. Wait for the cancellation acknowledgement.
            if (self.state != .authenticating) return .unchanged;
            if (result == .success) {
                box.clearPrompt();
                box.info_line.clearPam(box.allocator);
                self.state = .awaiting_session;
                return .authenticated;
            }

            try self.failAuthentication(box, locale.mark("Authentication failed"));
            return .auth_failed;
        },
        .login_cancelled => {
            if (self.state == .cancelling or self.state == .authenticating or
                self.state == .awaiting_session)
            {
                self.returnToIdle(box);
                box.info_line.clearPam(box.allocator);
            }
        },
        .err => |err| {
            if (self.state == .cancelling) return .unchanged;
            const failed = locale.mark("Login failed");
            if (self.autologin == .active and self.state == .starting) {
                try self.cancel(box);
                try box.addError(failed);
            } else if (self.state == .starting and err.code == .invalid_request) {
                self.state = .retry_session;
                box.focus = .session;
                try box.addError(locale.mark("Session rejected. Press Enter to retry."));
            } else if (self.state == .authenticating) {
                try self.failAuthentication(box, failed);
            } else {
                self.returnToIdle(box);
                try box.addError(failed);
            }
        },
        .session_accepted => return if (self.state == .starting) .accepted else .unchanged,
        else => return .unchanged,
    }
    return .redraw;
}

fn returnToIdle(self: *Login, box: *LoginBox) void {
    self.clearAutologin();
    self.state = .idle;
    box.returnToUsername();
}

fn failAuthentication(self: *Login, box: *LoginBox, message: [:0]const u8) !void {
    self.returnToIdle(box);
    if (!box.info_line.selectLastError()) try box.addError(message);
}

pub fn cancel(self: *Login, box: *LoginBox) !void {
    self.clearAutologin();
    box.clearPrompt();
    if (try self.send(box, .login_cancel)) {
        self.state = .cancelling;
        box.focus = null;
    }
}

pub fn startSession(self: *Login, box: *LoginBox) !void {
    var request: ?ipc.SessionRequest = null;
    if (self.autologin != .active) {
        const session = box.sessions.current().?;
        self.state = .retry_session;
        if (session.request == .custom) {
            const env: ipc.Event = .{ .set_session_env = .{
                .key = "XDG_SESSION_TYPE",
                .value = @tagName(session.kind),
            } };
            if (!try self.send(box, env)) return;
        }
        request = session.request;
    }

    if (try self.send(box, .{ .start_session = request })) {
        self.state = .starting;
        box.focus = null;
    }
}

fn send(self: *Login, box: *LoginBox, event: ipc.Event) !bool {
    self.connection.writeEvent(self.io, &event) catch |err| {
        switch (err) {
            error.EventTooLarge => try box.addError(locale.mark("Login request is too long")),
            else => try self.disconnected(box),
        }
        return false;
    };
    return true;
}

fn disconnected(self: *Login, box: *LoginBox) !void {
    self.clearAutologin();
    self.state = .disconnected;
    self.connection.interrupt(self.io);
    box.returnToUsername();
    box.info_line.clearPam(box.allocator);
    try box.addError(locale.mark("Lost connection to the login daemon"));
}

fn displayText(allocator: std.mem.Allocator, message: []const u8) ![]u8 {
    const text = try allocator.dupe(u8, message);
    // Each message occupies one row. Replace control characters and invalid UTF-8.
    var i: usize = 0;
    while (i < text.len) {
        const ch = Terminal.decodeUtf8(text[i..]) orelse {
            text[i] = '?';
            i += 1;
            continue;
        };
        if (Terminal.isControl(ch.codepoint)) {
            @memset(text[i..][0..ch.len], ' ');
        }
        i += ch.len;
    }
    return text;
}
