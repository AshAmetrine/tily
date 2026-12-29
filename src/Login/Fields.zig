const std = @import("std");
const tb = @import("termbox2");
const ipc = @import("zgsld").ipc;
const Key = tb.Event.Key;
const Config = @import("../Config.zig");
const LoginState = @import("../LoginState.zig");
const locale = @import("../Locale.zig");
const InfoLine = @import("../InfoLine.zig");
const Input = @import("../Input.zig");
const ListCursor = @import("../list_cursor.zig").ListCursor;

const Fields = @This();

pub const response_capacity = 512;

allocator: std.mem.Allocator,
opts: Options,
info_line: InfoLine = .{},
sessions: ListCursor(Session) = .{ .wrap = true },
users: ListCursor(UserChoice) = .{ .wrap = true },
remembered: LoginState = .{},
session_overridden: bool = false,
username: Input = .{},
prompt: ?Prompt = null,
prompt_revealed: bool = false,
response: Input,
editing_other_user: bool = false,
focus: ?Field = .username,
keymap: ?usize = null,

pub const Session = struct {
    id: []const u8,
    request: ipc.SessionRequest,
    kind: ipc.DesktopSession.Kind,
    label: union(enum) { literal: []const u8, msgid: [:0]const u8 },

    // ZGSLD sets SHELL and HOME for the authenticated account before running argv.
    pub const shell: Session = .{
        .id = "shell",
        .kind = .tty,
        // TRANSLATORS: Session that opens the user's login shell.
        .label = .{ .msgid = locale.mark("Shell") },
        .request = .{ .custom = .{
            .session_type = .command,
            .argv = &.{ "/bin/sh", "-c", "exec \"${SHELL:-/bin/sh}\" -l" },
        } },
    };

    pub fn text(self: Session) []const u8 {
        return switch (self.label) {
            .literal => |label| label,
            .msgid => |msgid| locale.gettext(msgid),
        };
    }

    pub fn kindLabel(kind: ipc.DesktopSession.Kind) []const u8 {
        return switch (kind) {
            .wayland => "Wayland",
            .x11 => "X11",
            // TRANSLATORS: Session type label for shell and other terminal sessions.
            .tty => locale.gettext("Other"),
        };
    }
};

pub const UserChoice = union(enum) {
    account: []const u8,
    other,

    pub fn lessThan(_: void, a: UserChoice, b: UserChoice) bool {
        return std.mem.lessThan(u8, a.account, b.account);
    }

    pub fn text(self: UserChoice) []const u8 {
        return switch (self) {
            .account => |name| name,
            // TRANSLATORS: Picker entry that opens a field for typing a username.
            .other => locale.gettext("Other..."),
        };
    }
};

pub const Field = enum { info_line, session, username, prompt };

pub const FieldList = struct {
    buffer: [std.enums.values(Field).len]Field = undefined,
    len: usize = 0,

    pub fn items(self: *const FieldList) []const Field {
        return self.buffer[0..self.len];
    }

    fn indexOf(self: *const FieldList, field: ?Field) ?usize {
        return std.mem.findScalar(Field, self.items(), field orelse return null);
    }

    pub fn contains(self: *const FieldList, field: Field) bool {
        return self.indexOf(field) != null;
    }

    fn previous(self: *const FieldList, current: ?Field, wrap: bool) Field {
        const last = self.len - 1;
        const i = self.indexOf(current) orelse return self.buffer[last];
        return self.buffer[if (wrap and i == 0) last else i -| 1];
    }

    fn next(self: *const FieldList, current: ?Field, wrap: bool) Field {
        const i = self.indexOf(current) orelse return self.buffer[0];
        return self.buffer[if (wrap) (i + 1) % self.len else @min(i + 1, self.len - 1)];
    }

    pub fn append(self: *FieldList, field: Field) void {
        if (self.contains(field)) return;
        self.buffer[self.len] = field;
        self.len += 1;
    }
};
const Prompt = struct {
    text: []u8,
    echo: bool,

    pub fn label(self: Prompt) []const u8 {
        return std.mem.trimEnd(u8, self.text, ": ");
    }
};

const Options = struct {
    username_mode: Config.UsernameOptions.Mode = .picker,
    default_session: ?[]const u8 = null,
};

/// Borrows response_buffer until deinit.
pub fn init(allocator: std.mem.Allocator, response_buffer: []u8, opts: Options) Fields {
    return .{
        .allocator = allocator,
        .opts = opts,
        .response = .{ .input = .initBuffer(response_buffer) },
    };
}

pub fn deinit(self: *Fields) void {
    self.clearPrompt();
    self.username.deinit(self.allocator);
    self.users.deinit(self.allocator);
    self.sessions.deinit(self.allocator);
    self.info_line.deinit(self.allocator);
}

pub fn restoreLastLogin(self: *Fields) !void {
    if (self.opts.username_mode == .picker) {
        if (self.remembered.last_user) |last_user| {
            for (self.users.list.items, 0..) |choice, i| {
                if (choice == .account and std.mem.eql(u8, choice.account, last_user)) {
                    self.users.idx = i;
                    break;
                }
            }
        }
        self.restorePickedSession();
        return;
    }

    const username = self.remembered.last_user orelse return self.restoreSession(null);
    for (username) |byte| {
        if (!std.ascii.isPrint(byte)) return self.restoreSession(null);
    }
    try self.username.input.appendSlice(self.allocator, username);
    self.username.moveEnd();
    self.restoreSession(username);
}

fn restorePickedSession(self: *Fields) void {
    self.session_overridden = false;
    self.restoreSession(switch (self.userChoice() orelse .other) {
        .account => |name| name,
        .other => null,
    });
}

