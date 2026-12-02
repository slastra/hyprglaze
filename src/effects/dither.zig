const std = @import("std");
const shader_mod = @import("../core/shader.zig");
const config_mod = @import("../core/config.zig");
const effects = @import("../effects.zig");
const spectral = @import("spectral.zig");
const geometry = @import("geometry.zig");

const Uniforms = @import("uniforms.zig").Uniforms;
const WindowRect = shader_mod.ShaderProgram.WindowRect;

const c = @import("c");

const log = std.log.scoped(.dither);

const max_windows = 32;

// A halo of dither dots round the focused window. The halo is a tone that
// is full at the window's frame and falls away with distance, printed in
// one bit the way a raster printer or an old screen would: ordered
// dithering against an 8x8 Bayer matrix, a dot wherever the tone is over
// the cell's threshold. Close in the dots are a solid grid, then a grid
// with holes, a checkerboard, and at the fringe a few lone dots.
//
// The lattice belongs to the window. It is stretched by a hair so a whole
// number of cells spans the window each way, which puts the first ring of
// dots flush against all four sides at once, whatever the window's size.
// That number is always odd, and a cell's threshold is taken by counting
// in from the nearer edge, so the pattern is the same at all four corners
// and mirrors itself about the middle column and the middle row. Its tone
// comes from how far out it is.
//
// The dots are things, not pixels. Each is bound to one cell and is drawn
// toward it as a weight on a critically damped spring, following a leader
// that itself eases toward the cell, so a dot starts gently, flies, and
// settles without overshooting. Both are stepped exactly (the closed form
// of the spring over the frame), so uneven frames cannot pump them. What
// is stepped is how far the dot is from its cell, not where it is on the
// screen: a window that moves or animates while dots are on their way to
// it carries them with it, and they arrive as it does.
//
// When the cells that should be lit change, the dots are dealt out again
// by one rule:
//
//   - a dot whose cell is still lit keeps it;
//   - the dots left without a cell and the cells left without a dot are
//     each put in order round their own middle (by direction, then by
//     how far out) and paired off rank for rank. If there are more cells
//     than dots a dot splits, the copies leaving from the same spot; if
//     there are more dots than cells several land on one cell and all
//     but one are dropped there, where nobody can see;
//   - with no dots to send, the new cells' dots grow where they stand,
//     and with no cells to go to, the spare dots shrink away.
//
// Focus moving to another window is the whole rule at once: a new
// lattice, so no cell is kept, and every dot flies. They leave in a wave,
// the side nearest the new window first, fan out a little on the way and
// knit the new halo. A window being resized is the same rule in small:
// each side's dots stay with that side, the lattice gains or loses a pair
// of columns in the middle, where new dots grow or spare ones shrink, and
// the dots between close up by a fraction of a cell. A window being moved
// is nothing at all: the lattice rides with it.
//
// Until a dot leaves it stays with the window it was on, so a window
// sliding off with its workspace takes its waiting dots along.
//
// A dot is drawn whole or not at all: one that a window's edge would cut
// in two (any window's, not only the focused one's) shrinks to nothing,
// so no slivers of dots line the gaps of a tiled desktop. Under a window
// the dots are all there, for whatever of them shows through it.
//
// In music the dots swell toward filling their cells, each ring out from
// the window with its own band: the bass against the frame, the top at
// the fringe. The cursor does the same to the dots it passes over.
//
// The dots are drawn as instanced squares into a layer that
// shaders/dither.frag lays over the background. Lengths are px, up from
// the bottom of the screen.

/// Lit cells, and so dots, at most.
pub const max_cells = 48_000;
/// Windows remembered: the focused one and those dots are still leaving.
const n_frames = 8;
/// Classes of spring stiffness, so a frame works out a few exponentials
/// rather than one a dot.
const n_paces = 16;
/// Never longer than this between a dot being told to go and its going,
/// which is what keeps `n_frames` enough: focus cannot change that many
/// times in so short a while.
const max_wait: f32 = 0.6;
/// Seconds a dot takes to grow or to shrink away.
const grow_secs: f32 = 0.28;
/// How steeply the tone falls away from the frame.
const tone_gamma: f32 = 1.7;

/// The 8x8 Bayer matrix: every number from 0 to 63 once, laid out so any
/// run of them from 0 up is as evenly spread as it can be.
pub fn bayer(x: i32, y: i32) u8 {
    const xs: u32 = @intCast(@mod(x, 8));
    const ys: u32 = @intCast(@mod(y, 8));
    var v: u32 = 0;
    inline for (0..3) |b| {
        const xb = (xs >> b) & 1;
        const yb = (ys >> b) & 1;
        v |= (((xb ^ yb) << 1) | yb) << (2 * (2 - b));
    }
    return @intCast(v);
}

/// A window's lattice: so many cells across it and up it, the same pitch
/// carried on outside.
pub const Lattice = struct {
    /// The window's left edge and top edge.
    x: f32 = 0,
    top: f32 = 0,
    w: f32 = 1,
    h: f32 = 1,
    /// Cells across the window and down it.
    nx: i32 = 1,
    ny: i32 = 1,
    /// A dot's side, for setting it on whole pixels.
    side: f32 = 0,
    /// The pitch the lattice would have if it were not stretched to fit.
    pitch: f32 = 8,

    /// How many cells of about `pitch` span `len`: the nearest odd
    /// number, so there is a middle one.
    pub fn count(len: f32, pitch: f32) i32 {
        return 2 * @max(0, @as(i32, @intFromFloat(@round(0.5 * (len / pitch - 1.0))))) + 1;
    }

    /// Cell `i` of `n` counted in from whichever edge is nearer, for its
    /// threshold: 0 just inside either edge, negative outside.
    pub fn fold(n: i32, i: i32) i32 {
        return if (i <= @divFloor(n - 1, 2)) i else n - 1 - i;
    }

    /// What cell `i` of `n` is called once there are `to` of them: the
    /// cells past the middle keep their place from the far edge.
    pub fn renumber(n: i32, to: i32, i: i32) i32 {
        return if (i <= @divFloor(n - 1, 2)) i else i + to - n;
    }

    pub fn place(self: *Lattice, win: WindowRect) void {
        self.x = @round(win.x);
        self.top = @round(win.y + win.h);
        self.w = @max(1.0, @round(win.w));
        self.h = @max(1.0, @round(win.h));
    }

    /// The middle of the dot in cell (ix, iy): column 0 is the first
    /// inside the window's left edge, row 0 the first under its top. Set
    /// so the dot's edges fall on whole pixels.
    pub fn at(self: *const Lattice, ix: i32, iy: i32) [2]f32 {
        const px = self.w / @as(f32, @floatFromInt(self.nx));
        const py = self.h / @as(f32, @floatFromInt(self.ny));
        const cx = self.x + (@as(f32, @floatFromInt(ix)) + 0.5) * px;
        const cy = self.top - (@as(f32, @floatFromInt(iy)) + 0.5) * py;
        const half = 0.5 * self.side;
        return .{ @floor(cx - half + 0.5) + half, @floor(cy - half + 0.5) + half };
    }

    /// Where cell (ix, iy) would be at the unstretched pitch, counted
    /// out from whichever edge of the window it is nearer: the place
    /// that moves exactly as that edge does.
    pub fn rigid(self: *const Lattice, ix: i32, iy: i32) [2]f32 {
        const kx = @as(f32, @floatFromInt(fold(self.nx, ix))) + 0.5;
        const ky = @as(f32, @floatFromInt(fold(self.ny, iy))) + 0.5;
        return .{
            if (ix <= @divFloor(self.nx - 1, 2)) self.x + kx * self.pitch else self.x + self.w - kx * self.pitch,
            if (iy <= @divFloor(self.ny - 1, 2)) self.top - ky * self.pitch else self.top - self.h + ky * self.pitch,
        };
    }

    /// How far the stretch to fit has put cell (ix, iy) from `rigid`.
    pub fn give(self: *const Lattice, ix: i32, iy: i32) [2]f32 {
        const a = self.at(ix, iy);
        const b = self.rigid(ix, iy);
        return .{ a[0] - b[0], a[1] - b[1] };
    }
};

