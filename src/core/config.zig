const std = @import("std");
const toml = @import("toml");
const iohelp = @import("io_helper.zig");
const workspace_slide = @import("workspace_slide.zig");

const log = std.log.scoped(.config);

/// Workspace-slide override. `auto` mirrors whatever animation is
/// detected from Hyprland; the rest force an axis or disable sliding.
pub const WorkspaceSlideOverride = enum { auto, horizontal, vertical, none };

pub const RotationOrder = enum { default, random, random_shuffle, ascending, descending, newest, oldest };

pub const Interval = struct {
    min_s: f32 = 0,
    max_s: f32 = 0,

    pub fn enabled(self: Interval) bool {
        return self.max_s > 0;
    }

    pub fn pick(self: Interval, rand: std.Random) f32 {
        if (!self.enabled()) return 0;
        const minv = @max(0, self.min_s);
        const maxv = @max(minv, self.max_s);
        if (maxv <= minv) return maxv;
        return minv + rand.float(f32) * (maxv - minv);
    }
};

/// Generic key-value params for effects to read from their config section.
/// Avoids coupling effects to the Config struct.
pub const EffectParams = struct {
    table: ?toml.Table,

    pub fn getFloat(self: EffectParams, key: []const u8, default: f32) f32 {
        if (self.table) |t| {
            if (t.get(key)) |val| {
                return switch (val) {
                    .float => @floatCast(val.float),
                    .integer => @floatFromInt(val.integer),
                    else => default,
                };
            }
        }
        return default;
    }

    pub fn getInt(self: EffectParams, key: []const u8, default: i64) i64 {
        if (self.table) |t| {
            if (t.get(key)) |val| {
                return switch (val) {
                    .integer => val.integer,
                    else => default,
                };
            }
        }
        return default;
    }

    /// Returns a string value from the section, or `default` if missing.
    ///
    /// LIFETIME: the returned slice points into `Config.raw_arena` (the
    /// arena owned by the parent Config). It is invalidated by the next
    /// `reloadConfig` in the main loop. **Consume immediately** — pass it
    /// to a function that copies it (e.g. `Texture.loadFromFile`,
    /// `bufPrint`). Do NOT store it on a Context struct that survives
    /// across frames; that's a use-after-free waiting to happen.
    pub fn getString(self: EffectParams, key: []const u8, default: ?[]const u8) ?[]const u8 {
        if (self.table) |t| {
            if (t.get(key)) |val| {
                return switch (val) {
                    .string => val.string,
                    else => default,
                };
            }
        }
        return default;
    }

    pub fn getBool(self: EffectParams, key: []const u8, default: bool) bool {
        if (self.table) |t| {
            if (t.get(key)) |val| {
                return switch (val) {
                    .boolean => val.boolean,
                    else => default,
                };
            }
        }
        return default;
    }

    pub const empty = EffectParams{ .table = null };
};

pub const CliOverrides = struct {
    effect: ?[]const u8 = null,
    shader: ?[]const u8 = null,
    shader_dir: ?[]const u8 = null,
    sprite_dir: ?[]const u8 = null,
    theme: ?[]const u8 = null,
    wallpaper: ?[]const u8 = null,
    wallpapers: ?[][]u8 = null,
    wallpaper_order: ?RotationOrder = null,
    wallpaper_interval: ?Interval = null,
    wallpaper_rotation_defer_while_visible: ?bool = null,
    wallpaper_recursive: ?bool = null,
    wallpaper_fit: ?[]const u8 = null,
    effects: ?[][]u8 = null,
    effect_order: ?RotationOrder = null,
    effect_interval: ?Interval = null,
    preload_wallpapers: ?bool = null,
};

pub const Config = struct {
    effect: []const u8,
    shader: []const u8,
    shader_dir: ?[]const u8 = null,
    sprite_dir: ?[]const u8 = null,
    theme: ?[]const u8,
    wallpaper: ?[]const u8 = null,
    wallpapers: [][]u8 = &.{},
    wallpaper_order: RotationOrder = .random,
    wallpaper_interval: Interval = .{},
    wallpaper_rotation_defer_while_visible: bool = true,
    wallpaper_recursive: bool = false,
    wallpaper_fit: []u8 = &.{}, // owned; empty means default "fill"
    effects: [][]u8 = &.{},
    effect_order: RotationOrder = .random,
    effect_interval: Interval = .{},
    preload_wallpapers: bool = true,
    cli: CliOverrides = .{},
    /// `output` — name of the monitor to render on, as reported by
    /// `hyprctl monitors`. null = the focused monitor at startup. Bound when
    /// the layer surface is created, so a change needs a restart.
    output: ?[]const u8,
    /// `output_wait` — seconds to wait for the output to come back after it
    /// is removed (a monitor power cycle, a mode change) before giving up
    /// and exiting non-zero. 0 = wait forever. Default 60 when `output` is
    /// set (a pinned instance has a supervisor that restarts it), 0
    /// otherwise (an unpinned one usually does not).
    output_wait: f32,
    /// Whether `output_wait` was written in the file. The default depends
    /// on `output`, which `--output` can set after parsing.
    output_wait_set: bool,
    transition_duration: f32,
    /// `[transition] fade_in` — seconds to fade in from the theme
    /// background on launch and whenever the surface is rebuilt (a
    /// reconnect, a lost context, the output coming back). 0 disables.
    fade_in: f32,
    cursor_smoothing: f32,
    geometry_smoothing: f32,
    /// `[transition] workspace_slide` — axis override, default auto.
    workspace_slide: WorkspaceSlideOverride,
    /// `[transition] workspace_duration` — seconds; 0 = auto (detected
    /// from Hyprland's animation speed). Bezier easing only.
    workspace_duration: f32,
    /// `[transition] workspace_spring = "mass,stiffness,dampening"` —
    /// mirrors a custom `hl.curve` spring (Hyprland does not expose
    /// spring parameters over IPC). null = hyprutils defaults.
    workspace_spring: ?workspace_slide.Spring,
    /// `[transition] window_spring = "mass,stiffness,dampening"` — the
    /// same mirror for the spring on Hyprland's window move animation.
    window_spring: ?workspace_slide.Spring,
    config_path: []const u8,

    /// Arena that owns every string slice inside `raw_table` (and hence
    /// every slice returned by `EffectParams.getString`). Freed in
    /// `Config.deinit`, which means a `reloadConfig` swap invalidates all
    /// outstanding string slices borrowed from this Config.
    raw_arena: ?std.heap.ArenaAllocator = null,
    /// Top-level TOML table. Effect params are read out of it lazily via
    /// `effectParams(cfg, "<section>")`. Slices into nested string values
    /// live in `raw_arena` — see the lifetime warning on
    /// `EffectParams.getString`.
    raw_table: ?toml.Table = null,
};

pub fn load(allocator: std.mem.Allocator, path: []const u8) !Config {
    const expanded = try expandHome(allocator, path);
    defer allocator.free(expanded);

    const data = iohelp.readFileAlloc(allocator, expanded, 1024 * 1024) catch |err| {
        log.err("failed to read config '{s}': {}", .{ expanded, err });
        return err;
    };
    defer allocator.free(data);

    return parse(allocator, data, path);
}

