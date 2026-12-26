//! Command-line parsing.
//!
//! The string fields borrow from argv, which lives for the whole process, so
//! nothing here is allocated and there is nothing to free.

const std = @import("std");

pub const CliArgs = struct {
    output: ?[]const u8 = null,
    shader_path: ?[]const u8 = null,
    shader_dir: ?[]const u8 = null,
    sprite_dir: ?[]const u8 = null,
    theme_name: ?[]const u8 = null,
    config_path: ?[]const u8 = null,
    effect_name: ?[]const u8 = null,
    set_theme: ?[]const u8 = null,
    wallpaper: ?[]const u8 = null,
    wallpapers: ?[]const u8 = null,
    wallpaper_fit: ?[]const u8 = null,
    wallpaper_order: ?[]const u8 = null,
    wallpaper_interval: ?[]const u8 = null,
    wallpaper_recursive: ?[]const u8 = null,
    wallpaper_rotation_defer_visible: ?[]const u8 = null,
    effects: ?[]const u8 = null,
    effect_order: ?[]const u8 = null,
    effect_interval: ?[]const u8 = null,
    preload_wallpapers: ?[]const u8 = null,
    list_themes: bool = false,
    list_effects: bool = false,
    fps: bool = false,
};

pub const usage_text =
    \\Wayland shader wallpaper daemon for Hyprland with window-aware effects.
    \\
    \\Usage: hyprglaze [options]
    \\
    \\  --output NAME      Monitor to render on, per `hyprctl monitors`
    \\                     (default: the focused monitor at startup)
    \\  --config PATH      TOML config path (default: ~/.config/hypr/hyprglaze.toml)
    \\  --effect NAME      Effect to render (or comma list: snow,fluid,none)
    \\  --effects LIST     Effect list (comma-separated; overrides --effect)
    \\  --effect-order O   Effect order: default|random|random-shuffle|ascending|descending|newest|oldest
    \\  --effect-interval I  Effect interval seconds or min:max (e.g. 300 or 120:600)
    \\  --shader PATH      Fragment shader path (overrides effect default)
    \\  --shader-dir DIR   Directory to resolve shader files from
    \\  --sprite-dir DIR   Directory to resolve sprite files from
    \\  --theme NAME       Gogh color scheme name
    \\  --wallpaper PATH   Wallpaper file/dir (or comma list via --wallpapers)
    \\  --wallpapers LIST  Wallpaper list (comma-separated; overrides --wallpaper)
    \\  --wallpaper-fit M  Wallpaper fit: fill|cover|contain|tile
    \\  --wallpaper-order O  Wallpaper order: default|random|random-shuffle|ascending|descending|newest|oldest
    \\  --wallpaper-interval I  Wallpaper interval seconds or min:max
    \\  --wallpaper-recursive B  Scan wallpaper dirs recursively (true/false)
    \\  --wallpaper-rotation-defer-visible B  Defer per-workspace wallpaper change while visible (true/false)
    \\  --preload-wallpapers B  Preload wallpapers (true/false)
    \\  --set-theme NAME   Persist a theme to the config file and exit (hot-reloads)
    \\  --list-themes      List available themes and exit
    \\  --list-effects     List available effects and exit
    \\  --fps              Log frames-per-second every second
    \\  --help, -h         Show this help
    \\
;

const StrField = enum {
    config, effect, shader, shader_dir, sprite_dir, theme, set_theme, output,
    wallpaper, wallpapers, wallpaper_fit, wallpaper_order, wallpaper_interval, wallpaper_recursive, wallpaper_rotation_defer_visible,
    effects, effect_order, effect_interval, preload_wallpapers,
};
const BoolField = enum { list_themes, list_effects, fps, help };

fn strField(key: []const u8) ?StrField {
    const map = [_]struct { []const u8, StrField }{
        .{ "--config", .config },
        .{ "--effect", .effect },
        .{ "--shader", .shader },
        .{ "--shader-dir", .shader_dir },
        .{ "--sprite-dir", .sprite_dir },
        .{ "--theme", .theme },
        .{ "--set-theme", .set_theme },
        .{ "--output", .output },
        .{ "--wallpaper", .wallpaper },
        .{ "--wallpapers", .wallpapers },
        .{ "--wallpaper-fit", .wallpaper_fit },
        .{ "--wallpaper-order", .wallpaper_order },
        .{ "--wallpaper-interval", .wallpaper_interval },
        .{ "--wallpaper-recursive", .wallpaper_recursive },
        .{ "--wallpaper-rotation-defer-visible", .wallpaper_rotation_defer_visible },
        .{ "--effects", .effects },
        .{ "--effect-order", .effect_order },
        .{ "--effect-interval", .effect_interval },
        .{ "--preload-wallpapers", .preload_wallpapers },
    };
    for (map) |e| if (std.mem.eql(u8, key, e[0])) return e[1];
    return null;
}