fn restoreSession(self: *Fields, username: ?[]const u8) void {
    self.sessions.idx = 0;
    const remembered = if (username) |name| self.remembered.sessions.map.get(name) else null;
    if (remembered == null and self.opts.default_session == null) return;

    for (self.sessions.list.items, 0..) |session, i| {
        if (remembered) |id| {
            if (std.mem.eql(u8, session.id, id)) {
                self.sessions.idx = i;
                return;
            }
        }
        if (self.opts.default_session) |id| {
            if (session.request == .desktop and std.mem.eql(u8, session.request.desktop, id)) {
                self.sessions.idx = i;
            }
        }
    }
}

pub fn addError(self: *Fields, message: [:0]const u8) !void {
    try self.info_line.append(self.allocator, .{
        .err = true,
        .message = .{ .msgid = message },
    });
}

pub fn setFocus(self: *Fields, field: ?Field) void {
    if (self.focus == field) return;
    self.focus = field;
    self.keymap = null;
}

pub fn selectKeymap(self: *Fields, mode: ?usize) void {
    if (self.focusedInput() != null) self.keymap = mode;
}

pub fn showPrompt(self: *Fields, text: []u8, echo: bool) void {
    self.clearPrompt();
    self.prompt = .{ .text = text, .echo = echo };
    self.setFocus(.prompt);
}

pub fn clearPrompt(self: *Fields) void {
    const prompt = self.prompt orelse return;
    self.allocator.free(prompt.text);
    self.prompt = null;
    self.clearResponse();
    if (self.focus == .prompt) self.setFocus(null);
}

pub const Username = struct {
    mode: Config.UsernameMode,
    has_input: bool,
};

pub const InputState = struct {
    focus: ?Field,
    username: Username,
    has_response: bool,
};

pub fn inputState(self: *const Fields) InputState {
    return .{
        .focus = self.focus,
        .username = if (self.userChoice()) |choice|
            .{ .mode = .picker, .has_input = choice == .account }
        else
            .{ .mode = .input, .has_input = self.username.input.items.len != 0 },
        .has_response = self.response.input.items.len != 0,
    };
}

pub fn inputChanged(self: *const Fields, before: InputState) bool {
    return !std.meta.eql(before, self.inputState());
}

pub fn clearResponse(self: *Fields) void {
    self.prompt_revealed = false;
    self.response.clear();
    if (self.focus == .prompt) self.keymap = null;
}

pub fn returnToUsername(self: *Fields) void {
    self.clearPrompt();
    self.setFocus(.username);
}

pub const Direction = enum { up, down, left, right };

pub fn navigate(self: *Fields, order: *const FieldList, direction: Direction) void {
    if (order.len == 0) return;
    switch (direction) {
        .up => return self.setFocus(order.previous(self.focus, false)),
        .down => return self.setFocus(order.next(self.focus, false)),
        .left, .right => {},
    }
    if (self.focusedInput()) |input| {
        if (direction == .left) input.left() else input.right();
        return;
    }
    switch (self.focus orelse return) {
        .username => if (moveSelection(&self.users, direction)) self.restorePickedSession(),
        .info_line => _ = moveSelection(&self.info_line.messages, direction),
        .session => {
            if (moveSelection(&self.sessions, direction)) self.session_overridden = true;
        },
        .prompt => {},
    }
}

fn moveSelection(cursor: anytype, direction: Direction) bool {
    return if (direction == .left) cursor.prev() else cursor.next();
}

/// Submitted text borrows from the account list or input buffer.
pub fn handle(self: *Fields, order: *const FieldList, key: Key) !?[]const u8 {
    if (order.len == 0) return null;
    if (key.matches(Key.tab, .{ .shift = true })) {
        self.setFocus(order.previous(self.focus, true));
        return null;
    }
    if (key.matches(Key.tab, .{})) {
        self.setFocus(order.next(self.focus, true));
        return null;
    }
    inline for (std.enums.values(Direction)) |direction| {
        if (key.matches(@field(Key, @tagName(direction)), .{})) {
            self.navigate(order, direction);
            return null;
        }
    }
    const field = self.focus orelse return null;
    if (key.matches(Key.enter, .{})) return switch (field) {
        .username => self.submitUsername(),
        .prompt => self.response.input.items,
        .info_line, .session => null,
    };

    const input = self.focusedInput() orelse return null;
    if (key.matches(Key.backspace, .{})) {
        input.backspace();
    } else if (field == .username and self.editing_other_user and key.matches(Key.escape, .{})) {
        self.editing_other_user = false;
        self.keymap = null;
    } else if (!key.mods.ctrl and !key.mods.alt) {
        if (field == .username) {
            try input.insertAscii(self.allocator, key.codepoint);
        } else {
            input.insertCodepointBounded(key.codepoint);
        }
    }
    return null;
}

fn submitUsername(self: *Fields) ?[]const u8 {
    if (self.userChoice()) |choice| switch (choice) {
        .account => |name| return name,
        .other => {
            self.editing_other_user = true;
            return null;
        },
    };
    const text = self.username.input.items;
    if (text.len == 0) return null;
    if (!self.session_overridden) self.restoreSession(text);
    return text;
}

pub fn userChoice(self: *const Fields) ?UserChoice {
    if (self.opts.username_mode != .picker or self.editing_other_user) return null;
    return self.users.current();
}

pub fn focusedInput(self: *Fields) ?*Input {
    return switch (self.focus orelse return null) {
        .username => if (self.userChoice() == null) &self.username else null,
        .prompt => if (self.prompt != null) &self.response else null,
        else => null,
    };
}
