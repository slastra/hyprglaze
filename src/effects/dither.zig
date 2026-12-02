const std = @import("std");
const shader_mod = @import("../core/shader.zig");
const config_mod = @import("../core/config.zig");
const effects = @import("../effects.zig");
const spectral = @import("spectral.zig");

const Uniforms = @import("uniforms.zig").Uniforms;
const WindowRect = shader_mod.ShaderProgram.WindowRect;

// A halo of dither dots round the focused window. The halo is a tone that
// is full at the window's frame and falls away with distance, printed in
// one bit the way a raster printer or an old screen would: ordered
// dithering against an 8x8 Bayer matrix, a dot wherever the tone is over
// the cell's threshold. Close in the dots are a solid grid, then a grid
// with holes, a checkerboard, and at the fringe a few lone dots.
//
// Nothing is kept of the dots. The whole picture is a filter, worked out
// afresh for every pixel from one rectangle (shaders/dither.frag):
//
//   - The lattice is fitted to the rectangle: stretched by a hair so a
//     whole, odd number of cells spans it each way, which puts the first
//     ring of dots flush against all four sides at once.
//   - A cell's threshold is taken by counting in from the nearer edge, so
//     the pattern is the same at all four corners and mirrors itself
//     about the middle column and the middle row.
//   - Its tone comes from how far out it is, as a share of how far the
//     halo reaches from the nearest point of the frame. That is more
//     here and less there, in smooth lobes along the frame, so the
//     halo's edge is ragged: it swells out in places and is pinched
//     close in others. The lobes are fixed to the window's corner.
//
// So the halo is always whole and exact for whatever rectangle it is
// given: each side's dots stay with that side, and columns come and go
// in the middle.
//
// For the dots to fly when focus moves, the halo is dealt out into
// `layers` layers, every cell belonging to one of them by a hash of its
// place. Each layer is the same filter run on a rectangle of its own.
// At rest the rectangles are all the focused window's, and the layers
// add up to the one halo. When focus moves, each rectangle sets off for
// the new window in its own time, at its own pace and along its own arc,
// drawn as a weight on a spring after a leader that itself eases onto
// the window, so it starts gently. It is thrown off its line as it
// leaves, any way at all, and swells or shrinks a little on the way; the
// quick ones are on springs a little short of fully damped, and run on
// past the window before they settle. A layer's dots ride with its rectangle, so they
// really do travel, a couple of dozen loose flights of them strung out
// and scattered along the way, and knit the halo again where they land.
// (With `chaos` at 0 they fly straighter, on fully damped springs, and
// settle without overshooting.)
//
// What is stepped is how far a rectangle is from the focused window's,
// not where it is on the screen, and it is stepped exactly (the closed
// form of the spring over the frame). So uneven frames cannot pump it, a
// window that moves or animates while layers are on their way carries
// them with it, and focus moving again mid-flight just gives them
// somewhere new to go. Until a layer sets off it stays with the window
// it was on, so a window sliding away with its workspace keeps its halo
// until the halo leaves.
//
// A window that is moved or resized shakes its halo loose. Every layer
// at rest on it is left where it was, in place and in size, and thrown a
// little its own way for every pixel the window goes; then it comes back
// on a spring of its own that is looser than a flight's and not fully
// damped, so it overshoots and wobbles in. Two dozen of them doing that
// out of step is the halo flying apart and gathering again. `chaos`
// says how much of this there is: at 0 the halo follows the window
// exactly.
//
// A layer on its way is not printed where its rectangle is to the pixel
// but on the focused window's own lattice: its rectangle is set to the
// nearest whole number of that lattice's cells, in place and in size. So
// its dots are always on cells that the halo has, moving from one to the
// next as pixels do on a raster screen, and two layers can never print
// the pattern a pixel or two out of step with each other. (They did, in
// the last moments of a flight, as each crept onto the window: the halo
// seemed to echo and wobble.)
//
// With nothing focused the tone sinks and the dots go out in the
// dither's own order, the fringe first; they come back the same way.
//
// In music the tone swells, each ring out from the window with its own
// band: the bass against the frame, the top at the fringe. The cursor
// swells the tone round itself. Lengths are px, up from the bottom of
// the screen.

/// Layers the halo is dealt into. Must match LAYERS in the shader.
pub const layers = 24;
/// Never longer than this between a layer being told to go and its going.
const max_wait: f32 = 0.5;
/// Seconds over which a layer setting off is given its throw: at once
/// would be a jump.
const throw_secs: f32 = 0.14;
/// Seconds the tone takes to sink or to rise when focus is lost or found.
const fade_secs: f32 = 0.45;

/// x, y (the bottom left corner), width, height.
pub const Rect = [4]f32;

