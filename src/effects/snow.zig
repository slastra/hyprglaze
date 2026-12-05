//! snow: snow falling past your windows and lying on them.
//!
//! What falls is four depths of flakes, seen as a lens would focus on
//! them. The two far ones only drift across the sky, softer the further
//! off they are; the near one, in focus, is what lands; and nearest the
//! eye a few big flakes drift by out of focus, as soft discs.
//!
//! The windows are lit, and light the snow round them: each throws a soft
//! glow of the theme's warm color, a little more from the focused one,
//! and the snow on and about it takes the warmth. A near flake carried by
//! the air onto the top of a window, or onto the bottom of the screen,
//! becomes part of the snow lying there.
//!
//! What lies there is modelled after Fearing, "Computer Modelling of
//! Fallen Snow" (SIGGRAPH 2000), cut down to one dimension: every window's
//! top edge, and the bottom of the screen, carries a row of snow columns.
//! A window's top is its outline as Hyprland draws it: over the border,
//! and down round its rounded corners, so snow piles where the top is
//! flat enough to hold it and runs off where a corner turns steep.
//! As in Fearing, snow builds up wherever a surface is open to the sky,
//! and not where something above it shelters it: a window keeps the snow
//! off whatever is under it, slanted the way the wind is blowing. The
//! flakes drawn are a few of the snowfall's flakes, and each that lands
//! adds itself to the pile where it lands. The pile holds a slope up to snow's
//! angle of repose and slumps where it is steeper, so it rounds into
//! mounds and runs off a window's ends. It settles slowly, which is what
//! bounds its depth: deep snow settles faster than snow arrives.
//!
//! The one way lying snow is taken up again is the air. Where the air
//! moves across a surface faster than a threshold, it lifts the surface
//! off as powder (saltation; Fearing's wind erosion), and the powder is
//! more particles in the air that fall and land again. A window dragged
//! through still air has the air rush over its top, so its snow streams
//! off behind it. A fast cursor is a gust that does the same where it
//! passes and swirls the flakes. Nothing else lifts snow.
//!
//! Snow is held on a window by friction and its own cohesion, and only so
//! hard: a window that jerks harder than that grip can carry it (shaken,
//! or yanked) leaves its snow behind, flung on at the speed it had while
//! the window turns under it.
//!
//! Snow that loses its footing falls as clumps. Snow holds together, so
//! what creeps off a window's end hangs there until a clump's worth
//! breaks away; a window that closes, or is resized out from under its
//! snow, has what it held break into clumps of all sizes. A clump drops
//! fast, and the air rushing past it is the same air that lifts snow off
//! a window: it strips powder off the clump as it falls, so a big clump
//! trails powder and arrives smaller, and a small one crumbles away.
//!
//! Only a window on screen carries snow. The daemon hands effects a strip
//! of windows, the neighboring workspaces parked a screen off to either
//! side, and on a switch eases the strip across exactly as Hyprland
//! slides its workspaces. So on a switch the outgoing windows slide off
//! with their snow, which is gone once they are out of view, and the
//! incoming ones slide in bare and start to gather it. The slide moves
//! the whole desk, air and all, so it lifts nothing; the sky and the
//! ground are the wallpaper's, which Hyprland does not slide.
//!
//! Music is in the weather: loudness quickens the wind and thickens the
//! fall. It never flashes anything.

const std = @import("std");
const shader_mod = @import("../core/shader.zig");
const config_mod = @import("../core/config.zig");
const effects = @import("../effects.zig");
const spectral = @import("spectral.zig");
const geometry = @import("geometry.zig");
const clock = @import("clock.zig");

const Uniforms = @import("uniforms.zig").Uniforms;

const c = @import("c");

const log = std.log.scoped(.snow);

const WindowRect = shader_mod.ShaderProgram.WindowRect;

const max_windows = 32;
/// Windows whose snow is remembered, the ones on other workspaces too.
const max_caps = 48;
/// Snow columns along one window.
pub const max_cols = 2048;
/// Powder and spilled snow in the air at once.
const max_drift = 8192;

/// The snow steps at this rate whatever the display's; a frame draws the
/// flakes on their way from the step before the last to the last.
const step: f32 = 1.0 / 60.0;
/// The most time one frame makes up.
const max_owed: f32 = step * 4.0;

/// A window faster than this is a jump (a workspace switch, a warp), not
/// a move: it has no velocity and scoops up nothing.
const jump_speed: f32 = 9000.0;
/// How quickly the tracked velocity follows a window (seconds).
const tau_vel: f32 = 0.025;
/// The eased velocity, and the acceleration read off it (seconds).
const tau_slow: f32 = 0.06;
const tau_acc: f32 = 0.04;

/// Slope snow holds without slumping (tan of its angle of repose).
const repose: f32 = 0.85;
/// Snow's friction on a window, as a share of its weight.
const snow_friction: f32 = 0.5;

pub const Layer = enum(u2) { near, mid, far, front };

/// How a depth of flakes looks and moves, in px at 4K.
const LayerLook = struct {
    /// Flakes at 4K with `amount` 1.
    count: f32,
    r: [2]f32,
    fall: [2]f32,
    /// Flutter: how far a flake swings across (px/s) and how fast (rad/s).
    sway: [2]f32,
    rate: [2]f32,
    /// How much of the wind reaches this far back.
    parallax: f32,
    alpha: f32,
    /// 0 = drawn in the snow's color, 1 = in the distance's.
    depth: f32,
    /// Out of focus by this much: px of blur at 4K, plus a share of the
    /// flake's own radius.
    blur: f32 = 0,
    blur_frac: f32 = 0,
};

const looks = [4]LayerLook{
    .{ .count = 520, .r = .{ 2.0, 3.6 }, .fall = .{ 75, 125 }, .sway = .{ 14, 36 }, .rate = .{ 1.6, 4.2 }, .parallax = 1.0, .alpha = 1.0, .depth = 0.0 },
    .{ .count = 700, .r = .{ 1.3, 2.1 }, .fall = .{ 42, 66 }, .sway = .{ 8, 20 }, .rate = .{ 1.2, 3.0 }, .parallax = 0.6, .alpha = 0.75, .depth = 0.45, .blur = 0.6 },
    .{ .count = 1300, .r = .{ 0.8, 1.3 }, .fall = .{ 22, 38 }, .sway = .{ 4, 12 }, .rate = .{ 0.8, 2.2 }, .parallax = 0.35, .alpha = 0.55, .depth = 0.85, .blur = 1.1 },
    // Nearest the eye, far out of focus: few, big and faint.
    .{ .count = 18, .r = .{ 16, 42 }, .fall = .{ 150, 260 }, .sway = .{ 30, 70 }, .rate = .{ 0.6, 1.6 }, .parallax = 1.8, .alpha = 0.3, .depth = 0.0, .blur = 2.0, .blur_frac = 0.55 },
};

/// A big flat crystal falls slower than a grain, and turns as it goes.
const crystal_r = [2]f32{ 6.0, 12.0 };
const crystal_fall = [2]f32{ 55, 85 };

pub const Flake = struct {
    p: [2]f32 = .{ 0, 0 },
    v: [2]f32 = .{ 0, 0 },
    r: f32 = 1,
    crystal: bool = false,
    angle: f32 = 0,
    spin: f32 = 0,
    phase: f32 = 0,
    rate: f32 = 1,
    sway: f32 = 0,
    fall: f32 = 50,
    /// How quickly it takes to the air (s): a flake at once, a clump of
    /// snow hardly at all.
    tau: f32 = 0.35,
    /// A clump of fallen snow rather than a flake or powder.
    clump: bool = false,
    /// A clump's snow (px²); its size follows from it.
    mass: f32 = 0,
    /// What a clump has shed that has not yet made a grain of powder.
    shed: f32 = 0,
    /// A clump's own ragged outline.
    seed: f32 = 0,
    /// Part of the snowfall. A flake off it falls unseen until it comes
    /// round to the top again, which is how the fall thickens and thins
    /// without anything appearing or vanishing in view.
    shown: bool = true,
};

/// The snow lying along one window's top edge, column by column, from the
/// window's left edge. Heights are px above the edge.
pub const Cap = struct {
    addr: u64 = 0,
    used: bool = false,
    /// In this frame's windows.
    seen: bool = false,
    /// The frame it was last seen, for handing the slot of a long-gone
    /// window to a new one.
    stamp: u64 = 0,
    /// How long its window has been missing from the window list (s). A
    /// closing window can leave the list a frame before its close event
    /// comes, and its snow must still be there to fall.
    missing: f32 = 0,
    /// x, y (bottom), w, h, as the window is now.
    rect: [4]f32 = .{ 0, 0, 0, 0 },
    /// The top edge at the last step, to catch a flake the edge rose
    /// through.
    top_prev: f32 = 0,
    pos: [2]f32 = .{ 0, 0 },
    vel: [2]f32 = .{ 0, 0 },
    /// The velocity again, eased further, and its rate of change: the
    /// window's acceleration, steady enough to read through positions
    /// that arrive on the watcher's ticks rather than every frame.
    vel_slow: [2]f32 = .{ 0, 0 },
    acc: [2]f32 = .{ 0, 0 },
    n: usize = 0,
    h: []f32,
    /// Snow lifted or spilled that has not yet made a whole particle, per
    /// column (px²).
    owed: []f32,
    /// 1 where the column is open to the sky, 0 where something above
    /// shelters it.
    open: []f32,
    hmax: f32 = 0,
    /// Snow crept off each end and still hanging there (px²), and how
    /// much must gather before it breaks away.
    edge: [2]f32 = .{ 0, 0 },
    edge_need: [2]f32 = .{ 0, 0 },

    fn top(self: *const Cap) f32 {
        return self.rect[1] + self.rect[3];
    }

    pub fn mass(self: *const Cap, cell: f32) f32 {
        var m: f32 = 0;
        for (self.h[0..self.n]) |v| m += v;
        return m * cell;
    }
};

pub const Settings = struct {
    amount: f32 = 1.0,
    wind: f32 = 1.0,
    depth: f32 = 1.0,
    rate: f32 = 1.0,
    size: f32 = 1.0,
    crystals: f32 = 0.3,
    /// How many out-of-focus flakes drift by nearest the eye.
    bokeh: f32 = 1.0,
    seed: u64 = 0x5_0E5_F1A,
};

pub const FrameIn = struct {
    dt: f32,
    windows: []const WindowRect = &.{},
    closed: []const u64 = &.{},
    cursor: [2]f32 = .{ -1e5, -1e5 },
    /// A workspace switch or its slide: windows move as the desk moves.
    carried: bool = false,
    /// Loudness, 0..1.
    music: f32 = 0,
    /// Hyprland's window outline in px: border, outer corner radius,
    /// rounding_power.
    outline: [3]f32 = .{ 0, 0, 2 },
};

pub const Instance = extern struct {
    pos_vel: [4]f32,
    look: [4]f32, // radius, crystal, angle, spin
    tint: [4]f32, // alpha, depth
};

pub const CapInstance = extern struct {
    a: [4]f32, // left, top, cell, columns
    b: [4]f32, // row in the heights texture, tallest column, 0, 0
};

