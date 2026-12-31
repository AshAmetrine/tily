const std = @import("std");
const tb = @import("termbox2");
const Key = tb.Event.Key;
const ipc = @import("zgsld").ipc;
const locale = @import("locale.zig");
pub const Cache = @import("Login/Cache.zig");
pub const Fields = @import("Login/Fields.zig");
pub const Input = @import("Login/Input.zig");
pub const Session = @import("Login/Session.zig");
const terminal = @import("terminal.zig");

const Login = @This();

io: std.Io,
fields: *Fields,
allocator: std.mem.Allocator,
connection: *ipc.Connection,
pam_locale: ?[:0]const u8,
reader: ipc.EventReader,
state: State = .idle,

const Attempt = union(enum) {
    user: [:0]u8,
    autologin,
};

const State = union(enum) {
    idle,
    requesting_autologin,
    countdown: Countdown,
    authenticating: Attempt,
    awaiting_session: Attempt,
    starting: Attempt,
    retry_session: [:0]u8,
    cancelling,
    disconnected,
};

const Countdown = struct {
    user: []u8,
    deadline_ms: i64,
    seconds: u16,

    fn update(self: *Countdown, now_ms: i64) enum { unchanged, changed, expired } {
        const remaining = self.deadline_ms - now_ms;
        if (remaining <= 0) return .expired;
        const seconds = @divCeil(remaining, std.time.ms_per_s);
        if (seconds == self.seconds) return .unchanged;
        self.seconds = @intCast(seconds);
        return .changed;
    }

    fn deinit(self: Countdown, allocator: std.mem.Allocator) void {
        allocator.free(self.user);
    }
};

const event_capacity = 8;
pub const EventBuffer = [event_capacity]ipc.EventReader.OwnedEvent;

pub fn deinit(self: *Login) void {
    self.reader.deinit();
    self.reset();
}

fn reset(self: *Login) void {
    switch (self.state) {
        .countdown => |countdown| countdown.deinit(self.allocator),
        .authenticating, .awaiting_session, .starting => |attempt| {
            if (attempt == .user) self.allocator.free(attempt.user);
        },
        .retry_session => |user| self.allocator.free(user),
        .idle, .requesting_autologin, .cancelling, .disconnected => {},
    }
    self.state = .idle;
}

pub fn isIdle(self: *const Login) bool {
    return switch (self.state) {
        .idle, .requesting_autologin, .countdown => true,
        else => false,
    };
}

pub fn requestAutologin(self: *Login) !void {
    if (!self.connection.capabilities.autologin) return;
    self.send(.get_autologin) catch |err| return self.sendFailed(err);
    self.state = .requesting_autologin;
}

pub fn cancelAutologinOnKey(self: *Login) !bool {
    switch (self.state) {
        .requesting_autologin => self.state = .idle,
        .countdown => {
            try self.cancel();
            return true;
        },
        else => {},
    }
    return false;
}

pub fn inputFields(self: *const Login) ?*Fields {
    return switch (self.state) {
        .awaiting_session, .cancelling, .starting => null,
        else => self.fields,
    };
}

pub fn isWaitingForPrompt(self: *const Login) bool {
    return self.state == .authenticating and self.fields.prompt == null;
}

pub const Update = union(enum) {
    unchanged,
    changed,
    cancelled,
    auth_failed,
    authenticated,
    /// Borrows the username and session ID.
    accepted: ?struct { user: []const u8, session: Session.Id },
};

pub fn update(self: *Login, now_ms: i64) !Update {
    if (self.state == .disconnected) return .unchanged;
    var update_result: Update = .unchanged;
    for (0..event_capacity) |_| {
        var incoming = (self.reader.poll() catch {
            try self.disconnected();
            return .changed;
        }) orelse break;
        defer incoming.deinit();
        switch (try self.handleEvent(incoming.event, now_ms)) {
            .unchanged => {},
            .changed => update_result = .changed,
            else => |result| return result,
        }
    }
    if (self.state != .countdown) return update_result;
    switch (self.state.countdown.update(now_ms)) {
        .unchanged => return update_result,
        .changed => return .changed,
        .expired => {
            self.reset();
            try self.beginAuthentication(.autologin);
            return .changed;
        },
    }
}