fn parseStringOrArray(allocator: std.mem.Allocator, v: toml.Value) ![][]u8 {
    switch (v) {
        .string => |str| {
            const one = try allocator.alloc([]u8, 1);
            errdefer allocator.free(one);
            one[0] = try allocator.dupe(u8, str);
            return one;
        },
        .array => |arr| {
            var list: std.ArrayList([]u8) = .empty;
            errdefer { for (list.items) |x| allocator.free(x); list.deinit(allocator); }
            for (arr.items) |item| {
                if (item != .string) continue;
                const duped = try allocator.dupe(u8, item.string);
                list.append(allocator, duped) catch |err| {
                    allocator.free(duped);
                    return err;
                };
            }
            if (list.items.len == 0) return &.{};
            return try list.toOwnedSlice(allocator);
        },
        else => return &.{},
    }
}

fn freeStringList(allocator: std.mem.Allocator, list: [][]u8) void {
    for (list) |x| allocator.free(x);
    if (list.len > 0) allocator.free(list);
}

fn parseInterval(v: toml.Value) Interval {
    switch (v) {
        .integer => |i| { const s: f32 = @floatFromInt(i); return .{ .min_s = s, .max_s = s }; },
        .float => |f| { const s: f32 = @floatCast(f); return .{ .min_s = s, .max_s = s }; },
        .array => |arr| {
            if (arr.items.len >= 2) {
                const a: f32 = switch (arr.items[0]) { .integer => |i| @floatFromInt(i), .float => |f| @floatCast(f), else => 0 };
                const b: f32 = switch (arr.items[1]) { .integer => |i| @floatFromInt(i), .float => |f| @floatCast(f), else => 0 };
                return .{ .min_s = @max(0, @min(a, b)), .max_s = @max(0, @max(a, b)) };
            }
            if (arr.items.len == 1) {
                const a: f32 = switch (arr.items[0]) { .integer => |i| @floatFromInt(i), .float => |f| @floatCast(f), else => 0 };
                return .{ .min_s = @max(0, a), .max_s = @max(0, a) };
            }
            return .{};
        },
        else => return .{},
    }
}

fn parseIntervalField(t: toml.Table, key: []const u8) Interval {
    const v = t.get(key) orelse return .{};
    return parseInterval(v);
}

pub fn parseOrderStr(s: []const u8) RotationOrder {
    if (std.ascii.eqlIgnoreCase(s, "default")) return .default;
    if (std.ascii.eqlIgnoreCase(s, "random")) return .random;
    if (std.ascii.eqlIgnoreCase(s, "random-shuffle") or std.ascii.eqlIgnoreCase(s, "shuffle")) return .random_shuffle;
    if (std.ascii.eqlIgnoreCase(s, "ascending") or std.ascii.eqlIgnoreCase(s, "asc") or std.ascii.eqlIgnoreCase(s, "sequential") or std.ascii.eqlIgnoreCase(s, "sequence") or std.ascii.eqlIgnoreCase(s, "in-order") or std.ascii.eqlIgnoreCase(s, "ordered") or std.ascii.eqlIgnoreCase(s, "order") or std.ascii.eqlIgnoreCase(s, "alphabetical"))
        return .ascending;
    if (std.ascii.eqlIgnoreCase(s, "descending") or std.ascii.eqlIgnoreCase(s, "desc") or std.ascii.eqlIgnoreCase(s, "reverse"))
        return .descending;
    if (std.ascii.eqlIgnoreCase(s, "newest")) return .newest;
    if (std.ascii.eqlIgnoreCase(s, "oldest")) return .oldest;
    return .random;
}

fn parseOrder(v: toml.Value) RotationOrder {
    if (v != .string) return .random;
    return parseOrderStr(v.string);
}

fn parseOrderField(t: toml.Table, key: []const u8, default: RotationOrder) RotationOrder {
    const v = t.get(key) orelse return default;
    return parseOrder(v);
}

