const depth = @import("Animation/depth.zig");
const ipc = @import("zgsld").ipc;

info_line: InfoLineOptions = .{},
username: UsernameOptions = .{},
prompt: PromptOptions = .{},
show_shell: bool = true,
sessions: []const Session = &.{},
animation: AnimationOptions = .{},
mode_color: ModeColor = .@"8",

/// A language code such as "ja", or an installed OS locale such as "ja_JP.UTF-8".
/// A short code selects Tily's translations and uses a matching OS locale for PAM if available.
/// Null follows the environment.
language: ?[:0]const u8 = null,

pub const ColorMap = [256]?u24;

pub const ModeColor = union(enum) {
    @"8": void,
    @"256": void,
    truecolor: ?ColorMap,
};

pub const AnimationOptions = struct {
    /// Simulation updates per second, from 1 to 1000.
    tick_rate: u16 = 15,
    /// Animation redraws per second, from 1 to 1000. Null draws after each update.
    max_fps: ?u16 = null,
    block_ramp: depth.Ramp = .half,
};

pub const InfoLineOptions = struct {
    /// First info-line message. Null starts the info line empty.
    initial_message: ?[]const u8 = null,
};

pub const UsernameMode = enum { input, picker };

pub const UsernameOptions = struct {
    mode: Mode = .picker,

    pub const Mode = UsernameMode;
};

pub const PromptOptions = struct {
    /// One terminal cell per hidden codepoint. Null hides input and cursor movement.
    mask: ?u21 = '*',
};

pub const Session = struct {
    id: [:0]const u8,
    argv: []const []const u8,
    label: ?[]const u8 = null,
    type: ipc.DesktopSession.Kind = .tty,
};
