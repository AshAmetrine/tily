const std = @import("std");
const zlua = @import("zlua");
const tb = @import("termbox2");
const Lua = zlua.Lua;
const Animation = @import("Animation.zig");
const LoginBox = @import("LoginBox.zig");
const Terminal = @import("terminal.zig");
pub const UiCanvas = @import("lua/ui.zig").canvas;
const keymap = @import("lua/keymap.zig");
const setup = @import("lua/setup.zig");
pub const Config = @import("Config.zig");
pub const Context = @import("lua/Context.zig");
pub const Scope = @import("lua/Scope.zig");

const log = std.log.scoped(.tily);

pub const root: Scope.Named = .{
    .name = "tily",
    .scope = .{
        .exports = &.{setup.binding},
        .types = setup.types,
        .scopes = Scope.named(.{
            .log = @import("lua/log.zig").scope,
            .animation = @import("lua/animation.zig").scope,
            .keymap = keymap.scope,
            .login = @import("lua/login.zig").scope,
            .cmd = @import("lua/cmd.zig").scope,
            .ui = @import("lua/ui.zig").scope,
            .system = @import("lua/system.zig").scope,
            .idle = @import("lua/idle.zig").scope,
            .timer = @import("lua/timer.zig").scope,
        }),
    },
};

pub const Runtime = struct {
    lua: *Lua,
    context: *Context,
    buffered_event: ?tb.Event = null,

    /// The caller keeps context at a stable address. Runtime.deinit releases its resources.
    pub fn init(allocator: std.mem.Allocator, context: *Context) !Runtime {
        const lua = try Lua.init(allocator);
        lua.openBase();
        lua.openPackage();
        lua.openString();
        lua.openMath();
        lua.openBit();
        lua.openTable();

        root.scope.push(lua, context);
        lua.setGlobal(root.name);

        return .{ .lua = lua, .context = context };
    }

    pub fn deinit(self: *Runtime) void {
        self.lua.deinit();
        self.context.idle.deinit();
        self.context.timers.deinit();
        self.context.keymaps.deinit();
        self.context.ui.deinit();
        self.context.battery.deinit();
    }

    pub fn dispatchTimers(self: *Runtime, animation: *Animation) bool {
        self.context.animation = animation;
        defer self.context.animation = null;
        return self.context.timers.dispatch(self.lua);
    }

    pub fn runInitFile(
        self: *Runtime,
        allocator: std.mem.Allocator,
        prefix: []const u8,
        path_override: ?[]const u8,
        validate: bool,
    ) !Config {
        const config_path = if (path_override) |path|
            try allocator.dupeSentinel(u8, path, 0)
        else
            null;
        defer if (config_path) |p| allocator.free(p);

        try self.context.animations.registerBuiltins(self.lua, allocator);
        self.context.startup = .{ .allocator = allocator };
        defer self.context.startup = null;

        const top = self.lua.getTop();
        defer self.lua.setTop(top);
        const path = config_path orelse "/etc/tily/init.lua";
        try self.setModulePath(allocator, prefix, path);
        self.lua.doFile(path) catch |err| load: {
            const message = self.lua.toString(-1) catch @errorName(err);
            if (err == error.LuaFile and config_path == null) {
                std.Io.Dir.accessAbsolute(self.context.io, path, .{}) catch |access_err| {
                    if (access_err == error.FileNotFound) return .{};
                };
                if (!validate) {
                    log.warn("{s}", .{message});
                    break :load;
                }
            }
            log.err("{s}", .{message});
            return err;
        };
        return self.context.startup.?.config;
    }

    fn setModulePath(
        self: *Runtime,
        allocator: std.mem.Allocator,
        prefix: []const u8,
        config: []const u8,
    ) !void {
        const lua = self.lua;
        const top = lua.getTop();
        defer lua.setTop(top);
        _ = lua.getGlobal("package");
        _ = lua.getField(-1, "path");
        const existing = try lua.toString(-1);
        const dir = std.Io.Dir.path.dirname(config) orelse ".";
        const path = try allocator.print(
            "{s}/lua/?.lua;{s}/lua/?/init.lua;{s}/share/tily/lua/?.lua;" ++
                "{s}/share/tily/lua/?/init.lua;{s}",
            .{ dir, dir, prefix, prefix, existing },
        );
        defer allocator.free(path);
        lua.pop(1);
        _ = lua.pushString(path);
        lua.setField(-2, "path");
    }

    pub fn syncEditor(self: *Runtime, box: *LoginBox) void {
        const keymaps = &self.context.keymaps;
        const editor = if (self.context.animations.keyboard_focus == null)
            box.focusedInput()
        else
            null;
        if (keymaps.editor == editor) return;

        keymaps.pending = null;
        if (keymaps.editor) |input| input.keymap = null;
        keymaps.editor = editor;
    }

    pub fn nextEvent(self: *Runtime, timeout_ms: u31) !?tb.Event {
        const context = self.context;
        const io = context.io;
        const event = self.buffered_event orelse
            try tb.Event.peek(io, timeout_ms) orelse return null;
        self.buffered_event = null;
        if (event != .key or !event.key.matches(tb.Event.Key.escape, .{})) return event;

        // Alt characters arrive as Esc followed by a character. Never wait for a
        // second key or consume it unless the active map accepts the combination.
        const focus_box = if (context.loginHasFocus()) context.login_box else null;
        const mode = context.activeMode(focus_box) orelse return event;
        const keymaps = &context.keymaps;
        if (!keymaps.maps.values()[mode.index].has_alt) return event;
        const next = try tb.Event.peek(io, 0) orelse return event;
        if (next == .key and !next.key.mods.alt) {
            var alt = next.key;
            alt.mods.alt = true;
            if (keymaps.findNode(mode, alt, keymaps.pending) != null) {
                return .{ .key = alt };
            }
        }
        self.buffered_event = next;
        return event;
    }

    pub fn dispatchKey(
        self: *Runtime,
        key: tb.Event.Key,
        animation: *Animation,
        focus_box: ?*LoginBox,
    ) bool {
        const context = self.context;
        const keymaps = &context.keymaps;
        const exclusive = context.hasExclusiveInput();

        // Every key consumes a pending prefix, including global and unbound keys.
        const pending = keymaps.pending;
        keymaps.pending = null;
        if (!exclusive) {
            if (key.matches(tb.Event.Key.escape, .{})) {
                if (context.login.cancel()) return true;
                if (context.ui.hidden) {
                    context.ui.hidden = false;
                    return true;
                }
                if (context.animations.keyboard_focus != null) {
                    context.setAnimationFocus(null);
                    return true;
                }
            }
            if (keymaps.globalCallback(key)) |callback| {
                self.callKey(callback, animation, focus_box);
                return true;
            }
        }

        const mode = context.activeMode(focus_box) orelse return exclusive;
        const map = &keymaps.maps.values()[mode.index];
        if (keymaps.findNode(mode, key, pending)) |node| {
            const binding = map.bindings.values()[node] orelse {
                keymaps.pending = .{ .mode = mode, .node = node };
                return true;
            };

            self.callKey(binding.callback, animation, focus_box);
            return true;
        }
        if (mode.target != .login) return true;
        const printable = !key.mods.ctrl and !key.mods.alt and Terminal.isPrintable(key.codepoint);
        return !map.text_input and printable and focus_box.?.focusedInput() != null;
    }

    fn callKey(
        self: *Runtime,
        callback: i32,
        animation: *Animation,
        focus_box: ?*LoginBox,
    ) void {
        const context = self.context;
        context.animation = animation;
        defer context.animation = null;
        context.focus_box = focus_box;
        defer context.focus_box = null;

        const top = self.lua.getTop();
        defer self.lua.setTop(top);
        _ = self.lua.getIndexRaw(zlua.registry_index, callback);
        self.lua.protectedCall(.{}) catch |err| {
            const message = self.lua.toString(-1) catch @errorName(err);
            log.err("keybind: {s}", .{message});
            context.callbackFailed();
        };
    }
};