const Frame = struct {
    address: u64 = 0,
    lat: Lattice = .{},
};

const Cell = struct { ix: i16, iy: i16 };

const Dot = struct {
    /// Where it is on the screen: its cell's place and `off`.
    pos: [2]f32,
    /// How far it is from its cell, and how fast that is changing.
    off: [2]f32 = .{ 0, 0 },
    vel: [2]f32 = .{ 0, 0 },
    /// What the dot follows, which itself eases onto the cell: how far
    /// that is from the cell.
    lead: [2]f32 = .{ 0, 0 },
    /// The cell it is bound to, and the window that cell belongs to.
    frame: u8,
    cell: Cell,
    /// Where it has been told to go next, once `wait` runs out.
    next: Cell = .{ .ix = 0, .iy = 0 },
    next_frame: u8 = 0,
    pending: bool = false,
    wait: f32 = 0,
    /// Velocity it sets off with, across its way: the fanning out.
    kick: [2]f32 = .{ 0, 0 },
    /// On its cell and at rest.
    landed: bool,
    pace: u8 = 0,
    /// 0 to 1: grown in, or shrinking away when `fading`.
    scale: f32 = 1,
    fading: bool = false,
    /// Seconds before a new dot starts to grow or a spare one to shrink.
    hold: f32 = 0,
    /// Its tone, 1 at the frame and 0 at the fringe: the color it takes
    /// and the band it listens to.
    shade: f32,
    gone: bool = false,
};

/// What the GPU is given for a dot.
pub const Instance = extern struct {
    x: f32,
    y: f32,
    scale: f32,
    shade: f32,
};

const State = enum(u8) { off = 0, lit = 1, claimed = 2, landed = 3 };