pub const Sim = struct {
    allocator: std.mem.Allocator,
    rng: std.Random.DefaultPrng,
    w: f32,
    h: f32,
    /// px at 4K to px here.
    s: f32,
    cell: f32,
    set: Settings,

    t: f64 = 0,
    frame_no: u64 = 0,
    /// Time owed to the snow since its last step.
    owed: f32 = 0,

    flakes: []Flake,
    /// near is [0, ends[0]), mid [ends[0], ends[1]), far [ends[1],
    /// ends[2]), front [ends[2], len).
    ends: [3]usize,
    drift: []Flake,
    drift_n: usize = 0,

    caps: []Cap,
    /// Every cap's columns, in one block.
    cols: []f32,
    ground: Cap,
    scratch: []f32,
    /// A cap's surface heights while it relaxes.
    bases: []f32,
    /// Hyprland's window outline, in px: border width, outer corner
    /// radius (0 = square), and the corners' rounding_power.
    border: f32 = 0,
    round_r: f32 = 0,
    round_p: f32 = 2,

    gust: [][2]f32,
    gust_tmp: [][2]f32,
    gw: usize,
    gh: usize,
    gcell: f32,

    shelter_in: i32 = 0,

    cursor: [2]f32 = .{ -1e5, -1e5 },
    cursor_vel: [2]f32 = .{ 0, 0 },
    cursor_known: bool = false,
    carried: bool = false,

    loud: f32 = 0,
    breeze: f32 = 0,
    /// Share of the flakes in the fall.
    density: f32 = base_density,

    // Derived from the settings.
    w0: f32,
    /// px/s of snow on open ground, with the fall at its base density.
    growth: f32,
    /// A near flake's mean fall, for the slant of the snowfall.
    fall_mean: f32,
    /// One grain of powder (px²).
    powder_area: f32,
    /// The smallest clump that holds together.
    clump_min: f32,
    settle_k: f32,
    threshold: f32,
    /// The acceleration snow's cohesion holds against, beyond friction
    /// (px/s²).
    cohesion: f32,
    erode_k: f32,

    const base_density: f32 = 0.6;

    pub fn init(allocator: std.mem.Allocator, width: f32, height: f32, set: Settings) !*Sim {
        const self = try allocator.create(Sim);
        errdefer allocator.destroy(self);
        const w = @max(width, 64.0);
        const h = @max(height, 64.0);
        // Sizes are px at 4K, scaled with the screen's height.
        const scale = std.math.clamp(h / 2160.0, 0.35, 3.0);
        const cell = @max(2.0, @round(4.0 * scale));
        const area = w * h / (3840.0 * 2160.0);

        var counts: [4]usize = undefined;
        var total: usize = 0;
        for (looks, 0..) |l, i| {
            const want = if (i == @intFromEnum(Layer.front)) std.math.clamp(set.bokeh, 0.0, 4.0) else std.math.clamp(set.amount, 0.0, 4.0);
            const floor: f32 = if (i == @intFromEnum(Layer.front)) 0 else 8;
            counts[i] = @intFromFloat(@max(floor, @round(l.count * area * want)));
            total += counts[i];
        }
        const flakes = try allocator.alloc(Flake, total);
        errdefer allocator.free(flakes);
        const drift = try allocator.alloc(Flake, max_drift);
        errdefer allocator.free(drift);

        const caps = try allocator.alloc(Cap, max_caps);
        errdefer allocator.free(caps);
        const cols = try allocator.alloc(f32, (max_caps + 1) * max_cols * 3);
        errdefer allocator.free(cols);
        @memset(cols, 0);
        for (caps, 0..) |*cap, i| {
            const b = cols[i * max_cols * 3 ..];
            cap.* = .{ .h = b[0..max_cols], .owed = b[max_cols .. 2 * max_cols], .open = b[2 * max_cols .. 3 * max_cols] };
        }
        const gb = cols[max_caps * max_cols * 3 ..];
        var ground = Cap{ .h = gb[0..max_cols], .owed = gb[max_cols .. 2 * max_cols], .open = gb[2 * max_cols .. 3 * max_cols], .used = true, .seen = true };
        ground.n = @min(max_cols, @as(usize, @intFromFloat(@ceil(w / cell))));
        ground.rect = .{ 0, 0, @as(f32, @floatFromInt(ground.n)) * cell, 0 };

        const scratch = try allocator.alloc(f32, max_cols + 1);
        errdefer allocator.free(scratch);
        const bases = try allocator.alloc(f32, max_cols + 1);
        errdefer allocator.free(bases);

        const gcell = 48.0 * scale;
        const gw: usize = @as(usize, @intFromFloat(@ceil(w / gcell))) + 1;
        const gh: usize = @as(usize, @intFromFloat(@ceil(h / gcell))) + 1;
        const gust = try allocator.alloc([2]f32, gw * gh);
        errdefer allocator.free(gust);
        @memset(gust, .{ 0, 0 });
        const gust_tmp = try allocator.alloc([2]f32, gw * gh);
        @memset(gust_tmp, .{ 0, 0 });

        // How fast snow piles up on open ground, and how deep it gets
        // before it settles as fast as it comes.
        const growth = 0.2 * scale * std.math.clamp(set.rate, 0.05, 50.0);
        const deep = 36.0 * scale * std.math.clamp(set.depth, 0.1, 4.0);

        self.* = .{
            .allocator = allocator,
            .rng = std.Random.DefaultPrng.init(set.seed),
            .w = w,
            .h = h,
            .s = scale,
            .cell = cell,
            .set = set,
            .flakes = flakes,
            .ends = .{ counts[0], counts[0] + counts[1], counts[0] + counts[1] + counts[2] },
            .drift = drift,
            .caps = caps,
            .ground = ground,
            .scratch = scratch,
            .bases = bases,
            .gust = gust,
            .gust_tmp = gust_tmp,
            .gw = gw,
            .gh = gh,
            .gcell = gcell,
            .w0 = 30.0 * scale * std.math.clamp(set.wind, -4.0, 4.0),
            .growth = growth,
            .fall_mean = (looks[0].fall[0] + looks[0].fall[1]) * 0.5 * scale,
            .powder_area = 8.0 * scale * scale,
            .clump_min = 24.0 * scale * scale,
            .settle_k = growth / deep,
            .threshold = 650.0 * scale,
            .cohesion = 6000.0 * scale,
            .erode_k = 7.0 * scale,
            .cols = cols,
        };

        // The sky starts mid-fall, not empty.
        for (self.flakes, 0..) |*f, i| {
            self.respawn(f, self.layerOf(i));
            f.p[1] = self.rng.random().float(f32) * self.h;
        }
        return self;
    }

    pub fn deinit(self: *Sim) void {
        const a = self.allocator;
        a.free(self.flakes);
        a.free(self.drift);
        a.free(self.caps);
        a.free(self.cols);
        a.free(self.scratch);
        a.free(self.bases);
        a.free(self.gust);
        a.free(self.gust_tmp);
        a.destroy(self);
    }

    fn layerOf(self: *const Sim, i: usize) Layer {
        if (i < self.ends[0]) return .near;
        if (i < self.ends[1]) return .mid;
        if (i < self.ends[2]) return .far;
        return .front;
    }

    fn rand(self: *Sim, lo: f32, hi: f32) f32 {
        return lo + (hi - lo) * self.rng.random().float(f32);
    }

    /// A flake back at the top, fresh.
    fn respawn(self: *Sim, f: *Flake, layer: Layer) void {
        const l = looks[@intFromEnum(layer)];
        const s = self.s;
        const size = std.math.clamp(self.set.size, 0.3, 3.0);
        f.crystal = layer == .near and self.rng.random().float(f32) < std.math.clamp(self.set.crystals, 0.0, 1.0);
        if (f.crystal) {
            f.r = self.rand(crystal_r[0], crystal_r[1]) * s * size;
            f.fall = self.rand(crystal_fall[0], crystal_fall[1]) * s;
        } else {
            f.r = self.rand(l.r[0], l.r[1]) * s * size;
            f.fall = self.rand(l.fall[0], l.fall[1]) * s;
        }
        f.sway = self.rand(l.sway[0], l.sway[1]) * s;
        // A broad crystal is slower to give way to the air than a grain.
        f.tau = if (f.crystal) 0.5 else 0.35;
        f.rate = self.rand(l.rate[0], l.rate[1]);
        f.phase = self.rand(0, std.math.tau);
        f.angle = self.rand(0, std.math.tau);
        f.spin = self.rand(-0.7, 0.7);
        f.p = .{ self.rand(0, self.w), self.h + f.r + self.rand(0, 40.0 * s) };
        f.v = .{ self.breeze * l.parallax, -f.fall };
        f.shown = self.rng.random().float(f32) < self.density;
    }

    // ------------------------------------------------------------ air ---

    fn gustAt(self: *const Sim, x: f32, y: f32) [2]f32 {
        const gx = std.math.clamp(x / self.gcell, 0.0, @as(f32, @floatFromInt(self.gw - 1)) - 0.001);
        const gy = std.math.clamp(y / self.gcell, 0.0, @as(f32, @floatFromInt(self.gh - 1)) - 0.001);
        const ix: usize = @intFromFloat(gx);
        const iy: usize = @intFromFloat(gy);
        const fx = gx - @as(f32, @floatFromInt(ix));
        const fy = gy - @as(f32, @floatFromInt(iy));
        const a = self.gust[iy * self.gw + ix];
        const b = self.gust[iy * self.gw + ix + 1];
        const cc = self.gust[(iy + 1) * self.gw + ix];
        const d = self.gust[(iy + 1) * self.gw + ix + 1];
        return .{
            (a[0] * (1 - fx) + b[0] * fx) * (1 - fy) + (cc[0] * (1 - fx) + d[0] * fx) * fy,
            (a[1] * (1 - fx) + b[1] * fx) * (1 - fy) + (cc[1] * (1 - fx) + d[1] * fx) * fy,
        };
    }

    /// The air's velocity at a point: the breeze and whatever gust is
    /// there.
    pub fn airAt(self: *const Sim, x: f32, y: f32) [2]f32 {
        const g = self.gustAt(x, y);
        return .{ self.breeze + g[0], g[1] };
    }

    fn stepAir(self: *Sim, dt: f32) void {
        // A gust dies away and spreads.
        const keep = @exp(-dt / 0.8);
        const gw = self.gw;
        const gh = self.gh;
        for (0..gh) |y| {
            for (0..gw) |x| {
                const i = y * gw + x;
                const l = self.gust[if (x > 0) i - 1 else i];
                const r = self.gust[if (x + 1 < gw) i + 1 else i];
                const b = self.gust[if (y > 0) i - gw else i];
                const t = self.gust[if (y + 1 < gh) i + gw else i];
                const m = self.gust[i];
                inline for (0..2) |k| {
                    const v = (m[k] * 0.8 + (l[k] + r[k] + b[k] + t[k]) * 0.05) * keep;
                    self.gust_tmp[i][k] = if (@abs(v) < 0.01) 0 else v;
                }
            }
        }
        std.mem.swap([][2]f32, &self.gust, &self.gust_tmp);

        // The cursor pushes the air it passes through along with it.
        const cv = self.cursor_vel;
        const speed = @sqrt(cv[0] * cv[0] + cv[1] * cv[1]);
        if (!self.cursor_known or speed < 80.0 * self.s) return;
        const reach = 140.0 * self.s;
        const k = 1.0 - @exp(-dt / 0.04);
        const x0: usize = @intFromFloat(std.math.clamp((self.cursor[0] - reach) / self.gcell, 0, @as(f32, @floatFromInt(gw - 1))));
        const x1: usize = @intFromFloat(std.math.clamp((self.cursor[0] + reach) / self.gcell + 1, 0, @as(f32, @floatFromInt(gw - 1))));
        const y0: usize = @intFromFloat(std.math.clamp((self.cursor[1] - reach) / self.gcell, 0, @as(f32, @floatFromInt(gh - 1))));
        const y1: usize = @intFromFloat(std.math.clamp((self.cursor[1] + reach) / self.gcell + 1, 0, @as(f32, @floatFromInt(gh - 1))));
        for (y0..y1 + 1) |y| {
            for (x0..x1 + 1) |x| {
                const dx = @as(f32, @floatFromInt(x)) * self.gcell - self.cursor[0];
                const dy = @as(f32, @floatFromInt(y)) * self.gcell - self.cursor[1];
                const d = @sqrt(dx * dx + dy * dy);
                if (d >= reach) continue;
                var wgt = 1.0 - d / reach;
                wgt *= wgt * k;
                const g = &self.gust[y * gw + x];
                g[0] += (cv[0] * 0.6 - g[0]) * wgt;
                g[1] += (cv[1] * 0.6 - g[1]) * wgt;
            }
        }
    }

    // ----------------------------------------------------------- caps ---

    fn capFor(self: *Sim, w: WindowRect) *Cap {
        var free: ?*Cap = null;
        var oldest: ?*Cap = null;
        for (self.caps) |*cap| {
            if (cap.used and cap.addr == w.address) return cap;
            if (!cap.used and free == null) free = cap;
            if (cap.used and !cap.seen and (oldest == null or cap.stamp < oldest.?.stamp)) oldest = cap;
        }
        // No room: the window gone longest gives up its snow. There are
        // more caps than windows in view, so one is always out of view.
        const cap = free orelse oldest orelse &self.caps[0];
        @memset(cap.h, 0);
        @memset(cap.owed, 0);
        cap.addr = w.address;
        cap.used = true;
        cap.missing = 0;
        cap.rect = .{ w.x, w.y, w.w, w.h };
        cap.top_prev = w.y + w.h;
        cap.pos = .{ w.x, w.y };
        cap.vel = .{ 0, 0 };
        cap.vel_slow = .{ 0, 0 };
        cap.acc = .{ 0, 0 };
        @memset(cap.open, 0);
        cap.edge = .{ 0, 0 };
        cap.edge_need = .{ self.clumpSize(), self.clumpSize() };
        cap.n = self.colsFor(w.w);
        cap.hmax = 0;
        self.shelter(cap);
        return cap;
    }

    fn colsFor(self: *const Sim, width: f32) usize {
        return @min(max_cols, @as(usize, @intFromFloat(@max(0.0, @round(width / self.cell)))));
    }

    /// Where a cap's column i rests, px above its window's top edge: on
    /// the border, and lower round a rounded corner, which is a circle or,
    /// for Hyprland's rounding_power above 2, a squarer superellipse. The
    /// ground is flat.
    pub fn baseAt(self: *const Sim, cap: *const Cap, i: usize) f32 {
        if (cap == &self.ground) return 0;
        const b = self.border;
        const ro = self.round_r;
        if (ro <= 0) return b;
        const xl = (@as(f32, @floatFromInt(i)) + 0.5) * self.cell;
        // From the nearer outer edge, which is the border's.
        const x = @max(0.0, @min(xl, cap.rect[2] - xl)) + b;
        if (x >= ro) return b;
        const t = (ro - x) / ro;
        const p = self.round_p;
        return b - ro * (1.0 - std.math.pow(f32, 1.0 - std.math.pow(f32, t, p), 1.0 / p));
    }

    /// Height at a column, by x on the screen.
    fn colAt(self: *const Sim, cap: *const Cap, x: f32) ?usize {
        const u = (x - cap.rect[0]) / self.cell;
        // Written so that NaN is outside too.
        if (!(u >= 0 and u < @as(f32, @floatFromInt(cap.n)))) return null;
        return @intFromFloat(u);
    }

    /// Which of a cap's columns the snowfall reaches. Followed back up
    /// against the wind, the fall above a column comes in on a slant; a
    /// window anywhere along that line shelters it.
    fn shelter(self: *Sim, cap: *Cap) void {
        const n = cap.n;
        @memset(cap.open[0..n], 1);
        const yc = cap.top();
        const k = self.breeze / self.fall_mean;
        const x0 = cap.rect[0];
        for (self.caps) |*o| {
            if (!o.used or !o.seen or o == cap) continue;
            const y0 = @max(yc, o.rect[1]);
            const y1 = o.rect[1] + o.rect[3];
            if (y1 <= y0) continue;
            const a = k * (y0 - yc);
            const b = k * (y1 - yc);
            const lo = (o.rect[0] + @min(a, b) - x0) / self.cell - 0.5;
            const hi = (o.rect[0] + o.rect[2] + @max(a, b) - x0) / self.cell - 0.5;
            if (hi < 0 or lo > @as(f32, @floatFromInt(n)) - 1) continue;
            const first: usize = @intFromFloat(@max(@ceil(lo), 0));
            const last: usize = @intFromFloat(@min(@floor(hi), @as(f32, @floatFromInt(n)) - 1));
            if (first <= last) @memset(cap.open[first .. last + 1], 0);
        }
    }

    /// The snow a flake brings: about its own size, fluffed up.
    fn flakeArea(self: *const Sim, f: *const Flake) f32 {
        const r = @min(f.r, 3.5 * self.s);
        return std.math.pi * r * r * 1.2;
    }

    /// Lay `area` px² of snow on a cap round x, spread over about
    /// `radius` either side.
    fn deposit(self: *Sim, cap: *Cap, x: f32, area: f32, radius: f32) void {
        const i: isize = @intCast(self.colAt(cap, x) orelse return);
        const reach: isize = @max(2, @as(isize, @intFromFloat(@ceil(radius / self.cell))));
        const n: isize = @intCast(cap.n);
        // A rounded mound (a raised cosine), not a peak.
        const span: f32 = @floatFromInt(reach + 1);
        var sum: f32 = 0;
        var k: isize = -reach;
        while (k <= reach) : (k += 1) {
            const j = i + k;
            if (j >= 0 and j < n) sum += 0.5 + 0.5 * @cos(std.math.pi * @as(f32, @floatFromInt(k)) / span);
        }
        k = -reach;
        while (k <= reach) : (k += 1) {
            const j = i + k;
            const wt = 0.5 + 0.5 * @cos(std.math.pi * @as(f32, @floatFromInt(k)) / span);
            if (j >= 0 and j < n) cap.h[@intCast(j)] += area * wt / sum / self.cell;
        }
    }

    /// How much snow a clump breaking off an end takes: mostly small,
    /// now and then a big one.
    fn clumpSize(self: *Sim) f32 {
        const u = self.rng.random().float(f32);
        return self.s * self.s * (60.0 + 260.0 * u * u * u);
    }

    /// How a grain falls: powder the air lifted drifts on it; a crumb
    /// shed by a falling clump, or broken off as one breaks away, drops.
    const Grain = enum { drift, crumb };

    /// A grain of powder at (x, y), leaving with velocity v.
    fn spawnPowder(self: *Sim, x: f32, y: f32, v: [2]f32, grain: Grain) void {
        if (self.drift_n >= self.drift.len) return; // the air is full: it is simply gone
        const s = self.s;
        const f = &self.drift[self.drift_n];
        self.drift_n += 1;
        f.* = .{
            .p = .{ x, y },
            .v = v,
            .r = self.rand(0.9, 1.5) * s * std.math.clamp(self.set.size, 0.3, 3.0),
            .fall = switch (grain) {
                .drift => self.rand(30, 70),
                .crumb => self.rand(90, 380),
            } * s,
            .tau = switch (grain) {
                .drift => 0.25,
                .crumb => self.rand(0.3, 0.7),
            },
            .sway = self.rand(4, 14) * s,
            .rate = self.rand(1.5, 4.0),
            .phase = self.rand(0, std.math.tau),
        };
    }

    /// A clump of `mass` px² at (x, y), leaving with velocity v.
    fn spawnClump(self: *Sim, x: f32, y: f32, mass: f32, v: [2]f32) void {
        if (mass < self.clump_min) {
            // Too little to hold together: it goes as powder.
            var m = mass;
            while (m >= self.powder_area) : (m -= self.powder_area) {
                self.spawnPowder(x + self.rand(-2, 2) * self.s, y + self.rand(-2, 2) * self.s, .{ v[0] + self.rand(-15, 15) * self.s, v[1] + self.rand(-10, 15) * self.s }, .crumb);
            }
            return;
        }
        if (self.drift_n >= self.drift.len) return;
        const s = self.s;
        const f = &self.drift[self.drift_n];
        self.drift_n += 1;
        f.* = .{
            .p = .{ x, y },
            .v = v,
            .clump = true,
            .mass = mass,
            .r = @sqrt(mass / std.math.pi),
            // A clump drops about as a stone would, then the air holds it
            // to a few hundred px a second.
            .fall = self.rand(650, 900) * s,
            .tau = self.rand(0.45, 0.6),
            .angle = self.rand(0, std.math.tau),
            .spin = self.rand(-2.5, 2.5),
            .seed = self.rng.random().float(f32),
        };
    }

    /// Snow the air takes off a cap at column i, as powder.
    fn lift(self: *Sim, cap: *Cap, i: usize, area: f32) void {
        cap.owed[i] += area;
        while (cap.owed[i] >= self.powder_area) {
            cap.owed[i] -= self.powder_area;
            const s = self.s;
            const x = cap.rect[0] + (@as(f32, @floatFromInt(i)) + self.rand(0, 1)) * self.cell;
            const y = cap.top() + self.baseAt(cap, i) + self.rand(0, @max(cap.h[i], 1.0));
            // Kicked up into the air that lifted it and carried off on it.
            const air = self.airAt(x, y);
            self.spawnPowder(x, y, .{ air[0] + self.rand(-30, 30) * s, air[1] + self.rand(30, 110) * s }, .drift);
        }
    }

    /// Columns first..last of a cap (heights in `h`, laid out as the cap
    /// is now) lose their footing: the snow breaks into clumps a few
    /// columns wide, and a little of it into powder.
    fn breakOff(self: *Sim, cap: *Cap, h: []const f32, first: usize, last: usize, vel: [2]f32) void {
        const s = self.s;
        var j = first;
        while (j <= last) {
            // Mostly small pieces, now and then a big slab.
            const u = self.rng.random().float(f32);
            const wide: usize = @max(1, @as(usize, @intFromFloat(@round((6.0 + 52.0 * u * u) * s / self.cell))));
            const end = @min(last + 1, j + wide);
            var m: f32 = 0;
            for (h[j..end]) |v| m += v;
            m *= self.cell;
            if (m > 0) {
                const mid = (@as(f32, @floatFromInt(j)) + @as(f32, @floatFromInt(end))) * 0.5;
                const x = cap.rect[0] + mid * self.cell;
                const deep = m / (@as(f32, @floatFromInt(end - j)) * self.cell);
                const y = cap.top() + self.baseAt(cap, (j + end) / 2) + deep * 0.5;
                const v = [2]f32{ vel[0] + self.rand(-20, 20) * s, vel[1] + self.rand(-25, 10) * s };
                // The break is not clean: some of it crumbles, and the
                // crumbs drop each at its own pace, a puff round the clump.
                const fines = m * self.rand(0.05, 0.12);
                self.spawnClump(x, y, m - fines, v);
                var k = fines;
                while (k >= self.powder_area) : (k -= self.powder_area) {
                    const px = cap.rect[0] + (@as(f32, @floatFromInt(j)) + self.rand(0, @floatFromInt(end - j))) * self.cell;
                    self.spawnPowder(px, cap.top() + self.baseAt(cap, (j + end) / 2) + self.rand(0, deep), .{ v[0] + self.rand(-30, 30) * s, v[1] - self.rand(0, 120) * s }, .crumb);
                }
            }
            j = end;
        }
    }

    fn spillAll(self: *Sim, cap: *Cap) void {
        if (cap.n > 0) self.breakOff(cap, cap.h[0..cap.n], 0, cap.n - 1, .{ cap.vel[0], @min(cap.vel[1], 0.0) });
        @memset(cap.h[0..cap.n], 0);
        cap.edge = .{ 0, 0 };
    }

    /// The window under a cap was resized so its left edge went by `dx`
    /// while the snow stayed where it was: the columns shift under it,
    /// and what is now off either end falls.
    fn shiftCols(self: *Sim, cap: *Cap, dx: f32, n_new: usize) void {
        const sh = dx / self.cell;
        const old_n = cap.n;
        const tmp = self.scratch;
        @memcpy(tmp[0..old_n], cap.h[0..old_n]);
        // Old column j lands at j - sh; whatever lands outside [0, n_new)
        // falls from where it was, which is where the cap's rect (still
        // the old one) puts it.
        var off_run: ?usize = null;
        for (0..old_n + 1) |j| {
            const off = j < old_n and blk: {
                const at = @as(f32, @floatFromInt(j)) - sh;
                break :blk at < -0.5 or at > @as(f32, @floatFromInt(n_new)) - 0.5;
            };
            if (off and off_run == null) off_run = j;
            if (!off and off_run != null) {
                self.breakOff(cap, tmp[0..old_n], off_run.?, j - 1, .{ cap.vel[0], @min(cap.vel[1], 0.0) });
                off_run = null;
            }
        }
        for (0..n_new) |i| {
            const src = @as(f32, @floatFromInt(i)) + sh;
            const j0f = @floor(src);
            const f = src - j0f;
            const j0: isize = @intFromFloat(j0f);
            const a: f32 = if (j0 >= 0 and j0 < old_n) tmp[@intCast(j0)] else 0;
            const b: f32 = if (j0 + 1 >= 0 and j0 + 1 < old_n) tmp[@intCast(j0 + 1)] else 0;
            cap.h[i] = a * (1 - f) + b * f;
            cap.owed[i] = 0;
        }
        for (n_new..@max(old_n, n_new)) |i| cap.h[i] = 0;
        cap.n = n_new;
    }

    /// Follow one window into this frame.
    fn track(self: *Sim, w: WindowRect, dt: f32, carried: bool) void {
        const cap = self.capFor(w);
        cap.seen = true;
        cap.stamp = self.frame_no;

        // Velocity, eased; a jump stands still.
        var jumped = carried;
        if (dt > 0 and !carried) {
            const vx = (w.x - cap.pos[0]) / dt;
            const vy = (w.y - cap.pos[1]) / dt;
            if (vx * vx + vy * vy > jump_speed * jump_speed) {
                jumped = true;
            } else {
                const k = 1.0 - @exp(-dt / tau_vel);
                cap.vel[0] += (vx - cap.vel[0]) * k;
                cap.vel[1] += (vy - cap.vel[1]) * k;
            }
        }
        if (jumped) {
            cap.vel = .{ 0, 0 };
            cap.vel_slow = .{ 0, 0 };
            cap.acc = .{ 0, 0 };
        } else if (dt > 0) {
            const ks = 1.0 - @exp(-dt / tau_slow);
            const ka = 1.0 - @exp(-dt / tau_acc);
            for (0..2) |k| {
                const was = cap.vel_slow[k];
                cap.vel_slow[k] += (cap.vel[k] - cap.vel_slow[k]) * ks;
                cap.acc[k] += ((cap.vel_slow[k] - was) / dt - cap.acc[k]) * ka;
                if (@abs(cap.vel_slow[k]) < 1e-3) cap.vel_slow[k] = 0;
                if (@abs(cap.acc[k]) < 1e-3) cap.acc[k] = 0;
            }
        }
        cap.pos = .{ w.x, w.y };

        // A move carries the snow; a resize slides the edge under it.
        const n_new = self.colsFor(w.w);
        const resized = @abs(w.w - cap.rect[2]) >= 0.5;
        if (resized and !carried) {
            self.shiftCols(cap, w.x - cap.rect[0], n_new);
        } else if (n_new != cap.n) {
            self.shiftCols(cap, 0, n_new);
        }
        cap.rect = .{ w.x, w.y, w.w, w.h };
        if (jumped) cap.top_prev = cap.top();
    }

    /// Slump, creep, settle. Fluxes are worked out first and applied
    /// after, so no direction is favored.
    fn relax(self: *Sim, cap: *Cap, dt: f32, open_ends: bool) void {
        const n = cap.n;
        if (n == 0) return;
        const talus = self.cell * repose;
        const creep = @min(0.2, 2.5 * dt);
        const flux = self.scratch; // flux[i] flows from i-1 to i; [0] and [n] are the ends
        // Slopes are of the snow's surface: the window's own outline under
        // it, and the snow on that. Only snow moves, never more than half
        // of what a column holds in a step.
        const base = self.bases;
        for (0..n) |i| base[i] = self.baseAt(cap, i) + cap.h[i];
        flux[0] = 0;
        flux[n] = 0;
        for (1..n) |i| {
            const d = base[i - 1] - base[i];
            var q = d * creep;
            const ex = @abs(d) - talus;
            if (ex > 0) q += std.math.sign(d) * ex * 0.25;
            q = if (q > 0) @min(q, cap.h[i - 1] * 0.5) else @max(q, -cap.h[i] * 0.5);
            flux[i] = q;
        }
        if (open_ends) {
            // Past each end is a drop to the foot of the corner: the outer
            // half column holds half the slope, and what stands steeper
            // runs off.
            const wall = if (self.round_r > 0) self.border - self.round_r else 0;
            const ex0 = base[0] - wall - talus * 0.5;
            if (ex0 > 0) flux[0] = -@min(ex0 * 0.25, cap.h[0] * 0.5);
            const exn = base[n - 1] - wall - talus * 0.5;
            if (exn > 0) flux[n] = @min(exn * 0.25, cap.h[n - 1] * 0.5);
        }
        const keep = @exp(-self.settle_k * dt);
        var hmax: f32 = 0;
        for (0..n) |i| {
            var v = cap.h[i] + flux[i] - flux[i + 1];
            v = @max(v, 0) * keep;
            if (v < 0.01) v = 0;
            cap.h[i] = v;
            hmax = @max(hmax, v);
        }
        if (open_ends) {
            // What runs off an end hangs there until a clump's worth
            // breaks away.
            if (flux[0] < 0) cap.edge[0] += -flux[0] * self.cell;
            if (flux[n] > 0) cap.edge[1] += flux[n] * self.cell;
            for (0..2) |side| {
                if (cap.edge[side] < cap.edge_need[side]) continue;
                const m = cap.edge[side];
                const r = @sqrt(m / std.math.pi);
                const x = if (side == 0) cap.rect[0] - r * 0.6 else cap.rect[0] + cap.rect[2] + r * 0.6;
                const end_i = if (side == 0) 0 else n - 1;
                const s = self.s;
                self.spawnClump(x, cap.top() + self.baseAt(cap, end_i) + cap.h[end_i] * 0.5 + r * 0.3, m, .{ cap.vel[0] + (if (side == 0) -self.rand(5, 25) else self.rand(5, 25)) * s, @min(cap.vel[1], 0.0) - self.rand(0, 20) * s });
                cap.edge[side] = 0;
                cap.edge_need[side] = self.clumpSize();
            }
        }
        cap.hmax = hmax;
    }

    /// Snow rides a window by friction, pressed on by its weight, and by
    /// its own cohesion. A window accelerating past that grip (sideways
    /// beyond friction and cohesion, or down faster than snow falls)
    /// leaves snow behind: it goes on at the speed the window had a
    /// moment ago, and breaks into clumps as it goes.
    fn shake(self: *Sim, cap: *Cap, dt: f32) void {
        if (cap.hmax <= 0) return;
        const s = self.s;
        const g = 1600.0 * s;
        const a = cap.acc;
        const side = @abs(a[0]) - (snow_friction * @max(g + a[1], 0.0) + self.cohesion);
        const drop = -a[1] - g - self.cohesion * 0.5;
        const over = @max(side, drop) / self.cohesion;
        if (over <= 0) return;
        const frac = 1.0 - @exp(-dt * 10.0 * @min(over, 5.0));
        const loose = self.scratch;
        for (0..cap.n) |i| {
            loose[i] = cap.h[i] * frac;
            cap.h[i] -= loose[i];
        }
        // It kept the velocity the window had before the jerk.
        const kept = [2]f32{ cap.vel_slow[0] - a[0] * tau_slow, cap.vel_slow[1] - a[1] * tau_slow };
        self.breakOff(cap, loose[0..cap.n], 0, cap.n - 1, kept);
    }

    /// The air lifts what it blows across hard enough.
    fn erode(self: *Sim, cap: *Cap, dt: f32) void {
        const t2 = self.threshold * self.threshold;
        // Sample the air every few columns: a gust is far wider.
        var i: usize = 0;
        while (i < cap.n) : (i += 1) {
            if (cap.h[i] <= 0) continue;
            const x = cap.rect[0] + (@as(f32, @floatFromInt(i)) + 0.5) * self.cell;
            const y = cap.top() + self.baseAt(cap, i) + cap.h[i];
            const air = self.airAt(x, y);
            const rx = air[0] - cap.vel[0];
            const ry = air[1] - cap.vel[1];
            const q = (rx * rx + ry * ry) / t2 - 1.0;
            if (q <= 0) continue;
            const dh = @min(cap.h[i], self.erode_k * @min(q, 8.0) * dt);
            cap.h[i] -= dh;
            self.lift(cap, i, dh * self.cell);
        }
    }

    /// Whether a particle that went from py0 to p this step came down on
    /// a surface, and on which.
    fn landing(self: *Sim, x: f32, py0: f32, py: f32) ?*Cap {
        for (self.caps) |*cap| {
            if (!cap.used or !cap.seen) continue;
            const i = self.colAt(cap, x) orelse continue;
            const top = cap.top();
            const hv = self.baseAt(cap, i) + cap.h[i];
            if (py0 >= cap.top_prev + hv and py < top + hv) return cap;
        }
        if (x >= 0 and x < self.ground.rect[2]) {
            const i = self.colAt(&self.ground, x) orelse return null;
            if (py < self.ground.h[i]) return &self.ground;
        }
        return null;
    }

    fn moveFlake(self: *Sim, f: *Flake, dt: f32, parallax: f32, local_air: bool) void {
        f.phase = @mod(f.phase + f.rate * dt, std.math.tau);
        var air = [2]f32{ self.breeze * parallax, 0 };
        if (local_air) air = self.airAt(f.p[0], f.p[1]);
        const sway = f.sway * @sin(f.phase);
        const tx = air[0] + sway;
        const ty = air[1] - f.fall;
        const k = 1.0 - @exp(-dt / f.tau);
        f.v[0] += (tx - f.v[0]) * k;
        f.v[1] += (ty - f.v[1]) * k;
        f.p[0] += f.v[0] * dt;
        f.p[1] += f.v[1] * dt;
        f.angle = @mod(f.angle + f.spin * dt, std.math.tau);
    }

    /// The air rushing past a falling clump strips powder off it, by the
    /// same rule as off a window. Returns true once it has crumbled away.
    fn shedClump(self: *Sim, f: *Flake, dt: f32, t2: f32) bool {
        const air = self.airAt(f.p[0], f.p[1]);
        const rx = air[0] - f.v[0];
        const ry = air[1] - f.v[1];
        const q = (rx * rx + ry * ry) / t2 - 1.0;
        if (q > 0) {
            const dm = @min(f.mass, self.erode_k * @min(q, 8.0) * dt * 2.0 * f.r);
            f.mass -= dm;
            f.shed += dm;
        }
        const crumbled = f.mass < self.clump_min * 0.5;
        if (crumbled) {
            f.shed += f.mass;
            f.mass = 0;
        }
        // Copied out: spawning may not move the clump, but keep clear of it.
        const p = f.p;
        const v = f.v;
        const r = f.r;
        const s = self.s;
        while (f.shed >= self.powder_area) {
            f.shed -= self.powder_area;
            // From the clump's skin, mostly its upper side, which the
            // rushing air scours; it slows at once and is left behind.
            const a = self.rand(0.15, std.math.pi - 0.15);
            const at = [2]f32{ p[0] + @cos(a) * r, p[1] + @sin(a) * r * 0.8 };
            self.spawnPowder(at[0], at[1], .{ v[0] * 0.35 + self.rand(-35, 35) * s, v[1] * 0.35 + self.rand(-20, 30) * s }, .drift);
        }
        f.r = @sqrt(f.mass / std.math.pi);
        return crumbled;
    }

    fn stepOnce(self: *Sim, dt: f32) void {
        self.t += dt;
        const gain = 1.0 + 2.5 * self.loud;
        const t = self.t;
        const wave = 0.6 + 0.3 * @sin(clock.phase(t, 0.043)) + 0.2 * @sin(clock.phase(t, 0.11) + 2.0) +
            0.12 * @sin(clock.phase(t, 0.37) + 1.0);
        self.breeze = self.w0 * gain * wave;
        self.density = base_density + (1.0 - base_density) * std.math.clamp(self.loud * 1.6, 0.0, 1.0);

        self.stepAir(dt);

        if (!self.carried) {
            for (self.caps) |*cap| {
                if (!cap.used or !cap.seen) continue;
                self.shake(cap, dt);
                self.erode(cap, dt);
            }
            self.erode(&self.ground, dt);
        }

        const margin = 24.0 * self.s;
        for (self.flakes, 0..) |*f, i| {
            const layer = self.layerOf(i);
            const l = looks[@intFromEnum(layer)];
            const y0 = f.p[1];
            self.moveFlake(f, dt, l.parallax, layer == .near);
            if (f.p[0] < -margin) f.p[0] += self.w + 2 * margin;
            if (f.p[0] > self.w + margin) f.p[0] -= self.w + 2 * margin;
            if (layer == .near and f.shown) {
                if (self.landing(f.p[0], y0, f.p[1])) |cap| {
                    self.deposit(cap, f.p[0], self.flakeArea(f), 4.0 * self.cell);
                    self.respawn(f, layer);
                    continue;
                }
            }
            if (f.p[1] < -margin) self.respawn(f, layer);
        }

        var i: usize = 0;
        const t2 = self.threshold * self.threshold;
        while (i < self.drift_n) {
            const f = &self.drift[i];
            const y0 = f.p[1];
            self.moveFlake(f, dt, 1.0, true);
            var gone = f.p[1] < -margin or f.p[0] < -margin or f.p[0] > self.w + margin;
            if (!gone and f.clump) gone = self.shedClump(f, dt, t2);
            if (!gone) {
                if (self.landing(f.p[0], y0, f.p[1])) |cap| {
                    if (f.clump)
                        self.deposit(cap, f.p[0], f.mass, 1.5 * f.r)
                    else
                        self.deposit(cap, f.p[0], self.powder_area, 3.0 * self.cell);
                    gone = true;
                }
            }
            if (gone) {
                self.drift_n -= 1;
                self.drift[i] = self.drift[self.drift_n];
            } else i += 1;
        }

        // The snowfall itself, on everything open to the sky; thicker
        // when the fall is.
        self.shelter_in -= 1;
        const refresh = self.shelter_in <= 0;
        if (refresh) self.shelter_in = shelter_every;
        const fall = self.growth * dt * self.density / base_density;
        for (self.caps) |*cap| {
            if (cap.used and cap.seen) {
                if (refresh) self.shelter(cap);
                for (cap.h[0..cap.n], cap.open[0..cap.n]) |*v, o| v.* += fall * o;
                self.relax(cap, dt, true);
                cap.top_prev = cap.top();
            }
        }
        if (refresh) self.shelter(&self.ground);
        for (self.ground.h[0..self.ground.n], self.ground.open[0..self.ground.n]) |*v, o| v.* += fall * o;
        self.relax(&self.ground, dt, false);
    }

    /// Steps between working out what shelters what.
    const shelter_every = 6;

    /// Follow the desk into this frame and step the snow; returns how
    /// many steps it took.
    pub fn frame(self: *Sim, in: FrameIn) usize {
        const dt = std.math.clamp(in.dt, 0.0, 0.25);
        self.frame_no += 1;
        self.carried = in.carried;
        self.border = @max(in.outline[0], 0);
        self.round_r = @max(in.outline[1], 0);
        self.round_p = std.math.clamp(in.outline[2], 1.0, 20.0);

        for (in.closed) |addr| {
            for (self.caps) |*cap| {
                if (cap.used and cap.addr == addr) {
                    self.spillAll(cap);
                    cap.used = false;
                    cap.seen = false;
                }
            }
        }

        for (self.caps) |*cap| cap.seen = false;
        for (in.windows[0..@min(in.windows.len, max_windows)]) |w| {
            if (w.address == 0 or w.w < 1 or w.h < 1) continue;
            // Parked on a neighboring workspace, or slid out of view.
            if (w.x + w.w <= 0 or w.x >= self.w or w.y + w.h <= 0 or w.y >= self.h) continue;
            self.track(w, dt, in.carried);
        }
        // A window out of view has no snow; back in view it starts bare.
        // One missing from the list altogether keeps it a moment, unseen,
        // in case it is closing.
        for (self.caps) |*cap| {
            if (!cap.used) continue;
            if (cap.seen) {
                cap.missing = 0;
                continue;
            }
            const listed = for (in.windows) |w| {
                if (w.address == cap.addr) break true;
            } else false;
            cap.missing += dt;
            if (listed or cap.missing > 0.5) cap.used = false;
        }

        // The cursor's velocity, eased; a warp is not a gust.
        if (self.cursor_known and dt > 0) {
            var vx = (in.cursor[0] - self.cursor[0]) / dt;
            var vy = (in.cursor[1] - self.cursor[1]) / dt;
            if (vx * vx + vy * vy > 20000.0 * 20000.0) {
                vx = 0;
                vy = 0;
            }
            const k = 1.0 - @exp(-dt / 0.03);
            self.cursor_vel[0] += (vx - self.cursor_vel[0]) * k;
            self.cursor_vel[1] += (vy - self.cursor_vel[1]) * k;
        }
        self.cursor = in.cursor;
        self.cursor_known = in.cursor[0] > -1e4;

        self.loud += (std.math.clamp(in.music, 0.0, 1.0) - self.loud) * (1.0 - @exp(-dt / 3.0));
        if (self.loud < 1e-4) self.loud = 0;

        self.owed = @min(self.owed + dt, max_owed);
        var steps: usize = 0;
        while (self.owed >= step) : (self.owed -= step) {
            self.stepOnce(step);
            steps += 1;
        }
        return steps;
    }

    /// The flakes to draw, back to front. Returns how many there are and
    /// how many of them are behind the lying snow.
    pub fn instances(self: *const Sim, out: []Instance) struct { n: usize, back: usize } {
        var n: usize = 0;
        // Far, then mid, behind the lying snow; then the near flakes, what
        // is falling off windows, and nearest of all the blurred ones.
        self.layerInstances(out, &n, .far);
        self.layerInstances(out, &n, .mid);
        const back = n;
        self.layerInstances(out, &n, .near);
        for (self.drift[0..self.drift_n]) |f| {
            if (n >= out.len) break;
            out[n] = .{
                .pos_vel = .{ f.p[0], f.p[1], f.v[0], f.v[1] },
                .look = if (f.clump) .{ f.r, 2, f.angle, f.spin } else .{ f.r, 0, 0, 0 },
                .tint = if (f.clump) .{ 1, 0, f.seed, 0 } else .{ 0.85, 0, 0, 0 },
            };
            n += 1;
        }
        self.layerInstances(out, &n, .front);
        return .{ .n = n, .back = back };
    }

    fn layerInstances(self: *const Sim, out: []Instance, n: *usize, layer: Layer) void {
        const lo: usize = switch (layer) {
            .near => 0,
            .mid => self.ends[0],
            .far => self.ends[1],
            .front => self.ends[2],
        };
        const hi: usize = switch (layer) {
            .near => self.ends[0],
            .mid => self.ends[1],
            .far => self.ends[2],
            .front => self.flakes.len,
        };
        const l = looks[@intFromEnum(layer)];
        for (self.flakes[lo..hi]) |f| {
            if (!f.shown or n.* >= out.len) continue;
            out[n.*] = .{
                .pos_vel = .{ f.p[0], f.p[1], f.v[0], f.v[1] },
                .look = .{ f.r, if (f.crystal) 1 else 0, f.angle, f.spin },
                .tint = .{ l.alpha, l.depth, 0, l.blur * self.s + l.blur_frac * f.r },
            };
            n.* += 1;
        }
    }

    pub fn maxInstances(self: *const Sim) usize {
        return self.flakes.len + max_drift;
    }
};

