const std = @import("std");
const zlua = @import("zlua");
const tb = @import("termbox2");
const Greeter = @import("../Greeter.zig");
const Scope = @import("Scope.zig");
const stack = @import("stack.zig");
const Lua = zlua.Lua;
const Focus = @import("animation.zig").Focus;
const Fields = @import("../Login.zig").Fields;
const terminal = @import("../terminal.zig");

const EventKey = tb.Event.Key;

const Binding = struct {
    callback: i32,
    sequence: []const u8,
    desc: ?[]const u8 = null,
};

const BindingInfo = struct {
    key: []const u8,
    mode: []const u8,
    desc: ?[]const u8,
};

const Handle = struct {
    const metatable = "tily.keymap.Handle";

    mode: usize,
    exclusive: bool,
    name: []const u8,
    label: ?[]const u8,

    fn index(lua: *Lua) i32 {
        const handle = lua.checkUserdata(Handle, 1, metatable);
        if (lua.typeOf(2) != .string) return 0;
        const key = lua.toString(2) catch unreachable;
        if (std.mem.eql(u8, key, "name")) {
            stack.pushValue(lua, handle.name);
        } else if (std.mem.eql(u8, key, "label")) {
            stack.pushValue(lua, handle.label);
        } else return 0;
        return 1;
    }
};

const Map = struct {
    const Edge = struct { parent: ?usize, key: EventKey };

    label: ?[]const u8,
    text_input: bool,
    has_alt: bool = false,
    handle: ?i32 = null,
    exclusive_handle: ?i32 = null,

    // Each entry's index identifies a trie node. Only leaves have callbacks.
    bindings: std.array_hash_map.Auto(Edge, ?Binding) = .empty,

    fn bind(self: *Map, allocator: std.mem.Allocator, keys: []const u8) !*?Binding {
        const original_len = self.bindings.count();
        errdefer self.bindings.shrinkRetainingCapacity(original_len);

        var has_alt = self.has_alt;
        var rest = keys;
        var parent: ?usize = null;
        while (true) {
            const key = nextKey(&rest) orelse return error.InvalidKey;
            if (key.mods.alt) has_alt = true;
            const edge: Edge = .{ .parent = parent, .key = key };
            const node = try self.bindings.getOrPutValue(allocator, edge, null);
            const last = rest.len == 0;
            const leaf = node.value_ptr.* != null;
            if (node.found_existing and leaf != last) return error.AmbiguousPrefix;
            if (last) {
                self.has_alt = has_alt;
                return node.value_ptr;
            }
            parent = node.index;
        }
    }
};

