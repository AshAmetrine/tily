const std = @import("std");
const build_options = @import("build_options");
const zgsld = @import("zgsld");
const clap = @import("clap");
const toml = @import("toml");
const tb = @import("termbox2");
const time = @import("time.zig");
const Terminal = @import("terminal.zig");
const Rect = Terminal.Rect;
const Animation = @import("Animation.zig");
const Layer = @import("Layer.zig");
const locale = @import("Locale.zig");
const Login = @import("Login.zig");
const LoginBox = @import("LoginBox.zig");
const LoginState = @import("LoginState.zig");
const Commands = @import("Commands.zig");
const lua = @import("lua.zig");
const key_hints = @import("lua/ui/key_hints.zig");

pub fn main(init: std.process.Init) !void {
    try zgsld.dispatch(init, .{
        .greeter = greeterMain,
        .daemon = .{ .run = if (build_options.embed_daemon) daemonMain else null },
    });
}

const cli_params_text =
    \\-h, --help              Shows all commands.
    \\-v, --version           Shows the version and build features of tily.
    \\-c, --config <str>      Lua configuration file (default: /etc/tily/init.lua)
    \\--default-session <str>  Desktop session ID to preselect when no saved session is available.
    \\--validate              Check configuration and exit.
    \\--preview               Preview the greeter with simulated authentication.
    \\--preview-autologin     Preview the greeter with a simulated autologin countdown.
;
const daemon_params =
    \\
    \\--daemon-config <str>   Embedded daemon config file (default: /etc/tily/daemon.toml)
    \\--vt <str>              Override the daemon VT with a number, current, or unmanaged.
;
const cli_params = clap.parseParamsComptime(
    cli_params_text ++ if (build_options.embed_daemon) daemon_params else "",
);
const CliResult = clap.Result(clap.Help, &cli_params, clap.parsers.default);
const PreviewMode = enum { password, autologin };

fn previewMode(res: *const CliResult) ?PreviewMode {
    if (res.args.@"preview-autologin" != 0) return .autologin;
    return if (res.args.preview != 0) .password else null;
}

fn daemonMain(init: std.process.Init) !void {
    try run(init, .daemon);
}

fn greeterMain(init: std.process.Init) !void {
    try run(init, .greeter);
}

fn run(init: std.process.Init, comptime role: enum { daemon, greeter }) !void {
    var diag = clap.Diagnostic{};
    const res = clap.parse(clap.Help, &cli_params, clap.parsers.default, init.minimal.args, .{
        .diagnostic = &diag,
        .allocator = init.gpa,
    }) catch |err| {
        diag.reportToFile(init.io, .stderr(), err) catch {};
        return err;
    };
    defer res.deinit();

    if (res.args.help != 0) {
        return clap.helpToFile(init.io, .stderr(), clap.Help, &cli_params, .{});
    }
    if (res.args.version != 0) {
        const x11 = if (build_options.x11_support) "yes" else "no";
        const version = std.fmt.comptimePrint("tily {s}\nfeatures: x11={s}\n", .{
            build_options.version,
            x11,
        });
        return std.Io.File.stderr().writeStreamingAll(init.io, version);
    }

    const preview_mode = previewMode(&res);
    if (res.args.validate != 0) {
        if (preview_mode != null) {
            std.log.err("--validate cannot be combined with preview modes", .{});
            return error.InvalidArguments;
        }
        const daemon_path = if (build_options.embed_daemon) res.args.@"daemon-config" else null;
        const defaults = res.args.config == null and daemon_path == null;
        if (build_options.embed_daemon and (defaults or daemon_path != null)) {
            try runDaemon(init, &res);
        }
        if (defaults or res.args.config != null) try runGreeter(init, &res, preview_mode);
        return;
    }

    if (role == .greeter or preview_mode != null) {
        return runGreeter(init, &res, preview_mode);
    }
    try runDaemon(init, &res);
}

