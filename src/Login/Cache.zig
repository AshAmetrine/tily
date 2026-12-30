const std = @import("std");
const Session = @import("Session.zig");

const Cache = @This();

pub const directory = "/var/lib/tily";
const filename = "state.json";

last_user: ?[]const u8 = null,
sessions: std.json.ArrayHashMap(Session.Id) = .{},

/// The returned cache borrows from the arena.
pub fn load(dir: std.Io.Dir, io: std.Io, arena: std.mem.Allocator) !Cache {
    const text = dir.readFileAlloc(io, filename, arena, .unlimited) catch |err| switch (err) {
        error.FileNotFound => return .{},
        else => return err,
    };
    return std.json.parseFromSliceLeaky(Cache, arena, text, .{}) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => {
            std.log.warn("Ignoring malformed login state ({t})", .{err});
            return .{};
        },
    };
}

pub fn save(
    dir: std.Io.Dir,
    io: std.Io,
    allocator: std.mem.Allocator,
    username: []const u8,
    session: Session.Id,
) !void {
    // Keep the lock on a separate file so it survives replacement of state.json.
    const lock = try dir.createFile(io, "state.lock", .{
        .truncate = false,
        .lock = .exclusive,
        .permissions = .fromMode(0o600),
    });
    defer lock.close(io);

    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    var cache = try load(dir, io, arena);
    cache.last_user = username;
    try cache.sessions.map.put(arena, username, session);

    var file = try dir.createFileAtomic(io, filename, .{
        .permissions = .fromMode(0o600),
        .replace = true,
    });
    defer file.deinit(io);
    var buffer: [1024]u8 = undefined;
    var writer = file.file.writer(io, &buffer);
    const json = std.json.fmt(cache, .{ .whitespace = .indent_2 });
    writer.interface.print("{f}\n", .{json}) catch return writer.err.?;
    try writer.flush();
    try file.replace(io);
}