/// The dots and the windows they belong to. No GL.
pub const Field = struct {
    allocator: std.mem.Allocator,
    rng: std.Random.DefaultPrng,

    /// Nominal pitch of the lattice and a dot's side, whole px.
    pitch: f32,
    side: f32,
    /// How many cells out the halo reaches.
    reach: i32,
    /// Tone by how many cells out a cell is each way, (reach + 1) square.
    tone: []f32,
    /// How fast the dots fly: 1 is about a second across the screen.
    speed: f32,

    dots: []Dot,
    n: usize = 0,

    frames: [n_frames]Frame = @splat(.{}),
    cur: u8 = 0,
    /// A window is focused and on the strip.
    has_target: bool = false,

    /// The current lattice's cells, `reach` beyond the window all round:
    /// what is lit, and what already has its dot.
    grid: []State = &.{},
    gw: i32 = 0,
    gh: i32 = 0,
    lit: []Cell,
    n_lit: usize = 0,

    // Scratch for dealing the dots out.
    spare: []u32,
    free: []Cell,
    keys_a: []u64,
    keys_b: []u64,

    /// Something is still moving, growing or waiting.
    active: bool = false,

    pub fn init(allocator: std.mem.Allocator, pitch: f32, side: f32, reach_px: f32, speed: f32, seed: u64) !Field {
        const reach: i32 = @intFromFloat(std.math.clamp(@ceil(reach_px / pitch), 2.0, 96.0));
        const n_tone: usize = @intCast(reach + 1);
        const tone = try allocator.alloc(f32, n_tone * n_tone);
        errdefer allocator.free(tone);
        const span = @as(f32, @floatFromInt(reach));
        for (0..n_tone) |gy| for (0..n_tone) |gx| {
            // From the window's frame to the cell's middle, less the half
            // cell that puts the first ring at no distance at all.
            const dx = if (gx > 0) @as(f32, @floatFromInt(gx)) - 0.5 else 0.0;
            const dy = if (gy > 0) @as(f32, @floatFromInt(gy)) - 0.5 else 0.0;
            const d = @max(0.0, @sqrt(dx * dx + dy * dy) - 0.5) / span;
            tone[gy * n_tone + gx] = if (gx == 0 and gy == 0 or d >= 1.0) 0.0 else std.math.pow(f32, 1.0 - d, tone_gamma);
        };

        const dots = try allocator.alloc(Dot, max_cells);
        errdefer allocator.free(dots);
        const lit = try allocator.alloc(Cell, max_cells);
        errdefer allocator.free(lit);
        const spare = try allocator.alloc(u32, max_cells);
        errdefer allocator.free(spare);
        const free = try allocator.alloc(Cell, max_cells);
        errdefer allocator.free(free);
        const keys_a = try allocator.alloc(u64, max_cells);
        errdefer allocator.free(keys_a);
        const keys_b = try allocator.alloc(u64, max_cells);
        return .{
            .allocator = allocator,
            .rng = std.Random.DefaultPrng.init(seed),
            .pitch = pitch,
            .side = side,
            .reach = reach,
            .tone = tone,
            .speed = speed,
            .dots = dots,
            .lit = lit,
            .spare = spare,
            .free = free,
            .keys_a = keys_a,
            .keys_b = keys_b,
        };
    }

    pub fn deinit(self: *Field) void {
        self.allocator.free(self.tone);
        self.allocator.free(self.dots);
        self.allocator.free(self.lit);
        self.allocator.free(self.spare);
        self.allocator.free(self.free);
        self.allocator.free(self.keys_a);
        self.allocator.free(self.keys_b);
        if (self.grid.len > 0) self.allocator.free(self.grid);
    }

    /// The tone of cell (ix, iy) of a lattice: nothing under the window.
    fn toneAt(self: *const Field, lat: *const Lattice, ix: i32, iy: i32) f32 {
        const gx: i32 = if (ix < 0) -ix else if (ix >= lat.nx) ix - lat.nx + 1 else 0;
        const gy: i32 = if (iy < 0) -iy else if (iy >= lat.ny) iy - lat.ny + 1 else 0;
        if (gx > self.reach or gy > self.reach) return 0;
        const n: usize = @intCast(self.reach + 1);
        return self.tone[@as(usize, @intCast(gy)) * n + @as(usize, @intCast(gx))];
    }

    fn gridIndex(self: *const Field, cell: Cell) ?usize {
        const gx = @as(i32, cell.ix) + self.reach;
        const gy = @as(i32, cell.iy) + self.reach;
        if (gx < 0 or gy < 0 or gx >= self.gw or gy >= self.gh) return null;
        return @intCast(gy * self.gw + gx);
    }

    /// Work out which cells of the current lattice are lit.
    fn light(self: *Field) !void {
        const lat = &self.frames[self.cur].lat;
        self.gw = lat.nx + 2 * self.reach;
        self.gh = lat.ny + 2 * self.reach;
        const need: usize = @intCast(self.gw * self.gh);
        if (self.grid.len < need) {
            if (self.grid.len > 0) self.allocator.free(self.grid);
            self.grid = &.{};
            self.grid = try self.allocator.alloc(State, need + need / 4);
        }
        @memset(self.grid[0..need], .off);
        self.n_lit = 0;
        var iy: i32 = -self.reach;
        while (iy < lat.ny + self.reach) : (iy += 1) {
            const inside_rows = iy >= 0 and iy < lat.ny;
            var ix: i32 = -self.reach;
            while (ix < lat.nx + self.reach) : (ix += 1) {
                // Under the window: skip across it.
                if (inside_rows and ix == 0) ix = lat.nx;
                const t = self.toneAt(lat, ix, iy);
                const level = bayer(Lattice.fold(lat.nx, ix), Lattice.fold(lat.ny, iy));
                if (t * 64.0 <= @as(f32, @floatFromInt(level)) + 0.5) continue;
                if (self.n_lit == max_cells) return;
                const cell = Cell{ .ix = @intCast(ix), .iy = @intCast(iy) };
                self.grid[self.gridIndex(cell).?] = .lit;
                self.lit[self.n_lit] = cell;
                self.n_lit += 1;
            }
        }
    }

    /// Deal the dots out over the cells that are lit now.
    fn deal(self: *Field) void {
        if (self.has_target) {
            self.light() catch {
                log.err("out of memory for the lattice", .{});
                return;
            };
        } else {
            self.n_lit = 0;
            self.gw = 0;
            self.gh = 0;
        }
        const r = self.rng.random();
        const lat = &self.frames[self.cur].lat;

        // A dot whose cell is still lit keeps it.
        var n_spare: usize = 0;
        for (self.dots[0..self.n], 0..) |*d, i| {
            if (d.gone or d.fading) continue;
            const frame = if (d.pending) d.next_frame else d.frame;
            const cell = if (d.pending) d.next else d.cell;
            const at_rest = d.landed and !d.pending;
            if (frame == self.cur) if (self.gridIndex(cell)) |g| switch (self.grid[g]) {
                .lit => {
                    self.grid[g] = if (at_rest) .landed else .claimed;
                    continue;
                },
                .claimed, .landed => if (at_rest) {
                    // A second dot lying on the same cell.
                    d.gone = true;
                    continue;
                },
                .off => {},
            };
            self.spare[n_spare] = @intCast(i);
            n_spare += 1;
        }
        var n_free: usize = 0;
        for (self.lit[0..self.n_lit]) |cell| {
            if (self.grid[self.gridIndex(cell).?] != .lit) continue;
            self.free[n_free] = cell;
            n_free += 1;
        }
        if (n_spare == 0 and n_free == 0) return;
        self.active = true;

        if (n_free == 0) {
            // Nowhere to go: the spare dots shrink away where they are.
            for (self.spare[0..n_spare]) |i| {
                const d = &self.dots[i];
                d.fading = true;
                d.pending = false;
                d.hold = 0.2 * r.float(f32);
            }
            return;
        }
        if (n_spare == 0) {
            // Nothing to send: the dots grow where they stand. A whole
            // halo blooms outward, the ring against the frame first; a
            // few new cells in a halo that is already there just fill in.
            const bloom = self.n == 0;
            for (self.free[0..n_free]) |cell| {
                if (self.n == self.dots.len) break;
                const p = lat.at(cell.ix, cell.iy);
                const shade = self.toneAt(lat, cell.ix, cell.iy);
                self.dots[self.n] = .{
                    .pos = p,
                    .frame = self.cur,
                    .cell = cell,
                    .landed = true,
                    .scale = 0,
                    .hold = if (bloom) (1.0 - shade) * 0.45 + 0.08 * r.float(f32) else 0,
                    .shade = shade,
                };
                self.n += 1;
                self.grid[self.gridIndex(cell).?] = .landed;
            }
            return;
        }

        // Each lot in order round its own middle.
        var mid_a: [2]f32 = .{ 0, 0 };
        var lo_a: [2]f32 = .{ std.math.floatMax(f32), std.math.floatMax(f32) };
        var hi_a: [2]f32 = .{ -std.math.floatMax(f32), -std.math.floatMax(f32) };
        for (self.spare[0..n_spare]) |i| {
            const p = self.dots[i].pos;
            inline for (0..2) |k| {
                mid_a[k] += p[k];
                lo_a[k] = @min(lo_a[k], p[k]);
                hi_a[k] = @max(hi_a[k], p[k]);
            }
        }
        var mid_b: [2]f32 = .{ 0, 0 };
        var lo_b = lo_a;
        var hi_b = hi_a;
        lo_b = .{ std.math.floatMax(f32), std.math.floatMax(f32) };
        hi_b = .{ -std.math.floatMax(f32), -std.math.floatMax(f32) };
        for (self.free[0..n_free]) |cell| {
            const p = lat.at(cell.ix, cell.iy);
            inline for (0..2) |k| {
                mid_b[k] += p[k];
                lo_b[k] = @min(lo_b[k], p[k]);
                hi_b[k] = @max(hi_b[k], p[k]);
            }
        }
        inline for (0..2) |k| {
            mid_a[k] /= @floatFromInt(n_spare);
            mid_b[k] /= @floatFromInt(n_free);
        }
        const ext_a = [2]f32{ @max(1.0, 0.5 * (hi_a[0] - lo_a[0])), @max(1.0, 0.5 * (hi_a[1] - lo_a[1])) };
        const ext_b = [2]f32{ @max(1.0, 0.5 * (hi_b[0] - lo_b[0])), @max(1.0, 0.5 * (hi_b[1] - lo_b[1])) };
        for (self.spare[0..n_spare], 0..) |i, k| {
            self.keys_a[k] = orderKey(self.dots[i].pos, mid_a, ext_a, k);
        }
        for (self.free[0..n_free], 0..) |cell, k| {
            self.keys_b[k] = orderKey(lat.at(cell.ix, cell.iy), mid_b, ext_b, k);
        }
        std.sort.pdq(u64, self.keys_a[0..n_spare], {}, std.sort.asc(u64));
        std.sort.pdq(u64, self.keys_b[0..n_free], {}, std.sort.asc(u64));

        // Which way the lot is going, for the order they leave in and the
        // side each fans out to.
        var way = [2]f32{ mid_b[0] - mid_a[0], mid_b[1] - mid_a[1] };
        const way_len = @sqrt(way[0] * way[0] + way[1] * way[1]);
        way = if (way_len > 1.0) .{ way[0] / way_len, way[1] / way_len } else .{ 1, 0 };
        const along_ext = @abs(way[0]) * ext_a[0] + @abs(way[1]) * ext_a[1];
        const across_ext = @abs(way[1]) * ext_a[0] + @abs(way[0]) * ext_a[1];

        const m = @max(n_spare, n_free);
        var last: usize = std.math.maxInt(usize);
        for (0..m) |k| {
            const a = k * n_spare / m;
            const b = k * n_free / m;
            var i: usize = self.spare[@intCast(self.keys_a[a] & 0xffff_ffff)];
            if (a == last) {
                // More cells than dots: this dot splits.
                if (self.n == self.dots.len) continue;
                self.dots[self.n] = self.dots[i];
                i = self.n;
                self.n += 1;
            }
            last = a;
            const cell = self.free[@intCast(self.keys_b[b] & 0xffff_ffff)];
            const d = &self.dots[i];
            const to = lat.at(cell.ix, cell.iy);
            const go = [2]f32{ to[0] - d.pos[0], to[1] - d.pos[1] };
            const far = @sqrt(go[0] * go[0] + go[1] * go[1]);
            // A hop of a few cells is made at once and straight.
            const journey = smoothstep(5.0 * self.pitch, 60.0 * self.pitch, far);
            const rel = [2]f32{ d.pos[0] - mid_a[0], d.pos[1] - mid_a[1] };
            const along = (rel[0] * way[0] + rel[1] * way[1]) / along_ext;
            const across = (rel[1] * way[0] - rel[0] * way[1]) / across_ext;

            const flying = !d.landed and !d.pending;
            if (!d.pending) {
                d.pace = r.uintLessThan(u8, n_paces);
                d.wait = if (flying) 0 else @min(max_wait, journey * (0.16 * (1.0 - along) + 0.12 * r.float(f32)) / self.speed);
                const omega = paceOmega(d.pace, self.speed);
                const bow = journey * far * omega * std.math.e * (0.10 * across + 0.05 * (r.float(f32) - 0.5));
                d.kick = if (flying or far < 1.0) .{ 0, 0 } else .{ -go[1] / far * bow, go[0] / far * bow };
            }
            d.pending = true;
            d.next = cell;
            d.next_frame = self.cur;
            self.grid[self.gridIndex(cell).?] = .claimed;
        }
    }

    /// Advance by `dt`. `windows` is the strip; `focused` the address of
    /// the focused window, wherever it is.
    pub fn step(self: *Field, dt_in: f32, windows: []const WindowRect, focused: u64) void {
        const dt = std.math.clamp(dt_in, 0.0, 0.05);

        // Every remembered window that is still about, where it is now.
        var target: ?WindowRect = null;
        for (windows) |win| {
            if (win.address == 0 or win.w < 1.0 or win.h < 1.0) continue;
            if (win.address == focused) target = win;
            for (&self.frames, 0..) |*f, i| {
                if (f.address != win.address) continue;
                if (i == self.cur and self.has_target) continue;
                f.lat.place(win);
            }
        }

        if (target) |win| {
            const f = &self.frames[self.cur];
            if (!self.has_target or f.address != win.address) {
                self.cur = (self.cur + 1) % n_frames;
                const nf = &self.frames[self.cur];
                nf.* = .{ .address = win.address, .lat = .{ .side = self.side, .pitch = self.pitch } };
                nf.lat.place(win);
                nf.lat.nx = Lattice.count(nf.lat.w, self.pitch);
                nf.lat.ny = Lattice.count(nf.lat.h, self.pitch);
                self.has_target = true;
                self.deal();
            } else {
                const before = f.lat;
                f.lat.place(win);
                f.lat.nx = Lattice.count(f.lat.w, self.pitch);
                f.lat.ny = Lattice.count(f.lat.h, self.pitch);
                const ticked = f.lat.nx != before.nx or f.lat.ny != before.ny;
                if (before.w != f.lat.w or before.h != f.lat.h) {
                    // Resized. Each dot rides with the edge of the
                    // window it is nearer, exactly; what the spring is
                    // given is only the little its cell has moved from
                    // there, as the lattice is stretched to fit and, when
                    // it gains or loses columns or rows in its middle,
                    // let go again. That is never more than a cell, so
                    // however fast the window is resized no dot is left
                    // behind.
                    for (self.dots[0..self.n]) |*d| {
                        if (ticked and d.pending and d.next_frame == self.cur) d.next = renumbered(d.next, &before, &f.lat);
                        if (d.frame != self.cur) continue;
                        const was = before.give(d.cell.ix, d.cell.iy);
                        const half = [2]bool{ d.cell.ix <= @divFloor(before.nx - 1, 2), d.cell.iy <= @divFloor(before.ny - 1, 2) };
                        if (ticked) d.cell = renumbered(d.cell, &before, &f.lat);
                        const now = f.lat.give(d.cell.ix, d.cell.iy);
                        // A cell of the middle that has changed halves
                        // has no edge it kept to.
                        const kept = [2]bool{
                            half[0] == (d.cell.ix <= @divFloor(f.lat.nx - 1, 2)),
                            half[1] == (d.cell.iy <= @divFloor(f.lat.ny - 1, 2)),
                        };
                        const shift = [2]f32{
                            if (kept[0]) was[0] - now[0] else 0,
                            if (kept[1]) was[1] - now[1] else 0,
                        };
                        if (!d.landed) {
                            inline for (0..2) |k| {
                                d.off[k] += shift[k];
                                d.lead[k] += shift[k];
                            }
                        } else if (@abs(shift[0]) > 0.05 or @abs(shift[1]) > 0.05) {
                            d.landed = false;
                            d.off = shift;
                            d.lead = shift;
                            d.vel = .{ 0, 0 };
                            // Its cell is spoken for but no longer has
                            // a dot lying on it (a deal works this out
                            // afresh).
                            if (!ticked) if (self.gridIndex(d.cell)) |g| {
                                self.grid[g] = .claimed;
                            };
                        }
                    }
                    if (ticked) self.deal();
                    self.active = true;
                } else if (!std.meta.eql(before, f.lat)) {
                    self.active = true;
                }
            }
        } else if (self.has_target) {
            self.has_target = false;
            self.deal();
        }

        if (!self.active) return;

        var ease: [n_paces][2]f32 = undefined;
        for (&ease, 0..) |*e, p| {
            const omega = paceOmega(@intCast(p), self.speed);
            e.* = .{ @exp(-omega * dt), 1.0 - @exp(-1.3 * omega * dt) };
        }

        var busy = false;
        var i: usize = 0;
        while (i < self.n) {
            const d = &self.dots[i];
            if (!d.gone) self.stepDot(d, dt, &ease);
            if (d.gone) {
                self.n -= 1;
                self.dots[i] = self.dots[self.n];
                continue;
            }
            if (!d.landed or d.pending or d.fading or d.scale < 1.0) busy = true;
            i += 1;
        }
        self.active = busy;
    }

    fn stepDot(self: *Field, d: *Dot, dt: f32, ease: *const [n_paces][2]f32) void {
        var lat = &self.frames[d.frame].lat;
        var to = lat.at(d.cell.ix, d.cell.iy);
        if (d.pending) {
            d.wait -= dt;
            if (d.wait <= 0) {
                // Off: from where it is now, toward the new cell.
                const here = if (d.landed) to else [2]f32{ to[0] + d.off[0], to[1] + d.off[1] };
                d.pending = false;
                d.frame = d.next_frame;
                d.cell = d.next;
                lat = &self.frames[d.frame].lat;
                to = lat.at(d.cell.ix, d.cell.iy);
                d.off = .{ here[0] - to[0], here[1] - to[1] };
                d.lead = d.off;
                d.vel[0] += d.kick[0];
                d.vel[1] += d.kick[1];
                d.landed = false;
            }
        }

        if (d.landed) {
            d.pos = to;
        } else {
            const e = ease[d.pace];
            const omega = paceOmega(d.pace, self.speed);
            inline for (0..2) |k| {
                d.lead[k] -= d.lead[k] * e[1];
                // The spring toward the leader, over the whole frame at
                // once.
                const x = d.off[k] - d.lead[k];
                const pull = d.vel[k] + omega * x;
                d.off[k] = d.lead[k] + (x + pull * dt) * e[0];
                d.vel[k] = (d.vel[k] - omega * pull * dt) * e[0];
                d.pos[k] = to[k] + d.off[k];
            }
            d.shade += (self.toneAt(lat, d.cell.ix, d.cell.iy) - d.shade) * e[1];
            if (d.off[0] * d.off[0] + d.off[1] * d.off[1] < 0.16 and
                d.lead[0] * d.lead[0] + d.lead[1] * d.lead[1] < 0.16 and
                d.vel[0] * d.vel[0] + d.vel[1] * d.vel[1] < 100.0)
            {
                d.landed = true;
                d.pos = to;
                d.off = .{ 0, 0 };
                d.lead = .{ 0, 0 };
                d.vel = .{ 0, 0 };
                d.shade = self.toneAt(lat, d.cell.ix, d.cell.iy);
                if (d.frame == self.cur and self.has_target and !d.fading) if (self.gridIndex(d.cell)) |g| {
                    // Landing where a dot already lies, it is one too
                    // many.
                    if (self.grid[g] == .landed) d.gone = true else self.grid[g] = .landed;
                };
            }
        }

        if (d.hold > 0) {
            d.hold -= dt;
        } else if (d.fading) {
            d.scale -= dt / grow_secs;
            if (d.scale <= 0) d.gone = true;
        } else if (d.scale < 1.0) {
            d.scale = @min(1.0, d.scale + dt / grow_secs);
        }
    }

    /// Fill `out` with the dots as they stand. Returns how many.
    pub fn instances(self: *const Field, out: []Instance) usize {
        var n: usize = 0;
        for (self.dots[0..self.n]) |d| {
            if (n == out.len) break;
            if (d.gone or d.scale <= 0) continue;
            // Eased, so a dot neither pops in nor snaps out.
            const s = d.scale * d.scale * (3.0 - 2.0 * d.scale);
            out[n] = .{ .x = d.pos[0], .y = d.pos[1], .scale = s, .shade = d.shade };
            n += 1;
        }
        return n;
    }
};