pub const State = struct {
    const Mode = struct {
        target: union(enum) { login: ?Fields.Field, animation, exclusive },
        index: usize,
    };
    pub const Route = struct {
        fields: ?*Fields = null,
        mode: ?Mode = null,
        exclusive: bool = false,
    };

    const Prefix = struct { mode: Mode, node: usize };

    allocator: std.mem.Allocator,
    maps: std.array_hash_map.String(Map) = .empty,
    initial: ?usize = null,
    navigation: ?usize = null,
    exclusive: ?usize = null,
    pending: ?Prefix = null,

    pub fn init(allocator: std.mem.Allocator, lua: *Lua) !State {
        try lua.newMetatable(Handle.metatable);
        lua.pushFunction(zlua.wrap(Handle.index));
        lua.setField(-2, "__index");
        lua.pushBoolean(false);
        lua.setField(-2, "__metatable");
        lua.pop(1);

        var self: State = .{ .allocator = allocator };
        errdefer self.deinit();
        try self.register("default", null, true);
        return self;
    }

    pub fn deinit(self: *State) void {
        for (self.maps.keys(), self.maps.values()) |name, *map| {
            self.allocator.free(name);
            if (map.label) |label| self.allocator.free(label);
            for (map.bindings.values()) |slot| {
                if (slot) |binding| self.freeBinding(binding);
            }
            map.bindings.deinit(self.allocator);
        }
        self.maps.deinit(self.allocator);
    }

    fn register(self: *State, name: []const u8, label: ?[]const u8, text_input: bool) !void {
        try self.maps.ensureUnusedCapacity(self.allocator, 1);
        const owned_name = try self.allocator.dupe(u8, name);
        errdefer self.allocator.free(owned_name);

        self.maps.putAssumeCapacityNoClobber(owned_name, .{
            .label = if (label) |text| try self.allocator.dupe(u8, text) else null,
            .text_input = text_input,
        });
    }

    fn bind(
        self: *State,
        mode: usize,
        name: []const u8,
        callback: i32,
        desc: ?[]const u8,
    ) !?i32 {
        // Normalised keys cannot distinguish aliases such as <Tab> and <C-i>.
        var binding: Binding = .{
            .callback = callback,
            .sequence = try self.allocator.dupe(u8, name),
        };
        errdefer self.freeBinding(binding);
        if (desc) |value| binding.desc = try self.allocator.dupe(u8, value);

        const slot = try self.maps.values()[mode].bind(self.allocator, name);
        const previous = slot.*;
        slot.* = binding;
        if (previous) |old| {
            self.freeBinding(old);
            return old.callback;
        }
        return null;
    }

    fn freeBinding(self: *State, binding: Binding) void {
        self.allocator.free(binding.sequence);
        if (binding.desc) |desc| self.allocator.free(desc);
    }

    pub fn resetPrefix(self: *State) void {
        self.pending = null;
    }

    pub fn getIndex(self: *const State, name: []const u8) ?usize {
        return self.maps.getIndex(name);
    }

    pub fn modeLabel(self: *const State, index: usize) ?[]const u8 {
        return self.maps.values()[index].label;
    }

    pub fn hasAlt(self: *const State, mode: Mode) bool {
        return self.maps.values()[mode.index].has_alt;
    }

    pub fn accepts(self: *const State, mode: Mode, key: EventKey) bool {
        return self.findNode(mode, key, self.pending) != null;
    }

    const Match = union(enum) { callback: i32, consumed, unbound };

    pub fn match(self: *State, target: Route, key: EventKey) Match {
        const prefix = self.pending;
        self.resetPrefix();
        const active = target.mode orelse return if (target.exclusive) .consumed else .unbound;
        const map = &self.maps.values()[active.index];
        if (self.findNode(active, key, prefix)) |node| {
            if (map.bindings.values()[node]) |binding| return .{ .callback = binding.callback };
            self.pending = .{ .mode = active, .node = node };
            return .consumed;
        }
        if (active.target != .login) return .consumed;
        const printable = !key.mods.ctrl and !key.mods.alt and terminal.isPrintable(key.codepoint);
        if (!map.text_input and printable and target.fields.?.focusedInput() != null) {
            return .consumed;
        }
        return .unbound;
    }

    fn findNode(self: *const State, mode: Mode, event: EventKey, pending: ?Prefix) ?usize {
        const key = normalize(event);
        const bindings = self.maps.values()[mode.index].bindings;
        if (pending) |prefix| {
            if (std.meta.eql(prefix.mode, mode)) {
                if (bindings.getIndex(.{ .parent = prefix.node, .key = key })) |node| return node;
            }
        }
        // A mismatch can itself start a new binding.
        return bindings.getIndex(.{ .parent = null, .key = key });
    }

    pub fn route(self: *const State, fields: ?*Fields, animation: ?Focus) Route {
        if (self.exclusive) |index| {
            return .{
                .mode = .{ .target = .exclusive, .index = index },
                .exclusive = true,
            };
        }
        if (animation) |focus| {
            var target: Route = .{ .exclusive = focus.exclusive };
            if (focus.keymap) |index| target.mode = .{ .target = .animation, .index = index };
            return target;
        }
        const login = fields orelse return .{};
        // init registers the default mode first.
        const index = self.loginMode(login) orelse 0;
        return .{
            .fields = login,
            .mode = .{ .target = .{ .login = login.focus }, .index = index },
        };
    }

    pub fn loginMode(self: *const State, fields: *Fields) ?usize {
        if (fields.focusedInput() == null and !fields.had_input_focus) return self.navigation;
        return fields.keymap orelse self.initial;
    }
};

