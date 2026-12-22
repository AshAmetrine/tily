const std = @import("std");
const tb = @import("termbox2");
const ipc = @import("zgsld").ipc;
const Key = tb.Event.Key;
const Config = @import("Config.zig");
const LoginState = @import("LoginState.zig");
const locale = @import("Locale.zig");
const InfoLine = @import("InfoLine.zig");
const Input = @import("Input.zig");
const ListCursor = @import("list_cursor.zig").ListCursor;
const Terminal = @import("terminal.zig");
const Rect = Terminal.Rect;

const LoginBox = @This();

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
hide_fields: bool = false,

pub const Autologin = struct {
    user: []const u8,
    seconds: u16,
    message: []const u8,
    cancel_hint: []const u8,
};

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

    fn text(self: Session) []const u8 {
        return switch (self.label) {
            .literal => |label| label,
            .msgid => |msgid| locale.gettext(msgid),
        };
    }

    fn kindLabel(kind: ipc.DesktopSession.Kind) []const u8 {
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

    fn text(self: UserChoice) []const u8 {
        return switch (self) {
            .account => |name| name,
            // TRANSLATORS: Picker entry that opens a field for typing a username.
            .other => locale.gettext("Other..."),
        };
    }
};

pub const Field = enum { info_line, session, username, prompt };