pub fn parse(allocator: std.mem.Allocator, data: []const u8, source_path: []const u8) !Config {
    // Parse as generic Table to retain all sections
    var parser = toml.Parser(toml.Table).init(allocator);
    defer parser.deinit();

    const result = parser.parseString(data) catch |err| {
        if (parser.error_info) |info| {
            switch (info) {
                .parse => |pos| log.warn("TOML parse error at line {d} (pos {d})", .{ pos.line, pos.pos }),
                .struct_mapping => log.warn("TOML struct mapping error", .{}),
                // Only raised under Options.disallow_unknown_fields, which we
                // leave off: parsing into a generic Table has no fields to miss.
                .unknown_fields => |uf| log.warn("TOML unknown keys: {d}", .{uf.keys.len}),
            }
        }
        return err;
    };
    // Don't deinit result on success — we keep the arena alive for effect
    // params (Config.raw_arena owns it from here).
    errdefer result.deinit();

    const t = result.value;

    // Effect: string or array. `effects` key takes precedence if present.
    var effect_items: [][]u8 = &.{};
    errdefer freeStringList(allocator, effect_items);
    const effect_name: []const u8 = blk: {
        if (t.get("effects")) |v| {
            effect_items = try parseStringOrArray(allocator, v);
            if (effect_items.len > 0) break :blk effect_items[0];
        }
        if (t.get("effect")) |v| {
            switch (v) {
                .string => |str| break :blk str,
                .array => {
                    if (effect_items.len == 0) effect_items = try parseStringOrArray(allocator, v);
                    if (effect_items.len > 0) break :blk effect_items[0];
                    break :blk "none";
                },
                else => break :blk "none",
            }
        }
        break :blk "none";
    };

    const shader_str = if (t.get("shader")) |v| (if (v == .string) v.string else "") else "";
    const theme_str = if (t.get("theme")) |v| (if (v == .string) v.string else null) else null;
    // Unlike the keys above, a wrong-typed `output` is not silently ignored:
    // falling back to "the focused monitor" would put two instances driven
    // from the same config template onto the same screen, and the adjacent
    // failure — a well-formed name that matches nothing — is already fatal.
    // Warn so the two paths do not give opposite diagnostics for one key.
    const output_str = if (t.get("output")) |v| blk: {
        if (v == .string) break :blk v.string;
        log.warn("config key 'output' must be a quoted string — ignoring it", .{});
        break :blk null;
    } else null;

    const output_wait = if (t.get("output_wait")) |v| switch (v) {
        .float => |f| @as(f32, @floatCast(f)),
        .integer => |i| @as(f32, @floatFromInt(i)),
        else => defaultOutputWait(output_str),
    } else defaultOutputWait(output_str);

    // Read core sections
    const transition_params = effectParamsFromTable(t, "transition");
    const cursor_params = effectParamsFromTable(t, "cursor");
    const geometry_params = effectParamsFromTable(t, "geometry");

    const effect_dup = try allocator.dupe(u8, effect_name);
    errdefer allocator.free(effect_dup);
    const shader_dup = try allocator.dupe(u8, shader_str);
    errdefer allocator.free(shader_dup);

    // Wallpaper: string or array. `wallpapers` key takes precedence if present.
    var wallpaper_items: [][]u8 = &.{};
    errdefer freeStringList(allocator, wallpaper_items);
    const wallpaper_str: ?[]const u8 = blk: {
        if (t.get("wallpapers")) |v| {
            wallpaper_items = try parseStringOrArray(allocator, v);
            if (wallpaper_items.len > 0) break :blk wallpaper_items[0];
        }
        if (t.get("wallpaper")) |v| {
            switch (v) {
                .string => |str| break :blk str,
                .array => {
                    if (wallpaper_items.len == 0) wallpaper_items = try parseStringOrArray(allocator, v);
                    if (wallpaper_items.len > 0) break :blk wallpaper_items[0];
                    break :blk null;
                },
                else => break :blk null,
            }
        }
        break :blk null;
    };

    const wallpaper_order = parseOrderField(t, "wallpaper_order", .random);
    const wallpaper_interval = parseIntervalField(t, "wallpaper_interval");
    const wallpaper_rotation_defer_while_visible = if (t.get("wallpaper_rotation_defer_while_visible")) |v| (if (v == .boolean) v.boolean else true) else true;
    const wallpaper_recursive = if (t.get("wallpaper_recursive")) |v| (if (v == .boolean) v.boolean else false) else false;
    const wallpaper_fit_str = if (t.get("wallpaper_fit")) |v| (if (v == .string) v.string else "fill") else "fill";
    const effect_order = parseOrderField(t, "effect_order", .random);
    const effect_interval = parseIntervalField(t, "effect_interval");

    const preload_wallpapers = if (t.get("preload_wallpapers")) |v| (if (v == .boolean) v.boolean else true) else true;
    const shader_dir_str = if (t.get("shader_dir")) |v| (if (v == .string) v.string else null) else null;
    const sprite_dir_str = if (t.get("sprite_dir")) |v| (if (v == .string) v.string else null) else null;

    const theme_dup = if (theme_str) |ts| try allocator.dupe(u8, ts) else null;
    errdefer if (theme_dup) |td| allocator.free(td);
    const output_dup = if (output_str) |os| try allocator.dupe(u8, os) else null;
    errdefer if (output_dup) |od| allocator.free(od);
    const wallpaper_dup = if (wallpaper_str) |ws| try allocator.dupe(u8, ws) else null;
    errdefer if (wallpaper_dup) |wd| allocator.free(wd);
    const shader_dir_dup = if (shader_dir_str) |sd| try expandHome(allocator, sd) else null;
    errdefer if (shader_dir_dup) |sd| allocator.free(sd);
    const sprite_dir_dup = if (sprite_dir_str) |sd| try expandHome(allocator, sd) else null;
    errdefer if (sprite_dir_dup) |sd| allocator.free(sd);
    const wallpaper_fit_dup = try allocator.dupe(u8, wallpaper_fit_str);
    errdefer allocator.free(wallpaper_fit_dup);

    return .{
        .effect = effect_dup,
        .shader = shader_dup,
        .shader_dir = shader_dir_dup,
        .sprite_dir = sprite_dir_dup,
        .theme = theme_dup,
        .wallpaper = wallpaper_dup,
        .wallpapers = wallpaper_items,
        .wallpaper_order = wallpaper_order,
        .wallpaper_interval = wallpaper_interval,
        .wallpaper_rotation_defer_while_visible = wallpaper_rotation_defer_while_visible,
        .wallpaper_recursive = wallpaper_recursive,
        .wallpaper_fit = wallpaper_fit_dup,
        .effects = effect_items,
        .effect_order = effect_order,
        .effect_interval = effect_interval,
        .preload_wallpapers = preload_wallpapers,
        .output = output_dup,
        .output_wait = @max(0.0, output_wait),
        .output_wait_set = t.get("output_wait") != null,
        .transition_duration = transition_params.getFloat("duration", 0.3),
        .fade_in = @max(0.0, transition_params.getFloat("fade_in", 1.0)),
        .cursor_smoothing = cursor_params.getFloat("smoothing", 0.0),
        .geometry_smoothing = geometry_params.getFloat("smoothing", 0.0),
        .workspace_slide = parseSlideOverride(transition_params.getString("workspace_slide", null)),
        .workspace_duration = transition_params.getFloat("workspace_duration", 0),
        .workspace_spring = parseSpring(transition_params.getString("workspace_spring", null)),
        .window_spring = parseSpring(transition_params.getString("window_spring", null)),
        .config_path = try allocator.dupe(u8, source_path),
        .raw_arena = result.arena,
        .raw_table = t,
    };
}

pub fn defaultOutputWait(output: ?[]const u8) f32 {
    return if (output != null) 60.0 else 0.0;
}

fn parseSlideOverride(value: ?[]const u8) WorkspaceSlideOverride {
    const s = value orelse return .auto;
    return std.meta.stringToEnum(WorkspaceSlideOverride, s) orelse {
        log.warn("unknown workspace_slide '{s}' — using auto", .{s});
        return .auto;
    };
}

/// "mass,stiffness,dampening" → Spring; anything malformed → null.
fn parseSpring(value: ?[]const u8) ?workspace_slide.Spring {
    const s = std.mem.trim(u8, value orelse return null, " \t");
    if (s.len == 0) return null;
    var it = std.mem.splitScalar(u8, s, ',');
    const mass = parseSpringField(it.next()) orelse return warnSpring(s);
    const stiffness = parseSpringField(it.next()) orelse return warnSpring(s);
    const damping = parseSpringField(it.next()) orelse return warnSpring(s);
    if (it.next() != null) return warnSpring(s);
    return .{ .mass = mass, .stiffness = stiffness, .damping = damping };
}

fn parseSpringField(field: ?[]const u8) ?f32 {
    const f = std.mem.trim(u8, field orelse return null, " \t");
    const v = std.fmt.parseFloat(f32, f) catch return null;
    if (!std.math.isFinite(v) or v <= 0) return null;
    return v;
}

fn warnSpring(s: []const u8) ?workspace_slide.Spring {
    log.warn("invalid spring '{s}' (want \"mass,stiffness,dampening\") — using defaults", .{s});
    return null;
}

/// Get effect-specific params from a TOML section by name
pub fn effectParams(cfg: *const Config, section: []const u8) EffectParams {
    return effectParamsFromTable(cfg.raw_table, section);
}

fn effectParamsFromTable(table: ?toml.Table, section: []const u8) EffectParams {
    if (table) |t| {
        if (t.get(section)) |val| {
            return switch (val) {
                .table => EffectParams{ .table = val.table.* },
                else => EffectParams.empty,
            };
        }
    }
    return EffectParams.empty;
}

pub const WorkspaceOverride = struct {
    effect: ?[]const u8 = null,
    shader: ?[]const u8 = null,
    theme: ?[]const u8 = null,
    wallpaper: ?[]const u8 = null,
    preload_wallpapers: ?bool = null,
    wallpaper_recursive: ?bool = null,
    wallpaper_fit: ?[]const u8 = null,
};

pub const RotationConfig = struct {
    wallpapers: []const []const u8 = &.{},
    wallpaper_order: RotationOrder = .random,
    wallpaper_interval: Interval = .{},
    wallpaper_rotation_defer_while_visible: bool = true,
    wallpaper_recursive: bool = false,
    effects: []const []const u8 = &.{},
    effect_order: RotationOrder = .random,
    effect_interval: Interval = .{},
};