fn runDaemon(init: std.process.Init, res: *const CliResult) !void {
    const Config = zgsld.embedded.Config;
    var parser = toml.Parser(Config).init(init.gpa);
    defer parser.deinit();
    parser.options.disallow_unknown_fields = true;

    const path_override = res.args.@"daemon-config";
    const path = path_override orelse "/etc/tily/daemon.toml";
    const parsed = parser.parseFile(init.io, path) catch |err| blk: {
        if (err == error.FileNotFound and path_override == null) break :blk null;

        std.log.err("Unable to load daemon config '{s}' ({t})", .{ path, err });
        return err;
    };
    defer if (parsed) |result| result.deinit();

    var config: Config = if (parsed) |result| result.value else .{};
    if (res.args.vt) |vt| config.vt = try Config.Vt.parse(vt);
    if (res.args.validate != 0) {
        return validateDaemon(config) catch |err| {
            std.log.err("Invalid daemon config '{s}' ({t})", .{ path, err });
            return err;
        };
    }
    try zgsld.embedded.run(.fromInit(&init), config);
}

fn validateDaemon(config: zgsld.embedded.Config) !void {
    try config.session.validate();
    if (config.vt == .number and config.vt.number == 0) return error.InvalidTty;
    const user = config.greeter.user;
    if (user.len == 0 or std.mem.findScalar(u8, user, 0) != null) return error.InvalidGreeterUser;
    const services = [_]?[]const u8{
        config.session.service_name,
        config.greeter.service_name,
        config.autologin.service_name,
    };
    for (services) |service| {
        const name = service orelse continue;
        if (name.len == 0 or std.mem.findScalar(u8, name, 0) != null) {
            return error.InvalidServiceName;
        }
    }
    if (config.greeter.wrapper.len != 0) {
        try zgsld.ipc.SessionInfo.validateArgv(config.greeter.wrapper);
    }
    if (build_options.x11_support) {
        if (config.x11.startup_timeout_seconds == 0) return error.InvalidX11StartupTimeout;
        if (config.x11.vt == 0) return error.InvalidTty;
        try zgsld.ipc.SessionInfo.validateArgv(config.x11.command);
    } else if (config.greeter.session_type == .x11) {
        return error.X11UnsupportedBuild;
    }
    if (config.autologin.session) |session| {
        if (session == .custom) try session.custom.validate(build_options.x11_support);
    }
}