fn renumbered(cell: Cell, from: *const Lattice, to: *const Lattice) Cell {
    return .{
        .ix = @intCast(Lattice.renumber(from.nx, to.nx, cell.ix)),
        .iy = @intCast(Lattice.renumber(from.ny, to.ny, cell.iy)),
    };
}

/// How stiff a dot's spring is: the classes spread over a range, so a
/// flight of dots strings out.
fn paceOmega(pace: u8, speed: f32) f32 {
    return speed * (6.5 + 5.5 * @as(f32, @floatFromInt(pace)) / @as(f32, n_paces - 1));
}

fn smoothstep(a: f32, b: f32, x: f32) f32 {
    const t = std.math.clamp((x - a) / (b - a), 0.0, 1.0);
    return t * t * (3.0 - 2.0 * t);
}

/// Where `p` comes in the order round `mid`: by direction first, in 96
/// sectors, then by how far out, with `index` carried in the low half.
/// Directions and distances are taken in a frame that makes the lot
/// square, so a wide window's corners fall where a tall one's do.
fn orderKey(p: [2]f32, mid: [2]f32, ext: [2]f32, index: usize) u64 {
    const dx = (p[0] - mid[0]) / ext[0];
    const dy = (p[1] - mid[1]) / ext[1];
    const turn = std.math.atan2(dy, dx) / (2.0 * std.math.pi) + 0.5;
    const sector: u64 = @intFromFloat(std.math.clamp(turn * 96.0, 0.0, 95.0));
    const out: u64 = @intFromFloat(std.math.clamp(@max(@abs(dx), @abs(dy)) * 2048.0, 0.0, 4095.0));
    return (sector << 44) | (out << 32) | @as(u64, @intCast(index));
}