/// Borrow string values from a TOML table. Returns null when the key has an
/// unsupported type so a malformed override does not wipe an inherited list.
fn collectStringOrArrayFromTable(allocator: std.mem.Allocator, t: toml.Table, key: []const u8) !?[]const []const u8 {
    const v = t.get(key) orelse return null;
    switch (v) {
        .string => |str| {
            const one = try allocator.alloc([]const u8, 1);
            one[0] = str;
            return one;
        },
        .array => |arr| {
            var list: std.ArrayList([]const u8) = .empty;
            errdefer list.deinit(allocator);
            for (arr.items) |item| {
                if (item != .string) continue;
                try list.append(allocator, item.string);
            }
            if (list.items.len == 0) return &.{};
            return try list.toOwnedSlice(allocator);
        },
        else => return null,
    }
}

fn applyRotationTable(out: *RotationConfig, allocator: std.mem.Allocator, t: toml.Table) !void {
    if (t.get("wallpapers") != null or t.get("wallpaper") != null) {
        const key: []const u8 = if (t.get("wallpapers") != null) "wallpapers" else "wallpaper";
        if (try collectStringOrArrayFromTable(allocator, t, key)) |list| {
            if (out.wallpapers.len > 0) allocator.free(out.wallpapers);
            out.wallpapers = list;
        }
    }
    if (t.get("effects") != null or t.get("effect") != null) {
        const key: []const u8 = if (t.get("effects") != null) "effects" else "effect";
        if (try collectStringOrArrayFromTable(allocator, t, key)) |list| {
            if (out.effects.len > 0) allocator.free(out.effects);
            out.effects = list;
        }
    }
    if (t.get("wallpaper_order")) |v| out.wallpaper_order = parseOrder(v);
    if (t.get("wallpaper_interval")) |v| out.wallpaper_interval = parseInterval(v);
    if (t.get("wallpaper_rotation_defer_while_visible")) |v| out.wallpaper_rotation_defer_while_visible = if (v == .boolean) v.boolean else out.wallpaper_rotation_defer_while_visible;
    if (t.get("wallpaper_recursive")) |v| out.wallpaper_recursive = if (v == .boolean) v.boolean else out.wallpaper_recursive;
    if (t.get("effect_order")) |v| out.effect_order = parseOrder(v);
    if (t.get("effect_interval")) |v| out.effect_interval = parseInterval(v);
}

pub fn workspaceRotationForMonitor(cfg: *const Config, allocator: std.mem.Allocator, monitor_name: ?[]const u8, ws_id: i64) !RotationConfig {
    var out = RotationConfig{
        .wallpapers = &.{},
        .wallpaper_order = cfg.wallpaper_order,
        .wallpaper_interval = cfg.wallpaper_interval,
        .wallpaper_rotation_defer_while_visible = cfg.wallpaper_rotation_defer_while_visible,
        .wallpaper_recursive = cfg.wallpaper_recursive,
        .effects = &.{},
        .effect_order = cfg.effect_order,
        .effect_interval = cfg.effect_interval,
    };
    // Any failure below must release the partial RotationConfig; callers do
    // not have a value to clean up when this function returns an error.
    errdefer freeRotationConfig(allocator, &out);

    if (cfg.wallpapers.len > 0) {
        const tmp = try allocator.alloc([]const u8, cfg.wallpapers.len);
        for (cfg.wallpapers, 0..) |w, i| tmp[i] = w;
        out.wallpapers = tmp;
    } else if (cfg.wallpaper) |w| {
        const tmp = try allocator.alloc([]const u8, 1);
        tmp[0] = w;
        out.wallpapers = tmp;
    }
    if (cfg.effects.len > 0) {
        const tmp = try allocator.alloc([]const u8, cfg.effects.len);
        for (cfg.effects, 0..) |e, i| tmp[i] = e;
        out.effects = tmp;
    } else {
        const tmp = try allocator.alloc([]const u8, 1);
        tmp[0] = cfg.effect;
        out.effects = tmp;
    }

    const root = cfg.raw_table orelse return out;
    // Wildcard defaults first, specific monitor blocks on top.
    if (namedTable(root, "monitor", "*")) |t| try applyRotationTable(&out, allocator, t);
    if (namedTable(root, "output", "*")) |t| try applyRotationTable(&out, allocator, t);
    if (monitor_name) |name| {
        if (namedTable(root, "monitor", name)) |t| try applyRotationTable(&out, allocator, t);
        if (namedTable(root, "monitors", name)) |t| try applyRotationTable(&out, allocator, t);
        if (namedTable(root, "output", name)) |t| try applyRotationTable(&out, allocator, t);
        if (namedTable(root, "outputs", name)) |t| try applyRotationTable(&out, allocator, t);
    }

    var id_buf: [16]u8 = undefined;
    const id_str = std.fmt.bufPrint(&id_buf, "{d}", .{ws_id}) catch return out;
    if (namedTable(root, "workspace", id_str)) |t| try applyRotationTable(&out, allocator, t);
    if (namedTable(root, "workspaces", id_str)) |t| try applyRotationTable(&out, allocator, t);

    // CLI overrides (highest precedence). Allocate the replacement before
    // freeing the old slice so a failed allocation leaves `out` intact for
    // freeRotationConfig's deferred cleanup.
    const cli = cfg.cli;
    if (cli.wallpapers) |ws| {
        if (ws.len == 0) {
            if (out.wallpapers.len > 0) allocator.free(out.wallpapers);
            out.wallpapers = &.{};
        } else {
            const tmp = try allocator.alloc([]const u8, ws.len);
            for (ws, 0..) |w, i| tmp[i] = w;
            if (out.wallpapers.len > 0) allocator.free(out.wallpapers);
            out.wallpapers = tmp;
        }
    } else if (cli.wallpaper) |w| {
        const tmp = try allocator.alloc([]const u8, 1);
        tmp[0] = w;
        if (out.wallpapers.len > 0) allocator.free(out.wallpapers);
        out.wallpapers = tmp;
    }
    if (cli.effects) |es| {
        if (es.len == 0) {
            if (out.effects.len > 0) allocator.free(out.effects);
            out.effects = &.{};
        } else {
            const tmp = try allocator.alloc([]const u8, es.len);
            for (es, 0..) |e, i| tmp[i] = e;
            if (out.effects.len > 0) allocator.free(out.effects);
            out.effects = tmp;
        }
    } else if (cli.effect) |e| {
        const tmp = try allocator.alloc([]const u8, 1);
        tmp[0] = e;
        if (out.effects.len > 0) allocator.free(out.effects);
        out.effects = tmp;
    }
    if (cli.wallpaper_order) |v| out.wallpaper_order = v;
    if (cli.wallpaper_interval) |v| out.wallpaper_interval = v;
    if (cli.wallpaper_rotation_defer_while_visible) |v| out.wallpaper_rotation_defer_while_visible = v;
    if (cli.wallpaper_recursive) |v| out.wallpaper_recursive = v;
    if (cli.effect_order) |v| out.effect_order = v;
    if (cli.effect_interval) |v| out.effect_interval = v;
    return out;
}