// ------------------------------------------------------------------ GL ---

const flake_vert: [*:0]const u8 =
    \\#version 300 es
    \\layout(location = 0) in vec2 aCorner;
    \\layout(location = 1) in vec4 aPosVel;
    \\layout(location = 2) in vec4 aLook;   // radius, kind (0 grain, 1 crystal, 2 clump), angle, spin
    \\layout(location = 3) in vec4 aTint;   // alpha, depth, a clump's seed, blur px
    \\uniform vec2 uRes;
    \\uniform float uLead;                  // seconds from the last step (<= 0)
    \\out vec2 vP;
    \\flat out vec3 vLook;
    \\flat out vec4 vTint;
    \\void main() {
    \\    float ext = aLook.x * (aLook.y > 1.5 ? 1.35 : 1.0) + aTint.w + 2.0;
    \\    vP = aCorner * ext;
    \\    vLook = vec3(aLook.x, aLook.y, aLook.z + aLook.w * uLead);
    \\    vTint = aTint;
    \\    vec2 at = aPosVel.xy + aPosVel.zw * uLead;
    \\    gl_Position = vec4((at + vP) / uRes * 2.0 - 1.0, 0.0, 1.0);
    \\}
;

// A grain is a disc; a crystal is six arms, each with two pairs of
// branches, in crisp lines a little over a pixel wide.
const flake_frag: [*:0]const u8 =
    \\#version 300 es
    \\precision highp float;
    \\in vec2 vP;
    \\flat in vec3 vLook;
    \\flat in vec4 vTint;
    \\uniform vec3 uInk;
    \\uniform vec3 uFar;
    \\uniform vec3 uFill;
    \\uniform vec3 uCrust;
    \\out vec4 fragColor;
    \\float seg(vec2 p, vec2 a, vec2 b) {
    \\    vec2 pa = p - a, ba = b - a;
    \\    float h = clamp(dot(pa, ba) / dot(ba, ba), 0.0, 1.0);
    \\    return length(pa - ba * h);
    \\}
    \\void main() {
    \\    float R = vLook.x;
    \\    float a;
    \\    if (vLook.y > 1.5) {
    \\        // A clump: the lying snow's own flat fill and lit crust, in a
    \\        // lumpy outline of its own that tumbles as it falls.
    \\        float sd = vTint.z * 6.2831853;
    \\        float th = atan(vP.y, vP.x) - vLook.z;
    \\        float r = R * (1.0 + 0.15 * sin(3.0 * th + sd) + 0.08 * sin(5.0 * th + sd * 3.0)
    \\                       + 0.05 * sin(7.0 * th + sd * 7.0));
    \\        float d = length(vP) - r;
    \\        a = clamp(0.5 - d, 0.0, 1.0);
    \\        float up = vP.y / max(length(vP), 1e-3);
    \\        float crust = clamp(d + 2.0, 0.0, 1.0) * smoothstep(0.0, 0.5, up);
    \\        a *= vTint.x;
    \\        fragColor = vec4(mix(uFill, uCrust, crust) * a, a);
    \\        return;
    \\    }
    \\    if (vLook.y < 0.5) {
    \\        // Below a pixel across, a grain is drawn as a pixel's worth
    \\        // of its coverage. Out of focus, its edge spreads over the
    \\        // blur, keeping the light it has.
    \\        float r = max(R, 0.75);
    \\        float b = max(vTint.w, 0.5);
    \\        a = (1.0 - smoothstep(r - b, r + b, length(vP))) * min(1.0, (R * R) / (r * r));
    \\        a *= min(1.0, r * r / (r * r + b * b * 0.33));
    \\    } else {
    \\        float c = cos(vLook.z), s = sin(vLook.z);
    \\        vec2 p = mat2(c, s, -s, c) * vP;
    \\        // Fold into one arm: six sectors, each mirrored.
    \\        const float sector = 1.0471976;
    \\        float th = atan(p.y, p.x);
    \\        th = mod(th + sector * 0.5, sector) - sector * 0.5;
    \\        vec2 q = length(p) * vec2(cos(th), abs(sin(th)));
    \\        const vec2 out60 = vec2(0.5, 0.8660254);
    \\        float d = seg(q, vec2(0.0), vec2(R, 0.0));
    \\        vec2 b1 = vec2(R * 0.42, 0.0);
    \\        d = min(d, seg(q, b1, b1 + R * 0.34 * out60));
    \\        vec2 b2 = vec2(R * 0.68, 0.0);
    \\        d = min(d, seg(q, b2, b2 + R * 0.22 * out60));
    \\        float hw = 0.55 + 0.02 * R;
    \\        a = clamp(hw + 0.5 - d, 0.0, 1.0);
    \\        // A small solid hexagon at the heart.
    \\        float hex = dot(q, vec2(0.8660254, 0.5)) - R * 0.13;
    \\        a = max(a, clamp(0.5 - hex, 0.0, 1.0));
    \\    }
    \\    a *= vTint.x;
    \\    vec3 col = mix(uInk, uFar, vTint.y);
    \\    fragColor = vec4(col * a, a);
    \\}