fn runGreeter(init: std.process.Init, res: *const CliResult, preview_mode: ?PreviewMode) !void {
    const validate = res.args.validate != 0;
    const preview = preview_mode != null;
    const arena = init.arena.allocator();

    var commands: Commands = .{ .allocator = init.gpa, .io = init.io, .dry_run = validate };
    defer commands.deinit();
    var terminal_color: Terminal.Color = .{};
    var lua_context: lua.Context = .init(init.gpa, init.io, &terminal_color, &commands);
    var lua_runtime = try lua.Runtime.init(init.gpa, &lua_context);
    defer lua_runtime.deinit();
    defer lua_context.commands = null;

    var bin_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const bin_len = try std.process.executableDirPath(init.io, &bin_buffer);
    const prefix = std.Io.Dir.path.dirname(bin_buffer[0..bin_len]) orelse
        return error.InvalidInstallPath;
    const config = try lua_runtime.runInitFile(arena, prefix, res.args.config, validate);
    terminal_color = Terminal.Color.init(&config.mode_color) catch |err| {
        std.log.err("tily.setup.mode_color: truecolor requires -Dtruecolor-support=true", .{});
        return err;
    };
    if (validate) return;
    const pam_locale = try locale.init(init, prefix, config.language);

    const preview_password = "tily";
    const preview_prompt = if (preview) locale.gettext("Password: ") else "";
    const preview_steps = [_]zgsld.Connector.Preview.Step{
        .challenge(preview_prompt, .{ .value = preview_password }, .{}),
    };
    var connector: union(enum) {
        preview: zgsld.Connector.Preview,
        zgsld: zgsld.Connector.Zgsld,
    } = if (preview) .{
        .preview = .init(.fromInit(&init), .{
            .preview = .{
                .authenticate_steps = &preview_steps,
                .post_auth_steps = &.{.delay(1000)},
            },
            .capabilities = .{
                .desktop_sessions = true,
                .custom_sessions = .{ .x11 = build_options.x11_support },
            },
            .desktop_sessions = &.{
                .{ .id = "wayland", .name = "Niri", .kind = .wayland },
            },
            .autologin = if (preview_mode == .autologin) .{
                .user = "alice",
                .session = .{ .desktop = "wayland" },
                .timeout_seconds = 5,
            } else null,
        }),
    } else .{ .zgsld = .init(.fromInit(&init)) };
    defer switch (connector) {
        inline else => |*active| active.deinit(),
    };

    const interface = switch (connector) {
        inline else => |*active| &active.interface,
    };
    const connection = try interface.connect(init.io);
    defer connection.close(init.io);

    const state_dir = if (preview)
        null
    else
        std.Io.Dir.openDirAbsolute(init.io, LoginState.directory, .{}) catch |err| blk: {
            std.log.warn("Unable to open '{s}' ({t})", .{ LoginState.directory, err });
            break :blk null;
        };
    defer if (state_dir) |dir| dir.close(init.io);

    const remembered: LoginState = if (state_dir) |dir|
        LoginState.load(dir, init.io, arena) catch |err| blk: {
            std.log.warn("Unable to load login state ({t})", .{err});
            break :blk .{};
        }
    else
        .{};

    try tb.init();
    defer tb.shutdown() catch {};
    try terminal_color.apply();

    var screen: Rect = .{ .x = 0, .y = 0, .width = try tb.width(), .height = try tb.height() };

    var seed: u64 = undefined;
    init.io.random(std.mem.asBytes(&seed));
    var rng = std.Random.DefaultPrng.init(seed);
    const random = rng.random();
    const term = init.environ_map.get("TERM") orelse "";
    var anim = Animation.init(init.gpa, screen, random, .{
        // The Linux console replaces dim foreground colours with grey.
        .dim_colors = !std.mem.eql(u8, term, "linux"),
        .block_ramp = config.animation.block_ramp,
    });
    defer anim.deinit();
    const animations = &lua_context.animations;
    if (animations.selected) |handle| try handle.prepare(&anim);

    var sessions: ?zgsld.ipc.SessionList = null;
    defer if (sessions) |*list| list.deinit();
    var accounts: ?zgsld.users.UserList = null;
    defer if (accounts) |*list| list.deinit();
    var response_buffer: [LoginBox.response_capacity]u8 = undefined;
    var login_box = LoginBox.init(init.gpa, &response_buffer, .{
        .box = lua_context.builtin_box,
        .username_mode = config.username.mode,
        .prompt_mask = config.prompt.mask,
        .default_session = res.args.@"default-session",
        .error_fg = terminal_color.namedColor(.red, .{}),
    });
    defer login_box.deinit();
    login_box.remembered = remembered;
    if (config.info_line.initial_message) |message| {
        try login_box.info_line.append(init.gpa, .{
            .err = false,
            .message = .{ .literal = message },
        });
    }
    if (preview) {
        // TRANSLATORS: The preview password is appended after this label.
        const label = locale.gettext("Preview password: ");
        try login_box.info_line.append(init.gpa, .{
            .err = false,
            .message = .{ .literal = try std.mem.concat(arena, u8, &.{ label, preview_password }) },
        });
    }
    if (config.username.mode == .picker) accounts = try loadUsers(init.io, &login_box, preview);
    sessions = try loadSessions(init.io, arena, &login_box, connection, &config);
    try login_box.restoreLastLogin();

    var incoming: Login.EventBuffer = undefined;
    var login: Login = .{
        .io = init.io,
        .allocator = init.gpa,
        .connection = connection,
        .pam_locale = pam_locale,
        .reader = .init(init.io, init.gpa, connection, &incoming),
    };
    defer login.deinit();
    try login.requestAutologin(&login_box);

    const login_poll_ms = 100;
    const tick_rate = config.animation.tick_rate;
    const draw_rate = @min(tick_rate, config.animation.max_fps orelse tick_rate);
    const tick_delay_ms: i64 = @divCeil(std.time.ms_per_s, tick_rate);
    const draw_delay_ms: i64 = @divCeil(std.time.ms_per_s, draw_rate);
    const start_ms = time.nowMs(init.io);
    lua_context.timers.start(start_ms);
    const idle = &lua_context.idle;
    idle.start(start_ms);
    var next_tick_ms = start_ms + tick_delay_ms;
    var next_draw_ms = start_ms;
    var last_system_refresh_ms = start_ms;
    const vt = detect: {
        const fds = tb.getFDs() catch break :detect null;
        const number = zgsld.vt.current(fds.tty_fd, init.environ_map) catch break :detect null;
        break :detect .{ .fd = fds.tty_fd, .number = number };
    };
    var vt_active = true;
    var next_poll_ms = start_ms;
    var animation_pending: bool = false;
    var failure_pending: bool = false;
    var refresh = false;

    const ui = &lua_context.ui;

    while (true) {
        const login_now_ms = time.nowMs(init.io);
        const was_cancelling = login.state == .cancelling;
        const login_update = try login.update(&login_box, login_now_ms);
        if (login_update != .unchanged) {
            if (was_cancelling and login.state == .idle) {
                if (login_box.focusedInput()) |input| input.keymap = lua_context.keymaps.navigation;
            }
            ui.dirty = true;
        }
        switch (login_update) {
            .auth_failed => failure_pending = lua_context.login.reject(),
            .authenticated => {
                if (!lua.Context.LoginHooks.authenticate(lua_runtime.lua, &lua_context, &anim)) {
                    try login.startSession(&login_box);
                }
            },
            .accepted => {
                if (login.autologin == .active) return;
                if (state_dir) |dir| {
                    const username = login.username.?;
                    const session = login_box.sessions.current().?;
                    LoginState.save(dir, init.io, init.gpa, username, session.id) catch |err| {
                        std.log.warn("Unable to save login state ({t})", .{err});
                    };
                }
                return;
            },
            else => {},
        }
        if (try login.advanceAutologin(&login_box, login_now_ms)) ui.dirty = true;
        if (try lua.Context.LoginHooks.poll(
            &lua_context,
            &anim,
            login.state == .awaiting_session,
        )) |action| {
            switch (action) {
                .start => try login.startSession(&login_box),
                .cancel => try login.cancel(&login_box),
            }
            ui.dirty = true;
        }
        lua_context.login_idle = login.state == .idle;
        if (!lua_context.allowsAnimationFocus()) lua_context.setAnimationFocus(null);
        if (lua_runtime.dispatchTimers(&anim)) ui.dirty = true;
        const now_ms = time.nowMs(init.io);
        const idle_due = vt_active and idle.isDue(now_ms);
        if (now_ms >= next_poll_ms or idle_due) {
            commands.poll() catch |err| {
                std.log.err("Lost ownership of a command child: {t}", .{err});
            };
            if (vt) |tty| {
                const active = zgsld.vt.active(init.io, tty.fd) catch tty.number;
                const was_active = vt_active;
                vt_active = active == tty.number;
                if (!was_active and vt_active) {
                    lua.Context.IdleState.reset(lua_runtime.lua, &lua_context, &anim, now_ms);
                    try tb.invalidate();
                    ui.dirty = true;
                }
            }
            next_poll_ms = now_ms + login_poll_ms;
        }
        if (idle_due and vt_active) {
            lua.Context.IdleState.dispatch(lua_runtime.lua, &lua_context, &anim, now_ms);
        }
        const drawable = !screen.isEmpty();
        const can_render = vt_active and drawable;
        if (ui.nextRefresh(last_system_refresh_ms, next_draw_ms)) |refresh_ms| {
            if (can_render and now_ms >= refresh_ms) {
                last_system_refresh_ms = now_ms;
                // A system reading can change a component's layout or visibility.
                ui.dirty = true;
            }
        }
        var autologin_buffer: [512]u8 = undefined;
        const view: lua.UiCanvas.View = .{
            .box = &login_box,
            .username_locked = login.usernameLocked(),
            .notice = login.notice(),
            .autologin = login.autologinView(&autologin_buffer),
        };
        lua_context.login_box = switch (login.state) {
            .awaiting_session, .cancelling, .starting => null,
            else => &login_box,
        };
        // Failure hooks can snapshot the back buffer even on an inactive VT.
        const render = vt_active or failure_pending;
        if (render and ui.dirty) {
            const required = login.requiredField(&login_box);
            try ui.rebuild(lua_runtime.lua, &lua_context, screen, view, required);
            refresh = true;
        }
        lua_runtime.syncEditor(&login_box);
        const scene: Animation.Scene = .{
            .collision = if (ui.hidden) &.{} else ui.collisions.items,
        };

        if (can_render and animations.isRunning() and now_ms >= next_tick_ms) {
            if (!try animations.update(lua_runtime.lua, &lua_context, &anim, scene, now_ms)) {
                refresh = true;
                continue;
            }
            animation_pending = true;
            next_tick_ms = now_ms + tick_delay_ms;
        }

        if (render and (refresh or (animation_pending and now_ms >= next_draw_ms))) {
            if (drawable) {
                login_box.hide_fields = login.autologin == .requested or
                    login.autologin == .active;
                if (!try drawFrame(&lua_runtime, &anim, scene, view)) {
                    refresh = true;
                    continue;
                }
                if (vt_active) try tb.present();
                if (animation_pending or ui.refresh_interval_ms != null) {
                    next_draw_ms = now_ms + draw_delay_ms;
                }
            }
            animation_pending = false;
            refresh = false;
        }

        if (failure_pending) {
            failure_pending = false;
            try lua.Context.LoginHooks.notifyFailure(lua_runtime.lua, &lua_context, &anim, screen);
            refresh = true;
            continue;
        }
        if (lua_context.login.pending) |pending| {
            if (pending.action != null) continue;
        }

        const wait_ms = wait: {
            const now = time.nowMs(init.io);
            var deadline = next_poll_ms;
            if (can_render) {
                if (animations.isRunning()) deadline = @min(deadline, next_tick_ms);
                if (animation_pending) deadline = @min(deadline, next_draw_ms);
                if (ui.nextRefresh(last_system_refresh_ms, next_draw_ms)) |refresh_ms| {
                    deadline = @min(deadline, refresh_ms);
                }
            }
            if (vt_active) {
                if (idle.nextDeadline()) |idle_ms| deadline = @min(deadline, idle_ms);
            }
            if (lua_context.timers.nextDeadline()) |timer_ms| deadline = @min(deadline, timer_ms);
            break :wait @max(deadline - now, 0);
        };
        const event = try lua_runtime.nextEvent(@intCast(wait_ms)) orelse continue;
        switch (event) {
            .key => |k| key: {
                if (preview and k.matches('c', .{ .ctrl = true })) return;
                const was_hidden = ui.hidden;
                lua.Context.IdleState.onKey(lua_runtime.lua, &lua_context, &anim);
                if (try login.cancelAutologinOnKey(&login_box)) break :key;
                if (was_hidden and !ui.hidden) break :key;

                const focus_box = if (lua_context.loginHasFocus()) lua_context.login_box else null;
                if (lua_runtime.dispatchKey(k, &anim, focus_box)) break :key;

                const box = focus_box orelse continue;
                try login.handle(box, ui.fields.items(), k);
            },
            .resize => |r| {
                screen.height = r.h;
                screen.width = r.w;
                try anim.resize(screen);
            },
            else => continue,
        }
        ui.dirty = true;
    }
}