pub fn workspaceRotation(cfg: *const Config, allocator: std.mem.Allocator, ws_id: i64) !RotationConfig {
    return workspaceRotationForMonitor(cfg, allocator, null, ws_id);
}

pub fn freeRotationConfig(allocator: std.mem.Allocator, rc: *RotationConfig) void {
    if (rc.wallpapers.len > 0) allocator.free(rc.wallpapers);
    if (rc.effects.len > 0) allocator.free(rc.effects);
    rc.* = .{};
}

/// Resolve per-workspace overrides. Supports `[workspace.<id>]` or
/// `[workspaces.<id>]` tables with optional `effect`, `shader`, `theme` keys.
pub fn workspaceIds(cfg: *const Config, allocator: std.mem.Allocator) ![]i64 {
    var list: std.ArrayList(i64) = .empty;
    errdefer list.deinit(allocator);
    const root = cfg.raw_table orelse return try list.toOwnedSlice(allocator);
    const ws_table = blk: {
        if (root.get("workspace")) |v| { if (v == .table) break :blk v.table.*; }
        if (root.get("workspaces")) |v| { if (v == .table) break :blk v.table.*; }
        return try list.toOwnedSlice(allocator);
    };
    var it = ws_table.iterator();
    while (it.next()) |entry| {
        const id = std.fmt.parseInt(i64, entry.key_ptr.*, 10) catch continue;
        try list.append(allocator, id);
    }
    std.mem.sort(i64, list.items, {}, std.sort.asc(i64));
    return try list.toOwnedSlice(allocator);
}

fn getStrAny(tab: toml.Table, key: []const u8) ?[]const u8 {
    const val = tab.get(key) orelse return null;
    return switch (val) {
        .string => val.string,
        .array => |arr| {
            if (arr.items.len > 0 and arr.items[0] == .string) return arr.items[0].string;
            return null;
        },
        else => null,
    };
}
fn getBoolAny(tab: toml.Table, key: []const u8) ?bool {
    const val = tab.get(key) orelse return null;
    return if (val == .boolean) val.boolean else null;
}

fn overrideFromTable(t: toml.Table) WorkspaceOverride {
    return .{
        .effect = getStrAny(t, "effect") orelse getStrAny(t, "effects"),
        .shader = getStrAny(t, "shader"),
        .theme = getStrAny(t, "theme"),
        .wallpaper = getStrAny(t, "wallpaper") orelse getStrAny(t, "wallpapers"),
        .preload_wallpapers = getBoolAny(t, "preload_wallpapers"),
        .wallpaper_recursive = getBoolAny(t, "wallpaper_recursive"),
        .wallpaper_fit = getStrAny(t, "wallpaper_fit"),
    };
}

fn namedTable(root: toml.Table, section: []const u8, name: []const u8) ?toml.Table {
    const sec = root.get(section) orelse return null;
    if (sec != .table) return null;
    const entry = sec.table.*.get(name) orelse return null;
    if (entry != .table) return null;
    return entry.table.*;
}

fn mergeOverride(base: WorkspaceOverride, overlay: WorkspaceOverride) WorkspaceOverride {
    return .{
        .effect = overlay.effect orelse base.effect,
        .shader = overlay.shader orelse base.shader,
        .theme = overlay.theme orelse base.theme,
        .wallpaper = overlay.wallpaper orelse base.wallpaper,
        .preload_wallpapers = overlay.preload_wallpapers orelse base.preload_wallpapers,
        .wallpaper_recursive = overlay.wallpaper_recursive orelse base.wallpaper_recursive,
        .wallpaper_fit = overlay.wallpaper_fit orelse base.wallpaper_fit,
    };
}

pub fn monitorOverride(cfg: *const Config, monitor_name: ?[]const u8) WorkspaceOverride {
    const root = cfg.raw_table orelse return .{};
    // Wildcard blocks act as per-monitor defaults; named blocks override
    // individual fields on top of them.
    var out: WorkspaceOverride = .{};
    if (namedTable(root, "monitor", "*")) |t| out = mergeOverride(out, overrideFromTable(t));
    if (namedTable(root, "output", "*")) |t| out = mergeOverride(out, overrideFromTable(t));
    if (monitor_name) |name| {
        if (namedTable(root, "monitor", name)) |t| out = mergeOverride(out, overrideFromTable(t));
        if (namedTable(root, "monitors", name)) |t| out = mergeOverride(out, overrideFromTable(t));
        if (namedTable(root, "output", name)) |t| out = mergeOverride(out, overrideFromTable(t));
        if (namedTable(root, "outputs", name)) |t| out = mergeOverride(out, overrideFromTable(t));
    }
    return out;
}

pub fn workspaceOverride(cfg: *const Config, ws_id: i64) WorkspaceOverride {
    const root = cfg.raw_table orelse return .{};
    var id_buf: [16]u8 = undefined;
    const id_str = std.fmt.bufPrint(&id_buf, "{d}", .{ws_id}) catch return .{};

    if (namedTable(root, "workspace", id_str)) |t| return overrideFromTable(t);
    if (namedTable(root, "workspaces", id_str)) |t| return overrideFromTable(t);
    return .{};
}

/// Effective values for a workspace (falls back to global config).
pub const EffectiveConfig = struct {
    effect: []const u8,
    shader: []const u8,
    theme: ?[]const u8,
    wallpaper: ?[]const u8,
    preload_wallpapers: bool,
    wallpaper_recursive: bool,
    wallpaper_fit: []const u8,
};

pub fn effectiveForMonitorWorkspace(cfg: *const Config, monitor_name: ?[]const u8, ws_id: i64) EffectiveConfig {
    const mon = monitorOverride(cfg, monitor_name);
    const ws = workspaceOverride(cfg, ws_id);
    const cli = cfg.cli;
    const effect: []const u8 = if (cli.effects) |es|
        (if (es.len > 0) es[0] else "none")
    else if (cli.effect) |e|
        e
    else
        ws.effect orelse mon.effect orelse cfg.effect;
    const wallpaper: ?[]const u8 = if (cli.wallpapers) |ws_|
        (if (ws_.len > 0) ws_[0] else null)
    else if (cli.wallpaper) |w|
        w
    else
        ws.wallpaper orelse mon.wallpaper orelse cfg.wallpaper;
    return .{
        .effect = effect,
        .shader = cli.shader orelse ws.shader orelse mon.shader orelse cfg.shader,
        .theme = cli.theme orelse ws.theme orelse mon.theme orelse cfg.theme,
        .wallpaper = wallpaper,
        .preload_wallpapers = cli.preload_wallpapers orelse ws.preload_wallpapers orelse mon.preload_wallpapers orelse cfg.preload_wallpapers,
        .wallpaper_recursive = cli.wallpaper_recursive orelse ws.wallpaper_recursive orelse mon.wallpaper_recursive orelse cfg.wallpaper_recursive,
        .wallpaper_fit = cli.wallpaper_fit orelse ws.wallpaper_fit orelse mon.wallpaper_fit orelse cfg.wallpaper_fit,
    };
}

pub fn effectiveForWorkspace(cfg: *const Config, ws_id: i64) EffectiveConfig {
    return effectiveForMonitorWorkspace(cfg, null, ws_id);
}