;

const cap_vert: [*:0]const u8 =
    \\#version 300 es
    \\layout(location = 0) in vec2 aCorner;
    \\layout(location = 1) in vec4 aCap;    // left, top, cell, columns
    \\layout(location = 2) in vec4 aCap2;   // row, tallest, on a window's outline
    \\uniform vec2 uRes;
    \\uniform vec3 uOutline;               // border, corner radius, rounding power
    \\out vec2 vX;
    \\flat out vec4 vCap;
    \\flat out vec2 vRow;
    \\void main() {
    \\    float w = aCap.z * aCap.w;
    \\    vec2 lo = vec2(aCap.x - 2.0, aCap.y - 1.0 - aCap2.z * uOutline.y);
    \\    vec2 hi = vec2(aCap.x + w + 2.0, aCap.y + aCap2.y + 4.0);
    \\    vec2 px = mix(lo, hi, aCorner * 0.5 + 0.5);
    \\    vX = px;
    \\    vCap = aCap;
    \\    vRow = aCap2.xz;
    \\    gl_Position = vec4(px / uRes * 2.0 - 1.0, 0.0, 1.0);
    \\}
;

// The lying snow: a flat fill under a smooth curve through the columns,
// with a lit crust along its top.
const cap_frag: [*:0]const u8 =
    \\#version 300 es
    \\precision highp float;
    \\in vec2 vX;
    \\flat in vec4 vCap;
    \\flat in vec2 vRow;
    \\uniform highp sampler2D uHeights;
    \\uniform vec3 uFill;
    \\uniform vec3 uCrust;
    \\uniform vec3 uOutline;
    \\out vec4 fragColor;
    \\float col(int i) {
    \\    int n = int(vCap.w);
    \\    if (i < 0 || i >= n) return 0.0;
    \\    return texelFetch(uHeights, ivec2(i, int(vRow.x)), 0).r;
    \\}
    \\// The window's outline under the snow, above its top edge: the
    \\// border, and down round a rounded corner (a superellipse; 2 is a
    \\// circle). As the simulation's baseAt.
    \\float base(float x) {
    \\    if (vRow.y < 0.5) return 0.0;
    \\    float b = uOutline.x, ro = uOutline.y, p = uOutline.z;
    \\    if (ro <= 0.0) return b;
    \\    float d = max(0.0, min(x, vCap.z * vCap.w - x)) + b;
    \\    if (d >= ro) return b;
    \\    float t = (ro - d) / ro;
    \\    return b - ro * (1.0 - pow(max(1.0 - pow(t, p), 0.0), 1.0 / p));
    \\}
    \\// Catmull-Rom through the column heights; a column's height is at its
    \\// middle, and past each end the snow comes down to the window's edge.
    \\float height(float u) {
    \\    float x = u - 0.5;
    \\    float fi = floor(x);
    \\    int i = int(fi);
    \\    float t = x - fi;
    \\    float p0 = col(i - 1), p1 = col(i), p2 = col(i + 1), p3 = col(i + 2);
    \\    float t2 = t * t, t3 = t2 * t;
    \\    float h = 0.5 * ((2.0 * p1) + (-p0 + p2) * t + (2.0 * p0 - 5.0 * p1 + 4.0 * p2 - p3) * t2
    \\                     + (-p0 + 3.0 * p1 - 3.0 * p2 + p3) * t3);
    \\    if (u < 0.0 || u > vCap.w) h = 0.0;
    \\    return max(h, 0.0);
    \\}
    \\void main() {
    \\    float cell = vCap.z;
    \\    float x = vX.x - vCap.x;
    \\    float u = x / cell;
    \\    float h = height(u);
    \\    float floor0 = base(x);
    \\    float top = floor0 + h;
    \\    float slope = (base(x + 0.25 * cell) + height(u + 0.25) - base(x - 0.25 * cell) - height(u - 0.25)) / (0.5 * cell);
    \\    float y = vX.y - vCap.y;
    \\    float d = (y - top) / sqrt(1.0 + slope * slope);
    \\    float a = clamp(0.5 - d, 0.0, 1.0);
    \\    // From the outline up; the thinnest dusting fades in.
    \\    a *= clamp(y - floor0 + 0.5, 0.0, 1.0) * clamp(h * 1.5, 0.0, 1.0);
    \\    // The crust: the top pixel and a half.
    \\    float crust = clamp(d + 2.0, 0.0, 1.0);
    \\    vec3 c = mix(uFill, uCrust, crust);
    \\    fragColor = vec4(c * a, a);
    \\}
