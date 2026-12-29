const std = @import("std");
const posix = std.posix;

const Commands = @This();
const log = std.log.scoped(.commands);

allocator: std.mem.Allocator,
io: std.Io,
dry_run: bool = false,
children: std.ArrayList(std.process.Child) = .empty,

pub fn deinit(self: *Commands) void {
    for (self.children.items) |*child| child.kill(self.io);
    self.children.deinit(self.allocator);
}

pub fn spawn(self: *Commands, argv: []const []const u8) !void {
    if (self.dry_run) return;
    try self.children.ensureUnusedCapacity(self.allocator, 1);
    const child = try std.process.spawn(self.io, .{
        .argv = argv,
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    });
    self.children.appendAssumeCapacity(child);
}

pub fn poll(self: *Commands) error{Unexpected}!void {
    var index: usize = 0;
    while (index < self.children.items.len) {
        const pid = self.children.items[index].id.?;
        const result = posix.system.waitpid(pid, null, posix.W.NOHANG);
        if (result > 0) {
            _ = self.children.swapRemove(index);
            continue;
        }
        switch (posix.errno(result)) {
            .SUCCESS, .INTR => {},
            .CHILD => {
                _ = self.children.swapRemove(index);
                return error.Unexpected;
            },
            else => |err| log.warn("waitpid({d}): {t}", .{ pid, err }),
        }
        index += 1;
    }
}
