const std = @import("std");
const ipc = @import("zgsld").ipc;
const Config = @import("../Config.zig");
const desktop = @import("../desktop.zig");
const locale = @import("../locale.zig");

const Session = @This();

id: Id,
request: ipc.SessionRequest,
kind: ipc.DesktopSession.Kind,
label: union(enum) { literal: []const u8, msgid: [:0]const u8 },
desktop_names: []const u8 = "",

pub const Id = union(enum) {
    desktop: []const u8,
    custom: []const u8,
    shell,

    pub fn eql(a: Id, b: Id) bool {
        return switch (a) {
            .desktop => |id| b == .desktop and std.mem.eql(u8, id, b.desktop),
            .custom => |id| b == .custom and std.mem.eql(u8, id, b.custom),
            .shell => b == .shell,
        };
    }
};

// ZGSLD sets SHELL and HOME for the authenticated account before running argv.
pub const shell: Session = .{
    .id = .shell,
    .kind = .tty,
    // TRANSLATORS: Session that opens the user's login shell.
    .label = .{ .msgid = locale.mark("Shell") },
    .request = .{ .custom = .{
        .session_type = .command,
        .argv = &.{ "/bin/sh", "-c", "exec \"${SHELL:-/bin/sh}\" -l" },
    } },
};

pub fn fromEntry(session: desktop.Session) Session {
    return .{
        .id = .{ .desktop = session.id },
        .request = .{ .custom = .{
            .session_type = .command,
            .argv = session.entry.argv,
        } },
        .kind = .wayland,
        .label = .{ .literal = session.entry.name },
        .desktop_names = if (session.entry.desktop_names) |names| names.value else "",
    };
}

pub fn fromDaemon(session: ipc.DesktopSession) Session {
    return .{
        .id = .{ .desktop = session.id },
        .request = .{ .desktop = session.id },
        .kind = session.kind,
        .label = .{ .literal = session.name },
    };
}

pub fn fromConfig(session: Config.Session) Session {
    return .{
        .id = .{ .custom = session.id },
        .request = .{ .custom = .{
            .session_type = if (session.type == .x11) .x11 else .command,
            .argv = session.argv,
        } },
        .kind = session.type,
        .label = .{ .literal = session.label orelse session.id },
    };
}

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
