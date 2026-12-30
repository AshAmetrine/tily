const std = @import("std");
const zgsld = @import("zgsld");

pub const Session = struct {
    id: []const u8,
    entry: zgsld.desktop.Entry,

    fn lessThan(_: void, a: Session, b: Session) bool {
        return std.ascii.lessThanIgnoreCase(a.entry.name, b.entry.name);
    }
};

pub fn listSessions(
    arena: std.mem.Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
) ![]const Session {
    var sessions: std.array_hash_map.String(Session) = .empty;

    const dirs = env.get("XDG_DATA_DIRS") orelse "";
    const paths = if (dirs.len == 0) "/usr/local/share:/usr/share" else dirs;
    var it = std.mem.splitBackwardsScalar(u8, paths, ':');
    while (it.next()) |base| {
        if (!std.Io.Dir.path.isAbsolute(base)) continue;

        const path = try std.Io.Dir.path.join(arena, &.{ base, "wayland-sessions" });
        const dir = std.Io.Dir.openDirAbsolute(io, path, .{ .iterate = true }) catch |err|
            switch (err) {
                error.Canceled => return err,
                else => continue,
            };
        defer dir.close(io);

        var files = zgsld.desktop.Iterator.init(dir);
        while (files.next(io) catch |err| switch (err) {
            error.Canceled => return err,
            else => break,
        }) |filename| {
            const file = try std.Io.Dir.path.join(arena, &.{ path, filename });
            const entry = zgsld.desktop.Entry.parseFile(arena, io, file) catch |err|
                switch (err) {
                    error.OutOfMemory, error.Canceled => return err,
                    else => continue,
                };
            if (entry.hidden or entry.no_display) continue;

            const id = std.Io.Dir.path.stem(file);
            try sessions.put(arena, id, .{ .id = id, .entry = entry });
        }
    }

    const values = sessions.values();
    std.mem.sort(Session, values, {}, Session.lessThan);
    return values;
}