/// How many cells of about `pitch` span `len`: the nearest odd number, so
/// there is a middle one.
pub fn count(len: f32, pitch: f32) f32 {
    return 2.0 * @max(0.0, @round(0.5 * (len / pitch - 1.0))) + 1.0;
}

/// A rectangle and the cells across and up it.
pub const Printed = struct { rect: Rect, n: [2]f32 };

/// `r` set on the lattice of `target`: moved and resized to the nearest
/// whole number of that lattice's cells, an odd number of them each way.
pub fn registered(target: Rect, r: Rect, pitch: f32) Printed {
    var out: Printed = undefined;
    inline for (0..2) |a| {
        const cells = count(target[2 + a], pitch);
        const step = target[2 + a] / cells;
        const n = @max(1.0, cells + 2.0 * @round((r[2 + a] - target[2 + a]) / (2.0 * step)));
        out.rect[a] = target[a] + @round((r[a] - target[a]) / step) * step;
        out.rect[2 + a] = n * step;
        out.n[a] = n;
    }
    return out;
}

fn smoothstep(a: f32, b: f32, x: f32) f32 {
    const t = std.math.clamp((x - a) / (b - a), 0.0, 1.0);
    return t * t * (3.0 - 2.0 * t);
}

const Layer = struct {
    /// How far its rectangle is from the focused window's, each of x, y,
    /// width and height, and how fast that is changing.
    off: Rect = @splat(0),
    vel: Rect = @splat(0),
    /// What it follows, which itself eases onto the window: how far that
    /// is from the window.
    lead: Rect = @splat(0),
    /// On the focused window and at rest.
    landed: bool = true,
    /// Told to go, and still with the window it was on.
    waiting: bool = false,
    wait: f32 = 0,
    home: Rect = @splat(0),
    home_addr: u64 = 0,
    /// How stiff its spring is, and the velocity it is thrown with as it
    /// sets off, in place and in size: its arc. `fuel` is how many
    /// seconds of that throw it has yet to be given.
    omega: f32 = 8,
    kick: Rect = @splat(0),
    fuel: f32 = 0,
    /// Shaken loose by its window moving, not flying to it: how far
    /// short of fully damped its spring is (1 = fully), and the way it
    /// is thrown for every pixel the window goes.
    loose: bool = false,
    damping: f32 = 1,
    throw: [2]f32 = .{ 0, 0 },
};

/// A weight `x` from where a spring of stiffness `omega` and damping
/// ratio `damping` draws it, moving at `v`: where it is and how fast
/// `dt` later, exactly.
pub fn spring(x: f32, v: f32, omega: f32, damping: f32, dt: f32) [2]f32 {
    if (damping >= 0.999) {
        const e = @exp(-omega * dt);
        const pull = v + omega * x;
        return .{ (x + pull * dt) * e, (v - omega * pull * dt) * e };
    }
    const decay = damping * omega;
    const ring = omega * @sqrt(1.0 - damping * damping);
    const e = @exp(-decay * dt);
    const co = @cos(ring * dt);
    const si = @sin(ring * dt);
    const b = (v + decay * x) / ring;
    const at = e * (x * co + b * si);
    return .{ at, -decay * at + e * ring * (b * co - x * si) };
}