pub const Fields = struct {
    buffer: [std.enums.values(Field).len]Field = undefined,
    len: usize = 0,

    pub fn items(self: *const Fields) []const Field {
        return self.buffer[0..self.len];
    }

    pub fn contains(self: *const Fields, field: Field) bool {
        return std.mem.findScalar(Field, self.items(), field) != null;
    }

    pub fn append(self: *Fields, field: Field) void {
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

pub const LayoutOptions = struct {
    /// Left-aligned text on the top border. Null leaves the border untitled.
    title: ?[]const u8 = null,
    /// Draw the active keymap's display label on the bottom border.
    show_keymap: bool = false,
    width: u31 = 49,
    /// Null sizes the box to the layout and vertical padding.
    height: ?u31 = null,
    padding: Rect.InsetByOptions = .{
        .left = 2,
        .right = 2,
        .top = 1,
        .bottom = 1,
    },
    /// Minimum value column from the padded left edge. Zero fits the labels.
    input_column: u31 = 10,
};

const Options = struct {
    box: LayoutOptions = .{},
    username_mode: Config.UsernameOptions.Mode = .picker,
    prompt_mask: ?u21,
    default_session: ?[]const u8 = null,
    bg: Terminal.Attributes.AttributeSet = .{},
    error_fg: Terminal.Attributes.AttributeSet,
    border: Rect.BorderOpts = .{},
};

/// Borrows response_buffer until deinit.
pub fn init(allocator: std.mem.Allocator, response_buffer: []u8, opts: Options) LoginBox {
    return .{
        .allocator = allocator,
        .opts = opts,
        .response = .{ .input = .initBuffer(response_buffer) },
    };
}

pub fn deinit(self: *LoginBox) void {
    self.clearPrompt();
    self.username.deinit(self.allocator);
    self.users.deinit(self.allocator);
    self.sessions.deinit(self.allocator);
    self.info_line.deinit(self.allocator);
}

pub fn restoreLastLogin(self: *LoginBox) !void {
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

fn restorePickedSession(self: *LoginBox) void {
    self.session_overridden = false;
    self.restoreSession(switch (self.userChoice() orelse .other) {
        .account => |name| name,
        .other => null,
    });
}

fn restoreSession(self: *LoginBox, username: ?[]const u8) void {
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

const FieldLayout = struct {
    content: Rect,
    session_y: ?u31,
    username_y: u31,
    response_y: u31,
};

fn fieldLayout(self: *const LoginBox, interior: Rect) FieldLayout {
    // Count the response even when no PAM prompt is active.
    const has_session = self.sessions.current() != null;
    const compact_rows: u31 = if (has_session) 4 else 3;
    const spaced_rows = 2 * compact_rows - 1;
    var content = interior.insetBy(self.opts.box.padding);
    if (content.height < compact_rows) {
        content.y = interior.y;
        content.height = interior.height;
    }
    if (content.width == 0) {
        content.x = interior.x;
        content.width = interior.width;
    }

    const step: u31 = if (content.height >= spaced_rows) 2 else 1;
    const session_y = if (has_session and content.height >= 3) step else null;
    const username_y = if (session_y != null) 2 * step else step;
    return .{
        .content = content,
        .session_y = session_y,
        .username_y = username_y,
        .response_y = username_y + step,
    };
}

pub fn addError(self: *LoginBox, message: [:0]const u8) !void {
    try self.info_line.append(self.allocator, .{
        .err = true,
        .message = .{ .msgid = message },
    });
}

pub fn showPrompt(self: *LoginBox, text: []u8, echo: bool) void {
    self.clearPrompt();
    self.prompt = .{ .text = text, .echo = echo };
    self.focus = .prompt;
}

pub fn clearPrompt(self: *LoginBox) void {
    const prompt = self.prompt orelse return;
    self.allocator.free(prompt.text);
    self.prompt = null;
    self.clearResponse();
    if (self.focus == .prompt) self.focus = null;
}

pub fn clearResponse(self: *LoginBox) void {
    self.prompt_revealed = false;
    self.response.clear();
}

pub fn returnToUsername(self: *LoginBox) void {
    self.clearPrompt();
    self.focus = .username;
}

pub fn fieldAvailable(self: *const LoginBox, field: Field, username_locked: bool) bool {
    return switch (field) {
        .info_line => !self.info_line.isEmpty(),
        .session => self.sessions.current() != null,
        .username => !username_locked,
        .prompt => self.prompt != null,
    };
}

pub fn stockFields(self: *const LoginBox, win: Rect, username_locked: bool) Fields {
    var fields: Fields = .{};
    const layout_fields = self.fieldLayout(win.inset(1));
    const content = layout_fields.content;
    if (content.isEmpty()) return fields;
    if ((self.prompt == null or content.height > 1) and !self.info_line.isEmpty()) {
        fields.append(.info_line);
    }
    if (layout_fields.session_y != null) fields.append(.session);
    if (!username_locked and layout_fields.username_y < content.height) {
        fields.append(.username);
    }
    if (self.prompt != null) fields.append(.prompt);
    return fields;
}

/// Returns submitted text borrowing from the account list or input buffer.
pub fn handle(self: *LoginBox, fields: []const Field, key: Key) !?[]const u8 {
    if (fields.len == 0) return null;

    const last = fields.len - 1;
    const index = if (self.focus) |focus|
        std.mem.findScalar(Field, fields, focus) orelse last
    else
        null;
    if (index) |i| self.focus = fields[i];

    if (key.matches(Key.tab, .{ .shift = true })) {
        const i = index orelse 0;
        self.focus = fields[if (i == 0) last else i - 1];
    } else if (key.matches(Key.tab, .{})) {
        self.focus = fields[((index orelse last) + 1) % fields.len];
    } else if (key.matches(Key.up, .{})) {
        self.focus = fields[(index orelse fields.len) -| 1];
    } else if (key.matches(Key.down, .{})) {
        self.focus = fields[if (index) |i| @min(i + 1, last) else 0];
    } else switch (self.focus orelse return null) {
        .username => return self.handleUsername(key),
        .prompt => {
            if (key.matches(Key.enter, .{})) return self.response.input.items;
            if (self.response.handleKey(key)) |ch| self.response.insertCodepointBounded(ch);
        },
        .info_line => _ = moveSelection(&self.info_line.messages, key),
        .session => {
            if (moveSelection(&self.sessions, key)) self.session_overridden = true;
        },
    }
    return null;
}

fn moveSelection(cursor: anytype, key: Key) bool {
    if (key.matches(Key.left, .{})) return cursor.prev();
    if (key.matches(Key.right, .{})) return cursor.next();
    return false;
}

fn userChoice(self: *const LoginBox) ?UserChoice {
    if (self.opts.username_mode != .picker or self.editing_other_user) return null;
    return self.users.current();
}

pub fn focusedInput(self: *LoginBox) ?*Input {
    return switch (self.focus orelse return null) {
        .username => if (self.userChoice() == null) &self.username else null,
        .prompt => if (self.prompt != null) &self.response else null,
        else => null,
    };
}

fn handleUsername(self: *LoginBox, key: Key) !?[]const u8 {
    if (self.userChoice()) |choice| {
        if (moveSelection(&self.users, key)) self.restorePickedSession();
        if (key.matches(Key.enter, .{})) switch (choice) {
            .account => |name| return name,
            .other => self.editing_other_user = true,
        };
        return null;
    }

    if (key.matches(Key.escape, .{})) {
        self.editing_other_user = false;
    } else if (key.matches(Key.enter, .{})) {
        const text = self.username.input.items;
        if (text.len == 0) return null;
        if (!self.session_overridden) self.restoreSession(text);
        return text;
    } else if (self.username.handleKey(key)) |ch| {
        if (std.math.cast(u8, ch)) |byte| try self.username.insert(self.allocator, byte);
    }
    return null;
}

pub fn layout(self: *const LoginBox, screen: Rect) Rect {
    const box = self.opts.box;
    const width = @min(screen.width, box.width);
    const height = @min(screen.height, box.height orelse (9 +| box.padding.top +| box.padding.bottom));
    return .{
        .x = screen.x + (screen.width - width) / 2,
        .y = screen.y + (screen.height - height) / 2,
        .width = width,
        .height = height,
    };
}

pub fn hasCollision(bounds: Rect) bool {
    return bounds.width >= 2 and bounds.height >= 2;
}

const Columns = struct {
    label_width: u31,
    value_x: u31,
};

fn fieldColumns(self: *const LoginBox, width: u31, user_label: []const u8, has_session: bool) !Columns {
    // Leave room for one value cell and the right arrow.
    const max_x = width -| 2;
    const gutter = @min(2, max_x);
    const limit = max_x -| gutter -| 1;
    var label_width = (try Terminal.clipLine(user_label, limit)).width;
    if (has_session) {
        for (std.enums.values(ipc.DesktopSession.Kind)) |kind| {
            const kind_width = (try Terminal.clipLine(Session.kindLabel(kind), limit)).width;
            label_width = @max(label_width, kind_width);
        }
    }
    const min_x = gutter + label_width + @as(u31, @intFromBool(label_width != 0));
    const value_x = std.math.clamp(self.opts.box.input_column, min_x, max_x);
    return .{ .label_width = value_x -| gutter -| 1, .value_x = value_x };
}

pub fn drawScene(self: *const LoginBox, win: Rect) !void {
    try win.drawBorder(self.opts.border);
    try self.drawBackground(win);
}

pub fn drawBackground(self: *const LoginBox, win: Rect) !void {
    try win.inset(1).fill(' ', .{ .bg = self.opts.bg });
}

pub fn drawForeground(
    self: *LoginBox,
    win: Rect,
    username_locked: bool,
    notice: ?[]const u8,
    autologin: ?Autologin,
    keymap_label: ?[]const u8,
) !void {
    try self.drawContent(win, username_locked, notice, autologin);
    if (win.height < 2) return;
    if (self.opts.box.title) |title| try self.drawBorderTitle(win, 0, title);
    if (self.opts.box.show_keymap) {
        if (keymap_label) |label| try self.drawBorderTitle(win, win.height - 1, label);
    }
}

pub fn drawContent(
    self: *LoginBox,
    win: Rect,
    username_locked: bool,
    notice: ?[]const u8,
    autologin: ?Autologin,
) !void {
    if (self.hide_fields) return tb.hideCursor();
    const interior = win.inset(1);
    const attrs: Terminal.Attributes = .{ .bg = self.opts.bg };

    const fields = self.fieldLayout(interior);
    const content = fields.content;
    if (content.isEmpty()) return tb.hideCursor();
    if (autologin) |countdown| {
        const gap: u31 = if (content.height >= 3) 2 else 1;
        const countdown_y = (content.height -| (gap + 1)) / 2;
        const hint_y = @min(countdown_y + gap, content.height - 1);
        if (countdown_y < hint_y) {
            const row = try content.row(0, countdown_y);
            try Terminal.drawListLine(row, countdown.message, attrs, .{ .alignment = .center });
        }
        const row = try content.row(0, hint_y);
        try Terminal.drawListLine(row, countdown.cancel_hint, attrs, .{ .alignment = .center });
        return tb.hideCursor();
    }
    if (notice != null or self.prompt == null or content.height > 1) {
        try self.drawField(.info_line, content, attrs, username_locked, notice);
    }

    // TRANSLATORS: Label for the username field.
    const user_label = locale.gettext("User");
    const columns = try self.fieldColumns(content.width, user_label, fields.session_y != null);
    const prompt_y = @min(fields.response_y, content.height - 1);

    if (fields.session_y) |y| {
        const session = self.sessions.current().?;
        const session_label = Session.kindLabel(session.kind);
        try drawLabel(content, y, session_label, columns.label_width, attrs);
        const x = if (self.sessions.hasNext()) columns.value_x -| 2 else columns.value_x;
        const row = try content.row(x, y);
        try self.drawField(.session, row, attrs, username_locked, notice);
    }
    if (self.prompt != null and prompt_y <= fields.username_y) {
        return self.drawResponse(content, prompt_y, columns.value_x, attrs);
    }
    if (content.height <= fields.username_y) return tb.hideCursor();

    try drawLabel(content, fields.username_y, user_label, columns.label_width, attrs);
    const username_focused = !username_locked and
        (self.focus == .username or (self.focus == .session and fields.session_y == null));
    const arrows = !username_locked and self.users.hasNext();
    const x = if (self.userChoice() != null and arrows) columns.value_x -| 2 else columns.value_x;
    const row = try content.row(x, fields.username_y);
    const caret = try self.drawUsername(row, attrs, arrows, username_focused);
    if (self.prompt != null) {
        return self.drawResponse(content, prompt_y, columns.value_x, attrs);
    }
    if (!caret) try tb.hideCursor();
}

fn drawUsername(
    self: *LoginBox,
    row: Rect,
    attrs: Terminal.Attributes,
    arrows: bool,
    focused: bool,
) !bool {
    if (self.userChoice()) |choice| {
        try drawPicker(row, choice.text(), attrs, focused, arrows);
        return false;
    }
    try self.username.draw(row, attrs, .ascii, focused);
    return focused;
}

/// Draw a native control without its label.
pub fn drawField(
    self: *LoginBox,
    field: Field,
    row: Rect,
    attrs: Terminal.Attributes,
    username_locked: bool,
    notice: ?[]const u8,
) !void {
    if (self.hide_fields) return;
    const focused = self.focus == field;
    switch (field) {
        .username => _ = try self.drawUsername(
            row,
            attrs,
            !username_locked and self.users.hasNext(),
            focused and !username_locked,
        ),
        .prompt => if (self.prompt) |prompt| {
            if (prompt.echo or self.prompt_revealed) {
                try self.response.draw(row, attrs, .utf8, focused);
            } else if (self.opts.prompt_mask) |mask| {
                try self.response.drawMasked(row, attrs, mask, focused);
            } else if (focused) {
                try row.setCursor(0, 0);
            }
        },
        .session => {
            const session = self.sessions.current() orelse return;
            try drawPicker(row, session.text(), attrs, focused, self.sessions.hasNext());
        },
        .info_line => if (notice) |text|
            try Terminal.drawListLine(row, text, attrs, .{ .alignment = .center })
        else
            try self.info_line.draw(row, attrs, focused, self.opts.error_fg),
    }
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

fn drawBorderTitle(self: *const LoginBox, win: Rect, row: u31, title: []const u8) !void {
    // Leave room for both corners and a space on either side of the title.
    const clipped = try Terminal.clipLine(title, win.width -| 4);
    if (clipped.width == 0) return;

    const attrs = self.opts.border.attrs;
    try win.setCell(1, row, ' ', attrs);
    try win.write(2, row, attrs, clipped.text);
    try win.setCell(clipped.width + 2, row, ' ', attrs);
}

fn drawLabel(
    content: Rect,
    y: u31,
    label: []const u8,
    width: u31,
    attrs: Terminal.Attributes,
) !void {
    if (width == 0 or label.len == 0) return;
    const clipped = try Terminal.clipLine(label, width);
    try content.write(0, y, attrs, clipped.text);
}

fn drawResponse(
    self: *LoginBox,
    content: Rect,
    y: u31,
    value_x: u31,
    attrs: Terminal.Attributes,
) !void {
    // Leave room for a gap, a response character, and the cursor.
    const label = try Terminal.clipLine(self.prompt.?.label(), content.width -| 3);
    if (label.text.len != 0) try content.write(0, y, attrs, label.text);
    const x = @max(value_x, label.width + @as(u31, @intFromBool(label.width != 0)));
    const row = try content.row(x, y);
    try self.drawField(.prompt, row, attrs, true, null);
    if (self.focus != .prompt) try tb.hideCursor();
}