pub fn deinit(self: *Config, allocator: std.mem.Allocator) void {
    allocator.free(self.effect);
    if (self.shader.len > 0) allocator.free(self.shader);
    if (self.shader_dir) |s| allocator.free(s);
    if (self.sprite_dir) |s| allocator.free(s);
    if (self.theme) |t2| allocator.free(t2);
    if (self.wallpaper) |w| allocator.free(w);
    if (self.wallpaper_fit.len > 0) allocator.free(self.wallpaper_fit);
    for (self.wallpapers) |it| allocator.free(it);
    if (self.wallpapers.len > 0) allocator.free(self.wallpapers);
    for (self.effects) |it| allocator.free(it);
    if (self.effects.len > 0) allocator.free(self.effects);
    if (self.cli.effect) |v| allocator.free(v);
    if (self.cli.shader) |v| allocator.free(v);
    if (self.cli.shader_dir) |v| allocator.free(v);
    if (self.cli.sprite_dir) |v| allocator.free(v);
    if (self.cli.theme) |v| allocator.free(v);
    if (self.cli.wallpaper) |v| allocator.free(v);
    if (self.cli.wallpaper_fit) |v| allocator.free(v);
    if (self.cli.wallpapers) |ws| {
        for (ws) |x| allocator.free(x);
        if (ws.len > 0) allocator.free(ws);
    }
    if (self.cli.effects) |es| {
        for (es) |x| allocator.free(x);
        if (es.len > 0) allocator.free(es);
    }
    if (self.output) |o| allocator.free(o);
    allocator.free(self.config_path);
    if (self.raw_arena) |*arena| arena.deinit();
}

pub fn expandHome(allocator: std.mem.Allocator, path: []const u8) ![]const u8 {
    // Only expand `~/...` or a lone `~` — a `~user/...` path would
    // otherwise silently become `$HOMEuser/...`.
    if (std.mem.eql(u8, path, "~") or std.mem.startsWith(u8, path, "~/")) {
        const home_z = std.c.getenv("HOME") orelse return error.NoHomeDir;
        const home = std.mem.span(home_z);
        return std.fmt.allocPrint(allocator, "{s}{s}", .{ home, path[1..] });
    }
    return allocator.dupe(u8, path);
}

/// Surgically replace (or insert) the top-level `theme = "..."` line in the
/// config file, preserving everything else verbatim. If the config doesn't
/// exist, it's created with just the theme line. Written atomically via
/// temp-file + rename so a running daemon either sees the old or new content.
pub fn setTheme(allocator: std.mem.Allocator, config_path: []const u8, new_theme: []const u8) !void {
    const contents: []u8 = iohelp.readFileAlloc(allocator, config_path, 1024 * 1024) catch |err| switch (err) {
        error.FileNotFound => try allocator.alloc(u8, 0),
        else => return err,
    };
    defer allocator.free(contents);

    // Locate existing top-level `theme = ...` (skip lines inside [section]s).
    var theme_start: ?usize = null;
    var theme_end: usize = 0;
    {
        var pos: usize = 0;
        var in_section = false;
        while (pos <= contents.len) {
            const end = std.mem.indexOfScalarPos(u8, contents, pos, '\n') orelse contents.len;
            const trimmed = std.mem.trim(u8, contents[pos..end], " \t\r");
            if (trimmed.len > 0 and trimmed[0] == '[') in_section = true;
            if (!in_section and isThemeLine(trimmed)) {
                theme_start = pos;
                theme_end = end;
                break;
            }
            if (end == contents.len) break;
            pos = end + 1;
        }
    }

    const line = try std.fmt.allocPrint(allocator, "theme = \"{s}\"", .{new_theme});
    defer allocator.free(line);

    const out = if (theme_start) |s| blk: {
        const total = s + line.len + (contents.len - theme_end);
        const buf = try allocator.alloc(u8, total);
        @memcpy(buf[0..s], contents[0..s]);
        @memcpy(buf[s .. s + line.len], line);
        @memcpy(buf[s + line.len ..], contents[theme_end..]);
        break :blk buf;
    } else blk: {
        const total = line.len + 1 + contents.len;
        const buf = try allocator.alloc(u8, total);
        @memcpy(buf[0..line.len], line);
        buf[line.len] = '\n';
        @memcpy(buf[line.len + 1 ..], contents);
        break :blk buf;
    };
    defer allocator.free(out);

    if (std.fs.path.dirname(config_path)) |dir| try iohelp.makePath(dir);

    // Atomic write
    const tmp = try std.fmt.allocPrint(allocator, "{s}.tmp", .{config_path});
    defer allocator.free(tmp);
    try iohelp.writeFile(tmp, out);
    try iohelp.rename(tmp, config_path);
}

fn isThemeLine(trimmed: []const u8) bool {
    if (trimmed.len < 6 or !std.mem.startsWith(u8, trimmed, "theme")) return false;
    const rest = std.mem.trimStart(u8, trimmed[5..], " \t");
    return rest.len > 0 and rest[0] == '=';
}

test "isThemeLine matches theme assignments only" {
    try std.testing.expect(isThemeLine("theme = \"Nord\""));
    try std.testing.expect(isThemeLine("theme=\"Nord\""));
    try std.testing.expect(isThemeLine("theme \t= x"));
    try std.testing.expect(!isThemeLine("theme"));
    try std.testing.expect(!isThemeLine("themes = 3"));
    try std.testing.expect(!isThemeLine("# theme = \"Nord\""));
    try std.testing.expect(!isThemeLine("effect = \"fire\""));
}

pub fn resolveConfigPath(allocator: std.mem.Allocator) ![]const u8 {
    if (std.c.getenv("XDG_CONFIG_HOME")) |config_home_z| {
        const config_home = std.mem.span(config_home_z);
        const path = try std.fmt.allocPrint(allocator, "{s}/hypr/hyprglaze.toml", .{config_home});
        if (iohelp.exists(path)) return path;
        allocator.free(path);
    }
    if (std.c.getenv("HOME")) |home_z| {
        const home = std.mem.span(home_z);
        const path = try std.fmt.allocPrint(allocator, "{s}/.config/hypr/hyprglaze.toml", .{home});
        if (iohelp.exists(path)) return path;
        allocator.free(path);
    }
    return error.ConfigNotFound;
}

test "parse minimal config" {
    const src =
        \\effect = "particles"
        \\shader = "shaders/particles.frag"
        \\theme = "rose-pine"
        \\
    ;
    var cfg = try parse(std.testing.allocator, src, "/tmp/test.toml");
    defer deinit(&cfg, std.testing.allocator);

    try std.testing.expectEqualStrings("particles", cfg.effect);
    try std.testing.expectEqualStrings("shaders/particles.frag", cfg.shader);
    try std.testing.expect(cfg.theme != null);
    try std.testing.expectEqualStrings("rose-pine", cfg.theme.?);
    try std.testing.expectEqualStrings("/tmp/test.toml", cfg.config_path);
}

