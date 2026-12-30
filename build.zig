const std = @import("std");
const build_zon = @import("build.zig.zon");
const Translator = @import("translate_c").Translator;

const Backend = enum { embedded, zgsld, greetd };

pub fn build(b: *std.Build) !void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const backend = b.option(
        Backend,
        "backend",
        "Select the daemon backend (default: embedded)",
    ) orelse .embedded;
    const x11_support = b.option(
        bool,
        "x11",
        "Enable X11 session support (default: true)",
    ) orelse true;
    const truecolor_support = b.option(
        bool,
        "truecolor-support",
        "Enable truecolor support (default: true)",
    ) orelse true;
    const man_pages = b.option(
        enum { auto, enabled, disabled },
        "man-pages",
        "Generate and install the man page (default: auto)",
    ) orelse .auto;

    const options = b.addOptions();
    options.addOption(Backend, "backend", backend);
    options.addOption(bool, "x11_support", backend != .greetd and x11_support);
    options.addOption(bool, "truecolor_support", truecolor_support);

    const sem_ver = try std.SemanticVersion.parse(build_zon.version);
    const version_str = try getVersionStr(b, sem_ver);
    options.addOption([]const u8, "version", version_str);

    const clap = b.dependency("clap", .{
        .target = target,
        .optimize = optimize,
    });
    const zlua = b.dependency("zlua", .{
        .lang = .luajit,
        .target = target,
        .optimize = optimize,
    });
    const zgsld = b.dependency("zgsld", .{
        .target = target,
        .optimize = optimize,
        .embed_daemon = backend == .embedded,
        .x11 = x11_support,
    });

    const attr_width: i32 = if (truecolor_support) 32 else 16;
    const termbox2 = b.dependency("termbox2_zig", .{
        .target = target,
        .optimize = optimize,
        .attr_w = attr_width,
    });

    const translate_c = b.dependency("translate_c", .{});
    const translator: Translator = .init(translate_c, .{
        .c_source_file = b.path("src/c.h"),
        .target = target,
        .optimize = optimize,
    });

    const tily_mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "build_options", .module = options.createModule() },
            .{ .name = "zgsld", .module = zgsld.module("greeter") },
            .{ .name = "clap", .module = clap.module("clap") },
            .{ .name = "zlua", .module = zlua.module("zlua") },
            .{ .name = "c", .module = translator.mod },
            .{ .name = "termbox2", .module = termbox2.module("termbox2") },
        },
    });

    switch (backend) {
        .embedded => {
            const toml = try b.dependencyLazy("toml", .{ .target = target, .optimize = optimize });
            tily_mod.addImport("toml", toml.module("toml"));
        },
        .greetd => {
            const greetd = try b.dependencyLazy("zgsld_greetd", .{
                .target = target,
                .optimize = optimize,
                .external_zgsld = true,
            });
            const greetd_mod = greetd.module("zgsld_greetd");
            greetd_mod.addImport("greeter", zgsld.module("greeter"));
            tily_mod.addImport("zgsld_greetd", greetd_mod);
        },
        else => {},
    }

    if (target.result.os.tag == .freebsd) {
        tily_mod.linkSystemLibrary("intl", .{ .use_pkg_config = .no });
    }

    try addTranslations(b);
    try addLuaDefs(b);

    const test_step = b.step("test", "Run unit tests");
    const tests = b.addTest(.{
        .name = "tily",
        .root_module = tily_mod,
    });
    test_step.dependOn(&b.addRunArtifact(tests).step);

    const exe = b.addExecutable(.{
        .name = "tily",
        .root_module = tily_mod,
    });

    b.installArtifact(exe);
    b.installDirectory(.{
        .source_dir = b.path("lua"),
        .install_dir = .prefix,
        .install_subdir = "share/tily/lua",
    });

    if (man_pages != .disabled) {
        if (b.findProgram(.{ .names = &.{"scdoc"} })) |program| {
            const man_section = if (backend == .embedded) "8" else "1";
            const man_name = b.fmt("{s}.{s}", .{ exe.name, man_section });
            const scdoc = b.addSystemCommand(&.{program});
            scdoc.setStdIn(.{ .lazy_path = b.path(b.fmt("man/{s}.scd", .{man_name})) });
            const man = b.addInstallFile(
                scdoc.captureStdOut(.{ .basename = man_name }),
                b.fmt("share/man/man{s}/{s}", .{ man_section, man_name }),
            );
            b.getInstallStep().dependOn(&man.step);
        } else if (man_pages == .enabled) {
            const fail = b.addFail("scdoc is required when -Dman-pages=enabled");
            b.getInstallStep().dependOn(&fail.step);
        }
    }

    const run_step = b.step("run", "Run the app");
    const run = b.addRunFile(.{ .relative = .{
        .base = .install_bin,
        .sub_path = exe.out_filename,
    } });
    run.step.dependOn(b.getInstallStep());
    run.addPassthruArgs();
    run_step.dependOn(&run.step);
}