/// The layers' rectangles. No GL.
pub const Flight = struct {
    rng: std.Random.DefaultPrng,
    pitch: f32,
    /// How fast the layers fly: 1 is about a second across the screen.
    speed: f32,
    /// How far a moved or resized window shakes its halo loose (0 = not
    /// at all).
    chaos: f32,

    layer: [layers]Layer = @splat(.{}),
    /// The focused window's rectangle, on whole pixels, or where it last
    /// was.
    target: Rect = .{ 0, 0, 1, 1 },
    target_addr: u64 = 0,
    /// A window is focused and on the strip.
    has_target: bool = false,
    /// The tone's strength, 0 with nothing focused.
    gain: f32 = 0,

    pub fn init(pitch: f32, speed: f32, chaos: f32, seed: u64) Flight {
        return .{ .rng = std.Random.DefaultPrng.init(seed), .pitch = pitch, .speed = speed, .chaos = chaos };
    }

    fn snapped(win: WindowRect) Rect {
        const x = @round(win.x);
        const y = @round(win.y);
        return .{ x, y, @max(1.0, @round(win.x + win.w) - x), @max(1.0, @round(win.y + win.h) - y) };
    }

    /// Advance by `dt`. `windows` is the strip; `focused` the address of
    /// the focused window, wherever it is.
    pub fn step(self: *Flight, dt_in: f32, windows: []const WindowRect, focused: u64) void {
        const dt = std.math.clamp(dt_in, 0.0, 0.05);

        var found: ?WindowRect = null;
        for (windows) |win| {
            if (win.address == 0 or win.w < 1.0 or win.h < 1.0) continue;
            if (win.address == focused) found = win;
            // A layer yet to leave stays with its window.
            for (&self.layer) |*l| {
                if (l.waiting and l.home_addr == win.address) l.home = snapped(win);
            }
        }

        if (found) |win| {
            const to = snapped(win);
            if (!self.has_target or self.target_addr != win.address) {
                if (self.gain <= 0) {
                    // Nothing on the screen to fly from: the halo comes
                    // up where it is wanted.
                    self.layer = @splat(.{});
                } else {
                    self.send(to);
                }
                self.target_addr = win.address;
                self.has_target = true;
            } else if (self.chaos > 0 and !std.meta.eql(to, self.target)) {
                self.shake(to);
            }
            self.target = to;
        } else {
            self.has_target = false;
        }

        const want: f32 = if (self.has_target) 1.0 else 0.0;
        self.gain = std.math.clamp(self.gain + std.math.sign(want - self.gain) * dt / fade_secs, 0.0, 1.0);

        for (&self.layer) |*l| {
            if (l.waiting) {
                l.wait -= dt;
                if (l.wait > 0) continue;
                // Off: from where it stands, toward the window.
                l.waiting = false;
                l.landed = false;
                inline for (0..4) |k| l.off[k] = l.home[k] - self.target[k];
                l.lead = l.off;
                l.vel = @splat(0);
                l.fuel = throw_secs;
            }
            if (l.landed) continue;
            const follow = 1.0 - @exp(-1.3 * l.omega * dt);
            // Its throw, a frame's share of it at a time: the same in
            // all however the frames fall.
            const share = @max(0.0, @min(dt, l.fuel)) / throw_secs;
            l.fuel -= dt;
            var near = l.fuel <= 0;
            inline for (0..4) |k| {
                l.vel[k] += l.kick[k] * share;
                l.lead[k] -= l.lead[k] * follow;
                // The spring toward the leader, over the whole frame at
                // once.
                const now = spring(l.off[k] - l.lead[k], l.vel[k], l.omega, l.damping, dt);
                l.off[k] = l.lead[k] + now[0];
                l.vel[k] = now[1];
                if (@abs(l.off[k]) > 0.4 or @abs(l.lead[k]) > 0.4 or @abs(l.vel[k]) > 10.0) near = false;
            }
            if (near) l.* = .{};
        }
    }

    /// The focused window has moved or been resized, to `to`: the layers
    /// at rest on it are shaken loose.
    fn shake(self: *Flight, to: Rect) void {
        const r = self.rng.random();
        const from = self.target;
        const held = @min(1.0, self.chaos);
        // How far the window went: its middle, and half of what its
        // size changed by.
        const went = @abs(to[0] + 0.5 * to[2] - from[0] - 0.5 * from[2]) + @abs(to[1] + 0.5 * to[3] - from[1] - 0.5 * from[3]) +
            0.5 * (@abs(to[2] - from[2]) + @abs(to[3] - from[3]));
        for (&self.layer) |*l| {
            if (l.waiting) continue; // on another window still
            if (!l.landed and !l.loose) continue; // flying here: carried with the window
            if (l.landed) {
                const turn = 2.0 * std.math.pi * r.float(f32);
                const far = 0.15 + 0.6 * r.float(f32);
                l.* = .{
                    .landed = false,
                    .loose = true,
                    .omega = 9.0 + 19.0 * r.float(f32),
                    .damping = 0.28 + 0.5 * r.float(f32),
                    .throw = .{ far * @cos(turn), far * @sin(turn) },
                };
            }
            // Left where it was, in place and in size, and thrown its own
            // way.
            inline for (0..4) |k| l.off[k] += (from[k] - to[k]) * held;
            l.vel[0] += l.throw[0] * went * l.omega * self.chaos;
            l.vel[1] += l.throw[1] * went * l.omega * self.chaos;
        }
    }

    /// Focus has moved to the window at `to`: every layer is told to go.
    fn send(self: *Flight, to: Rect) void {
        const r = self.rng.random();
        const from = self.target;
        const go = [2]f32{
            (to[0] + 0.5 * to[2]) - (from[0] + 0.5 * from[2]),
            (to[1] + 0.5 * to[3]) - (from[1] + 0.5 * from[3]),
        };
        const far = @sqrt(go[0] * go[0] + go[1] * go[1]);
        // A hop of a few cells is made at once and straight.
        const journey = smoothstep(5.0 * self.pitch, 60.0 * self.pitch, far);
        for (&self.layer) |*l| {
            if (l.waiting) continue; // still where it was; it will go from there
            if (!l.landed) {
                // In flight: the same place on the screen, seen from the
                // new window, and no pause.
                inline for (0..4) |k| {
                    l.off[k] += from[k] - to[k];
                    l.lead[k] += from[k] - to[k];
                }
                continue;
            }
            const wild = @min(1.0, self.chaos);
            // The wilder, the wider the spread of paces.
            const omega = self.speed * (6.5 - 1.5 * wild + (5.5 + 5.5 * wild) * r.float(f32));
            // A throw that carries a layer off its line before the spring
            // has it back: a share of the journey sideways, a share along
            // it, and a burst any way at all. The same throw whatever the
            // layer's pace, so the slow ones swing wide and the quick
            // ones are hardly turned, and none is thrown faster than it
            // flies.
            const carry = journey * self.speed * 6.5 * std.math.e;
            const bow = carry * (0.28 + 0.32 * wild) * (r.float(f32) - 0.5);
            const along = carry * 0.3 * wild * (r.float(f32) - 0.5);
            const turn = 2.0 * std.math.pi * r.float(f32);
            const burst = @max(journey, 0.3) * self.speed * 6.5 * std.math.e * self.pitch * (6.0 + 30.0 * r.float(f32)) * self.chaos;
            const swell = @max(journey, 0.3) * omega * self.pitch * 40.0 * self.chaos;
            l.* = .{
                .landed = true,
                .waiting = true,
                .wait = @min(max_wait, journey * (0.26 + 0.1 * wild) * r.float(f32) / self.speed),
                .home = from,
                .home_addr = self.target_addr,
                .omega = omega,
                // Loose enough to overshoot, but never so loose that it
                // is still wobbling two seconds on.
                .damping = @max(1.0 - wild * (0.08 + 0.3 * r.float(f32)), @min(1.0, 5.0 * self.speed / omega)),
                .kick = .{
                    -go[1] * bow + go[0] * along + burst * @cos(turn),
                    go[0] * bow + go[1] * along + burst * @sin(turn),
                    swell * (r.float(f32) - 0.5),
                    swell * (r.float(f32) - 0.5),
                },
            };
        }
    }

    /// Layer `k`'s rectangle as it is printed: one in flight is set on
    /// the focused window's lattice.
    pub fn printed(self: *const Flight, k: usize) Printed {
        const l = &self.layer[k];
        const r = self.rect(k);
        if (l.waiting or l.landed) return .{ .rect = r, .n = .{ count(r[2], self.pitch), count(r[3], self.pitch) } };
        return registered(self.target, r, self.pitch);
    }

    /// Layer `k`'s rectangle as it stands.
    pub fn rect(self: *const Flight, k: usize) Rect {
        const l = &self.layer[k];
        if (l.waiting) return l.home;
        if (l.landed) return self.target;
        return .{
            self.target[0] + l.off[0],
            self.target[1] + l.off[1],
            @max(1.0, self.target[2] + l.off[2]),
            @max(1.0, self.target[3] + l.off[3]),
        };
    }

    /// Every layer is on the focused window: the halo is one filter.
    pub fn solo(self: *const Flight) bool {
        for (self.layer) |l| if (l.waiting or !l.landed) return false;
        return true;
    }
};