const dot_vert: [*:0]const u8 =
    \\#version 300 es
    \\layout(location = 0) in vec2 aCorner;
    \\layout(location = 1) in vec4 aDot;     // middle px, scale, shade
    \\uniform vec2 uRes;
    \\uniform vec2 uSize;                    // a dot's side px, the pitch px
    \\uniform float uBands[6];               // bass to top, 0 in silence
    \\uniform vec3 uCursor;                  // where px, how far it reaches px
    \\uniform vec4 uWins[32];                // every window: corner px, size px
    \\uniform int uWinCount;
    \\out vec2 vP;
    \\flat out float vHalf;
    \\flat out float vShade;
    \\void main() {
    \\    // The ring against the frame hears the bass, the fringe the top.
    \\    float f = clamp(1.0 - aDot.w, 0.0, 1.0) * 5.0;
    \\    int i = min(int(f), 4);
    \\    float heard = mix(uBands[i], uBands[i + 1], f - float(i));
    \\    vec2 away = (aDot.xy - uCursor.xy) / max(uCursor.z, 1.0);
    \\    float near = exp(-dot(away, away));
    \\    float swell = clamp(max(heard, near), 0.0, 1.0);
    \\    // Whole or not at all: nothing where a window's edge would cut
    \\    // the dot in two.
    \\    float whole = 1.0;
    \\    float h = 0.5 * uSize.x;
    \\    for (int k = 0; k < uWinCount; k++) {
    \\        vec2 q = abs(aDot.xy - uWins[k].xy - 0.5 * uWins[k].zw) - 0.5 * uWins[k].zw;
    \\        float d = length(max(q, 0.0)) + min(max(q.x, q.y), 0.0);
    \\        whole = min(whole, clamp((abs(d) - h + 1.5) / 1.5, 0.0, 1.0));
    \\    }
    \\    vHalf = 0.5 * mix(uSize.x, uSize.y, swell) * aDot.z * whole;
    \\    vShade = aDot.w;
    \\    vP = aCorner * (vHalf + 1.0);
    \\    gl_Position = vec4((aDot.xy + vP) / uRes * 2.0 - 1.0, 0.0, 1.0);
    \\}
;

// A flat square with a pixel of antialiasing, its corners rounded by
// uRound of the way to a disc.
const dot_frag: [*:0]const u8 =
    \\#version 300 es
    \\precision highp float;
    \\in vec2 vP;
    \\flat in float vHalf;
    \\flat in float vShade;
    \\uniform vec3 uNear;
    \\uniform vec3 uFar;
    \\uniform float uRound;
    \\out vec4 fragColor;
    \\void main() {
    \\    float r = uRound * vHalf;
    \\    vec2 q = abs(vP) - (vHalf - r);
    \\    float d = length(max(q, 0.0)) + min(max(q.x, q.y), 0.0) - r;
    \\    float a = clamp(0.5 - d, 0.0, 1.0);
    \\    fragColor = vec4(mix(uFar, uNear, vShade) * a, a);
    \\}
;