;

pub const Context = struct {
    allocator: std.mem.Allocator,
    music: spectral.Analyzer,
    sim: *Sim,
    width: f32,
    height: f32,

    switches: u32 = 0,
    last_slide: f32 = 1.0,
    color: i64,

    ink: [3]f32 = .{ 0.9, 0.9, 0.9 },
    far: [3]f32 = .{ 0.4, 0.45, 0.6 },
    fill: [3]f32 = .{ 0.85, 0.87, 0.92 },
    crust: [3]f32 = .{ 1, 1, 1 },
    /// The windows' lamplight, and how strong it is (0 = unlit).
    warm: [3]f32 = .{ 0.95, 0.75, 0.48 },
    lamps: f32,

    inst: []Instance,
    inst_n: usize = 0,
    inst_back: usize = 0,
    /// The instances changed since they were last sent to the GPU.
    inst_dirty: bool = false,
    heights: []f32,
    caps: [max_windows + 1]CapInstance = undefined,
    cap_n: usize = 0,
    cols_max: usize = 0,

    gl_ready: bool = false,
    gl_failed: bool = false,
    flake_prog: c.GLuint = 0,
    cap_prog: c.GLuint = 0,
    flake_vao: c.GLuint = 0,
    cap_vao: c.GLuint = 0,
    quad_vbo: c.GLuint = 0,
    inst_vbo: c.GLuint = 0,
    cap_vbo: c.GLuint = 0,
    heights_tex: c.GLuint = 0,
    tex: c.GLuint = 0,
    fbo: c.GLuint = 0,

    fu: Uniforms(.{ .res = "uRes", .lead = "uLead", .ink = "uInk", .far = "uFar", .fill = "uFill", .crust = "uCrust" }) = .{},
    cu: Uniforms(.{ .res = "uRes", .heights = "uHeights", .fill = "uFill", .crust = "uCrust", .outline = "uOutline" }) = .{},
    mu: Uniforms(.{ .snow = "iSnow", .ink = "iSnowInk", .warm = "iSnowWarm", .lamp = "iSnowLamp" }) = .{},

    pub fn init(allocator: std.mem.Allocator, width: f32, height: f32, params: config_mod.EffectParams) !Context {
        var music = try spectral.Analyzer.init(allocator, params);
        errdefer music.deinit(allocator);
        const sim = try Sim.init(allocator, width, height, .{
            .amount = std.math.clamp(params.getFloat("amount", 1.0), 0.0, 4.0),
            .wind = std.math.clamp(params.getFloat("wind", 1.0), -4.0, 4.0),
            .depth = std.math.clamp(params.getFloat("depth", 1.0), 0.1, 4.0),
            .rate = std.math.clamp(params.getFloat("rate", 1.0), 0.05, 50.0),
            .size = std.math.clamp(params.getFloat("size", 1.0), 0.3, 3.0),
            .crystals = std.math.clamp(params.getFloat("crystals", 0.3), 0.0, 1.0),
            .bokeh = std.math.clamp(params.getFloat("bokeh", 1.0), 0.0, 4.0),
        });
        errdefer sim.deinit();
        const inst = try allocator.alloc(Instance, sim.maxInstances());
        errdefer allocator.free(inst);
        const heights = try allocator.alloc(f32, (max_windows + 1) * max_cols);
        @memset(heights, 0);
        return .{
            .allocator = allocator,
            .music = music,
            .sim = sim,
            .width = width,
            .height = height,
            .color = std.math.clamp(params.getInt("color", -1), -1, 15),
            .lamps = std.math.clamp(params.getFloat("lamps", 1.0), 0.0, 3.0),
            .inst = inst,
            .heights = heights,
        };
    }

    pub fn update(self: *Context, state: effects.FrameState) void {
        const dt = std.math.clamp(state.dt, 0.0, 0.25);
        _ = self.music.update(dt);
        const carried = state.workspace_slide < 1.0 or self.last_slide < 1.0 or state.workspace_switches != self.switches;
        self.switches = state.workspace_switches;
        self.last_slide = state.workspace_slide;

        const steps = self.sim.frame(.{
            .dt = dt,
            .windows = state.windows,
            .closed = state.closed_windows,
            .cursor = state.cursor,
            .carried = carried,
            .music = std.math.clamp(self.music.bands.energy_ema * 1.6, 0.0, 1.0),
            .outline = .{ state.window_border, state.window_round, state.window_round_power },
        });

        if (state.palette) |p| self.paint(p);

        // Between steps the flakes are carried along by the vertex
        // shader, and the snow lying has not changed.
        if (steps > 0) {
            const got = self.sim.instances(self.inst);
            self.inst_n = got.n;
            self.inst_back = got.back;
            self.inst_dirty = true;
        }

        // The lying snow: the ground in row 0, then each window in view.
        self.cap_n = 0;
        self.cols_max = 0;
        self.addCap(&self.sim.ground);
        for (self.sim.caps) |*cap| {
            if (cap.used and cap.seen and self.cap_n < self.caps.len) self.addCap(cap);
        }
    }

    fn addCap(self: *Context, cap: *const Cap) void {
        if (cap.n == 0 or cap.hmax <= 0) return;
        const row = self.cap_n;
        @memcpy(self.heights[row * max_cols ..][0..cap.n], cap.h[0..cap.n]);
        self.caps[row] = .{
            .a = .{ cap.rect[0], cap.rect[1] + cap.rect[3], self.sim.cell, @floatFromInt(cap.n) },
            // Whether it sits on a window's outline, or is the ground.
            .b = .{ @floatFromInt(row), cap.hmax, if (cap == &self.sim.ground) 0 else 1, 0 },
        };
        self.cap_n += 1;
        self.cols_max = @max(self.cols_max, cap.n);
    }

    fn paint(self: *Context, p: *const @import("../core/palette.zig").Palette) void {
        const fg = if (self.color >= 0 and self.color < p.color_count) p.colors[@intCast(self.color)] else p.foreground;
        const bg = p.background;
        const ink = [3]f32{ fg.r, fg.g, fg.b };
        self.ink = ink;
        // Far flakes lean to the theme's bright blue and into the dark:
        // distance, not another color.
        const tint = if (p.color_count > 12) p.colors[12] else fg;
        self.far = .{
            (tint.r * 0.4 + ink[0] * 0.6) * 0.7 + bg.r * 0.3,
            (tint.g * 0.4 + ink[1] * 0.6) * 0.7 + bg.g * 0.3,
            (tint.b * 0.4 + ink[2] * 0.6) * 0.7 + bg.b * 0.3,
        };
        // Lying snow is a touch bluer than falling snow, in its own
        // shade, with a crust that catches the light.
        const blue = if (p.color_count > 4) p.colors[4] else fg;
        self.fill = .{
            ink[0] * 0.86 + blue.r * 0.14,
            ink[1] * 0.86 + blue.g * 0.14,
            ink[2] * 0.86 + blue.b * 0.14,
        };
        // Lamplight: the theme's yellow, leaning a little to its red so a
        // pale yellow still reads as warm rather than khaki.
        if (p.color_count > 3) {
            const y = p.colors[3];
            const r = p.colors[1];
            self.warm = .{ y.r * 0.8 + r.r * 0.2, y.g * 0.8 + r.g * 0.2, y.b * 0.8 + r.b * 0.2 };
        }
        self.crust = .{
            @min(1.0, ink[0] + (1.0 - ink[0]) * 0.5),
            @min(1.0, ink[1] + (1.0 - ink[1]) * 0.5),
            @min(1.0, ink[2] + (1.0 - ink[2]) * 0.5),
        };
    }

    fn ensureGl(self: *Context) bool {
        if (self.gl_ready) return true;
        if (self.gl_failed) return false;
        self.gl_failed = true;

        self.flake_prog = geometry.compileProgram(flake_vert, flake_frag);
        self.cap_prog = geometry.compileProgram(cap_vert, cap_frag);
        if (self.flake_prog == 0 or self.cap_prog == 0) return false;

        const corners = [_]f32{ -1, -1, 1, -1, -1, 1, 1, 1 };
        c.glGenBuffers(1, &self.quad_vbo);
        c.glBindBuffer(c.GL_ARRAY_BUFFER, self.quad_vbo);
        c.glBufferData(c.GL_ARRAY_BUFFER, @sizeOf(@TypeOf(corners)), &corners, c.GL_STATIC_DRAW);

        // Flakes.
        c.glGenVertexArrays(1, &self.flake_vao);
        c.glBindVertexArray(self.flake_vao);
        c.glBindBuffer(c.GL_ARRAY_BUFFER, self.quad_vbo);
        c.glEnableVertexAttribArray(0);
        c.glVertexAttribPointer(0, 2, c.GL_FLOAT, c.GL_FALSE, 0, null);
        c.glGenBuffers(1, &self.inst_vbo);
        c.glBindBuffer(c.GL_ARRAY_BUFFER, self.inst_vbo);
        c.glBufferData(c.GL_ARRAY_BUFFER, @intCast(@sizeOf(Instance) * self.inst.len), null, c.GL_STREAM_DRAW);
        inline for (.{ 1, 2, 3 }) |loc| {
            c.glEnableVertexAttribArray(loc);
            c.glVertexAttribDivisor(loc, 1);
        }
        self.pointFlakes(0);

        // Lying snow.
        c.glGenVertexArrays(1, &self.cap_vao);
        c.glBindVertexArray(self.cap_vao);
        c.glBindBuffer(c.GL_ARRAY_BUFFER, self.quad_vbo);
        c.glEnableVertexAttribArray(0);
        c.glVertexAttribPointer(0, 2, c.GL_FLOAT, c.GL_FALSE, 0, null);
        c.glGenBuffers(1, &self.cap_vbo);
        c.glBindBuffer(c.GL_ARRAY_BUFFER, self.cap_vbo);
        c.glBufferData(c.GL_ARRAY_BUFFER, @sizeOf(@TypeOf(self.caps)), null, c.GL_STREAM_DRAW);
        inline for (.{ 1, 2 }) |loc| {
            c.glEnableVertexAttribArray(loc);
            c.glVertexAttribPointer(loc, 4, c.GL_FLOAT, c.GL_FALSE, @sizeOf(CapInstance), @ptrFromInt((loc - 1) * 4 * @sizeOf(f32)));
            c.glVertexAttribDivisor(loc, 1);
        }
        c.glBindVertexArray(0);
        c.glBindBuffer(c.GL_ARRAY_BUFFER, 0);

        c.glGenTextures(1, &self.heights_tex);
        c.glBindTexture(c.GL_TEXTURE_2D, self.heights_tex);
        c.glTexImage2D(c.GL_TEXTURE_2D, 0, c.GL_R32F, max_cols, max_windows + 1, 0, c.GL_RED, c.GL_FLOAT, null);
        c.glTexParameteri(c.GL_TEXTURE_2D, c.GL_TEXTURE_MIN_FILTER, c.GL_NEAREST);
        c.glTexParameteri(c.GL_TEXTURE_2D, c.GL_TEXTURE_MAG_FILTER, c.GL_NEAREST);

        c.glGenTextures(1, &self.tex);
        c.glBindTexture(c.GL_TEXTURE_2D, self.tex);
        c.glTexImage2D(c.GL_TEXTURE_2D, 0, c.GL_RGBA8, @intFromFloat(self.width), @intFromFloat(self.height), 0, c.GL_RGBA, c.GL_UNSIGNED_BYTE, null);
        c.glTexParameteri(c.GL_TEXTURE_2D, c.GL_TEXTURE_MIN_FILTER, c.GL_NEAREST);
        c.glTexParameteri(c.GL_TEXTURE_2D, c.GL_TEXTURE_MAG_FILTER, c.GL_NEAREST);
        c.glTexParameteri(c.GL_TEXTURE_2D, c.GL_TEXTURE_WRAP_S, c.GL_CLAMP_TO_EDGE);
        c.glTexParameteri(c.GL_TEXTURE_2D, c.GL_TEXTURE_WRAP_T, c.GL_CLAMP_TO_EDGE);
        c.glGenFramebuffers(1, &self.fbo);
        c.glBindFramebuffer(c.GL_FRAMEBUFFER, self.fbo);
        c.glFramebufferTexture2D(c.GL_FRAMEBUFFER, c.GL_COLOR_ATTACHMENT0, c.GL_TEXTURE_2D, self.tex, 0);
        const complete = c.glCheckFramebufferStatus(c.GL_FRAMEBUFFER) == c.GL_FRAMEBUFFER_COMPLETE;
        c.glBindFramebuffer(c.GL_FRAMEBUFFER, 0);
        if (!complete) {
            log.err("snow layer framebuffer incomplete", .{});
            return false;
        }
        self.gl_failed = false;
        self.gl_ready = true;
        return true;
    }

    /// Point the flake VAO's instance attributes at instance `first`.
    /// GLES 3.0 has no base instance, so a later run of instances is
    /// drawn by moving the pointers.
    fn pointFlakes(self: *Context, first: usize) void {
        c.glBindVertexArray(self.flake_vao);
        c.glBindBuffer(c.GL_ARRAY_BUFFER, self.inst_vbo);
        inline for (.{ 1, 2, 3 }) |loc| {
            const off = first * @sizeOf(Instance) + (loc - 1) * 4 * @sizeOf(f32);
            c.glVertexAttribPointer(loc, 4, c.GL_FLOAT, c.GL_FALSE, @sizeOf(Instance), @ptrFromInt(off));
        }
    }

    fn drawFlakes(self: *Context, first: usize, count: usize) void {
        if (count == 0) return;
        c.glUseProgram(self.flake_prog);
        self.pointFlakes(first);
        c.glDrawArraysInstanced(c.GL_TRIANGLE_STRIP, 0, 4, @intCast(count));
    }

    pub fn upload(self: *Context, prog: *const shader_mod.ShaderProgram) void {
        if (!self.ensureGl()) return;

        c.glBindFramebuffer(c.GL_FRAMEBUFFER, self.fbo);
        c.glViewport(0, 0, @intFromFloat(self.width), @intFromFloat(self.height));
        c.glClearColor(0, 0, 0, 0);
        c.glClear(c.GL_COLOR_BUFFER_BIT);
        c.glEnable(c.GL_BLEND);
        c.glBlendFunc(c.GL_ONE, c.GL_ONE_MINUS_SRC_ALPHA);

        // A fresh store each time: writing into the one the GPU may still
        // be drawing from makes the driver wait for it.
        if (self.inst_dirty and self.inst_n > 0) {
            c.glBindBuffer(c.GL_ARRAY_BUFFER, self.inst_vbo);
            c.glBufferData(c.GL_ARRAY_BUFFER, @intCast(@sizeOf(Instance) * self.inst_n), self.inst.ptr, c.GL_STREAM_DRAW);
        }
        self.inst_dirty = false;

        self.fu.use(self.flake_prog);
        self.fu.f2(.res, self.width, self.height);
        // The last step ended `owed` ago; draw the flakes that far along
        // the step before it.
        self.fu.f1(.lead, self.sim.owed - step);
        self.fu.f3(.ink, self.ink[0], self.ink[1], self.ink[2]);
        self.fu.f3(.far, self.far[0], self.far[1], self.far[2]);
        self.fu.f3(.fill, self.fill[0], self.fill[1], self.fill[2]);
        self.fu.f3(.crust, self.crust[0], self.crust[1], self.crust[2]);

        // Far and mid flakes, then the lying snow, then the near flakes
        // and the powder in front of it.
        self.drawFlakes(0, self.inst_back);

        if (self.cap_n > 0) {
            c.glActiveTexture(c.GL_TEXTURE0);
            c.glBindTexture(c.GL_TEXTURE_2D, self.heights_tex);
            c.glPixelStorei(c.GL_UNPACK_ROW_LENGTH, max_cols);
            c.glTexSubImage2D(c.GL_TEXTURE_2D, 0, 0, 0, @intCast(self.cols_max), @intCast(self.cap_n), c.GL_RED, c.GL_FLOAT, self.heights.ptr);
            c.glPixelStorei(c.GL_UNPACK_ROW_LENGTH, 0);
            c.glBindBuffer(c.GL_ARRAY_BUFFER, self.cap_vbo);
            c.glBufferData(c.GL_ARRAY_BUFFER, @sizeOf(@TypeOf(self.caps)), null, c.GL_STREAM_DRAW);
            c.glBufferSubData(c.GL_ARRAY_BUFFER, 0, @intCast(@sizeOf(CapInstance) * self.cap_n), &self.caps);
            self.cu.use(self.cap_prog);
            self.cu.f2(.res, self.width, self.height);
            self.cu.int(.heights, 0);
            self.cu.f3(.fill, self.fill[0], self.fill[1], self.fill[2]);
            self.cu.f3(.crust, self.crust[0], self.crust[1], self.crust[2]);
            self.cu.f3(.outline, self.sim.border, self.sim.round_r, self.sim.round_p);
            c.glBindVertexArray(self.cap_vao);
            c.glDrawArraysInstanced(c.GL_TRIANGLE_STRIP, 0, 4, @intCast(self.cap_n));
        }

        self.drawFlakes(self.inst_back, self.inst_n - self.inst_back);

        c.glDisable(c.GL_BLEND);
        c.glBindVertexArray(0);
        c.glBindBuffer(c.GL_ARRAY_BUFFER, 0);
        c.glBindFramebuffer(c.GL_FRAMEBUFFER, 0);

        self.mu.use(prog.program);
        c.glActiveTexture(c.GL_TEXTURE0);
        c.glBindTexture(c.GL_TEXTURE_2D, self.tex);
        self.mu.int(.snow, 0);
        self.mu.f3(.ink, self.ink[0], self.ink[1], self.ink[2]);
        self.mu.f3(.warm, self.warm[0], self.warm[1], self.warm[2]);
        self.mu.f2(.lamp, self.lamps, 170.0 * self.sim.s);
    }

    pub fn deinit(self: *Context) void {
        if (self.fbo != 0) c.glDeleteFramebuffers(1, &self.fbo);
        if (self.tex != 0) c.glDeleteTextures(1, &self.tex);
        if (self.heights_tex != 0) c.glDeleteTextures(1, &self.heights_tex);
        if (self.inst_vbo != 0) c.glDeleteBuffers(1, &self.inst_vbo);
        if (self.cap_vbo != 0) c.glDeleteBuffers(1, &self.cap_vbo);
        if (self.quad_vbo != 0) c.glDeleteBuffers(1, &self.quad_vbo);
        if (self.flake_vao != 0) c.glDeleteVertexArrays(1, &self.flake_vao);
        if (self.cap_vao != 0) c.glDeleteVertexArrays(1, &self.cap_vao);
        if (self.flake_prog != 0) c.glDeleteProgram(self.flake_prog);
        if (self.cap_prog != 0) c.glDeleteProgram(self.cap_prog);
        self.music.deinit(self.allocator);
        self.sim.deinit();
        self.allocator.free(self.inst);
        self.allocator.free(self.heights);
    }
};