pub const Context = struct {
    allocator: std.mem.Allocator,
    music: spectral.Analyzer,
    flight: Flight,

    pitch: f32,
    side: f32,
    round: f32,
    reach: f32,
    /// How ragged the halo's edge is (0 = even), and how long its lobes
    /// are along the frame.
    ragged: f32,
    lobe: f32,
    /// Palette slots of the color against the frame and at the fringe
    /// (-1 = the foreground).
    from: f32,
    to: f32,

    u: Uniforms(.{
        .rects = "iDitherRects[0]",
        .counts = "iDitherCounts[0]",
        .n = "iDitherLayers",
        .box = "iDitherBox",
        .look = "iDitherLook",
        .ink = "iDitherInk",
        .bands = "iDitherBands[0]",
        .shape = "iDitherShape",
    }) = .{},

    pub fn init(allocator: std.mem.Allocator, width: f32, height: f32, params: config_mod.EffectParams) !Context {
        _ = width;
        const h = @max(height, 64.0);
        var music = try spectral.Analyzer.init(allocator, params);
        errdefer music.deinit(allocator);

        // A cell is a 540th of the screen's height: 4 px on a 4K screen,
        // and the dot in it 2.
        const size = std.math.clamp(params.getFloat("size", 1.0), 0.5, 8.0);
        const pitch = @max(3.0, @round(h / 540.0 * size));
        // A whole number of pixels, and at least one clear either side.
        const fill = std.math.clamp(params.getFloat("dot", 0.5), 0.2, 1.0);
        const side = std.math.clamp(@round(pitch * fill), 1.0, pitch - 2.0);
        return .{
            .allocator = allocator,
            .music = music,
            .flight = Flight.init(
                pitch,
                std.math.clamp(params.getFloat("speed", 1.0), 0.3, 4.0),
                std.math.clamp(params.getFloat("chaos", 1.0), 0.0, 3.0),
                0xd17e,
            ),
            .pitch = pitch,
            .side = side,
            .round = std.math.clamp(params.getFloat("round", 0.0), 0.0, 1.0),
            // A sixtieth of the screen's height: nine cells.
            .reach = h / 60.0 * std.math.clamp(params.getFloat("reach", 1.0), 0.3, 24.0),
            .ragged = std.math.clamp(params.getFloat("ragged", 1.0), 0.0, 1.5),
            // A lobe is a thirtieth of the screen's height long.
            .lobe = h / 30.0 * std.math.clamp(params.getFloat("lobe", 1.0), 0.2, 10.0),
            .from = @floatFromInt(std.math.clamp(params.getInt("from", 5), -1, 15)),
            .to = @floatFromInt(std.math.clamp(params.getInt("to", 4), -1, 15)),
        };
    }

    pub fn update(self: *Context, state: effects.FrameState) void {
        const dt = std.math.clamp(state.dt, 0.0, 0.05);
        _ = self.music.update(dt);
        self.flight.step(dt, state.windows, state.focused_address);
    }

    pub fn upload(self: *Context, prog: *const shader_mod.ShaderProgram) void {
        // At rest every layer has the same rectangle, and the shader is
        // given the one.
        const n: usize = if (self.flight.solo()) 1 else layers;
        var rects: [layers]Rect = undefined;
        var counts: [layers][2]f32 = undefined;
        const out = self.reach * (1.0 + 0.65 * self.ragged) + 2.0 * self.pitch;
        var box = [4]f32{ std.math.floatMax(f32), std.math.floatMax(f32), -std.math.floatMax(f32), -std.math.floatMax(f32) };
        for (0..n) |k| {
            const print = self.flight.printed(k);
            const r = print.rect;
            rects[k] = r;
            counts[k] = print.n;
            box = .{
                @min(box[0], r[0] - out),
                @min(box[1], r[1] - out),
                @max(box[2], r[0] + r[2] + out),
                @max(box[3], r[1] + r[3] + out),
            };
        }
        // Nothing to print: an empty box, and the shader does no more
        // than fill the background.
        if (self.flight.gain <= 0) box = .{ 0, 0, -1, -1 };

        self.u.use(prog.program);
        self.u.f4v(.rects, @intCast(n), &rects);
        self.u.f2v(.counts, @intCast(n), &counts);
        self.u.int(.n, @intCast(n));
        self.u.f4(.box, box[0], box[1], box[2], box[3]);
        self.u.f4(.look, self.pitch, self.side, self.round, self.reach);
        self.u.f3(.ink, self.from, self.to, self.flight.gain);
        self.u.f1v(.bands, 6, &self.music.bands.smooth);
        self.u.f2(.shape, self.ragged, self.lobe);
    }

    pub fn deinit(self: *Context) void {
        self.music.deinit(self.allocator);
    }
};