fn addLuaDefs(b: *std.Build) !void {
    const zlua = b.dependency("zlua", .{
        .lang = .luajit,
        .target = b.graph.host,
        .optimize = .Debug,
    });
    const zgsld = b.dependency("zgsld", .{
        .target = b.graph.host,
        .optimize = .Debug,
        .native_auth = false,
        .x11 = false,
    });
    const lua = b.createModule(.{
        .root_source_file = b.path("src/Lua.zig"),
        .imports = &.{
            .{ .name = "zlua", .module = zlua.module("zlua") },
            .{ .name = "zgsld", .module = zgsld.module("greeter") },
        },
    });
    const generator = b.addExecutable(.{
        .name = "gen-lua-defs",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/gen_lua_defs.zig"),
            .target = b.graph.host,
            .imports = &.{.{ .name = "lua", .module = lua }},
        }),
    });
    const run = b.addRunArtifact(generator);
    const definitions = run.captureStdOut(.{ .basename = "tily.d.lua" });
    const install = b.addInstallFile(definitions, "share/tily/meta/tily.d.lua");
    b.getInstallStep().dependOn(&install.step);
    b.step("install-lua-defs", "Install LuaLS API definitions").dependOn(&install.step);

    try addLuaReference(b, definitions);
}

fn addLuaReference(b: *std.Build, definitions: std.Build.LazyPath) !void {
    const source_path = "docs";
    const source = b.path(source_path);
    const sphinx = b.addSystemCommand(&.{
        "uv", "run", "--no-project", "--no-python-downloads", "--with-requirements",
    });
    sphinx.addFileArg2(source.path(b, "requirements.txt"), .{});
    sphinx.addArgs(&.{ "sphinx-build", "-b", "html", "-n", "-W", "-d" });
    _ = sphinx.addOutputDirectoryArg2("doctrees", .{});
    sphinx.addArg("-D");
    sphinx.addDirectoryArg2(definitions.dirname(), .{
        .prefix = "lua_ls_project_root=",
        .make_absolute = true,
    });
    sphinx.addDirectoryArg2(source, .{});
    const html = sphinx.addOutputDirectoryArg2("html", .{});

    const io = b.graph.io;
    const dir = try b.root.openDir(io, source_path, .{ .iterate = true });
    defer dir.close(io);
    var walker = try dir.walk(b.allocator);
    defer walker.deinit();
    b.dependOnDirectoryMetadata(source);
    while (try walker.next(io)) |entry| {
        const path = source.path(b, entry.path);
        switch (entry.kind) {
            .directory => b.dependOnDirectoryMetadata(path),
            .file => sphinx.addFileInput(path),
            else => {},
        }
    }
    sphinx.addFileInput(b.path("assets/icons/favicon.svg"));

    const install = b.addInstallDirectory(.{
        .source_dir = html,
        .install_dir = .prefix,
        .install_subdir = "lua-api",
    });
    b.step("lua-reference", "Build the Lua API reference (requires uv and EmmyLua)")
        .dependOn(&install.step);
}