fn boolField(key: []const u8) ?BoolField {
    const map = [_]struct { []const u8, BoolField }{
        .{ "--list-themes", .list_themes },
        .{ "--list-effects", .list_effects },
        .{ "--fps", .fps },
        .{ "--help", .help },
        .{ "-h", .help },
    };
    for (map) |e| if (std.mem.eql(u8, key, e[0])) return e[1];
    return null;
}

/// Minimal in-tree CLI parser. Supports `--key value`, `--key=value`, and
/// bool flags; an unknown argument is an error. `--help` prints the usage
/// and exits. `argv[0]` (the program path) is skipped.
pub fn parse(argv: []const [*:0]const u8) !CliArgs {
    var out = CliArgs{};
    var i: usize = 1;
    while (i < argv.len) : (i += 1) {
        const arg = std.mem.span(argv[i]);
        // Split "--key=value" → key, value.
        var key: []const u8 = arg;
        var value: ?[]const u8 = null;
        if (std.mem.indexOfScalar(u8, arg, '=')) |eq| {
            key = arg[0..eq];
            value = arg[eq + 1 ..];
        }

        if (strField(key)) |sk| {
            const v = value orelse blk: {
                i += 1;
                if (i >= argv.len) {
                    std.log.err("missing value for {s}", .{key});
                    return error.MissingArgValue;
                }
                break :blk std.mem.span(argv[i]);
            };
            switch (sk) {
                .config => out.config_path = v,
                .effect => {
                    out.effect_name = v;
                    out.effects = null;
                },
                .shader => out.shader_path = v,
                .shader_dir => out.shader_dir = v,
                .sprite_dir => out.sprite_dir = v,
                .theme => out.theme_name = v,
                .set_theme => out.set_theme = v,
                .output => out.output = v,
                .wallpaper => {
                    out.wallpaper = v;
                    out.wallpapers = null;
                },
                .wallpapers => {
                    out.wallpapers = v;
                    out.wallpaper = null;
                },
                .wallpaper_fit => out.wallpaper_fit = v,
                .wallpaper_order => out.wallpaper_order = v,
                .wallpaper_interval => out.wallpaper_interval = v,
                .wallpaper_recursive => out.wallpaper_recursive = v,
                .wallpaper_rotation_defer_visible => out.wallpaper_rotation_defer_visible = v,
                .effects => {
                    out.effects = v;
                    out.effect_name = null;
                },
                .effect_order => out.effect_order = v,
                .effect_interval => out.effect_interval = v,
                .preload_wallpapers => out.preload_wallpapers = v,
            }
            continue;
        }

        const bk = boolField(key) orelse {
            std.log.err("unknown argument: {s}", .{arg});
            return error.UnknownArg;
        };
        switch (bk) {
            .list_themes => out.list_themes = true,
            .list_effects => out.list_effects = true,
            .fps => out.fps = true,
            .help => {
                // Plain stdout, not the log: help is program output.
                const io = std.Io.Threaded.global_single_threaded.io();
                var stdout_buf: [1024]u8 = undefined;
                var stdout_writer = std.Io.File.stdout().writer(io, &stdout_buf);
                stdout_writer.interface.writeAll(usage_text) catch {};
                stdout_writer.interface.flush() catch {};
                std.process.exit(0);
            },
        }
    }
    return out;
}

test "parse reads --key value, --key=value and flags without copying" {
    const argv = [_][*:0]const u8{ "hyprglaze", "--effect", "fire", "--output=DP-1", "--fps" };
    const a = try parse(&argv);
    try std.testing.expectEqualStrings("fire", a.effect_name.?);
    try std.testing.expectEqualStrings("DP-1", a.output.?);
    try std.testing.expect(a.fps);
    try std.testing.expect(a.theme_name == null);
    // Borrowed straight from argv.
    try std.testing.expectEqual(@intFromPtr(argv[2]), @intFromPtr(a.effect_name.?.ptr));
}

test "conflicting single and list flags: last one wins" {
    const argv1 = [_][*:0]const u8{ "hyprglaze", "--effect", "snow", "--effects", "fire,fluid" };
    const a1 = try parse(&argv1);
    try std.testing.expect(a1.effect_name == null);
    try std.testing.expectEqualStrings("fire,fluid", a1.effects.?);

    const argv2 = [_][*:0]const u8{ "hyprglaze", "--effects", "fire,fluid", "--effect", "snow" };
    const a2 = try parse(&argv2);
    try std.testing.expect(a2.effects == null);
    try std.testing.expectEqualStrings("snow", a2.effect_name.?);

    const argv3 = [_][*:0]const u8{ "hyprglaze", "--wallpaper", "a.png", "--wallpapers", "a.png,b.png" };
    const a3 = try parse(&argv3);
    try std.testing.expect(a3.wallpaper == null);
    try std.testing.expectEqualStrings("a.png,b.png", a3.wallpapers.?);

    const argv4 = [_][*:0]const u8{ "hyprglaze", "--wallpapers", "a.png,b.png", "--wallpaper", "c.png" };
    const a4 = try parse(&argv4);
    try std.testing.expect(a4.wallpapers == null);
    try std.testing.expectEqualStrings("c.png", a4.wallpaper.?);
}