// ---------------------------------------------------------------- tests ---

const testing = std.testing;

const win_a = WindowRect{ .x = 400, .y = 900, .w = 1200, .h = 700, .address = 0xa };
const win_b = WindowRect{ .x = 2200, .y = 300, .w = 800, .h = 500, .address = 0xb };

fn testSim(set: Settings) !*Sim {
    return Sim.init(testing.allocator, 3840, 2160, set);
}

fn capOf(sim: *Sim, addr: u64) ?*Cap {
    for (sim.caps) |*cap| if (cap.used and cap.addr == addr) return cap;
    return null;
}

fn run(sim: *Sim, seconds: f32, dt: f32, wins: []const WindowRect) void {
    var t: f32 = 0;
    while (t < seconds) : (t += dt) _ = sim.frame(.{ .dt = dt, .windows = wins });
}

test "snow piles up on a window and on the ground, and its depth is bounded" {
    const sim = try testSim(.{ .rate = 10 });
    defer sim.deinit();
    const wins = [_]WindowRect{win_a};
    run(sim, 20, 1.0 / 60.0, &wins);
    const cap = capOf(sim, 0xa).?;
    try testing.expect(cap.hmax > 4);
    try testing.expect(sim.ground.hmax > 4);
    // Long after it would have buried the screen at the rate it falls,
    // it has settled to a depth.
    run(sim, 400, 1.0 / 30.0, &wins);
    try testing.expect(cap.hmax < 36.0 * 4.0);
    for (cap.h[0..cap.n]) |v| try testing.expect(std.math.isFinite(v));
}

