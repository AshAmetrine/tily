const std = @import("std");
const build_options = @import("build_options");
const zgsld = @import("zgsld");
const clap = @import("clap");
const toml = @import("toml");
const tb = @import("termbox2");
const time = @import("time.zig");
const terminal = @import("terminal.zig");
const Rect = terminal.Rect;
const Greeter = @import("Greeter.zig");
const Animation = @import("Animation.zig");
const locale = @import("locale.zig");
const Login = @import("Login.zig");
const Fields = Login.Fields;
const GreeterConfig = @import("Config.zig");
const desktop = @import("desktop.zig");

const Connector = switch (build_options.backend) {
    .embedded, .zgsld => zgsld.Connector.Zgsld,
    .greetd => @import("zgsld_greetd").Connector,
};

pub fn main(init: std.process.Init) !void {
    try zgsld.dispatch(init, .{
        .greeter = greeterMain,
        .daemon = .{ .run = if (build_options.backend == .embedded) daemonMain else null },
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
    cli_params_text ++ if (build_options.backend == .embedded) daemon_params else "",
);
const CliResult = clap.Result(clap.Help, &cli_params, clap.parsers.default);

fn previewMode(res: *const CliResult) ?Greeter.PreviewMode {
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
        const version = std.fmt.comptimePrint(
            "tily {s}\nfeatures: backend={s}, truecolor={}, x11={}\n",
            .{
                build_options.version,
                @tagName(build_options.backend),
                build_options.truecolor_support,
                build_options.x11_support,
            },
        );
        return std.Io.File.stderr().writeStreamingAll(init.io, version);
    }

    const preview_mode = previewMode(&res);
    if (res.args.validate != 0) {
        if (preview_mode != null) {
            std.log.err("--validate cannot be combined with preview modes", .{});
            return error.InvalidArguments;
        }

        const daemon_path = if (build_options.backend == .embedded)
            res.args.@"daemon-config"
        else
            null;

        const defaults = res.args.config == null and daemon_path == null;
        if (build_options.backend == .embedded and (defaults or daemon_path != null)) {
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

fn runGreeter(init: std.process.Init, res: *const CliResult, mode: ?Greeter.PreviewMode) !void {
    var bin_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const bin_len = try std.process.executableDirPath(init.io, &bin_buffer);
    const prefix = std.Io.Dir.path.dirname(bin_buffer[0..bin_len]) orelse
        return error.InvalidInstallPath;

    const options: Greeter.Options = .{
        .prefix = prefix,
        .path = res.args.config,
        .validate = res.args.validate != 0,
        .preview_mode = mode,
        .default_session = res.args.@"default-session",
    };
    if (!options.validate) try tb.init();
    defer if (!options.validate) tb.shutdown() catch {};

    if (mode != null) return @import("preview.zig").run(init, options);
    return runLogin(init, options);
}

pub fn runLogin(init: std.process.Init, options: Greeter.Options) !void {
    var greeter = try Greeter.init(init.gpa, init.io);
    defer greeter.deinit();
    const config = try greeter.loadConfig(options);
    if (options.validate) return;

    const preview = options.preview_mode != null;
    const arena = greeter.arena.allocator();
    const env = init.environ_map;
    const pam_locale = try locale.init(
        &greeter.arena,
        init.io,
        env,
        options.prefix,
        config.language,
    );

    const preview_password = "tily";
    const preview_prompt = if (preview) locale.gettext("Password: ") else "";
    const preview_steps = [_]zgsld.Connector.Preview.Step{
        .challenge(preview_prompt, .{ .value = preview_password }, .{}),
    };
    var connector: union(enum) {
        preview: zgsld.Connector.Preview,
        backend: Connector,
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
            .autologin = if (options.preview_mode == .autologin) .{
                .user = "alice",
                .session = .{ .desktop = "wayland" },
                .timeout_seconds = 5,
            } else null,
        }),
    } else .{ .backend = .init(.fromInit(&init)) };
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
        std.Io.Dir.openDirAbsolute(init.io, Login.Cache.directory, .{}) catch |err| blk: {
            std.log.warn("Unable to open '{s}' ({t})", .{ Login.Cache.directory, err });
            break :blk null;
        };
    defer if (state_dir) |dir| dir.close(init.io);

    const cache: Login.Cache = if (state_dir) |dir|
        Login.Cache.load(dir, init.io, arena) catch |err| blk: {
            std.log.warn("Unable to load login state ({t})", .{err});
            break :blk .{};
        }
    else
        .{};

    try greeter.terminal_color.apply();

    const screen: Rect = .{ .x = 0, .y = 0, .width = try tb.width(), .height = try tb.height() };

    var seed: u64 = undefined;
    init.io.random(std.mem.asBytes(&seed));
    var rng = std.Random.DefaultPrng.init(seed);
    const random = rng.random();
    const term = env.get("TERM") orelse "";
    var anim = Animation.init(init.gpa, screen, random, .{
        // The Linux console replaces dim foreground colours with grey.
        .dim_colors = !std.mem.eql(u8, term, "linux"),
        .block_ramp = config.animation.block_ramp,
    });
    defer anim.deinit();
    if (greeter.animations.selected) |handle| try handle.prepare(&anim);

    var sessions: ?zgsld.ipc.SessionList = null;
    defer if (sessions) |*list| list.deinit();
    var accounts: ?zgsld.users.UserList = null;
    defer if (accounts) |*list| list.deinit();
    greeter.ui.style = .{
        .prompt_mask = config.prompt.mask,
        .error_fg = greeter.terminal_color.namedColor(.red, .{}),
    };
    var response_buffer: [Fields.response_capacity]u8 = undefined;
    var fields = Fields.init(init.gpa, &response_buffer, .{
        .username_mode = config.username.mode,
        .default_session = options.default_session,
    });
    defer fields.deinit();
    fields.cache = cache;
    if (config.info_line.initial_message) |message| {
        try fields.info_line.append(init.gpa, .{
            .err = false,
            .message = .{ .literal = message },
        });
    }
    if (preview) {
        // TRANSLATORS: The preview password is appended after this label.
        const label = locale.gettext("Preview password: ");
        try fields.info_line.append(init.gpa, .{
            .err = false,
            .message = .{ .literal = try std.mem.concat(arena, u8, &.{ label, preview_password }) },
        });
    }
    if (config.username.mode == .picker) accounts = try loadUsers(init.io, &fields, preview);
    sessions = try loadSessions(arena, init.io, env, &fields, connection, &config);
    try fields.restoreLastLogin();

    var incoming: Login.EventBuffer = undefined;
    var login: Login = .{
        .fields = &fields,
        .io = init.io,
        .allocator = init.gpa,
        .connection = connection,
        .pam_locale = pam_locale,
        .reader = .init(init.io, init.gpa, connection, &incoming),
    };
    defer login.deinit();
    try login.requestAutologin();

    const start_ms = time.nowMs(init.io);
    greeter.timers.start(start_ms);
    greeter.idle.start(start_ms);
    var event_loop: Greeter.EventLoop = .{
        .greeter = &greeter,
        .login = &login,
        .anim = &anim,
        .renderer = .init(config.animation, start_ms),
        .state_dir = state_dir,
        .next_poll_ms = start_ms,
        .vt = detect: {
            const fds = tb.getFDs() catch break :detect null;
            const number = zgsld.vt.current(fds.tty_fd, env) catch break :detect null;
            break :detect .{ .fd = fds.tty_fd, .number = number };
        },
    };
    try event_loop.run();
    if (preview and config.language != null) try locale.restoreLanguage(init.gpa, env);
}

fn loadUsers(io: std.Io, fields: *Fields, preview: bool) !?zgsld.users.UserList {
    const allocator = fields.allocator;
    var accounts: ?zgsld.users.UserList = if (preview)
        null
    else
        zgsld.users.passwd.getUsers(allocator, io, .{}) catch |err| switch (err) {
            error.OutOfMemory, error.Canceled => return err,
            else => {
                try fields.addError(locale.mark("Unable to list users"));
                return null;
            },
        };
    errdefer if (accounts) |*list| list.deinit();

    if (accounts) |list| {
        for (list.items) |user| {
            if (user.name.len == 0 or !std.unicode.utf8ValidateSlice(user.name)) continue;
            try fields.users.append(allocator, .{ .account = user.name });
        }
    } else {
        for ([_][]const u8{ "alice", "bob" }) |name| {
            try fields.users.append(allocator, .{ .account = name });
        }
    }

    const users = fields.users.list.items;
    if (users.len != 0) {
        std.mem.sort(Fields.UserChoice, users, {}, Fields.UserChoice.lessThan);
        try fields.users.append(allocator, .other);
    }
    return accounts;
}

fn loadSessions(
    arena: std.mem.Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    fields: *Fields,
    connection: *zgsld.ipc.Connection,
    config: *const GreeterConfig,
) !?zgsld.ipc.SessionList {
    const allocator = fields.allocator;
    const result = connection.listSessions(io, allocator);
    var sessions: ?zgsld.ipc.SessionList = result catch |err| switch (err) {
        error.DesktopSessionsUnsupported => blk: {
            if (connection.capabilities.custom_sessions == null) return null;

            const desktop_sessions = try desktop.listSessions(arena, io, env);
            for (desktop_sessions) |session| {
                try fields.sessions.append(allocator, .fromEntry(session));
            }
            break :blk null;
        },
        error.SessionListFailed => blk: {
            try fields.addError(locale.mark("Unable to list sessions"));
            break :blk null;
        },
        else => return err,
    };
    errdefer if (sessions) |*list| list.deinit();

    if (sessions) |list| {
        for (list.items) |session| {
            try fields.sessions.append(allocator, .fromDaemon(session));
        }
    }

    const custom = connection.capabilities.custom_sessions orelse return sessions;
    if (config.show_shell) try fields.sessions.append(allocator, Login.Session.shell);
    for (config.sessions) |session| {
        if (session.type == .x11 and !custom.x11) continue;
        try fields.sessions.append(allocator, .fromConfig(session));
    }
    return sessions;
}