/// Returns true if the layout needs refreshing.
pub fn handle(self: *Login, order: *const Fields.FieldList, key: Key) !bool {
    switch (self.state) {
        .authenticating, .retry_session => {
            if (key.matches(Key.escape, .{})) {
                try self.cancel();
                return true;
            }
            if (self.isWaitingForPrompt()) return false;
            if (self.state == .retry_session and key.matches(Key.enter, .{})) {
                try self.startSession();
                return true;
            }
        },
        else => {},
    }
    const before = self.fields.inputState();
    const text = try self.fields.handle(order, key) orelse
        return self.fields.inputChanged(before);
    try self.submit(text);
    return true;
}

fn submit(self: *Login, text: []const u8) !void {
    const fields = self.fields;
    switch (self.state) {
        .idle => {
            if (fields.sessions.current() == null) {
                return fields.addError(locale.mark("No sessions available"));
            }
            const user = try self.allocator.dupeSentinel(u8, text, 0);
            try self.beginAuthentication(.{ .user = user });
        },
        .authenticating => {
            self.send(.{ .auth_response = text }) catch |err| {
                fields.clearResponse();
                return self.sendFailed(err);
            };
            fields.clearPrompt();
        },
        else => {},
    }
}

fn beginAuthentication(self: *Login, attempt: Attempt) !void {
    const request: ipc.Event = .{ .start_auth = switch (attempt) {
        .user => |user| .{ .user = .{ .user = user, .locale = self.pam_locale } },
        .autologin => .autologin,
    } };
    self.send(request) catch |err| {
        if (attempt == .user) self.allocator.free(attempt.user);
        return self.sendFailed(err);
    };
    self.state = .{ .authenticating = attempt };
    self.fields.info_line.beginPam(self.fields.allocator);
    self.fields.setFocus(null);
}

fn handleEvent(self: *Login, event: ipc.Event, now_ms: i64) !Update {
    const fields = self.fields;
    switch (event) {
        .autologin => |offer| {
            if (self.state != .requesting_autologin) return .unchanged;
            if (offer) |settings| {
                self.state = .{ .countdown = .{
                    .user = try displayText(self.allocator, settings.user),
                    .deadline_ms = now_ms + @as(i64, settings.timeout_seconds) * std.time.ms_per_s,
                    .seconds = settings.timeout_seconds,
                } };
                fields.setFocus(null);
            } else {
                self.reset();
            }
        },
        .auth_message => |msg| if (self.state == .authenticating) {
            const text = try displayText(fields.allocator, msg.message);
            errdefer fields.allocator.free(text);
            if (std.mem.allEqual(u8, text, ' ')) {
                fields.allocator.free(text);
                return .unchanged;
            }
            try fields.info_line.append(fields.allocator, .{
                .err = msg.is_error,
                .message = .{ .owned = text },
            });
        },
        .auth_prompt => |prompt| if (self.state == .authenticating) {
            fields.showPrompt(try displayText(fields.allocator, prompt.message), prompt.echo);
        },
        .auth_result => |result| {
            // A result can race with Escape. Wait for the cancellation acknowledgement.
            if (self.state != .authenticating) return .unchanged;
            if (result == .success) {
                fields.clearPrompt();
                fields.info_line.clearPam(fields.allocator);
                const attempt = self.state.authenticating;
                self.state = .{ .awaiting_session = attempt };
                return .authenticated;
            }

            try self.failAuthentication(locale.mark("Authentication failed"));
            return .auth_failed;
        },
        .login_cancelled => {
            const result: Update = switch (self.state) {
                .cancelling => .cancelled,
                .authenticating, .awaiting_session => .changed,
                else => return .unchanged,
            };
            self.returnToIdle();
            fields.info_line.clearPam(fields.allocator);
            return result;
        },
        .err => |err| {
            const failed = locale.mark("Login failed");
            switch (self.state) {
                .cancelling => return .unchanged,
                .authenticating => {
                    try self.failAuthentication(failed);
                    return .changed;
                },
                .starting => |attempt| {
                    if (attempt == .autologin) {
                        try self.cancel();
                    } else if (err.code == .invalid_request) {
                        // Keep the username across session retries.
                        self.state = .{ .retry_session = attempt.user };
                        fields.setFocus(.session);
                        const msg = locale.mark("Session rejected. Press Enter to retry.");
                        try fields.addError(msg);
                        return .changed;
                    } else self.returnToIdle();
                },
                else => self.returnToIdle(),
            }
            try fields.addError(failed);
        },
        .session_accepted => {
            if (self.state != .starting) return .unchanged;
            return .{ .accepted = switch (self.state.starting) {
                .autologin => null,
                .user => |user| .{ .user = user, .session = fields.sessions.current().?.id },
            } };
        },
        else => return .unchanged,
    }
    return .changed;
}