test "parse config with no theme uses null" {
    const src = "effect = \"windowglow\"\n";
    var cfg = try parse(std.testing.allocator, src, "/tmp/x.toml");
    defer deinit(&cfg, std.testing.allocator);

    try std.testing.expectEqualStrings("windowglow", cfg.effect);
    try std.testing.expect(cfg.theme == null);
    try std.testing.expectEqualStrings("", cfg.shader);
}

test "parse config defaults when fields missing" {
    const src = "";
    var cfg = try parse(std.testing.allocator, src, "/tmp/empty.toml");
    defer deinit(&cfg, std.testing.allocator);

    try std.testing.expectEqualStrings("none", cfg.effect);
    try std.testing.expectEqual(@as(usize, 0), cfg.wallpapers.len);
    try std.testing.expectEqual(@as(usize, 0), cfg.effects.len);
    try std.testing.expectEqualStrings("fill", cfg.wallpaper_fit);
    try std.testing.expect(cfg.preload_wallpapers);
    try std.testing.expectApproxEqAbs(@as(f32, 0.3), cfg.transition_duration, 0.001);
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), cfg.fade_in, 0.001);
    try std.testing.expectApproxEqAbs(@as(f32, 0.0), cfg.cursor_smoothing, 0.001);
    try std.testing.expectEqual(WorkspaceSlideOverride.auto, cfg.workspace_slide);
    try std.testing.expectEqual(@as(f32, 0), cfg.workspace_duration);
    try std.testing.expectEqual(@as(?workspace_slide.Spring, null), cfg.workspace_spring);
    // Unpinned: wait for the output forever.
    try std.testing.expectEqual(@as(f32, 0), cfg.output_wait);
}

test "output_wait defaults to 60 for a pinned instance and parses either number form" {
    var pinned = try parse(std.testing.allocator, "output = \"DP-1\"\n", "/tmp/p.toml");
    defer deinit(&pinned, std.testing.allocator);
    try std.testing.expectEqual(@as(f32, 60), pinned.output_wait);

    var explicit = try parse(std.testing.allocator, "output = \"DP-1\"\noutput_wait = 7.5\n", "/tmp/e.toml");
    defer deinit(&explicit, std.testing.allocator);
    try std.testing.expectApproxEqAbs(@as(f32, 7.5), explicit.output_wait, 0.001);

    var whole = try parse(std.testing.allocator, "output_wait = 30\n", "/tmp/w.toml");
    defer deinit(&whole, std.testing.allocator);
    try std.testing.expectEqual(@as(f32, 30), whole.output_wait);
}

test "parse workspace slide overrides" {
    // Suppress the intentional bad-value warnings on a green run.
    std.testing.log_level = .err;
    defer std.testing.log_level = .warn;

    const src =
        \\[transition]
        \\workspace_slide = "none"
        \\workspace_duration = 0.6
        \\workspace_spring = "1, 71.26, 15.83"
        \\fade_in = 0.4
        \\
    ;
    var cfg = try parse(std.testing.allocator, src, "/tmp/ws.toml");
    defer deinit(&cfg, std.testing.allocator);

    try std.testing.expectEqual(WorkspaceSlideOverride.none, cfg.workspace_slide);
    try std.testing.expectApproxEqAbs(@as(f32, 0.4), cfg.fade_in, 0.001);
    try std.testing.expectApproxEqAbs(@as(f32, 0.6), cfg.workspace_duration, 0.001);
    const sp = cfg.workspace_spring.?;
    try std.testing.expectApproxEqAbs(@as(f32, 71.26), sp.stiffness, 0.001);
    try std.testing.expectApproxEqAbs(@as(f32, 15.83), sp.damping, 0.001);

    // Unknown mode and malformed springs degrade, not fail.
    try std.testing.expectEqual(WorkspaceSlideOverride.auto, parseSlideOverride("diagonal"));
    try std.testing.expectEqual(@as(?workspace_slide.Spring, null), parseSpring("1,2"));
    try std.testing.expectEqual(@as(?workspace_slide.Spring, null), parseSpring("a,b,c"));
    try std.testing.expectEqual(@as(?workspace_slide.Spring, null), parseSpring("1,-5,3"));
    try std.testing.expectEqual(@as(?workspace_slide.Spring, null), parseSpring("1,2,3,4"));
}

test "parse invalid toml returns error" {
    // The parse failure logs a warning by design; suppress it so the build
    // runner doesn't echo a misleading "failed command:" on a green run.
    std.testing.log_level = .err;
    defer std.testing.log_level = .warn;

    const src = "this is = = not valid\n";
    const result = parse(std.testing.allocator, src, "/tmp/bad.toml");
    try std.testing.expectError(error.UnexpectedToken, result);
}

test "effectParams reads section values" {
    const src =
        \\effect = "particles"
        \\[particles]
        \\count = 100
        \\speed = 0.5
        \\
    ;
    var cfg = try parse(std.testing.allocator, src, "/tmp/e.toml");
    defer deinit(&cfg, std.testing.allocator);

    const params = effectParams(&cfg, "particles");
    try std.testing.expectEqual(@as(i64, 100), params.getInt("count", 0));
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), params.getFloat("speed", 0.0), 0.001);
    try std.testing.expectApproxEqAbs(@as(f32, 1.23), params.getFloat("missing", 1.23), 0.001);
}

test "expandHome leaves absolute paths alone" {
    const out = try expandHome(std.testing.allocator, "/etc/foo");
    defer std.testing.allocator.free(out);
    try std.testing.expectEqualStrings("/etc/foo", out);
}

test "parse empty config uses defaults" {
    var cfg = try parse(std.testing.allocator, "", "/tmp/test.toml");
    defer deinit(&cfg, std.testing.allocator);
    try std.testing.expectEqualStrings("none", cfg.effect);
}

test "parse wallpaper and effect rotation options" {
    const src =
        \\wallpaper = "~/Pictures/walls"
        \\wallpaper_fit = "tile"
        \\wallpaper_interval = [10, 20]
        \\wallpaper_order = "newest"
        \\wallpaper_recursive = true
        \\wallpaper_rotation_defer_while_visible = false
        \\preload_wallpapers = false
        \\effects = ["snow", "fire"]
        \\effect_interval = 30
        \\effect_order = "sequential"
        \\
    ;
    var cfg = try parse(std.testing.allocator, src, "/tmp/rot.toml");
    defer deinit(&cfg, std.testing.allocator);

    try std.testing.expectEqualStrings("snow", cfg.effect);
    try std.testing.expectEqual(@as(usize, 2), cfg.effects.len);
    try std.testing.expectEqualStrings("fire", cfg.effects[1]);
    try std.testing.expectEqualStrings("~/Pictures/walls", cfg.wallpaper.?);
    try std.testing.expectEqualStrings("tile", cfg.wallpaper_fit);
    try std.testing.expectApproxEqAbs(@as(f32, 10), cfg.wallpaper_interval.min_s, 0.001);
    try std.testing.expectApproxEqAbs(@as(f32, 20), cfg.wallpaper_interval.max_s, 0.001);
    try std.testing.expectEqual(RotationOrder.newest, cfg.wallpaper_order);
    try std.testing.expect(cfg.wallpaper_recursive);
    try std.testing.expect(!cfg.wallpaper_rotation_defer_while_visible);
    try std.testing.expect(!cfg.preload_wallpapers);
    try std.testing.expectApproxEqAbs(@as(f32, 30), cfg.effect_interval.min_s, 0.001);
    try std.testing.expectEqual(RotationOrder.ascending, cfg.effect_order);
}