pub const Context = struct {
    allocator: std.mem.Allocator,
    music: spectral.Analyzer,
    field: Field,

    width: f32,
    height: f32,
    pitch: f32,
    side: f32,
    round: f32,
    /// Palette slots of the color against the frame and at the fringe
    /// (-1 = the foreground).
    from: i32,
    to: i32,
    near: [3]f32 = .{ 0.73, 0.62, 0.74 },
    far: [3]f32 = .{ 0.43, 0.58, 0.70 },

    /// What the dots hear, bass to top, and what they heard when the
    /// layer was last drawn.
    heard: [6]f32 = @splat(0),
    drawn_heard: [6]f32 = @splat(0),
    cursor: [2]f32 = .{ -1e5, -1e5 },
    drawn_cursor: [2]f32 = .{ -1e5, -1e5 },
    /// Every window on the strip, and those the layer was drawn with.
    wins: [max_windows][4]f32 = @splat(.{ 0, 0, 0, 0 }),
    win_n: usize = 0,
    drawn_wins: [max_windows][4]f32 = @splat(.{ 0, 0, 0, 0 }),
    drawn_win_n: usize = 0,
    drawn_ink: [6]f32 = @splat(-1),

    inst: []Instance,
    inst_n: usize = 0,
    inst_dirty: bool = true,
    /// The layer needs drawing again.
    stale: bool = true,

    // GL, created on the first upload.
    gl_ready: bool = false,
    gl_failed: bool = false,
    prog: c.GLuint = 0,
    vao: c.GLuint = 0,
    quad_vbo: c.GLuint = 0,
    inst_vbo: c.GLuint = 0,
    tex: c.GLuint = 0,
    fbo: c.GLuint = 0,
    du: Uniforms(.{
        .res = "uRes",
        .size = "uSize",
        .bands = "uBands[0]",
        .cursor = "uCursor",
        .wins = "uWins[0]",
        .win_count = "uWinCount",
        .near = "uNear",
        .far = "uFar",
        .round = "uRound",
    }) = .{},

    mu: Uniforms(.{ .layer = "iDither" }) = .{},

    pub fn init(allocator: std.mem.Allocator, width: f32, height: f32, params: config_mod.EffectParams) !Context {
        const w = @max(width, 64.0);
        const h = @max(height, 64.0);
        var music = try spectral.Analyzer.init(allocator, params);
        errdefer music.deinit(allocator);

        // A cell is a 270th of the screen's height: 8 px on a 4K screen.
        const size = std.math.clamp(params.getFloat("size", 1.0), 0.5, 4.0);
        const pitch = @max(3.0, @round(h / 270.0 * size));
        // The dot's side is whole and as odd or even as the pitch, so
        // the gaps either side of it are equal.
        const fill = std.math.clamp(params.getFloat("dot", 0.7), 0.2, 1.0);
        var side = @round(pitch * fill);
        if (@mod(side, 2.0) != @mod(pitch, 2.0)) side -= 1.0;
        side = std.math.clamp(side, 1.0, pitch);
        const reach = 0.1 * h * std.math.clamp(params.getFloat("reach", 1.0), 0.1, 4.0);

        var field = try Field.init(allocator, pitch, side, reach, std.math.clamp(params.getFloat("speed", 1.0), 0.3, 4.0), 0xd17e);
        errdefer field.deinit();
        const inst = try allocator.alloc(Instance, max_cells);

        return .{
            .allocator = allocator,
            .music = music,
            .field = field,
            .width = w,
            .height = h,
            .pitch = pitch,
            .side = side,
            .round = std.math.clamp(params.getFloat("round", 0.0), 0.0, 1.0),
            .from = @intCast(std.math.clamp(params.getInt("from", 5), -1, 15)),
            .to = @intCast(std.math.clamp(params.getInt("to", 4), -1, 15)),
            .inst = inst,
        };
    }

    pub fn update(self: *Context, state: effects.FrameState) void {
        const dt = std.math.clamp(state.dt, 0.0, 0.05);
        _ = self.music.update(dt);
        self.heard = self.music.bands.smooth;
        self.cursor = state.cursor;
        self.win_n = 0;
        self.wins = @splat(.{ 0, 0, 0, 0 });
        for (state.windows) |win| {
            if (self.win_n == max_windows) break;
            if (win.w < 1.0 or win.h < 1.0) continue;
            self.wins[self.win_n] = .{ win.x, win.y, win.w, win.h };
            self.win_n += 1;
        }

        const was_active = self.field.active;
        self.field.step(dt, state.windows, state.focused_address);
        if (was_active or self.field.active) {
            self.inst_n = self.field.instances(self.inst);
            self.inst_dirty = true;
        }

        if (state.palette) |p| {
            inline for (.{ self.from, self.to }, .{ &self.near, &self.far }) |slot, ink| {
                const col = if (slot >= 0 and slot < p.color_count) p.colors[@intCast(slot)] else p.foreground;
                ink.* = .{ col.r, col.g, col.b };
            }
        }
    }

    fn ensureGl(self: *Context) bool {
        if (self.gl_ready) return true;
        if (self.gl_failed) return false;
        self.gl_failed = true;

        self.prog = geometry.compileProgram(dot_vert, dot_frag);
        if (self.prog == 0) return false;

        const corners = [_]f32{ -1, -1, 1, -1, -1, 1, 1, 1 };
        c.glGenVertexArrays(1, &self.vao);
        c.glBindVertexArray(self.vao);
        c.glGenBuffers(1, &self.quad_vbo);
        c.glBindBuffer(c.GL_ARRAY_BUFFER, self.quad_vbo);
        c.glBufferData(c.GL_ARRAY_BUFFER, @sizeOf(@TypeOf(corners)), &corners, c.GL_STATIC_DRAW);
        c.glEnableVertexAttribArray(0);
        c.glVertexAttribPointer(0, 2, c.GL_FLOAT, c.GL_FALSE, 0, null);

        c.glGenBuffers(1, &self.inst_vbo);
        c.glBindBuffer(c.GL_ARRAY_BUFFER, self.inst_vbo);
        c.glBufferData(c.GL_ARRAY_BUFFER, @intCast(@sizeOf(Instance) * self.inst.len), null, c.GL_STREAM_DRAW);
        c.glEnableVertexAttribArray(1);
        c.glVertexAttribPointer(1, 4, c.GL_FLOAT, c.GL_FALSE, @sizeOf(Instance), null);
        c.glVertexAttribDivisor(1, 1);
        c.glBindVertexArray(0);
        c.glBindBuffer(c.GL_ARRAY_BUFFER, 0);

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
            log.err("dot layer framebuffer incomplete", .{});
            return false;
        }
        self.gl_failed = false;
        self.gl_ready = true;
        self.inst_dirty = true;
        self.stale = true;
        return true;
    }

    pub fn upload(self: *Context, prog: *const shader_mod.ShaderProgram) void {
        if (!self.ensureGl()) return;

        // The layer is only drawn again when something on it changed: at
        // rest in silence the dots cost one texture read a pixel.
        const ink = self.near ++ self.far;
        const reach = 9.0 * self.pitch;
        const cursor_moved = !std.meta.eql(self.cursor, self.drawn_cursor) and self.cursorNearDots(reach);
        const wins_moved = self.win_n != self.drawn_win_n or !std.meta.eql(self.wins, self.drawn_wins);
        if (self.inst_dirty or cursor_moved or wins_moved or
            !std.meta.eql(self.heard, self.drawn_heard) or !std.meta.eql(ink, self.drawn_ink)) self.stale = true;

        if (self.stale) {
            self.stale = false;
            self.drawn_heard = self.heard;
            self.drawn_cursor = self.cursor;
            self.drawn_ink = ink;
            self.drawn_wins = self.wins;
            self.drawn_win_n = self.win_n;
            c.glBindFramebuffer(c.GL_FRAMEBUFFER, self.fbo);
            c.glViewport(0, 0, @intFromFloat(self.width), @intFromFloat(self.height));
            c.glClearColor(0, 0, 0, 0);
            c.glClear(c.GL_COLOR_BUFFER_BIT);
            if (self.inst_n > 0) {
                self.du.use(self.prog);
                self.du.f2(.res, self.width, self.height);
                self.du.f2(.size, self.side, self.pitch);
                self.du.f1v(.bands, 6, &self.heard);
                self.du.f3(.cursor, self.cursor[0], self.cursor[1], reach * 0.6);
                self.du.f3(.near, self.near[0], self.near[1], self.near[2]);
                self.du.f3(.far, self.far[0], self.far[1], self.far[2]);
                self.du.f1(.round, self.round);
                self.du.f4v(.wins, @intCast(self.win_n), &self.wins);
                self.du.int(.win_count, @intCast(self.win_n));
                c.glBindVertexArray(self.vao);
                if (self.inst_dirty) {
                    c.glBindBuffer(c.GL_ARRAY_BUFFER, self.inst_vbo);
                    // A fresh store each time: writing into the one the
                    // GPU may still be drawing from makes the driver wait.
                    c.glBufferData(c.GL_ARRAY_BUFFER, @intCast(@sizeOf(Instance) * self.inst.len), null, c.GL_STREAM_DRAW);
                    c.glBufferSubData(c.GL_ARRAY_BUFFER, 0, @intCast(@sizeOf(Instance) * self.inst_n), self.inst.ptr);
                }
                c.glEnable(c.GL_BLEND);
                c.glBlendFunc(c.GL_ONE, c.GL_ONE_MINUS_SRC_ALPHA);
                c.glDrawArraysInstanced(c.GL_TRIANGLE_STRIP, 0, 4, @intCast(self.inst_n));
                c.glDisable(c.GL_BLEND);
                c.glBindVertexArray(0);
                c.glBindBuffer(c.GL_ARRAY_BUFFER, 0);
            }
            self.inst_dirty = false;
            c.glBindFramebuffer(c.GL_FRAMEBUFFER, 0);
        }

        self.mu.use(prog.program);
        c.glActiveTexture(c.GL_TEXTURE0);
        c.glBindTexture(c.GL_TEXTURE_2D, self.tex);
        self.mu.int(.layer, 0);
    }

    /// The cursor, where it is now or where it was drawn, is near enough
    /// the halo to have swelled a dot.
    fn cursorNearDots(self: *const Context, reach: f32) bool {
        if (!self.field.has_target) return false;
        const lat = &self.field.frames[self.field.cur].lat;
        const out = @as(f32, @floatFromInt(self.field.reach)) * self.pitch + reach;
        inline for (.{ self.cursor, self.drawn_cursor }) |p| {
            if (p[0] > lat.x - out and p[0] < lat.x + lat.w + out and
                p[1] > lat.top - lat.h - out and p[1] < lat.top + out) return true;
        }
        return false;
    }

    pub fn deinit(self: *Context) void {
        if (self.fbo != 0) c.glDeleteFramebuffers(1, &self.fbo);
        if (self.tex != 0) c.glDeleteTextures(1, &self.tex);
        if (self.inst_vbo != 0) c.glDeleteBuffers(1, &self.inst_vbo);
        if (self.quad_vbo != 0) c.glDeleteBuffers(1, &self.quad_vbo);
        if (self.vao != 0) c.glDeleteVertexArrays(1, &self.vao);
        if (self.prog != 0) c.glDeleteProgram(self.prog);
        self.music.deinit(self.allocator);
        self.field.deinit();
        self.allocator.free(self.inst);
    }
};