pub const scope: Scope = .{
    .types = &.{
        .{ .name = "Binding", .definition = .{ .zig = BindingInfo } },
        .{ .name = "Handle", .definition = .{ .fields = &.{
            .{ .name = "name", .signature = "string" },
            .{ .name = "label", .signature = "string?" },
        } } },
    },
    .exports = &.{
        .{
            .name = "register",
            .callback = .withGreeter(register),
            .signature = .{ .function = .{
                .params = &.{
                    .{ .name = "mode", .type = "string" },
                    .{
                        .name = "opts",
                        .type = "{ text_input?: boolean, label?: string }",
                        .optional = true,
                    },
                },
            } },
            .doc = "Registers a mode. Enable text_input to type unbound characters.",
        },
        .{
            .name = "select",
            .callback = .withGreeter(select),
            .signature = .{ .function = .{
                .params = &.{
                    .{ .name = "mode", .type = "string|tily.keymap.Handle|nil" },
                    .{
                        .name = "opts",
                        .type = "{ navigation?: string, exclusive?: boolean }",
                        .optional = true,
                    },
                },
            } },
            .doc = "Selects a mode by name or restores a saved keymap handle.",
        },
        .{
            .name = "get",
            .callback = .withGreeter(get),
            .signature = .{ .function = .{
                .returns = &.{"tily.keymap.Handle?"},
            } },
            .doc = "Returns the active keymap handle, or ``nil`` if no mode is active.",
        },
        .{
            .name = "set",
            .callback = .withGreeter(set),
            .signature = .{ .function = .{
                .params = &.{
                    .{ .name = "mode", .type = "string|string[]" },
                    .{ .name = "key", .type = "string" },
                    .{ .name = "callback", .type = "fun()" },
                    .{ .name = "opts", .type = "{ desc?: string }", .optional = true },
                },
            } },
            .doc = "Sets or replaces a keybinding in one or more modes.",
        },
        .{
            .name = "bindings",
            .callback = .withGreeter(listBindings),
            .signature = .{ .function = .{ .returns = &.{"tily.keymap.Binding[]"} } },
            .doc = "Returns all registered keybindings, including those without descriptions.",
        },
    },
};

fn register(lua: *Lua, greeter: *Greeter) i32 {
    _ = greeter.lua.requireStartup(lua, "tily.keymap.register");
    const name = readName(lua, 1);
    const state = &greeter.keymaps;
    if (state.maps.contains(name)) lua.raiseErrorStr("keymap already registered", .{});

    var text_input = false;
    var label: ?[]const u8 = null;
    switch (lua.typeOf(2)) {
        .none, .nil => {},
        .table => {
            text_input = stack.boolField(lua, 2, "text_input");
            switch (stack.getRawField(lua, 2, "label")) {
                .nil => {},
                .string => {
                    const text = lua.toString(-1) catch unreachable;
                    if (!std.unicode.utf8ValidateSlice(text)) {
                        lua.raiseErrorStr("keymap label must be valid UTF-8", .{});
                    }
                    label = text;
                },
                else => lua.raiseErrorStr("keymap label must be a string", .{}),
            }
            lua.pop(1);
        },
        else => lua.raiseErrorStr("keymap options must be a table", .{}),
    }

    state.register(name, label, text_input) catch
        lua.raiseErrorStr("unable to allocate keymap", .{});
    return 0;
}

fn listBindings(lua: *Lua, greeter: *Greeter) i32 {
    const state = &greeter.keymaps;
    lua.createTable(0, 0);
    var index: i32 = 1;
    for (state.maps.keys(), state.maps.values()) |name, map| {
        for (map.bindings.values()) |slot| {
            const binding = slot orelse continue;
            stack.pushValue(lua, BindingInfo{
                .key = binding.sequence,
                .mode = name,
                .desc = binding.desc,
            });
            lua.setIndexRaw(-2, index);
            index += 1;
        }
    }
    return 1;
}

fn get(lua: *Lua, greeter: *Greeter) i32 {
    const state = &greeter.keymaps;
    const mode = greeter.activeKeymapIndex() orelse {
        lua.pushNil();
        return 1;
    };
    const map = &state.maps.values()[mode];
    const exclusive = state.exclusive != null;
    const ref = if (exclusive) &map.exclusive_handle else &map.handle;
    if (ref.*) |id| {
        greeter.lua.pushRef(id);
        return 1;
    }

    const handle = lua.newUserdata(Handle);
    handle.* = .{
        .mode = mode,
        .exclusive = exclusive,
        .name = state.maps.keys()[mode],
        .label = map.label,
    };
    _ = lua.getMetatableRegistry(Handle.metatable);
    lua.setMetatable(-2);
    ref.* = stack.refValue(lua, -1);
    return 1;
}