test "monitor wildcard defaults, named monitor and workspace precedence" {
    const src =
        \\[monitor."*"]
        \\wallpaper = "~/Pictures/all"
        \\wallpaper_fit = "cover"
        \\preload_wallpapers = false
        \\
        \\[monitor."DP-1"]
        \\wallpaper = "~/Pictures/dp1.jpg"
        \\theme = "nord"
        \\
        \\[workspace.2]
        \\effect = "snow"
        \\wallpaper = "~/Pictures/ws2.jpg"
        \\wallpaper_order = "descending"
        \\
    ;
    var cfg = try parse(std.testing.allocator, src, "/tmp/prec.toml");
    defer deinit(&cfg, std.testing.allocator);

    const mon = monitorOverride(&cfg, "DP-1");
    try std.testing.expectEqualStrings("~/Pictures/dp1.jpg", mon.wallpaper.?);
    try std.testing.expectEqualStrings("cover", mon.wallpaper_fit.?);
    try std.testing.expectEqual(false, mon.preload_wallpapers.?);
    try std.testing.expectEqualStrings("nord", mon.theme.?);

    const eff = effectiveForMonitorWorkspace(&cfg, "DP-1", 2);
    try std.testing.expectEqualStrings("snow", eff.effect);
    try std.testing.expectEqualStrings("~/Pictures/ws2.jpg", eff.wallpaper.?);
    try std.testing.expectEqualStrings("nord", eff.theme.?);
    try std.testing.expectEqual(false, eff.preload_wallpapers);
    try std.testing.expectEqualStrings("cover", eff.wallpaper_fit);

    // Named monitor must beat the wildcard for rotation settings too.
    var rc = try workspaceRotationForMonitor(&cfg, std.testing.allocator, "DP-1", 2);
    defer freeRotationConfig(std.testing.allocator, &rc);
    try std.testing.expectEqual(@as(usize, 1), rc.wallpapers.len);
    try std.testing.expectEqualStrings("~/Pictures/ws2.jpg", rc.wallpapers[0]);
    try std.testing.expectEqual(RotationOrder.descending, rc.wallpaper_order);
    try std.testing.expectEqualStrings("snow", rc.effects[0]);

    var rc_mon = try workspaceRotationForMonitor(&cfg, std.testing.allocator, "DP-1", 3);
    defer freeRotationConfig(std.testing.allocator, &rc_mon);
    try std.testing.expectEqualStrings("~/Pictures/dp1.jpg", rc_mon.wallpapers[0]);
}

test "CLI overrides beat workspace and monitor config" {
    const src =
        \\wallpaper = "~/Pictures/global"
        \\wallpaper_fit = "fill"
        \\effects = ["snow", "fire"]
        \\
        \\[monitor."DP-1"]
        \\wallpaper = "~/Pictures/monitor"
        \\theme = "nord"
        \\
        \\[workspace.1]
        \\effect = "coral"
        \\wallpaper = "~/Pictures/ws1"
        \\wallpaper_fit = "tile"
        \\
    ;
    var cfg = try parse(std.testing.allocator, src, "/tmp/cli.toml");
    defer deinit(&cfg, std.testing.allocator);

    cfg.cli.effect = try std.testing.allocator.dupe(u8, "fluid");
    cfg.cli.wallpaper = try std.testing.allocator.dupe(u8, "~/Pictures/cli");
    cfg.cli.wallpaper_fit = try std.testing.allocator.dupe(u8, "contain");
    cfg.cli.wallpaper_order = .random_shuffle;
    cfg.cli.preload_wallpapers = true;

    const eff = effectiveForMonitorWorkspace(&cfg, "DP-1", 1);
    try std.testing.expectEqualStrings("fluid", eff.effect);
    try std.testing.expectEqualStrings("~/Pictures/cli", eff.wallpaper.?);
    try std.testing.expectEqualStrings("contain", eff.wallpaper_fit);
    try std.testing.expectEqual(true, eff.preload_wallpapers);

    var rc = try workspaceRotationForMonitor(&cfg, std.testing.allocator, "DP-1", 1);
    defer freeRotationConfig(std.testing.allocator, &rc);
    try std.testing.expectEqualStrings("~/Pictures/cli", rc.wallpapers[0]);
    try std.testing.expectEqualStrings("fluid", rc.effects[0]);
    try std.testing.expectEqual(RotationOrder.random_shuffle, rc.wallpaper_order);
}

test "CLI empty wallpaper/effect overrides clear config values" {
    const src =
        \\wallpaper = "~/Pictures/global"
        \\effect = "fire"
        \\[workspace.1]
        \\wallpaper = "~/Pictures/ws1"
        \\effect = "snow"
        \\
    ;
    var cfg = try parse(std.testing.allocator, src, "/tmp/cli_empty.toml");
    defer deinit(&cfg, std.testing.allocator);

    cfg.cli.wallpapers = @as([][]u8, &.{});
    cfg.cli.effect = try std.testing.allocator.dupe(u8, "none");

    const eff = effectiveForMonitorWorkspace(&cfg, null, 1);
    try std.testing.expect(eff.wallpaper == null);
    try std.testing.expectEqualStrings("none", eff.effect);

    var rc = try workspaceRotationForMonitor(&cfg, std.testing.allocator, null, 1);
    defer freeRotationConfig(std.testing.allocator, &rc);
    try std.testing.expectEqual(@as(usize, 0), rc.wallpapers.len);
    try std.testing.expectEqualStrings("none", rc.effects[0]);
}

test "invalid rotation table type preserves inherited list" {
    const src =
        \\wallpapers = ["a.jpg", "b.jpg"]
        \\[workspace.1]
        \\wallpapers = 42
        \\
    ;
    var cfg = try parse(std.testing.allocator, src, "/tmp/rot_bad.toml");
    defer deinit(&cfg, std.testing.allocator);

    var rc = try workspaceRotationForMonitor(&cfg, std.testing.allocator, null, 1);
    defer freeRotationConfig(std.testing.allocator, &rc);
    try std.testing.expectEqual(@as(usize, 2), rc.wallpapers.len);
    try std.testing.expectEqualStrings("a.jpg", rc.wallpapers[0]);
    try std.testing.expectEqualStrings("b.jpg", rc.wallpapers[1]);
}

test "workspaceIds lists configured workspace tables sorted" {
    const src =
        \\[workspace.5]
        \\effect = "snow"
        \\[workspace.2]
        \\effect = "fire"
        \\[workspace.bad]
        \\effect = "coral"
        \\
    ;
    var cfg = try parse(std.testing.allocator, src, "/tmp/ids.toml");
    defer deinit(&cfg, std.testing.allocator);

    const ids = try workspaceIds(&cfg, std.testing.allocator);
    defer std.testing.allocator.free(ids);
    try std.testing.expectEqual(@as(usize, 2), ids.len);
    try std.testing.expectEqual(@as(i64, 2), ids[0]);
    try std.testing.expectEqual(@as(i64, 5), ids[1]);
}