// ---------------------------------------------------------------- tests ---

const testing = std.testing;

fn testField(speed: f32) !Field {
    return Field.init(testing.allocator, 8, 6, 216, speed, 1);
}

/// Step until nothing moves. Returns the steps taken.
fn settle(field: *Field, windows: []const WindowRect, focused: u64, dts: []const f32) usize {
    var steps: usize = 0;
    while (steps < 4000) : (steps += 1) {
        field.step(dts[steps % dts.len], windows, focused);
        if (!field.active) break;
    }
    return steps;
}

/// Every lit cell of the current lattice has exactly one dot, at rest on
/// it, and there are no other dots.
fn expectPrinted(field: *const Field) !void {
    try testing.expect(!field.active);
    try testing.expectEqual(field.n_lit, field.n);
    const lat = &field.frames[field.cur].lat;
    for (field.lit[0..field.n_lit]) |cell| {
        try testing.expectEqual(State.landed, field.grid[field.gridIndex(cell).?]);
    }
    var seen = std.AutoHashMap(u32, void).init(testing.allocator);
    defer seen.deinit();
    for (field.dots[0..field.n]) |d| {
        try testing.expect(d.landed and !d.pending and !d.fading and d.scale == 1.0);
        try testing.expectEqual(field.cur, d.frame);
        try testing.expectEqual(State.landed, field.grid[field.gridIndex(d.cell).?]);
        try testing.expectEqual(lat.at(d.cell.ix, d.cell.iy), d.pos);
        const id = (@as(u32, @as(u16, @bitCast(d.cell.ix))) << 16) | @as(u16, @bitCast(d.cell.iy));
        try testing.expect(!(try seen.fetchPut(id, {}) != null));
    }
}

const win_a = WindowRect{ .x = 400, .y = 900, .w = 1203, .h = 757, .address = 0xa };
const win_b = WindowRect{ .x = 2300, .y = 300, .w = 611, .h = 420, .address = 0xb };
const win_c = WindowRect{ .x = 1900, .y = 1400, .w = 1500, .h = 500, .address = 0xc };
const even = [_]f32{1.0 / 120.0};
// Frames of very uneven length, long and short turn about.
const uneven = [_]f32{ 1.0 / 240.0, 1.0 / 20.0, 1.0 / 120.0, 1.0 / 30.0, 1.0 / 500.0 };

test "the Bayer matrix holds every number from 0 to 63 once, and repeats every 8 cells" {
    var seen: [64]bool = @splat(false);
    for (0..8) |y| for (0..8) |x| {
        const v = bayer(@intCast(x), @intCast(y));
        try testing.expect(!seen[v]);
        seen[v] = true;
    };
    try testing.expectEqual(bayer(3, 5), bayer(3 - 16, 5 + 24));
    // The first two levels are as far apart as the matrix allows.
    try testing.expectEqual(@as(u8, 0), bayer(0, 0));
    try testing.expectEqual(@as(u8, 1), bayer(4, 4));
}

test "the first ring of dots is flush against all four sides, whatever the window's size" {
    var field = try testField(1.0);
    defer field.deinit();
    const sizes = [_][2]f32{ .{ 1203, 757 }, .{ 611, 420 }, .{ 1000, 1000 }, .{ 37, 53 }, .{ 3811, 2103 }, .{ 5, 5 } };
    for (sizes) |s| {
        var lat = Lattice{ .side = 6, .pitch = 8 };
        lat.place(.{ .x = 100, .y = 200, .w = s[0], .h = s[1] });
        lat.nx = Lattice.count(lat.w, 8);
        lat.ny = Lattice.count(lat.h, 8);
        const gap = 0.5 * (8.0 - 6.0);
        // Left and right of the window, above and below it: each dot's
        // near edge the same small way off the frame.
        const left = lat.at(-1, 0)[0] + 3.0;
        const right = lat.at(lat.nx, 0)[0] - 3.0;
        const above = lat.at(0, -1)[1] - 3.0;
        const below = lat.at(0, lat.ny)[1] + 3.0;
        const pitch_x = lat.w / @as(f32, @floatFromInt(lat.nx));
        const pitch_y = lat.h / @as(f32, @floatFromInt(lat.ny));
        try testing.expect(@abs((100.0 - left) - gap) <= 0.5 * @abs(pitch_x - 8.0) + 0.5);
        try testing.expect(@abs((right - (100.0 + lat.w)) - gap) <= 0.5 * @abs(pitch_x - 8.0) + 0.5);
        try testing.expect(@abs((above - (200.0 + lat.h)) - gap) <= 0.5 * @abs(pitch_y - 8.0) + 0.5);
        try testing.expect(@abs((200.0 - below) - gap) <= 0.5 * @abs(pitch_y - 8.0) + 0.5);
        // And every dot sits on whole pixels.
        const p = lat.at(7, -3);
        try testing.expectEqual(@round(p[0] - 3.0), p[0] - 3.0);
        try testing.expectEqual(@round(p[1] - 3.0), p[1] - 3.0);
    }
}

test "a halo is thick against the frame, thin at the fringe, and empty under the window" {
    var field = try testField(1.0);
    defer field.deinit();
    _ = settle(&field, &.{win_a}, 0xa, &even);
    try expectPrinted(&field);
    const lat = &field.frames[field.cur].lat;
    var rings: [3][2]usize = @splat(.{ 0, 0 });
    for (field.lit[0..field.n_lit]) |cell| {
        try testing.expect(cell.ix < 0 or cell.ix >= lat.nx or cell.iy < 0 or cell.iy >= lat.ny);
    }
    // Along the top, the rows 1, 10 and 24 cells out.
    for ([_]i32{ -1, -10, -24 }, &rings) |iy, *ring| {
        var ix: i32 = 0;
        while (ix < lat.nx) : (ix += 1) {
            ring[1] += 1;
            if (field.grid[field.gridIndex(.{ .ix = @intCast(ix), .iy = @intCast(iy) }).?] != .off) ring[0] += 1;
        }
    }
    try testing.expectEqual(rings[0][1], rings[0][0]);
    try testing.expect(rings[1][0] * 3 > rings[1][1] and rings[1][0] * 3 < rings[1][1] * 2);
    try testing.expect(rings[2][0] > 0 and rings[2][0] * 6 < rings[2][1]);
}

test "focus moving between windows of any sizes ends with one dot on every lit cell" {
    var field = try testField(1.0);
    defer field.deinit();
    const all = [_]WindowRect{ win_a, win_b, win_c };
    _ = settle(&field, &all, 0xa, &even);
    try expectPrinted(&field);
    const n_a = field.n;
    // To a smaller window (dots merge), a larger (dots split), and back.
    for ([_]u64{ 0xb, 0xc, 0xa, 0xc, 0xb }) |addr| {
        const steps = settle(&field, &all, addr, &even);
        try testing.expect(steps > 30 and steps < 600);
        try expectPrinted(&field);
        try testing.expectEqual(addr, field.frames[field.cur].address);
    }
    _ = settle(&field, &all, 0xa, &even);
    try testing.expectEqual(n_a, field.n);
}