// ---------------------------------------------------------------- tests ---

const testing = std.testing;

const win_a = WindowRect{ .x = 400, .y = 900, .w = 1203, .h = 757, .address = 0xa };
const win_b = WindowRect{ .x = 2300, .y = 300, .w = 611, .h = 420, .address = 0xb };
const win_c = WindowRect{ .x = 1900, .y = 1400, .w = 1500, .h = 500, .address = 0xc };
const even = [_]f32{1.0 / 120.0};
// Frames of very uneven length, long and short turn about.
const uneven = [_]f32{ 1.0 / 240.0, 1.0 / 20.0, 1.0 / 120.0, 1.0 / 30.0, 1.0 / 500.0 };

fn rectOf(win: WindowRect) Rect {
    return .{ win.x, win.y, win.w, win.h };
}

/// Step until every layer is on the focused window. Returns the steps.
fn settle(flight: *Flight, windows: []const WindowRect, focused: u64, dts: []const f32) usize {
    var steps: usize = 0;
    while (steps < 4000) : (steps += 1) {
        flight.step(dts[steps % dts.len], windows, focused);
        if (flight.solo() and flight.gain == 1.0) break;
    }
    return steps;
}

fn expectOn(flight: *const Flight, win: WindowRect) !void {
    try testing.expect(flight.solo());
    for (0..layers) |k| try testing.expectEqual(rectOf(win), flight.rect(k));
}

test "a lattice has an odd number of cells each way, of very nearly the pitch asked for" {
    for ([_]f32{ 5, 37, 611, 1000, 1203, 3811 }) |len| {
        const n = count(len, 5);
        try testing.expectEqual(@as(f32, 1), @mod(n, 2.0));
        if (len >= 100) try testing.expect(@abs(len / n - 5.0) < 0.3);
    }
    try testing.expectEqual(@as(f32, 1), count(2, 5));
}

