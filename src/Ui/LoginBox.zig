const std = @import("std");
const tb = @import("termbox2");
const ipc = @import("zgsld").ipc;
const locale = @import("../locale.zig");
const terminal = @import("../terminal.zig");
const Rect = terminal.Rect;
const Login = @import("../Login.zig");
const Fields = Login.Fields;
const Session = Login.Session;
const Layout = @import("Layout.zig");
const View = @import("View.zig");

const LoginBox = @This();

options: LayoutOptions = .{},
bg: terminal.Attributes.AttributeSet = .{},
border: Rect.BorderOpts = .{},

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

const FieldLayout = struct {
    content: Rect,
    session_y: ?u31,
    username_y: u31,
    response_y: u31,
};

fn fieldLayout(self: *const LoginBox, interior: Rect, has_session: bool) FieldLayout {
    // Count the response even when no PAM prompt is active.
    const compact_rows: u31 = if (has_session) 4 else 3;
    const spaced_rows = 2 * compact_rows - 1;
    var content = interior.insetBy(self.options.padding);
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

pub fn layout(self: *const LoginBox, screen: Rect) Rect {
    const box = self.options;
    const width = @min(screen.width, box.width);
    const height = box.height orelse (9 +| box.padding.top +| box.padding.bottom);
    const rows = @min(screen.height, height);
    return .{
        .x = screen.x + (screen.width - width) / 2,
        .y = screen.y + (screen.height - rows) / 2,
        .width = width,
        .height = rows,
    };
}

pub fn resolve(box: *const LoginBox, view: View, bounds: Rect) Layout.Item {
    return .{
        .bounds = bounds,
        .fields = box.stockFields(view, bounds),
        .collision = bounds.width >= 2 and bounds.height >= 2,
    };
}

const Columns = struct {
    label_width: u31,
    value_x: u31,
};

fn fieldColumns(
    self: *const LoginBox,
    width: u31,
    user_label: []const u8,
    has_session: bool,
) !Columns {
    // Leave room for one value cell and the right arrow.
    const max_x = width -| 2;
    const gutter = @min(2, max_x);
    const limit = max_x -| gutter -| 1;
    var label_width = (try terminal.clipLine(user_label, limit)).width;
    if (has_session) {
        for (std.enums.values(ipc.DesktopSession.Kind)) |kind| {
            const kind_width = (try terminal.clipLine(Session.kindLabel(kind), limit)).width;
            label_width = @max(label_width, kind_width);
        }
    }
    const min_x = gutter + label_width + @as(u31, @intFromBool(label_width != 0));
    const value_x = std.math.clamp(self.options.input_column, min_x, max_x);
    return .{ .label_width = value_x -| gutter -| 1, .value_x = value_x };
}

pub fn drawScene(self: *const LoginBox, win: Rect) !void {
    try win.drawBorder(self.border);
    try self.drawBackground(win);
}

pub fn drawBackground(self: *const LoginBox, win: Rect) !void {
    try win.inset(1).fill(' ', .{ .bg = self.bg });
}

fn drawBorderTitle(self: *const LoginBox, win: Rect, row: u31, title: []const u8) !void {
    // Leave room for both corners and a space on either side of the title.
    const clipped = try terminal.clipLine(title, win.width -| 4);
    if (clipped.width == 0) return;

    const attrs = self.border.attrs;
    try win.setCell(1, row, ' ', attrs);
    try win.write(2, row, attrs, clipped.text);
    try win.setCell(clipped.width + 2, row, ' ', attrs);
}

fn drawLabel(
    content: Rect,
    y: u31,
    label: []const u8,
    width: u31,
    attrs: terminal.Attributes,
) !void {
    if (width == 0 or label.len == 0) return;
    const clipped = try terminal.clipLine(label, width);
    try content.write(0, y, attrs, clipped.text);
}

fn stockFields(self: *const LoginBox, view: View, win: Rect) Fields.FieldList {
    var fields: Fields.FieldList = .{};
    if (view.autologin != null) return fields;
    const inputs = view.fields;
    const layout_fields = self.fieldLayout(win.inset(1), inputs.sessions.current() != null);
    const content = layout_fields.content;
    if (content.isEmpty()) return fields;
    if ((inputs.prompt == null or content.height > 1) and !inputs.info_line.isEmpty()) {
        fields.append(.info_line);
    }
    if (layout_fields.session_y != null) fields.append(.session);
    if (!view.username_locked and layout_fields.username_y < content.height) {
        fields.append(.username);
    }
    if (inputs.prompt != null) fields.append(.prompt);
    return fields;
}

pub fn drawForeground(
    self: *const LoginBox,
    view: View,
    win: Rect,
    keymap_label: ?[]const u8,
) !void {
    try self.drawContent(view, win);
    if (win.height < 2) return;
    if (self.options.title) |title| try self.drawBorderTitle(win, 0, title);
    if (self.options.show_keymap) {
        if (keymap_label) |label| try self.drawBorderTitle(win, win.height - 1, label);
    }
}

pub fn drawContent(self: *const LoginBox, view: View, win: Rect) !void {
    if (view.hide_fields) return tb.hideCursor();
    const inputs = view.fields;
    const interior = win.inset(1);
    const attrs: terminal.Attributes = .{ .bg = self.bg };

    const fields = self.fieldLayout(interior, inputs.sessions.current() != null);
    const content = fields.content;
    if (content.isEmpty()) return tb.hideCursor();
    if (view.autologin) |countdown| {
        const gap: u31 = if (content.height >= 3) 2 else 1;
        const countdown_y = (content.height -| (gap + 1)) / 2;
        const hint_y = @min(countdown_y + gap, content.height - 1);
        if (countdown_y < hint_y) {
            const row = try content.row(0, countdown_y);
            try terminal.drawListLine(row, countdown.message, attrs, .{ .alignment = .center });
        }
        const row = try content.row(0, hint_y);
        try terminal.drawListLine(row, countdown.cancel_hint, attrs, .{ .alignment = .center });
        return tb.hideCursor();
    }
    if (view.notice != null or inputs.prompt == null or content.height > 1) {
        try view.drawField(.info_line, content, attrs);
    }

    // TRANSLATORS: Label for the username field.
    const user_label = locale.gettext("User");
    const columns = try self.fieldColumns(content.width, user_label, fields.session_y != null);
    const prompt_y = @min(fields.response_y, content.height - 1);

    if (fields.session_y) |y| {
        const session = inputs.sessions.current().?;
        const session_label = Session.kindLabel(session.kind);
        try drawLabel(content, y, session_label, columns.label_width, attrs);
        const x = if (inputs.sessions.hasNext()) columns.value_x -| 2 else columns.value_x;
        const row = try content.row(x, y);
        try view.drawField(.session, row, attrs);
    }
    if (inputs.prompt != null and prompt_y <= fields.username_y) {
        return drawResponse(view, content, prompt_y, columns.value_x, attrs);
    }
    if (content.height <= fields.username_y) return tb.hideCursor();

    try drawLabel(content, fields.username_y, user_label, columns.label_width, attrs);
    const username_focused = !view.username_locked and
        (inputs.focus == .username or (inputs.focus == .session and fields.session_y == null));
    const arrows = !view.username_locked and inputs.users.hasNext();
    const picker = arrows and inputs.userChoice() != null;
    const x = if (picker) columns.value_x -| 2 else columns.value_x;
    const row = try content.row(x, fields.username_y);
    const caret = try view.drawUsername(row, attrs, arrows, username_focused);
    if (inputs.prompt != null) {
        return drawResponse(view, content, prompt_y, columns.value_x, attrs);
    }
    if (!caret) try tb.hideCursor();
}

fn drawResponse(
    view: View,
    content: Rect,
    y: u31,
    value_x: u31,
    attrs: terminal.Attributes,
) !void {
    // Leave room for a gap, a response character, and the cursor.
    const label = try terminal.clipLine(view.fields.prompt.?.label(), content.width -| 3);
    if (label.text.len != 0) try content.write(0, y, attrs, label.text);
    const x = @max(value_x, label.width + @as(u31, @intFromBool(label.width != 0)));
    const row = try content.row(x, y);
    try view.drawField(.prompt, row, attrs);
    if (view.fields.focus != .prompt) try tb.hideCursor();
}