test "the pile holds no slope steeper than snow's repose for long" {
    const sim = try testSim(.{ .rate = 20 });
    defer sim.deinit();
    const wins = [_]WindowRect{win_a};
    run(sim, 30, 1.0 / 60.0, &wins);
    const cap = capOf(sim, 0xa).?;
    // Landing flakes leave fresh bumps; most of the pile is relaxed.
    var steep: usize = 0;
    for (1..cap.n) |i| {
        if (@abs(cap.h[i] - cap.h[i - 1]) > sim.cell * repose * 2.5) steep += 1;
    }
    try testing.expect(steep * 20 < cap.n);
}

test "uneven frames step the snow the same as even ones" {
    const uneven = [_]f32{ 1.0 / 240.0, 1.0 / 20.0, 1.0 / 120.0, 1.0 / 30.0, 1.0 / 500.0 };
    const sim = try testSim(.{ .rate = 10 });
    defer sim.deinit();
    const wins = [_]WindowRect{win_a};
    var k: usize = 0;
    var t: f32 = 0;
    while (t < 30) : (k += 1) {
        const dt = uneven[k % uneven.len];
        t += dt;
        _ = sim.frame(.{ .dt = dt, .windows = &wins });
    }
    const cap = capOf(sim, 0xa).?;
    try testing.expect(cap.hmax > 2 and cap.hmax < 100);
    for (cap.h[0..cap.n]) |v| try testing.expect(std.math.isFinite(v) and v >= 0);
}