fn select(lua: *Lua, greeter: *Greeter) i32 {
    const state = &greeter.keymaps;
    state.resetPrefix();
    if (lua.typeOf(1) == .nil and lua.getTop() == 1) {
        state.exclusive = null;
        return 0;
    }
    const restoring = lua.typeOf(1) == .userdata;
    const mode = if (restoring) blk: {
        if (lua.getTop() > 1) lua.raiseErrorStr("keymap options require a mode name", .{});
        const handle = lua.checkUserdata(Handle, 1, Handle.metatable);
        if (handle.exclusive) {
            state.exclusive = handle.mode;
            return 0;
        }
        break :blk handle.mode;
    } else readMode(lua, state, 1);
    if (lua.typeOf(2) == .table and stack.boolField(lua, 2, "exclusive")) {
        state.exclusive = mode;
        return 0;
    }
    if (greeter.lua.phase != .startup and greeter.lua.phase != .event) {
        lua.raiseErrorStr("tily.keymap.select is unavailable in this context", .{});
    }
    if (restoring) state.exclusive = null;
    if (greeter.lua.phase == .startup) {
        switch (lua.typeOf(2)) {
            .none, .nil => {},
            .table => {
                if (stack.getRawField(lua, 2, "navigation") != .nil) {
                    state.navigation = readMode(lua, state, -1);
                }
                lua.pop(1);
            },
            else => lua.raiseErrorStr("keymap options must be a table", .{}),
        }
        state.initial = mode;
    } else {
        if (lua.getTop() > 1) lua.raiseErrorStr("keymap options require startup", .{});
        // An exclusive callback has no login fields until normal input resumes.
        const fields = if (restoring) greeter.inputRoute().fields else greeter.lua.focusedFields();
        if (greeter.animations.keyboard_focus) |*focus| {
            focus.keymap = mode;
        } else if (fields) |inputs| inputs.selectKeymap(mode);
    }
    return 0;
}

fn readName(lua: *Lua, index: i32) []const u8 {
    if (lua.typeOf(index) != .string) lua.raiseErrorStr("expected a keymap name or key", .{});
    const name = lua.checkString(index);
    if (name.len == 0 or std.mem.findScalar(u8, name, 0) != null) {
        lua.raiseErrorStr("invalid keymap name or key", .{});
    }
    return name;
}

fn readMode(lua: *Lua, state: *const State, index: i32) usize {
    return state.getIndex(readName(lua, index)) orelse
        lua.raiseErrorStr("unknown keymap mode", .{});
}

fn set(lua: *Lua, greeter: *Greeter) i32 {
    _ = greeter.lua.requireStartup(lua, "tily.keymap.set");
    const state = &greeter.keymaps;
    if (lua.getTop() > 4 or lua.typeOf(3) != .function) {
        lua.raiseErrorStr("expected a mode, key and callback", .{});
    }
    const name = readName(lua, 2);
    const desc = readDescription(lua, 4);
    const list = lua.typeOf(1) == .table;
    const count = if (list) lua.lenRaw(1) else 1;
    if (count == 0) lua.raiseErrorStr("expected a non-empty list of keymap modes", .{});

    for (1..count + 1) |i| {
        if (list) _ = lua.getIndexRaw(1, @intCast(i));
        const mode = readMode(lua, state, if (list) -1 else 1);
        if (list) lua.pop(1);

        const callback = stack.refValue(lua, 3);
        const previous = state.bind(mode, name, callback, desc) catch |err| {
            lua.unref(zlua.registry_index, callback);
            switch (err) {
                error.InvalidKey => lua.raiseErrorStr("unknown keymap key", .{}),
                error.AmbiguousPrefix => lua.raiseErrorStr("ambiguous keymap prefix", .{}),
                error.OutOfMemory => lua.raiseErrorStr("unable to allocate key binding", .{}),
            }
        };
        if (previous) |ref| lua.unref(zlua.registry_index, ref);
    }
    return 0;
}

