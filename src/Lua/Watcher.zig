const std = @import("std");
const zlua = @import("zlua");

const Watcher = @This();

const Stat = struct {
    inode: std.Io.File.INode,
    size: u64,
    mtime: std.Io.Timestamp,

    fn read(io: std.Io, path: []const u8) ?Stat {
        const stat = std.Io.Dir.cwd().statFile(io, path, .{}) catch return null;
        return .{ .inode = stat.inode, .size = stat.size, .mtime = stat.mtime };
    }
};

arena: std.heap.ArenaAllocator,
io: std.Io,
files: std.StringArrayHashMapUnmanaged(?Stat) = .empty,
pending: bool = false,
changed: bool = false,
message: ?[]const u8 = null,

pub fn reportError(self: *Watcher, comptime fmt: []const u8, args: anytype) void {
    if (self.message != null) return;
    self.message = self.arena.allocator().print(fmt, args) catch "Out of memory";
}

fn add(self: *Watcher, path: []const u8) !void {
    if (self.files.contains(path)) return;
    const allocator = self.arena.allocator();
    const copy = try allocator.dupe(u8, path);
    try self.files.putNoClobber(allocator, copy, Stat.read(self.io, path));
}

pub fn install(self: *Watcher, lua: *zlua.Lua, path: []const u8) !void {
    try self.add(path);

    // Record the path before the loader compiles it, even if it has a syntax error.
    try lua.loadString(
        \\local watch = ...
        \\local package = package
        \\local loader = package.loaders[2]
        \\package.loaders[2] = function(name)
        \\    local path = package.searchpath(name, package.path)
        \\    if path then
        \\        watch(path)
        \\    else
        \\        -- Creating a missing module should also fix a failed reload.
        \\        local module = name:gsub("%.", "/")
        \\        for pattern in package.path:gmatch("[^;]+") do
        \\            watch(pattern:gsub("%?", function() return module end))
        \\        end
        \\    end
        \\    return loader(name)
        \\end
    );
    lua.pushLightUserdata(self);
    lua.pushClosure(zlua.wrap(watchModule), 1);
    try lua.protectedCall(.{ .args = 1 });
}

fn watchModule(lua: *zlua.Lua) i32 {
    const self = lua.toUserdata(Watcher, zlua.Lua.upvalueIndex(1)) catch unreachable;
    const path = lua.toString(1) catch return 0;
    self.add(path) catch lua.raiseErrorStr("Unable to watch Lua module", .{});
    return 0;
}

pub fn poll(self: *Watcher) bool {
    var modified = false;
    for (self.files.keys(), self.files.values()) |path, *previous| {
        const stat = Stat.read(self.io, path);
        if (std.meta.eql(previous.*, stat)) continue;
        previous.* = stat;
        modified = true;
    }
    // Wait for a quiet poll so a burst of writes only runs startup commands once.
    self.changed = self.pending and !modified;
    self.pending = modified;
    return self.changed;
}