test "the halo comes up on the focused window without flying there" {
    var flight = Flight.init(5, 1.0, 1.0, 1);
    flight.step(1.0 / 120.0, &.{ win_a, win_b }, 0xa);
    try expectOn(&flight, win_a);
    try testing.expect(flight.gain > 0 and flight.gain < 0.1);
    const steps = settle(&flight, &.{ win_a, win_b }, 0xa, &even);
    try testing.expect(steps > 20 and steps < 120);
    try expectOn(&flight, win_a);
}

test "focus moving sends every layer to the new window, each in its own time, and all arrive" {
    var flight = Flight.init(5, 1.0, 1.0, 1);
    const all = [_]WindowRect{ win_a, win_b, win_c };
    _ = settle(&flight, &all, 0xa, &even);

    flight.step(1.0 / 120.0, &all, 0xb);
    try testing.expect(!flight.solo());
    // A sixth of a second on, some are away and some have yet to leave.
    for (0..20) |_| flight.step(1.0 / 120.0, &all, 0xb);
    var left: usize = 0;
    for (0..layers) |k| {
        if (!std.meta.eql(flight.rect(k), rectOf(win_a))) left += 1;
    }
    try testing.expect(left > 4 and left < layers);

    for ([_]u64{ 0xb, 0xc, 0xa }) |addr| {
        const steps = settle(&flight, &all, addr, &even);
        try testing.expect(steps < 400);
        try expectOn(&flight, all[addr - 0xa]);
    }
}

test "a layer in flight stays between the windows it flies between, and never jumps" {
    var flight = Flight.init(5, 1.0, 1.0, 1);
    const all = [_]WindowRect{ win_a, win_b };
    _ = settle(&flight, &all, 0xa, &even);
    var before: [layers]Rect = undefined;
    var flown = false;
    for (0..600) |_| {
        for (0..layers) |k| before[k] = flight.rect(k);
        flight.step(1.0 / 120.0, &all, 0xb);
        for (0..layers) |k| {
            const r = flight.rect(k);
            inline for (0..4) |i| try testing.expect(std.math.isFinite(r[i]));
            try testing.expect(r[0] > -600 and r[0] < 3600 and r[1] > -900 and r[1] < 2200);
            try testing.expect(r[2] > 400 and r[2] < 1400 and r[3] > 250 and r[3] < 900);
            const moved = @sqrt((r[0] - before[k][0]) * (r[0] - before[k][0]) + (r[1] - before[k][1]) * (r[1] - before[k][1]));
            try testing.expect(moved < 150.0);
            if (moved > 15.0) flown = true;
        }
    }
    try testing.expect(flown);
    try expectOn(&flight, win_b);
}

test "frames of very uneven length land the layers just the same" {
    var flight = Flight.init(5, 1.0, 1.0, 1);
    const all = [_]WindowRect{ win_a, win_b, win_c };
    _ = settle(&flight, &all, 0xa, &uneven);
    for ([_]u64{ 0xc, 0xb, 0xa }) |addr| {
        var steps: usize = 0;
        while (steps < 4000) : (steps += 1) {
            flight.step(uneven[steps % uneven.len], &all, addr);
            for (flight.layer) |l| inline for (0..4) |i| {
                try testing.expect(std.math.isFinite(l.off[i]) and std.math.isFinite(l.vel[i]));
                try testing.expect(@abs(l.off[i]) < 4000 and @abs(l.vel[i]) < 40000);
            };
            if (flight.solo()) break;
        }
        try testing.expect(steps < 500);
        try expectOn(&flight, all[addr - 0xa]);
    }
}

test "focus hopping about faster than the layers can land still ends on the last window" {
    var flight = Flight.init(5, 1.0, 1.0, 1);
    const all = [_]WindowRect{ win_a, win_b, win_c };
    _ = settle(&flight, &all, 0xa, &even);
    const hops = [_]u64{ 0xb, 0xc, 0xa, 0xb, 0xa, 0xc, 0xb, 0xc, 0xa, 0xc, 0xb, 0xa };
    var before: [layers]Rect = undefined;
    for (hops, 0..) |addr, n| {
        // From an eighth to a third of a second on each window.
        for (0..15 + (n * 7) % 26) |_| {
            for (0..layers) |k| before[k] = flight.rect(k);
            flight.step(1.0 / 120.0, &all, addr);
            // Wherever focus goes, no layer jumps to follow it.
            for (0..layers) |k| {
                const r = flight.rect(k);
                try testing.expect(@abs(r[0] - before[k][0]) < 150 and @abs(r[1] - before[k][1]) < 150);
            }
        }
    }
    _ = settle(&flight, &all, 0xc, &even);
    try expectOn(&flight, win_c);
}