test "a window that moves carries its snow; one that closes drops it" {
    const sim = try testSim(.{ .rate = 10 });
    defer sim.deinit();
    var w = win_a;
    run(sim, 20, 1.0 / 60.0, &.{w});
    const cap = capOf(sim, 0xa).?;
    const before = cap.mass(sim.cell);
    try testing.expect(before > 0);
    // A slow move, a few px a frame: the air does not lift it.
    for (0..60) |_| {
        w.x += 2;
        _ = sim.frame(.{ .dt = 1.0 / 60.0, .windows = &.{w} });
    }
    try testing.expect(cap.mass(sim.cell) > before * 0.8);
    const drift_before = sim.drift_n;
    _ = sim.frame(.{ .dt = 1.0 / 60.0, .windows = &.{}, .closed = &.{0xa} });
    try testing.expect(capOf(sim, 0xa) == null);
    try testing.expect(sim.drift_n > drift_before + 50);
}

test "a fast drag strips the snow off as powder" {
    const sim = try testSim(.{ .rate = 10, .wind = 0 });
    defer sim.deinit();
    var w = win_a;
    run(sim, 20, 1.0 / 60.0, &.{w});
    const cap = capOf(sim, 0xa).?;
    const before = cap.mass(sim.cell);
    // 1800 px/s, back and forth.
    var dir: f32 = 1;
    for (0..90) |k| {
        if (k % 30 == 0) dir = -dir;
        w.x += 30 * dir;
        _ = sim.frame(.{ .dt = 1.0 / 60.0, .windows = &.{w} });
    }
    try testing.expect(cap.mass(sim.cell) < before * 0.5);
    try testing.expect(sim.drift_n > 0);
}

test "a workspace switch: the outgoing window slides off with its snow, the incoming one arrives bare" {
    const sim = try testSim(.{ .rate = 10 });
    defer sim.deinit();
    // B is parked on the next workspace, a screen to the right.
    var a = win_a;
    var b = win_b;
    b.x += sim.w;
    run(sim, 20, 1.0 / 60.0, &.{ a, b });
    try testing.expect(capOf(sim, 0xa).?.mass(sim.cell) > 0);
    try testing.expect(capOf(sim, 0xb) == null);
    // The slide: the whole strip moves left by a screen.
    const before = capOf(sim, 0xa).?.mass(sim.cell);
    var moved: f32 = 0;
    while (moved < sim.w) {
        const d = @min(sim.w / 24.0, sim.w - moved);
        moved += d;
        a.x -= d;
        b.x -= d;
        _ = sim.frame(.{ .dt = 1.0 / 60.0, .windows = &.{ a, b }, .carried = true });
        // Nothing is lifted on the way, however fast the desk moves.
        if (capOf(sim, 0xa)) |cap| try testing.expect(cap.mass(sim.cell) > before * 0.9);
    }
    try testing.expect(capOf(sim, 0xa) == null);
    const arrived = capOf(sim, 0xb).?;
    try testing.expect(arrived.mass(sim.cell) < before * 0.1);
    // And coming back, A is bare.
    a.x += sim.w;
    b.x += sim.w;
    _ = sim.frame(.{ .dt = 1.0 / 60.0, .windows = &.{ a, b }, .carried = true });
    try testing.expect(capOf(sim, 0xa).?.mass(sim.cell) < before * 0.05);
}

test "a window narrowed from the right drops what overhangs" {
    const sim = try testSim(.{ .rate = 10 });
    defer sim.deinit();
    var w = win_a;
    run(sim, 20, 1.0 / 60.0, &.{w});
    const cap = capOf(sim, 0xa).?;
    const before = cap.mass(sim.cell);
    const drift_before = sim.drift_n;
    w.w = 600;
    _ = sim.frame(.{ .dt = 1.0 / 60.0, .windows = &.{w} });
    try testing.expect(cap.mass(sim.cell) < before * 0.7);
    try testing.expect(sim.drift_n > drift_before);
}

test "with nothing falling the snow settles to exactly nothing" {
    const sim = try testSim(.{ .rate = 10 });
    defer sim.deinit();
    const cap = sim.capFor(win_a);
    for (cap.h[0..cap.n]) |*v| v.* = 20;
    const smallest = std.math.floatMin(f32);
    for (0..60 * 3000) |_| {
        sim.relax(cap, step, true);
        sim.drift_n = 0;
        for (cap.h[0..cap.n]) |v| try testing.expect(v == 0 or v >= smallest);
    }
    try testing.expectEqual(@as(f32, 0), cap.hmax);
}

test "a window shelters what is under it, on the wind's slant" {
    const sim = try testSim(.{ .wind = 0 });
    defer sim.deinit();
    // B sits under A's right half.
    const under = WindowRect{ .x = 1000, .y = 200, .w = 1200, .h = 400, .address = 0xc };
    _ = sim.frame(.{ .dt = 1.0 / 60.0, .windows = &.{ win_a, under } });
    sim.breeze = 0;
    const low = capOf(sim, 0xc).?;
    sim.shelter(low);
    // A spans x 400..1600: the low window's columns up to x 1600 are
    // sheltered, the rest open.
    try testing.expectEqual(@as(f32, 0), low.open[sim.colAt(low, 1300).?]);
    try testing.expectEqual(@as(f32, 1), low.open[sim.colAt(low, 1900).?]);
    // With the wind from the left, the shelter falls further right.
    sim.breeze = sim.fall_mean * 0.5;
    sim.shelter(low);
    try testing.expectEqual(@as(f32, 0), low.open[sim.colAt(low, 1700).?]);
}


test "a window that leaves the list a frame before its close event still drops its snow" {
    const sim = try testSim(.{ .rate = 10 });
    defer sim.deinit();
    run(sim, 20, 1.0 / 60.0, &.{win_a});
    const m = capOf(sim, 0xa).?.mass(sim.cell);
    try testing.expect(m > 0);
    sim.drift_n = 0;
    _ = sim.frame(.{ .dt = 1.0 / 60.0, .windows = &.{} });
    try testing.expectEqual(@as(usize, 0), sim.drift_n);
    _ = sim.frame(.{ .dt = 1.0 / 60.0, .windows = &.{}, .closed = &.{0xa} });
    var fell: f32 = 0;
    for (sim.drift[0..sim.drift_n]) |f| fell += if (f.clump) f.mass else sim.powder_area;
    try testing.expect(fell > m * 0.8);
    var clumps: usize = 0;
    for (sim.drift[0..sim.drift_n]) |f| clumps += @intFromBool(f.clump);
    try testing.expect(clumps > 10);
}

test "snow rests on a rounded corner where it is flat enough, and runs off where it turns steep" {
    const sim = try testSim(.{ .rate = 10 });
    defer sim.deinit();
    // Hyprland's rounding 8 and border 1 at scale 1.25.
    const outline = [3]f32{ 1.25, 11.25, 2 };
    var t: f32 = 0;
    while (t < 30) : (t += 1.0 / 60.0) _ = sim.frame(.{ .dt = 1.0 / 60.0, .windows = &.{win_a}, .outline = outline });
    const cap = capOf(sim, 0xa).?;
    const mid = cap.n / 2;
    // The surface: on the border in the middle, down round the corner.
    try testing.expectApproxEqAbs(@as(f32, 1.25), sim.baseAt(cap, mid), 1e-4);
    try testing.expect(sim.baseAt(cap, 0) < 0);
    try testing.expect(sim.baseAt(cap, 0) > -11.25);
    try testing.expect(sim.baseAt(cap, 0) < sim.baseAt(cap, 1));
    // The outermost column, on the steep end of the arc, holds less than
    // the middle; the snow's surface still comes down toward the corner.
    try testing.expect(cap.h[0] < cap.h[mid]);
    const e0 = sim.baseAt(cap, 0) + cap.h[0];
    const em = sim.baseAt(cap, mid) + cap.h[mid];
    try testing.expect(e0 < em);
    for (cap.h[0..cap.n]) |v| try testing.expect(v >= 0 and std.math.isFinite(v));
}

/// Frames at 120 Hz, with the window's x as the watcher last reported it:
/// on its own ~16.7 ms tick, out of step with the frames, as drags arrive.
fn drive(sim: *Sim, seconds: f32, w0: WindowRect, path: *const fn (t: f32) f32) void {
    var w = w0;
    var t: f32 = 0;
    var tick: f32 = 0;
    while (t < seconds) : (t += 1.0 / 120.0) {
        if (t >= tick) {
            w.x = w0.x + path(t);
            tick += 0.0167;
        }
        _ = sim.frame(.{ .dt = 1.0 / 120.0, .windows = &.{w} });
    }
}

/// A hand drag: up to 550 px/s over its first 0.15 s, then steady.
fn dragPath(t: f32) f32 {
    const ramp: f32 = 0.15;
    const v: f32 = 550.0;
    return if (t < ramp) 0.5 * v / ramp * t * t else v * (t - ramp * 0.5);
}

fn shakePath(t: f32) f32 {
    return 70.0 * @sin(std.math.tau * 5.0 * t);
}

fn gentleShakePath(t: f32) f32 {
    return 50.0 * @sin(std.math.tau * 3.0 * t);
}

test "a steady drag, however its positions arrive, keeps its snow" {
    const sim = try testSim(.{ .rate = 10, .wind = 0 });
    defer sim.deinit();
    run(sim, 25, 1.0 / 60.0, &.{win_a});
    const before = capOf(sim, 0xa).?.mass(sim.cell);
    drive(sim, 1.0, win_a, &dragPath);
    try testing.expect(capOf(sim, 0xa).?.mass(sim.cell) > before * 0.85);
}

test "shaking a window throws its snow off as clumps" {
    const sim = try testSim(.{ .rate = 10, .wind = 0 });
    defer sim.deinit();
    run(sim, 25, 1.0 / 60.0, &.{win_a});
    const before = capOf(sim, 0xa).?.mass(sim.cell);
    sim.drift_n = 0;
    drive(sim, 1.0, win_a, &shakePath);
    try testing.expect(capOf(sim, 0xa).?.mass(sim.cell) < before * 0.3);
    var clumps: usize = 0;
    for (sim.drift[0..sim.drift_n]) |f| clumps += @intFromBool(f.clump);
    try testing.expect(clumps > 5);
}

test "a gentler shake still throws most of it off" {
    const sim = try testSim(.{ .rate = 10, .wind = 0 });
    defer sim.deinit();
    run(sim, 25, 1.0 / 60.0, &.{win_a});
    const before = capOf(sim, 0xa).?.mass(sim.cell);
    drive(sim, 1.5, win_a, &gentleShakePath);
    try testing.expect(capOf(sim, 0xa).?.mass(sim.cell) < before * 0.5);
}