fn returnToIdle(self: *Login) void {
    self.reset();
    self.fields.returnToUsername();
}

fn failAuthentication(self: *Login, message: [:0]const u8) !void {
    self.returnToIdle();
    if (!self.fields.info_line.selectLastError()) try self.fields.addError(message);
}

pub fn cancel(self: *Login) !void {
    self.reset();
    self.fields.clearPrompt();
    self.send(.login_cancel) catch |err| return self.sendFailed(err);
    self.state = .cancelling;
    self.fields.setFocus(null);
}

pub fn startSession(self: *Login) !void {
    var request: ?ipc.SessionRequest = null;
    const attempt: Attempt = switch (self.state) {
        .awaiting_session => |attempt| attempt,
        .retry_session => |user| .{ .user = user },
        else => unreachable,
    };
    if (attempt == .user) {
        const session = self.fields.sessions.current().?;
        self.state = .{ .retry_session = attempt.user };
        if (session.request == .custom) {
            self.setSessionEnv(session) catch |err| return self.sendFailed(err);
        }
        request = session.request;
    }

    self.send(.{ .start_session = request }) catch |err| return self.sendFailed(err);
    self.state = .{ .starting = attempt };
    self.fields.setFocus(null);
}

fn setSessionEnv(self: *const Login, session: Session) !void {
    try self.send(.{ .set_session_env = .{
        .key = "XDG_SESSION_TYPE",
        .value = @tagName(session.kind),
    } });
    if (session.id != .desktop) return;
    try self.send(.{ .set_session_env = .{
        .key = "XDG_SESSION_DESKTOP",
        .value = session.id.desktop,
    } });
    try self.send(.{ .set_session_env = .{
        .key = "XDG_CURRENT_DESKTOP",
        .value = session.desktop_names,
    } });
}

fn send(self: *const Login, event: ipc.Event) !void {
    return self.connection.writeEvent(self.io, &event);
}

fn sendFailed(self: *Login, err: anyerror) !void {
    switch (err) {
        error.EventTooLarge => try self.fields.addError(locale.mark("Login request is too long")),
        else => try self.disconnected(),
    }
}

fn disconnected(self: *Login) !void {
    const fields = self.fields;
    self.reset();
    self.state = .disconnected;
    self.connection.interrupt(self.io);
    fields.returnToUsername();
    fields.info_line.clearPam(fields.allocator);
    try fields.addError(locale.mark("Lost connection to the login daemon"));
}

fn displayText(allocator: std.mem.Allocator, message: []const u8) ![]u8 {
    const text = try allocator.dupe(u8, message);
    // Each message occupies one row. Replace control characters and invalid UTF-8.
    var i: usize = 0;
    while (i < text.len) {
        const ch = terminal.decodeUtf8(text[i..]) orelse {
            text[i] = '?';
            i += 1;
            continue;
        };
        if (terminal.isControl(ch.codepoint)) {
            @memset(text[i..][0..ch.len], ' ');
        }
        i += ch.len;
    }
    return text;
}