test "with no chaos a moved or resized window has its halo that very frame" {
    var flight = Flight.init(5, 1.0, 0.0, 1);
    var win = win_a;
    _ = settle(&flight, &.{win}, 0xa, &even);
    for (0..60) |k| {
        win.x += if (k < 30) 17 else -9;
        win.y -= 4;
        win.w += if (k % 2 == 0) 21 else -6;
        win.h += 3;
        flight.step(1.0 / 120.0, &.{win}, 0xa);
        try expectOn(&flight, win);
    }
}

test "a spring, damped fully or not, comes to rest however uneven the frames" {
    for ([_]f32{ 1.0, 0.8, 0.5, 0.28 }) |damping| for ([_]f32{ 6.5, 12, 28 }) |omega| {
        var x: f32 = 300;
        var v: f32 = -900;
        var furthest: f32 = 0;
        for (0..1500) |n| {
            const now = spring(x, v, omega, damping, uneven[n % uneven.len]);
            x = now[0];
            v = now[1];
            try testing.expect(std.math.isFinite(x) and std.math.isFinite(v));
            furthest = @max(furthest, @abs(x));
        }
        try testing.expect(furthest <= 300.0);
        try testing.expect(@abs(x) < 0.01 and @abs(v) < 0.1);
        // One long step lands where many short ones do.
        const one = spring(300, -900, omega, damping, 0.05);
        var many = [2]f32{ 300, -900 };
        for (0..50) |_| many = spring(many[0], many[1], omega, damping, 0.001);
        try testing.expect(@abs(one[0] - many[0]) < 0.05);
    };
}

test "a window that is moved or resized shakes its halo loose, and the halo gathers on it again" {
    var flight = Flight.init(5, 1.0, 1.0, 1);
    var win = win_a;
    _ = settle(&flight, &.{win}, 0xa, &even);
    var before: [layers]Rect = undefined;
    var widest: f32 = 0;
    // Dragged for half a second, then resized for a quarter.
    for (0..90) |n| {
        if (n < 60) {
            win.x += 11;
            win.y -= 5;
        } else {
            win.w += 9;
            win.h -= 4;
        }
        for (0..layers) |k| before[k] = flight.rect(k);
        flight.step(uneven[n % uneven.len], &.{win}, 0xa);
        var lo: f32 = std.math.floatMax(f32);
        var hi: f32 = -std.math.floatMax(f32);
        for (0..layers) |k| {
            const r = flight.rect(k);
            inline for (0..4) |i| try testing.expect(std.math.isFinite(r[i]));
            // Loose, but not lost, and never jumping.
            try testing.expect(@abs(r[0] - win.x) < 500 and @abs(r[1] - win.y) < 500);
            try testing.expect(@abs(r[2] - win.w) < 200 and @abs(r[3] - win.h) < 200);
            try testing.expect(@abs(r[0] - before[k][0]) < 120 and @abs(r[1] - before[k][1]) < 120);
            lo = @min(lo, r[0]);
            hi = @max(hi, r[0]);
        }
        widest = @max(widest, hi - lo);
    }
    // The layers were all over the place.
    try testing.expect(widest > 40.0);
    try testing.expect(!flight.solo());
    const steps = settle(&flight, &.{win}, 0xa, &uneven);
    try testing.expect(steps > 10 and steps < 400);
    try expectOn(&flight, win);
}

test "with no chaos a flight is straight and settles without overshooting" {
    var flight = Flight.init(5, 1.0, 0.0, 1);
    // Straight across: nothing should ever be beyond the new window.
    const b = WindowRect{ .x = 2300, .y = 900, .w = 1203, .h = 757, .address = 0xb };
    _ = settle(&flight, &.{ win_a, b }, 0xa, &even);
    for (0..600) |_| {
        flight.step(1.0 / 120.0, &.{ win_a, b }, 0xb);
        for (0..layers) |k| {
            const r = flight.rect(k);
            try testing.expect(r[0] >= 399.5 and r[0] <= 2300.5);
            try testing.expectEqual(@as(f32, 1203), r[2]);
        }
    }
    try expectOn(&flight, b);
}

test "a wild flight scatters the layers every way, and they still all land" {
    var flight = Flight.init(5, 1.0, 1.0, 1);
    const b = WindowRect{ .x = 2300, .y = 900, .w = 1203, .h = 757, .address = 0xb };
    _ = settle(&flight, &.{ win_a, b }, 0xa, &even);
    var widest: f32 = 0;
    var swelled = false;
    var steps: usize = 0;
    while (steps < 600) : (steps += 1) {
        flight.step(1.0 / 120.0, &.{ win_a, b }, 0xb);
        // Straight across, so any spread up and down is the throw's.
        var lo: f32 = std.math.floatMax(f32);
        var hi: f32 = -std.math.floatMax(f32);
        for (0..layers) |k| {
            const r = flight.rect(k);
            lo = @min(lo, r[1]);
            hi = @max(hi, r[1]);
            if (@abs(r[2] - 1203) > 8) swelled = true;
        }
        widest = @max(widest, hi - lo);
        if (steps > 10 and flight.solo()) break;
    }
    try testing.expect(widest > 300.0 and swelled);
    try testing.expect(steps < 330);
    try expectOn(&flight, b);
}