fn readDescription(lua: *Lua, index: i32) ?[]const u8 {
    switch (lua.typeOf(index)) {
        .none, .nil => return null,
        .table => {},
        else => lua.raiseErrorStr("key binding options must be a table", .{}),
    }
    const kind = stack.getRawField(lua, index, "desc");
    defer lua.pop(1);
    switch (kind) {
        .nil => return null,
        .string => {},
        else => lua.raiseErrorStr("key description must be a string", .{}),
    }
    const desc = lua.toString(-1) catch unreachable;
    if (desc.len == 0) return null;
    const view = std.unicode.Utf8View.init(desc) catch
        lua.raiseErrorStr("key description must be valid UTF-8", .{});
    var iter = view.iterator();
    while (iter.nextCodepoint()) |codepoint| {
        if (!terminal.isPrintable(codepoint)) {
            lua.raiseErrorStr("key description must be printable", .{});
        }
    }
    return desc;
}

fn nextKey(rest: *[]const u8) ?EventKey {
    const text = rest.*;
    if (text.len > 1 and text[0] == '<') {
        const name, const remaining = std.mem.cutScalar(u8, text[1..], '>') orelse return null;
        rest.* = remaining;
        return parseKey(name);
    }
    return .{ .codepoint = takePrintable(rest) orelse return null };
}

fn takePrintable(rest: *[]const u8) ?u21 {
    const ch = terminal.decodeUtf8(rest.*) orelse return null;
    rest.* = rest.*[ch.len..];
    return if (terminal.isPrintable(ch.codepoint)) ch.codepoint else null;
}

fn parseKey(text: []const u8) ?EventKey {
    var name = text;
    var mods: EventKey.Modifiers = .{};
    while (name.len >= 2 and name[1] == '-') {
        switch (name[0]) {
            'C' => {
                if (mods.ctrl) return null;
                mods.ctrl = true;
            },
            'A' => {
                if (mods.alt) return null;
                mods.alt = true;
            },
            'S' => {
                if (mods.shift) return null;
                mods.shift = true;
            },
            else => return null,
        }
        name = name[2..];
    }
    const codepoint = namedKey(name) orelse blk: {
        if (name.len == text.len) return null;
        const ch = takePrintable(&name) orelse return null;
        if (name.len != 0) return null;
        break :blk ch;
    };
    return normalize(.{ .codepoint = codepoint, .mods = mods });
}

// Match the characters and named keys Termbox produces for control bytes.
fn normalize(event: EventKey) EventKey {
    var key = event;
    if (key.mods.shift and terminal.isPrintable(key.codepoint)) {
        if (key.codepoint >= 'a' and key.codepoint <= 'z') key.codepoint -= 'a' - 'A';
        key.mods.shift = false;
    }
    if (!key.mods.ctrl) return key;
    if (key.codepoint >= 'A' and key.codepoint <= 'Z') key.codepoint += 'a' - 'A';
    key.codepoint = switch (key.codepoint) {
        'h', '?' => EventKey.backspace,
        'i' => EventKey.tab,
        'm' => EventKey.enter,
        '[' => EventKey.escape,
        ' ' => return .{ .codepoint = '@', .mods = key.mods },
        else => return key,
    };
    key.mods.ctrl = false;
    return key;
}

fn namedKey(name: []const u8) ?u21 {
    const named = std.StaticStringMap(u21).initComptime(.{
        .{ "F1", EventKey.f1 },       .{ "F2", EventKey.f2 },
        .{ "F3", EventKey.f3 },       .{ "F4", EventKey.f4 },
        .{ "F5", EventKey.f5 },       .{ "F6", EventKey.f6 },
        .{ "F7", EventKey.f7 },       .{ "F8", EventKey.f8 },
        .{ "F9", EventKey.f9 },       .{ "F10", EventKey.f10 },
        .{ "F11", EventKey.f11 },     .{ "F12", EventKey.f12 },
        .{ "Esc", EventKey.escape },  .{ "CR", EventKey.enter },
        .{ "Enter", EventKey.enter }, .{ "BS", EventKey.backspace },
        .{ "Del", EventKey.delete },  .{ "Tab", EventKey.tab },
        .{ "Left", EventKey.left },   .{ "Right", EventKey.right },
        .{ "Up", EventKey.up },       .{ "Down", EventKey.down },
        .{ "Home", EventKey.home },   .{ "End", EventKey.end },
        .{ "Space", ' ' },            .{ "lt", '<' },
    });
    return named.get(name);
}