fn drawFrame(
    runtime: *const lua.Runtime,
    anim: *Animation,
    scene: Animation.Scene,
    view: lua.UiCanvas.View,
) !bool {
    const context = runtime.context;
    const animations = &context.animations;
    const ui = &context.ui;
    try tb.clear();

    const layers = if (ui.hidden)
        animations.layers
    else
        animations.layers.unionWith(ui.layers);
    const stock = !ui.hidden and ui.showStock();
    if (!stock) try tb.hideCursor();

    var ordered = layers.iterator(.{});
    while (ordered.next()) |index| {
        const layer: u8 = @intCast(index);
        if (!try animations.draw(runtime.lua, context, anim, scene, layer)) return false;
        if (stock and layer == Layer.scene) try view.box.drawScene(ui.stock_box);
        if (stock and layer == Layer.foreground) {
            try view.drawForeground(ui.stock_box, context.activeKeymapLabel());
            if (ui.stock) try key_hints.drawStock(context, anim.win);
        }
        if (!ui.draw(runtime.lua, context, view, layer)) return false;
    }

    if (animations.keyboard_focus != null or context.keymaps.exclusive != null) {
        try tb.hideCursor();
    }
    return true;
}

fn loadUsers(io: std.Io, login_box: *LoginBox, preview: bool) !?zgsld.users.UserList {
    const allocator = login_box.allocator;
    var accounts: ?zgsld.users.UserList = if (preview)
        null
    else
        zgsld.users.passwd.getUsers(allocator, io, .{}) catch |err| switch (err) {
            error.OutOfMemory, error.Canceled => return err,
            else => {
                try login_box.addError(locale.mark("Unable to list users"));
                return null;
            },
        };
    errdefer if (accounts) |*list| list.deinit();

    if (accounts) |list| {
        for (list.items) |user| {
            if (user.name.len == 0 or !std.unicode.utf8ValidateSlice(user.name)) continue;
            try login_box.users.append(allocator, .{ .account = user.name });
        }
    } else {
        for ([_][]const u8{ "alice", "bob" }) |name| {
            try login_box.users.append(allocator, .{ .account = name });
        }
    }

    const users = login_box.users.list.items;
    if (users.len != 0) {
        std.mem.sort(LoginBox.UserChoice, users, {}, LoginBox.UserChoice.lessThan);
        try login_box.users.append(allocator, .other);
    }
    return accounts;
}