test "a layer in flight is printed on the focused window's own lattice" {
    const target = Rect{ 400, 900, 1203, 757 };
    const cells = [2]f32{ count(1203, 5), count(757, 5) };
    const step = [2]f32{ 1203 / cells[0], 757 / cells[1] };
    const offs = [_]Rect{ .{ 0.9, -1.4, 0.2, -0.7 }, .{ 2.6, 2.4, 0, 0 }, .{ -733.3, 412.9, 61.4, -38.2 }, .{ 55, 55, -3000, -3000 }, .{ 1e-3, 0, 4.9, 5.1 } };
    for (offs) |off| {
        const r = Rect{ target[0] + off[0], target[1] + off[1], @max(1.0, target[2] + off[2]), @max(1.0, target[3] + off[3]) };
        const print = registered(target, r, 5);
        inline for (0..2) |a| {
            // A whole number of the window's cells from it, and an odd
            // number of them across, each the window's own size.
            const along = (print.rect[a] - target[a]) / step[a];
            try testing.expect(@abs(along - @round(along)) < 1e-3);
            try testing.expectEqual(@as(f32, 1), @mod(print.n[a], 2.0));
            try testing.expect(print.n[a] >= 1);
            try testing.expect(@abs(print.rect[2 + a] / print.n[a] - step[a]) < 1e-4);
            // And as near where it is as the lattice allows.
            try testing.expect(@abs(print.rect[a] - r[a]) <= 0.5 * step[a] + 1e-3);
        }
    }
    // Within half a cell of the window it is printed on the window.
    try testing.expectEqual(target, registered(target, .{ 401.9, 898.2, 1205, 754 }, 5).rect);
}

test "a window that moves while layers are on their way carries them along" {
    var flight = Flight.init(5, 1.0, 1.0, 1);
    var b = win_b;
    _ = settle(&flight, &.{ win_a, b }, 0xa, &even);
    for (0..10) |_| flight.step(1.0 / 120.0, &.{ win_a, b }, 0xb);
    // One in flight and one yet to leave.
    var flying: ?usize = null;
    var waiting: ?usize = null;
    for (flight.layer, 0..) |l, k| {
        if (l.waiting and l.wait > 0.02) waiting = k;
        if (!l.waiting and !l.landed) flying = k;
    }
    const was_flying = flight.rect(flying.?);
    const was_waiting = flight.rect(waiting.?);
    const dt: f32 = 1.0 / 2000.0;
    b.x += 300;
    flight.step(dt, &.{ win_a, b }, 0xb);
    // The one in flight has gone with the window, bar its own motion in
    // that half millisecond; the one still on the old window has not.
    try testing.expect(@abs(flight.rect(flying.?)[0] - (was_flying[0] + 300)) < 4.0);
    try testing.expectEqual(was_waiting, flight.rect(waiting.?));
}

test "a layer waiting to leave rides with the window it is still on" {
    var flight = Flight.init(5, 1.0, 1.0, 1);
    var a = win_a;
    _ = settle(&flight, &.{ a, win_c }, 0xa, &even);
    flight.step(1.0 / 120.0, &.{ a, win_c }, 0xc);
    var waiting: ?usize = null;
    for (flight.layer, 0..) |l, k| {
        if (l.waiting and l.wait > 0.05) waiting = k;
    }
    a.x -= 50;
    flight.step(1.0 / 120.0, &.{ a, win_c }, 0xc);
    try testing.expectEqual(rectOf(a), flight.rect(waiting.?));
}

test "with nothing focused the tone sinks to nothing, and rises again when focus returns" {
    var flight = Flight.init(5, 1.0, 1.0, 1);
    _ = settle(&flight, &.{win_a}, 0xa, &even);
    try testing.expectEqual(@as(f32, 1), flight.gain);

    // The focused window is no longer on the strip.
    var steps: usize = 0;
    while (flight.gain > 0 and steps < 1000) : (steps += 1) flight.step(1.0 / 120.0, &.{win_b}, 0xa);
    try testing.expect(steps > 30 and steps < 80);
    try testing.expectEqual(@as(f32, 0), flight.gain);
    // It went out where it was.
    try testing.expectEqual(rectOf(win_a), flight.rect(0));

    flight.step(1.0 / 120.0, &.{win_b}, 0xb);
    try expectOn(&flight, win_b);
    _ = settle(&flight, &.{win_b}, 0xb, &even);
    try testing.expectEqual(@as(f32, 1), flight.gain);
}