test "dots in flight stay near the windows they fly between, and never jump" {
    var field = try testField(1.0);
    defer field.deinit();
    const all = [_]WindowRect{ win_a, win_b };
    _ = settle(&field, &all, 0xa, &even);
    const inst = try testing.allocator.alloc(Instance, max_cells);
    defer testing.allocator.free(inst);
    const before = try testing.allocator.alloc([2]f32, max_cells);
    defer testing.allocator.free(before);
    var steps: usize = 0;
    var flown = false;
    while (steps < 2000) : (steps += 1) {
        const n0 = field.n;
        for (field.dots[0..n0], before[0..n0]) |d, *b| b.* = d.pos;
        field.step(1.0 / 120.0, &all, 0xb);
        // Dots are only ever removed by moving the last into their
        // place, so those that kept their place are the same dots.
        for (field.dots[0..@min(n0, field.n)], before[0..@min(n0, field.n)], 0..) |d, b, i| {
            try testing.expect(std.math.isFinite(d.pos[0]) and std.math.isFinite(d.pos[1]));
            try testing.expect(d.pos[0] > -400 and d.pos[0] < 3700 and d.pos[1] > -400 and d.pos[1] < 2400);
            const moved = @sqrt((d.pos[0] - b[0]) * (d.pos[0] - b[0]) + (d.pos[1] - b[1]) * (d.pos[1] - b[1]));
            if (i < field.n and field.n == n0) try testing.expect(moved < 90.0);
            if (moved > 20.0) flown = true;
        }
        if (!field.active) break;
    }
    try testing.expect(flown);
    try expectPrinted(&field);
}

test "frames of very uneven length land the dots just the same" {
    var field = try testField(1.0);
    defer field.deinit();
    const all = [_]WindowRect{ win_a, win_b, win_c };
    _ = settle(&field, &all, 0xa, &uneven);
    try expectPrinted(&field);
    for ([_]u64{ 0xc, 0xb, 0xa }) |addr| {
        var steps: usize = 0;
        while (steps < 4000) : (steps += 1) {
            field.step(uneven[steps % uneven.len], &all, addr);
            for (field.dots[0..field.n]) |d| {
                try testing.expect(std.math.isFinite(d.pos[0]) and std.math.isFinite(d.vel[0]));
                try testing.expect(@abs(d.pos[0]) < 6000 and @abs(d.pos[1]) < 6000);
                try testing.expect(@abs(d.vel[0]) < 40000 and @abs(d.vel[1]) < 40000);
            }
            if (!field.active) break;
        }
        try testing.expect(steps < 700);
        try expectPrinted(&field);
    }
}

test "focus hopping about faster than the dots can land still ends printed" {
    var field = try testField(1.0);
    defer field.deinit();
    const all = [_]WindowRect{ win_a, win_b, win_c };
    _ = settle(&field, &all, 0xa, &even);
    const hops = [_]u64{ 0xb, 0xc, 0xa, 0xb, 0xa, 0xc, 0xb, 0xc, 0xa, 0xc, 0xb, 0xa };
    for (hops, 0..) |addr, k| {
        // From an eighth to a third of a second on each window.
        for (0..15 + (k * 7) % 26) |_| {
            field.step(1.0 / 120.0, &all, addr);
            try testing.expect(field.n <= max_cells);
        }
    }
    _ = settle(&field, &all, 0xc, &even);
    try expectPrinted(&field);
    try testing.expectEqual(@as(u64, 0xc), field.frames[field.cur].address);
}

test "a moved window carries its halo, and a resized one is printed afresh" {
    var field = try testField(1.0);
    defer field.deinit();
    var win = win_a;
    _ = settle(&field, &.{win}, 0xa, &even);
    const n0 = field.n;
    const first = field.dots[0];

    // Moved: the same dots, each the same way off the window.
    win.x += 333;
    win.y -= 121;
    field.step(1.0 / 120.0, &.{win}, 0xa);
    field.step(1.0 / 120.0, &.{win}, 0xa);
    try expectPrinted(&field);
    try testing.expectEqual(n0, field.n);
    try testing.expectEqual(first.pos[0] + 333, field.dots[0].pos[0]);
    try testing.expectEqual(first.pos[1] - 121, field.dots[0].pos[1]);

    // Resized a few px at a time, as an animation or a drag would.
    for (0..90) |k| {
        win.w += 5;
        win.h -= 3;
        field.step(1.0 / 120.0, &.{win}, 0xa);
        if (k % 30 == 0) try testing.expect(field.n > n0 / 2 and field.n < n0 * 2);
    }
    _ = settle(&field, &.{win}, 0xa, &even);
    try expectPrinted(&field);
    try testing.expect(field.n != n0);
}

test "a window resized about its middle keeps every dot within a cell or two of its place" {
    var field = try testField(1.0);
    defer field.deinit();
    var win = win_a;
    _ = settle(&field, &.{win}, 0xa, &even);
    // Growing fast, then shrinking, both edges moving: a pop-in, or a
    // tiled window given more room.
    for (0..80) |k| {
        const grow: f32 = if (k < 40) 9 else -7;
        win.x -= grow;
        win.w += 2 * grow;
        win.y -= 0.5 * grow;
        win.h += grow;
        field.step(1.0 / 120.0, &.{win}, 0xa);
        const lat = &field.frames[field.cur].lat;
        for (field.dots[0..field.n]) |d| {
            const to = lat.at(d.cell.ix, d.cell.iy);
            try testing.expect(@abs(d.pos[0] - to[0]) < 20 and @abs(d.pos[1] - to[1]) < 20);
        }
    }
    _ = settle(&field, &.{win}, 0xa, &even);
    try expectPrinted(&field);
}

test "with nothing focused the dots shrink away, and grow again when focus returns" {
    var field = try testField(1.0);
    defer field.deinit();
    _ = settle(&field, &.{win_a}, 0xa, &even);
    try testing.expect(field.n > 1000);

    // The focused window is no longer on the strip.
    const steps = settle(&field, &.{win_b}, 0xa, &even);
    try testing.expect(steps > 10 and steps < 120);
    try testing.expectEqual(@as(usize, 0), field.n);

    field.step(1.0 / 120.0, &.{win_b}, 0xb);
    try testing.expect(field.n > 300);
    const inst = try testing.allocator.alloc(Instance, max_cells);
    defer testing.allocator.free(inst);
    // Grown, not flown: nothing is drawn the instant focus arrives.
    try testing.expectEqual(@as(usize, 0), field.instances(inst));
    _ = settle(&field, &.{win_b}, 0xb, &even);
    try expectPrinted(&field);
    try testing.expectEqual(field.n, field.instances(inst));
}

test "a dot waiting to leave rides with the window it is still on" {
    var field = try testField(1.0);
    defer field.deinit();
    var a = win_a;
    _ = settle(&field, &.{ a, win_c }, 0xa, &even);
    field.step(1.0 / 120.0, &.{ a, win_c }, 0xc);
    // The last to leave: still waiting after a frame.
    var waiting: ?usize = null;
    for (field.dots[0..field.n], 0..) |d, i| {
        if (d.pending and d.landed and d.wait > 0.1) waiting = i;
    }
    const i = waiting.?;
    const was = field.dots[i].pos;
    a.x -= 50;
    field.step(1.0 / 120.0, &.{ a, win_c }, 0xc);
    try testing.expect(field.dots[i].pending);
    try testing.expectEqual(was[0] - 50, field.dots[i].pos[0]);
    try testing.expectEqual(was[1], field.dots[i].pos[1]);
}

test "at rest nothing is worked out" {
    var field = try testField(1.0);
    defer field.deinit();
    _ = settle(&field, &.{win_a}, 0xa, &even);
    try testing.expect(!field.active);
    for (0..10) |_| field.step(1.0 / 120.0, &.{win_a}, 0xa);
    try testing.expect(!field.active);
}