fn loadSessions(
    io: std.Io,
    arena: std.mem.Allocator,
    login_box: *LoginBox,
    connection: *zgsld.ipc.Connection,
    config: *const lua.Config,
) !?zgsld.ipc.SessionList {
    const allocator = login_box.allocator;
    const result = connection.listSessions(io, allocator);
    var sessions: ?zgsld.ipc.SessionList = result catch |err| switch (err) {
        error.DesktopSessionsUnsupported => null,
        error.SessionListFailed => blk: {
            try login_box.addError(locale.mark("Unable to list sessions"));
            break :blk null;
        },
        else => return err,
    };
    errdefer if (sessions) |*list| list.deinit();

    if (sessions) |list| {
        for (list.items) |session| {
            try login_box.sessions.append(allocator, .{
                .id = try std.mem.concat(arena, u8, &.{ "desktop:", session.id }),
                .request = .{ .desktop = session.id },
                .kind = session.kind,
                .label = .{ .literal = session.name },
            });
        }
    }

    const custom = connection.capabilities.custom_sessions orelse return sessions;
    if (config.show_shell) try login_box.sessions.append(allocator, LoginBox.Session.shell);
    for (config.sessions) |session| {
        if (session.type == .x11 and !custom.x11) continue;
        try login_box.sessions.append(allocator, .{
            .id = try std.mem.concat(arena, u8, &.{ "custom:", session.id }),
            .request = .{ .custom = .{
                .session_type = if (session.type == .x11) .x11 else .command,
                .argv = session.argv,
            } },
            .kind = session.type,
            .label = .{ .literal = session.label orelse session.id },
        });
    }
    return sessions;
}