fn addTranslations(b: *std.Build) !void {
    const io = b.graph.io;
    const extract = b.addSystemCommand(&.{
        "xgettext",
        "--language=C",
        "--from-code=UTF-8",
        "--keyword",
        "--keyword=gettext:1",
        "--keyword=ngettext:1,2",
        "--flag=ngettext:1:c-format",
        "--flag=ngettext:2:c-format",
        "--keyword=mark:1",
        "--add-comments=TRANSLATORS:",
        "--package-name=tily",
        "--copyright-holder=Ash Ametrine",
        "--output",
    });
    const template = extract.addOutputFileArg2("tily.pot", .{});
    extract.setCwd(b.path("."));

    const src = try b.root.openDir(io, "src", .{ .iterate = true });
    defer src.close(io);
    var walker = try src.walk(b.allocator);
    defer walker.deinit();
    var sources: std.ArrayList([]const u8) = .empty;
    b.dependOnDirectoryMetadata(b.path("src"));
    while (try walker.next(io)) |entry| {
        const path = b.fmt("src/{s}", .{entry.path});
        if (entry.kind == .directory) b.dependOnDirectoryMetadata(b.path(path));
        if (entry.kind == .file and std.mem.endsWith(u8, entry.path, ".zig")) {
            try sources.append(b.allocator, path);
        }
    }
    std.mem.sortUnstable([]const u8, sources.items, {}, struct {
        fn lessThan(_: void, a: []const u8, c: []const u8) bool {
            return std.mem.lessThan(u8, a, c);
        }
    }.lessThan);
    for (sources.items) |path| extract.addFileArg(b.path(path));

    const update = b.addUpdateSourceFiles();
    update.addCopyFileToSource(template, "po/tily.pot");
    b.step("update-translations", "Regenerate the translation template and sync catalogs")
        .dependOn(&update.step);

    const install = b.step("install-translations", "Compile and install translation catalogs");
    const po = try b.root.openDir(io, "po", .{ .iterate = true });
    defer po.close(io);
    b.dependOnDirectoryMetadata(b.path("po"));
    var iter = po.iterate();
    while (try iter.next(io)) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.name, ".po")) continue;
        const path = b.fmt("po/{s}", .{entry.name});

        const merge = b.addSystemCommand(&.{ "msgmerge", "--quiet", "--no-fuzzy-matching" });
        merge.addFileArg(b.path(path));
        merge.addFileArg(template);
        update.addCopyFileToSource(merge.captureStdOut(.{}), path);

        const language = std.Io.Dir.path.stem(entry.name);
        const msgfmt = b.addSystemCommand(&.{ "msgfmt", "--check", "-o" });
        const catalog = msgfmt.addOutputFileArg2("tily.mo", .{});
        msgfmt.addFileArg(b.path(path));
        const dest = b.fmt("share/locale/{s}/LC_MESSAGES/tily.mo", .{language});
        install.dependOn(&b.addInstallFile(catalog, dest).step);
    }
}

fn getVersionStr(b: *std.Build, version: std.SemanticVersion) ![]const u8 {
    const version_str = b.fmt("{d}.{d}.{d}", .{ version.major, version.minor, version.patch });

    const git_describe_raw = switch (b.runFallible(&[_][]const u8{
        "git",
        "-C",
        b.root.root_dir.path orelse ".",
        "describe",
        "--match",
        "*.*.*",
        "--tags",
    }, .{ .stderr_behavior = .ignore })) {
        .success => |stdout| stdout,
        else => return version_str,
    };
    var git_describe = std.mem.trim(u8, git_describe_raw, " \n\r");
    git_describe = std.mem.trimStart(u8, git_describe, "v");

    switch (std.mem.countScalar(u8, git_describe, '-')) {
        0 => {
            if (!std.mem.eql(u8, version_str, git_describe)) {
                std.debug.print("version '{s}' does not match git tag: '{s}'\n", .{ version_str, git_describe });
                std.process.exit(1);
            }
            return version_str;
        },
        2 => {
            // Untagged development build (e.g. 0.10.0-dev.2025+ecf0050a9).
            var it = std.mem.splitScalar(u8, git_describe, '-');
            const tagged_ancestor = it.first();
            const commit_height = it.next().?;
            const commit_id = it.next().?;

            const ancestor_ver = try std.SemanticVersion.parse(tagged_ancestor);
            if (version.order(ancestor_ver) != .gt) {
                std.debug.print("version '{f}' must be greater than tagged ancestor '{f}'\n", .{ version, ancestor_ver });
                std.process.exit(1);
            }

            const hash = std.mem.cutPrefix(u8, commit_id, "g") orelse {
                std.debug.print("Unexpected `git describe` output: {s}\n", .{git_describe});
                return version_str;
            };

            // The version is reformatted in accordance with the https://semver.org specification.
            return b.fmt("{s}-dev.{s}+{s}", .{ version_str, commit_height, hash });
        },
        else => {
            std.debug.print("Unexpected `git describe` output: {s}\n", .{git_describe});
            return version_str;
        },
    }
}
