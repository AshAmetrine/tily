const std = @import("std");
const builtin = @import("builtin");
const c = @import("c");

const domain = "tily";

const intl = if (builtin.os.tag == .linux) struct {
    extern fn bindtextdomain(name: [*:0]const u8, dir: [*:0]const u8) ?[*:0]const u8;
    extern fn bind_textdomain_codeset(name: [*:0]const u8, codeset: [*:0]const u8) ?[*:0]const u8;
    extern fn dgettext(name: [*:0]const u8, msgid: [*:0]const u8) [*:0]const u8;
    extern fn dngettext(
        name: [*:0]const u8,
        singular: [*:0]const u8,
        plural: [*:0]const u8,
        count: c_ulong,
    ) [*:0]const u8;
} else c;

pub fn init(
    arena: *std.heap.ArenaAllocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    prefix: []const u8,
    language: ?[:0]const u8,
) !?[:0]const u8 {
    var locale_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const directory = try std.mem.printSentinel(&locale_buffer, "{s}/share/locale", .{prefix}, 0);
    if (intl.bindtextdomain(domain, directory.ptr) == null) return error.OutOfMemory;

    // musl uses UTF-8 and accepts language codes directly in LC_MESSAGES.
    if (!builtin.target.isMuslLibC()) {
        if (intl.bind_textdomain_codeset(domain, "UTF-8") == null) return error.OutOfMemory;
        if (language) |name| {
            if (isLanguageCode(name)) return initLanguage(arena, io, name);
            if (env.contains("LANGUAGE")) {
                if (c.setenv("LANGUAGE", "", 1) != 0) return error.LocaleSetupFailed;
            }
        }
    }
    if (c.setlocale(c.LC_MESSAGES, language orelse "") == null) {
        _ = c.setlocale(c.LC_MESSAGES, "C");
    }
    return language;
}

/// Undo the previous preview's gettext override before applying the next one.
pub fn restoreLanguage(gpa: std.mem.Allocator, env: *const std.process.Environ.Map) !void {
    if (builtin.target.isMuslLibC()) return;
    if (env.get("LANGUAGE")) |original| {
        const value = try gpa.dupeSentinel(u8, original, 0);
        defer gpa.free(value);
        if (c.setenv("LANGUAGE", value.ptr, 1) != 0) return error.LocaleSetupFailed;
    } else if (c.unsetenv("LANGUAGE") != 0) {
        return error.LocaleSetupFailed;
    }
}

fn initLanguage(
    arena: *std.heap.ArenaAllocator,
    io: std.Io,
    language: [:0]const u8,
) !?[:0]const u8 {
    const allocator = arena.allocator();
    const current = c.setlocale(c.LC_MESSAGES, "");
    const current_name = if (current == null) "" else std.mem.span(current);
    const base = localeLanguage(current_name);

    if (c.setenv("LANGUAGE", language.ptr, 1) != 0) return error.LocaleSetupFailed;
    if (std.ascii.eqlIgnoreCase(base, language)) {
        return try allocator.dupeSentinel(u8, current_name, 0);
    }

    const gpa = arena.child_allocator;
    const locales = std.process.run(gpa, io, .{
        .argv = &.{ "locale", "-a" },
        .stdout_limit = .limited(128 * 1024),
        .stderr_limit = .limited(4096),
    }) catch |err| switch (err) {
        error.OutOfMemory, error.Canceled => return err,
        else => return null,
    };
    defer gpa.free(locales.stdout);
    defer gpa.free(locales.stderr);
    if (locales.term != .exited or locales.term.exited != 0) return null;

    const pam_locale = if (findUtf8Locale(locales.stdout, language)) |name|
        try allocator.dupeSentinel(u8, name, 0)
    else
        null;

    // Gettext ignores LANGUAGE in the C locale, including C.UTF-8.
    if (base.len == 0 or std.mem.eql(u8, base, "C") or std.mem.eql(u8, base, "POSIX")) {
        if (pam_locale) |name| {
            _ = c.setlocale(c.LC_MESSAGES, name.ptr);
        } else if (findUtf8Locale(locales.stdout, null)) |name| {
            const fallback = try gpa.dupeSentinel(u8, name, 0);
            defer gpa.free(fallback);
            _ = c.setlocale(c.LC_MESSAGES, fallback.ptr);
        }
    }

    return pam_locale;
}

fn isLanguageCode(name: []const u8) bool {
    if (name.len != 2 and name.len != 3) return false;
    for (name) |byte| {
        if (!std.ascii.isLower(byte)) return false;
    }
    return true;
}

fn localeLanguage(name: []const u8) []const u8 {
    return name[0 .. std.mem.findAny(u8, name, "_.@-") orelse name.len];
}

fn findUtf8Locale(locales: []const u8, language: ?[]const u8) ?[]const u8 {
    var best: ?[]const u8 = null;
    var lines = std.mem.tokenizeScalar(u8, locales, '\n');
    while (lines.next()) |line| {
        const name = std.mem.trim(u8, line, " \t\r");
        _, const suffix = std.mem.cutScalar(u8, name, '.') orelse continue;
        const encoding = std.mem.sliceTo(suffix, '@');
        if (!std.ascii.eqlIgnoreCase(encoding, "utf8") and
            !std.ascii.eqlIgnoreCase(encoding, "utf-8")) continue;

        const code = localeLanguage(name);
        if (!isLanguageCode(code)) continue;
        if (language) |requested| {
            if (!std.mem.eql(u8, code, requested)) continue;
        }
        if (best == null or std.mem.lessThan(u8, name, best.?)) best = name;
    }
    return best;
}

pub fn gettext(msgid: [:0]const u8) []const u8 {
    return std.mem.span(intl.dgettext(domain, msgid.ptr));
}

pub fn ngettext(singular: [:0]const u8, plural: [:0]const u8, count: c_ulong) []const u8 {
    return std.mem.span(intl.dngettext(domain, singular.ptr, plural.ptr, count));
}

/// Mark a message for extraction and defer translation until it is drawn.
pub fn mark(comptime msgid: [:0]const u8) [:0]const u8 {
    return msgid;
}
