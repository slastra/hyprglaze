//! The GL side of the daemon: the EGL context, the fragment shader program,
//! the active effect, the theme palette bound into the shader, and the size
//! of the surface they draw on.
//!
//! Everything that tears the pipeline down or builds it back up goes through
//! here, so the ordering rules live in one place:
//!
//! - An effect's GL names belong to the context that was current when the
//!   effect created them (lazily, on its first `upload`). It is deinited
//!   while THAT context is still current — after the context is destroyed,
//!   GL reissues the same names to whatever is created next, and a late
//!   glDelete* would free the new owner's objects.
//! - `Effect.init` touches no GL, so the replacement effect is built before
//!   anything is torn down, and a failure leaves the old pipeline intact.
//! - A rebuilt surface is primed (drawn and swapped once) before the main
//!   loop waits on a frame callback; see `prime`.

const std = @import("std");
const c = @import("c");
const shm = @import("core/shm.zig");
const iohelp = @import("core/io_helper.zig");
const wayland = @import("core/wayland.zig");
const egl_mod = @import("core/egl.zig");
const shader_mod = @import("core/shader.zig");
const hypr = @import("core/hypr.zig");
const palette_mod = @import("core/palette.zig");
const transition = @import("core/transition.zig");
const config_mod = @import("core/config.zig");
const effects = @import("effects.zig");

const log = std.log.scoped(.hyprglaze);

const WindowRect = shader_mod.ShaderProgram.WindowRect;

/// What a frame draws besides the effect: the focus/cursor transition and
/// the window rects, both owned by the main loop.
pub const Scene = struct {
    trans: *const transition.TransitionState,
    windows: *const [hypr.max_visible_windows]WindowRect,
    window_count: u8,
};

const CachedImage = struct {
    pixels: []u8,
    w: c_int,
    h: c_int,
    shared: ?shm.SharedImage = null,
    owned: bool = true,
};

pub const Renderer = struct {
    allocator: std.mem.Allocator,
    /// main's config. The struct is replaced in place on a reload, so the
    /// pointer stays valid.
    cfg: *const config_mod.Config,
    egl: egl_mod.EglState,
    prog: shader_mod.ShaderProgram,
    /// Null only between `release` and the next `rebuild`, while there is no
    /// surface and so no context for an effect's GL names to live in.
    effect: ?effects.Effect,
    /// CLI name of the effect variant running (or, while released, last
    /// running). Static: comes from `Effect.cliNameOf`.
    effect_name: []const u8,
    pal: ?palette_mod.Palette,
    /// Expanded path of the loaded fragment shader, owned.
    shader_path: []const u8,
    monitor_name: ?[]u8 = null,
    /// Whether `egl` and `prog` are live.
    gl_live: bool,
    /// Surface size in BUFFER pixels, which on a scaled output are larger
    /// than the logical size the layer surface was configured with —
    /// glViewport, iResolution and the layout-to-surface transform all work
    /// in this one unit.
    width: f32,
    height: f32,
    scale: f32,
    /// Launch fade origin, on main's clock. Reset by every rebuild, so a
    /// rebuilt surface fades in from the background like a launch.
    fade_start: f64 = 0,
    /// The surface changed size (or was rebuilt), so window rects cached in
    /// surface space were flipped about a stale height. Consumed by main.
    rects_stale: bool = false,
    /// Bounded retries for a failed effect resize; see `resize`.
    resize_retries: u8 = 0,

    wallpaper_tex: c.GLuint = 0,
    wallpaper_w: f32 = 0,
    wallpaper_h: f32 = 0,
    wallpaper_fit: c_int = 0,
    wallpaper_path: ?[]u8 = null,
    wallpaper_context: ?[]u8 = null,
    pending_wallpaper_path: ?[]u8 = null,
    pending_wallpaper_context: ?[]u8 = null,
    pending_wallpaper_actual: ?[]u8 = null,
    image_cache: std.StringHashMapUnmanaged(CachedImage) = .{},
    /// Paths whose last background decode failed. Protected by the same lock
    /// as the image cache; lets `tickWallpaper` drop a stuck pending decode
    /// and retry when the workspace is shown again.
    decode_failed: std.StringHashMapUnmanaged(void) = .{},
    image_cache_mu: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    /// Background decode/preload workers. Detached threads increment this
    /// counter before spawning and decrement it on exit; `deinit` waits for
    /// it to reach zero before freeing the cache/allocator.
    active_workers: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),

    /// Build the pipeline on a configured surface with an EGL window: the
    /// context, the effect at the real buffer size, and the shader. main has
    /// already resolved and read the shader (`shader_path`, expanded; copied
    /// here) so that a bad path fails before Wayland is touched.
    pub fn init(
        allocator: std.mem.Allocator,
        cfg: *const config_mod.Config,
        wl: *wayland.WaylandState,
        pal: ?palette_mod.Palette,
        shader_path: []const u8,
        frag_source: [:0]const u8,
        monitor_name: ?[]const u8,
    ) !Renderer {
        var egl = egl_mod.EglState.init(wl.display, wl.egl_window.?) catch |err| {
            log.err("EGL init failed: {}", .{err});
            return err;
        };
        errdefer egl.deinit();

        const w: f32 = @floatFromInt(wl.buffer_width);
        const h: f32 = @floatFromInt(wl.buffer_height);
        const s = wl.scale();
        wl.resize_pending = false;
        wl.scale_changed = false;
        if (s != 1.0)
            log.info("rendering at {d}x{d} for a {d}x{d} surface (scale {d:.2})", .{
                wl.buffer_width, wl.buffer_height, wl.width, wl.height, s,
            });

        var effect = effects.Effect.init(cfg.effect, allocator, w, h, cfg) catch |err| {
            log.err("effect init failed: {}", .{err});
            return err;
        };
        errdefer effect.deinit();

        const path = try allocator.dupe(u8, shader_path);
        errdefer allocator.free(path);
        const mon_name: ?[]u8 = if (monitor_name) |m| try allocator.dupe(u8, m) else null;
        errdefer if (mon_name) |m| allocator.free(m);

        var prog = shader_mod.ShaderProgram.init(frag_source) catch |err| {
            log.err("shader compilation failed: {}", .{err});
            return err;
        };
        errdefer prog.deinit();
        if (pal) |*p| prog.setPalette(p);

        return .{
            .allocator = allocator,
            .cfg = cfg,
            .egl = egl,
            .prog = prog,
            .effect = effect,
            .effect_name = effect.cliNameOf(),
            .pal = pal,
            .shader_path = path,
            .monitor_name = mon_name,
            .gl_live = true,
            .width = w,
            .height = h,
            .scale = s,
        };
    }

    /// Effect, then program, then context: each GL object is released while
    /// the context that owns it is still current.
    pub fn deinit(self: *Renderer) void {
        // Workers touch the image cache and allocator, so they must be done
        // before any of that is torn down.
        self.waitWorkers();
        self.release();
        self.allocator.free(self.shader_path);
        if (self.monitor_name) |m| self.allocator.free(m);
        if (self.wallpaper_path) |p| self.allocator.free(p);
        self.wallpaper_path = null;
        if (self.wallpaper_context) |p| self.allocator.free(p);
        self.wallpaper_context = null;
        self.clearPendingWallpaper();
        var it = self.image_cache.iterator();
        while (it.next()) |entry| {
            self.allocator.free(entry.key_ptr.*);
            if (entry.value_ptr.shared) |*sh| {
                sh.close();
            } else if (entry.value_ptr.owned) {
                self.allocator.free(entry.value_ptr.pixels);
            }
        }
        self.image_cache.deinit(self.allocator);
        var fit = self.decode_failed.iterator();
        while (fit.next()) |entry| self.allocator.free(entry.key_ptr.*);
        self.decode_failed.deinit(self.allocator);
    }

    /// The running effect. Only valid while the pipeline is built, which is
    /// whenever the main loop is drawing.
    pub fn fx(self: *Renderer) *effects.Effect {
        return &self.effect.?;
    }

    pub fn palette(self: *const Renderer) ?*const palette_mod.Palette {
        return if (self.pal) |*p| p else null;
    }

    /// Drop the whole GL pipeline while its context is still current. For
    /// when the surface under the context is about to go (the output was
    /// lost, the Wayland connection died): the EGL surface sits on the
    /// wl_egl_window, so it has to be destroyed first. Idempotent; `rebuild`
    /// brings everything back.
    pub fn release(self: *Renderer) void {
        if (self.effect) |*e| e.deinit();
        self.effect = null;
        if (self.gl_live) {
            if (self.wallpaper_tex != 0) {
                c.glDeleteTextures(1, &self.wallpaper_tex);
                self.wallpaper_tex = 0;
            }
            self.prog.deinit();
            self.egl.deinit();
            self.gl_live = false;
        }
    }

    /// Rebuild the pipeline on `wl`'s current surface and prime it. The one
    /// recovery path: Wayland reconnect, output return, lost context, and a
    /// wedged swap chain all come through here. `why` is for the log.
    ///
    /// Order (see the file comment): fresh effect first, then the old effect
    /// while its context is current, then context and program, then install
    /// and upload. On error nothing is half-installed: the pipeline is left
    /// released and the caller is expected to exit.
    pub fn rebuild(self: *Renderer, wl: *wayland.WaylandState, scene: Scene, now: f64, why: []const u8) !void {
        self.rebuildInner(wl) catch |err| {
            log.err("graphics rebuild failed ({s}): {}", .{ why, err });
            return err;
        };
        self.width = @floatFromInt(wl.buffer_width);
        self.height = @floatFromInt(wl.buffer_height);
        self.scale = wl.scale();
        // The flags are consumed here; the effect was just built at the new
        // size.
        wl.resize_pending = false;
        wl.scale_changed = false;
        self.rects_stale = true;
        self.resize_retries = 0;
        self.fade_start = now;
        try self.prime(wl, scene);
    }

    fn rebuildInner(self: *Renderer, wl: *wayland.WaylandState) !void {
        var fresh = effects.Effect.init(
            self.effect_name,
            self.allocator,
            @floatFromInt(wl.buffer_width),
            @floatFromInt(wl.buffer_height),
            self.cfg,
        ) catch |err| {
            // Keeping the old effect is not an option: its GL names die with
            // the context below.
            log.err("effect '{s}' could not be rebuilt: {}", .{ self.effect_name, err });
            return err;
        };
        var fresh_installed = false;
        errdefer if (!fresh_installed) fresh.deinit();

        self.release();

        self.egl = try egl_mod.EglState.init(wl.display, wl.egl_window.?);
        errdefer self.egl.deinit();
        self.prog = try compileShader(self.allocator, self.shader_path);
        self.gl_live = true;
        if (self.pal) |*p| self.prog.setPalette(p);

        self.effect = fresh;
        fresh_installed = true;
        self.effect.?.upload(&self.prog);

        // Reload the wallpaper texture for the new GL context. If a
        // background decode for a newer wallpaper was in flight, keep that
        // target instead of reverting to the previous image: decoded pixels
        // are context-independent and will upload into the new context.
        const target_path = self.pending_wallpaper_path orelse self.wallpaper_path;
        const target_ctx = if (self.pending_wallpaper_path != null)
            self.pending_wallpaper_context
        else
            self.wallpaper_context;
        if (target_path) |wp| {
            const keep = self.allocator.dupe(u8, wp) catch {
                self.clearWallpaper();
                return;
            };
            defer self.allocator.free(keep);
            const keep_ctx = if (target_ctx) |cctx| self.allocator.dupe(u8, cctx) catch null else null;
            defer if (keep_ctx) |cctx| self.allocator.free(cctx);
            const old = self.wallpaper_path;
            const old_ctx = self.wallpaper_context;
            self.wallpaper_path = null;
            self.wallpaper_context = null;
            self.wallpaper_tex = 0;
            self.clearPendingWallpaper();
            self.loadWallpaper(keep, keep_ctx orelse "global") catch {
                // Restore the old path/context for a future retry.
                self.clearPendingWallpaper();
                self.wallpaper_path = old;
                self.wallpaper_context = old_ctx;
                return;
            };
            if (old) |o| self.allocator.free(o);
            if (old_ctx) |o| self.allocator.free(o);
        }
    }

    /// First frame on a fresh surface: draw and swap BEFORE waiting on a
    /// frame callback. A compositor sends no callbacks for a surface that has
    /// never committed a buffer, so requesting one first and then waiting for
    /// it in the loop deadlocks the daemon on a surface that never draws.
    /// The frame is at time 0 into the fade: the bare background, which the
    /// fade then rises out of.
    pub fn prime(self: *Renderer, wl: *wayland.WaylandState, scene: Scene) !void {
        self.fx().upload(&self.prog);
        try wl.requestFrame();
        self.draw(scene, 0.0, transition.fadeIn(0.0, self.cfg.fade_in));
        self.egl.swapBuffers() catch |err| log.warn("first swapBuffers on a new surface failed: {}", .{err});
    }

    /// Launch-fade level at `now` on main's clock.
    pub fn fadeAt(self: *const Renderer, now: f64) f32 {
        return transition.fadeIn(now - self.fade_start, self.cfg.fade_in);
    }

    pub fn draw(self: *Renderer, scene: Scene, time: f32, fade: f32) void {
        const trans = scene.trans;
        // Resolve focused / previously-focused window indices by address —
        // reliable during motion where smoothed iWindow.xy lags behind raw
        // positions.
        var focused_index: i32 = -1;
        var prev_index: i32 = -1;
        for (0..scene.window_count) |i| {
            const addr = scene.windows[i].address;
            if (addr == 0) continue;
            if (addr == trans.focused_address) focused_index = @intCast(i);
            if (addr == trans.prev_focused_address) prev_index = @intCast(i);
        }

        self.prog.draw(.{
            .width = self.width,
            .height = self.height,
            .time = time,
            .mouse_x = trans.current_cursor[0],
            .mouse_y = trans.current_cursor[1],
            .win_x = trans.current_win.x,
            .win_y = trans.current_win.y,
            .win_w = trans.current_win.w,
            .win_h = trans.current_win.h,
            .transition = trans.transition_progress,
            .windows = scene.windows.*,
            .window_count = scene.window_count,
            .focused_index = focused_index,
            .prev_index = prev_index,
            .fade = fade,
            .fade_bg = self.fadeBg(),
            .has_wallpaper = self.wallpaper_tex != 0,
            .wallpaper_tex = self.wallpaper_tex,
            .wallpaper_w = self.wallpaper_w,
            .wallpaper_h = self.wallpaper_h,
            .wallpaper_fit = self.wallpaper_fit,
        });
    }

    pub fn swap(self: *Renderer) !void {
        return self.egl.swapBuffers();
    }

    /// The color the launch fade starts from: the theme background, or a
    /// near-black when no theme is loaded.
    fn fadeBg(self: *const Renderer) [3]f32 {
        if (self.pal) |p| return .{ p.background.r, p.background.g, p.background.b };
        return .{ 0.02, 0.02, 0.02 };
    }

    /// Follow a change in the surface's buffer size or scale. Effects capture
    /// their bounds at init — milkdrop sizes its FBOs, swarm its flock layer — so
    /// any change to the buffer size rebuilds the effect, not just a scale
    /// change. Returns false when the effect rebuild failed and should be
    /// retried on a later frame (the Wayland flags are left set for that).
    pub fn resize(self: *Renderer, wl: *wayland.WaylandState) bool {
        const new_w: f32 = @floatFromInt(wl.buffer_width);
        const new_h: f32 = @floatFromInt(wl.buffer_height);
        const dims_changed = new_w != self.width or new_h != self.height;
        self.width = new_w;
        self.height = new_h;
        self.scale = wl.scale();
        // Window rects are cached in surface space, and the y-flip that
        // produced them used the OLD height. A resize emits no new watcher
        // snapshot, so without this they would stay flipped about the
        // previous surface for as long as no window happens to move.
        if (dims_changed) self.rects_stale = true;
        if (dims_changed and !self.resizeEffect()) {
            // A transient failure (an FBO allocation losing a race with
            // something else on the GPU) would otherwise strand the effect at
            // the old size for the life of the process, since nothing
            // re-raises the flag. Retry on the next frames, bounded so a
            // permanent failure does not spin.
            if (self.resize_retries < 3) {
                self.resize_retries += 1;
                return false;
            }
            log.err("effect stuck at the old size after {d} attempts", .{self.resize_retries});
        }
        self.resize_retries = 0;
        wl.resize_pending = false;
        wl.scale_changed = false;
        return true;
    }

    /// Re-init the running effect at the current size, in place. The context
    /// is live, so the old effect's GL names are released where they belong.
    ///
    /// The replacement is built from the live variant, not from
    /// `cfg.effect`: a reload that fell back to another effect leaves those
    /// two disagreeing. On failure the existing effect keeps running at the
    /// old size, which is wrong but visible, rather than taking the
    /// wallpaper down.
    fn resizeEffect(self: *Renderer) bool {
        const fresh = effects.Effect.init(self.effect_name, self.allocator, self.width, self.height, self.cfg) catch |err| {
            log.warn("effect resize to {d}x{d} failed: {} — keeping the old size", .{ self.width, self.height, err });
            return false;
        };
        self.install(fresh);
        return true;
    }

    fn install(self: *Renderer, fresh: effects.Effect) void {
        if (self.effect) |*old| old.deinit();
        self.effect = fresh;
        self.effect_name = fresh.cliNameOf();
    }

    fn resolvePath(self: *Renderer, path: []const u8) ![]u8 {
        if (path.len == 0) return error.EmptyPath;
        if (path[0] == '~') {
            const home_z = std.c.getenv("HOME") orelse return error.NoHome;
            const home = std.mem.span(home_z);
            if (path.len == 1) return try self.allocator.dupe(u8, home);
            if (path[1] == '/') return try std.fmt.allocPrint(self.allocator, "{s}{s}", .{ home, path[1..] });
        }
        if (std.fs.path.isAbsolute(path)) return try self.allocator.dupe(u8, path);
        const base = std.fs.path.dirname(self.cfg.config_path) orelse ".";
        return try std.fs.path.join(self.allocator, &.{ base, path });
    }

    fn spawnWorker(self: *Renderer, comptime func: anytype, args: anytype) bool {
        _ = self.active_workers.fetchAdd(1, .acq_rel);
        const t = std.Thread.spawn(.{}, func, args) catch {
            _ = self.active_workers.fetchSub(1, .release);
            return false;
        };
        t.detach();
        return true;
    }

    fn workerDone(self: *Renderer) void {
        _ = self.active_workers.fetchSub(1, .release);
    }

    fn waitWorkers(self: *Renderer) void {
        while (self.active_workers.load(.acquire) > 0) {
            iohelp.sleepNs(1 * std.time.ns_per_ms);
        }
    }

    fn lockCache(self: *Renderer) void {
        while (self.image_cache_mu.cmpxchgWeak(0, 1, .acquire, .monotonic) != null) std.atomic.spinLoopHint();
    }

    fn unlockCache(self: *Renderer) void {
        self.image_cache_mu.store(0, .release);
    }

    fn cacheGet(self: *Renderer, path: []const u8) ?CachedImage {
        self.lockCache();
        defer self.unlockCache();
        return self.image_cache.get(path);
    }

    fn markDecodeFailed(self: *Renderer, path: []const u8) void {
        self.lockCache();
        defer self.unlockCache();
        if (self.decode_failed.contains(path)) return;
        const key = self.allocator.dupe(u8, path) catch return;
        self.decode_failed.put(self.allocator, key, {}) catch self.allocator.free(key);
    }

    fn clearDecodeFailure(self: *Renderer, path: []const u8) void {
        self.lockCache();
        defer self.unlockCache();
        if (self.decode_failed.fetchRemove(path)) |kv| self.allocator.free(kv.key);
    }

    fn hasDecodeFailure(self: *Renderer, path: []const u8) bool {
        self.lockCache();
        defer self.unlockCache();
        return self.decode_failed.contains(path);
    }

    const DecodeRequest = struct {
        r: *Renderer,
        path: []u8,

        fn run(q: *DecodeRequest) void {
            defer q.r.workerDone();
            if (q.r.getOrDecodeImage(q.path)) |_| {
                q.r.clearDecodeFailure(q.path);
            } else |_| {
                q.r.markDecodeFailed(q.path);
            }
            q.r.allocator.free(q.path);
            q.r.allocator.destroy(q);
        }
    };

    /// Decode `path` on a tracked background thread. Returns false when the
    /// thread could not be spawned (caller may decode synchronously).
    pub fn decodeAsync(self: *Renderer, path: []const u8) bool {
        const p = self.allocator.dupe(u8, path) catch return false;
        const req = self.allocator.create(DecodeRequest) catch {
            self.allocator.free(p);
            return false;
        };
        req.* = .{ .r = self, .path = p };
        if (!self.spawnWorker(DecodeRequest.run, .{req})) {
            self.allocator.free(p);
            self.allocator.destroy(req);
            return false;
        }
        return true;
    }

    fn clearPendingWallpaper(self: *Renderer) void {
        if (self.pending_wallpaper_path) |p| self.allocator.free(p);
        self.pending_wallpaper_path = null;
        if (self.pending_wallpaper_context) |p| self.allocator.free(p);
        self.pending_wallpaper_context = null;
        if (self.pending_wallpaper_actual) |p| self.allocator.free(p);
        self.pending_wallpaper_actual = null;
    }

    fn clearWallpaper(self: *Renderer) void {
        if (self.wallpaper_tex != 0) {
            c.glDeleteTextures(1, &self.wallpaper_tex);
            self.wallpaper_tex = 0;
        }
        self.wallpaper_w = 0;
        self.wallpaper_h = 0;
        if (self.wallpaper_path) |p| {
            self.allocator.free(p);
            self.wallpaper_path = null;
        }
        if (self.wallpaper_context) |p| {
            self.allocator.free(p);
            self.wallpaper_context = null;
        }
        self.clearPendingWallpaper();
    }

    fn imageHash(path: []const u8) u64 {
        var hasher = std.hash.Wyhash.init(0);
        hasher.update("hyprglaze-img-v1");
        hasher.update(path);
        // include mtime/size when available so stale shm is not reused
        if (iohelp.statPath(path)) |st| {
            hasher.update(std.mem.asBytes(&st.size));
            hasher.update(std.mem.asBytes(&st.mtime_ns));
        }
        return hasher.final();
    }

    /// Insert `img` under `path` unless another thread already cached the
    /// same path. Returns the winning entry; on error the cache lock is
    /// always released and `cleanup` is closed/freed by the caller.
    fn insertCachedImage(self: *Renderer, path: []const u8, img: CachedImage) !CachedImage {
        self.lockCache();
        if (self.image_cache.get(path)) |existing| {
            self.unlockCache();
            return existing;
        }
        const key = self.allocator.dupe(u8, path) catch |err| {
            self.unlockCache();
            return err;
        };
        self.image_cache.put(self.allocator, key, img) catch |err| {
            self.unlockCache();
            self.allocator.free(key);
            return err;
        };
        self.unlockCache();
        return img;
    }

    fn getCachedImageIfReady(self: *Renderer, path: []const u8) ?CachedImage {
        if (self.cacheGet(path)) |img| return img;
        const h = imageHash(path);
        if (shm.openReady(h)) |hit| {
            const sh = hit.img;
            const img = CachedImage{ .pixels = sh.bytes(), .w = hit.w, .h = hit.h, .shared = sh, .owned = false };
            const stored = self.insertCachedImage(path, img) catch {
                var tmp = sh;
                tmp.close();
                return null;
            };
            if (stored.pixels.ptr != img.pixels.ptr) {
                // Another thread won the race; close our duplicate SHM handle.
                var tmp = sh;
                tmp.close();
            }
            return stored;
        }
        return null;
    }

    pub fn preloadImage(self: *Renderer, path: []const u8) void {
        _ = self.getOrDecodeImage(path) catch {};
    }

    pub fn getOrDecodeImage(self: *Renderer, path: []const u8) !CachedImage {
        if (self.cacheGet(path)) |img| {
            self.clearDecodeFailure(path);
            return img;
        }

        const img_hash = imageHash(path);

        // Try shared cache first (another process may have decoded it).
        if (shm.openReady(img_hash)) |hit| {
            const sh = hit.img;
            const img = CachedImage{ .pixels = sh.bytes(), .w = hit.w, .h = hit.h, .shared = sh, .owned = false };
            const stored = self.insertCachedImage(path, img) catch |err| {
                var tmp = sh;
                tmp.close();
                return err;
            };
            if (stored.pixels.ptr != img.pixels.ptr) {
                var tmp = sh;
                tmp.close();
            } else {
                log.info("image cached (shm hit): {s} ({d}x{d})", .{ path, hit.w, hit.h });
            }
            self.clearDecodeFailure(path);
            return stored;
        }

        var path_z_buf: [std.fs.max_path_bytes]u8 = undefined;
        if (path.len >= path_z_buf.len) return error.PathTooLong;
        @memcpy(path_z_buf[0..path.len], path);
        path_z_buf[path.len] = 0;
        const path_z: [*:0]const u8 = @ptrCast(&path_z_buf);

        var w: c_int = 0;
        var h: c_int = 0;
        var n: c_int = 0;
        c.stbi_set_flip_vertically_on_load_thread(0);
        const pixels = c.stbi_load(path_z, &w, &h, &n, 4);
        if (pixels == null) {
            log.warn("failed to decode image '{s}'", .{path});
            return error.WallpaperLoadFailed;
        }
        defer c.stbi_image_free(pixels);
        if (w <= 0 or h <= 0) return error.WallpaperLoadFailed;
        const size: usize = @as(usize, @intCast(w)) * @as(usize, @intCast(h)) * 4;

        // Publish/read via SHM so other monitor instances can reuse pixels.
        if (shm.createAndWrite(img_hash, @as([*]const u8, @ptrCast(pixels))[0..size], w, h)) |shared| {
            const sh = shared;
            const img = CachedImage{ .pixels = sh.bytes(), .w = w, .h = h, .shared = sh, .owned = false };
            const stored = self.insertCachedImage(path, img) catch |err| {
                var tmp = sh;
                tmp.close();
                return err;
            };
            if (stored.pixels.ptr != img.pixels.ptr) {
                var tmp = sh;
                tmp.close();
                self.clearDecodeFailure(path);
                return stored;
            }
            log.info("image cached (shm): {s} ({d}x{d})", .{ path, w, h });
            self.clearDecodeFailure(path);
            return stored;
        }

        // Fallback: local RAM copy
        const copy = try self.allocator.alloc(u8, size);
        @memcpy(copy, @as([*]const u8, @ptrCast(pixels))[0..size]);
        const img = CachedImage{ .pixels = copy, .w = w, .h = h, .shared = null, .owned = true };
        const stored = self.insertCachedImage(path, img) catch |err| {
            self.allocator.free(copy);
            return err;
        };
        if (stored.pixels.ptr != copy.ptr) {
            // Another thread won; free our duplicate local copy.
            self.allocator.free(copy);
            self.clearDecodeFailure(path);
            return stored;
        }
        log.info("image cached: {s} ({d}x{d})", .{ path, w, h });
        self.clearDecodeFailure(path);
        return stored;
    }

    const PreloadItem = struct {
        path: []u8,
    };

    fn preloadBatchThread(self: *Renderer, items: []PreloadItem) void {
        defer self.workerDone();
        defer {
            for (items) |it| self.allocator.free(it.path);
            self.allocator.free(items);
        }
        for (items) |it| {
            if (self.getOrDecodeImage(it.path)) |_| {
                self.clearDecodeFailure(it.path);
            } else |_| {
                self.markDecodeFailed(it.path);
            }
        }
    }

    fn preloadWorkspaceWallpaper(self: *Renderer, ws_id: i64, list: *std.ArrayList(PreloadItem)) void {
        const eff = config_mod.effectiveForMonitorWorkspace(self.cfg, self.monitor_name, ws_id);
        if (!eff.preload_wallpapers) return;

        var ws_buf: [16]u8 = undefined;
        const ws_key = std.fmt.bufPrint(&ws_buf, "{d}", .{ws_id}) catch return;
        var rc = config_mod.workspaceRotationForMonitor(self.cfg, self.allocator, self.monitor_name, ws_id) catch return;
        defer config_mod.freeRotationConfig(self.allocator, &rc);
        if (rc.wallpapers.len == 0) return;

        const actual = self.resolveWallpaperCandidate(rc.wallpapers, ws_key, 0, rc.wallpaper_order, rc.wallpaper_recursive) catch return;
        for (list.items) |it| {
            if (std.mem.eql(u8, it.path, actual)) {
                self.allocator.free(actual);
                return;
            }
        }
        list.append(self.allocator, .{ .path = actual }) catch {
            self.allocator.free(actual);
        };
    }

    /// Preload the wallpaper each workspace will show. Paths are resolved on
    /// the main thread with the same resolver/context key as the visible
    /// renderer so the cache actually warms the image that will be shown;
    /// the worker only decodes concrete paths (no config access).
    pub fn preloadWallpapersFromConfigAsync(self: *Renderer) void {
        var list: std.ArrayList(PreloadItem) = .empty;
        defer {
            for (list.items) |it| self.allocator.free(it.path);
            list.deinit(self.allocator);
        }

        // Preload the default workspaces and any explicitly configured ids
        // (including ids > 12), so a single `[workspace.N]` override does not
        // suppress preloading for every other workspace.
        var ws_id: i64 = 1;
        while (ws_id <= 12) : (ws_id += 1) self.preloadWorkspaceWallpaper(ws_id, &list);
        const cfg_ws_ids = config_mod.workspaceIds(self.cfg, self.allocator) catch null;
        defer if (cfg_ws_ids) |ids| self.allocator.free(ids);
        if (cfg_ws_ids) |ids| {
            for (ids) |id| {
                if (id < 1 or id > 12) self.preloadWorkspaceWallpaper(id, &list);
            }
        }

        if (list.items.len == 0) return;
        const items = list.toOwnedSlice(self.allocator) catch return;
        if (!self.spawnWorker(preloadBatchThread, .{ self, items })) {
            for (items) |it| self.allocator.free(it.path);
            self.allocator.free(items);
            return;
        }
    }

    pub fn preloadWallpapersFromConfig(self: *Renderer) void {
        self.preloadWallpapersFromConfigAsync();
    }

    fn wallpaperSeed(sources: []const []const u8, context_key: []const u8) u64 {
        var h = std.hash.Wyhash.init(0xC3A5_C85C_97CB_3127);
        const sig = std.mem.span(std.c.getenv("HYPRLAND_INSTANCE_SIGNATURE") orelse "nosig");
        h.update(sig);
        h.update("|");
        h.update(context_key);
        for (sources) |src| {
            h.update("|");
            h.update(src);
        }
        return h.final();
    }

    fn randomPick(seed: u64, step: usize, n: usize) usize {
        var h = std.hash.Wyhash.init(seed ^ @as(u64, @intCast(step)));
        return @intCast(h.final() % @as(u64, @intCast(n)));
    }

    /// Deterministic random pick per step, avoiding an immediate repeat of
    /// the previous step's actual pick. Replaying from step 0 keeps the
    /// result identical between display, preload, and monitor instances.
    fn randomNonRepeat(seed: u64, index: usize, n: usize) usize {
        if (n <= 1) return 0;
        var prev = randomPick(seed, 0, n);
        var i: usize = 1;
        while (i <= index) : (i += 1) {
            var p = randomPick(seed, i, n);
            if (p == prev) p = (p + 1) % n;
            prev = p;
        }
        return prev;
    }

    /// Resolve the concrete wallpaper for `step` from all configured sources
    /// (files and/or directories, optionally recursive). One resolver serves
    /// both display and preload so they always agree on the selected file.
    pub fn resolveWallpaperCandidate(
        self: *Renderer,
        sources: []const []const u8,
        context_key: []const u8,
        index: usize,
        order: config_mod.RotationOrder,
        recursive: bool,
    ) ![]u8 {
        var items: std.ArrayList(WallpaperItem) = .empty;
        defer {
            for (items.items) |it| self.allocator.free(it.name);
            items.deinit(self.allocator);
        }
        var saw_dir = false;

        for (sources) |source| {
            if (source.len == 0) continue;
            const resolved = try self.resolvePath(source);
            defer self.allocator.free(resolved);

            var dirs: std.ArrayList([]u8) = .empty;
            defer {
                for (dirs.items) |p_| self.allocator.free(p_);
                dirs.deinit(self.allocator);
            }
            const root_dup = try self.allocator.dupe(u8, resolved);
            dirs.append(self.allocator, root_dup) catch |err| {
                self.allocator.free(root_dup);
                return err;
            };
            var opened_dir = false;
            var di: usize = 0;
            while (di < dirs.items.len) : (di += 1) {
                const cur_dir_path = dirs.items[di];
                var cur = std.Io.Dir.cwd().openDir(iohelp.io(), cur_dir_path, .{ .iterate = true }) catch continue;
                defer cur.close(iohelp.io());
                if (di == 0) opened_dir = true;
                var it = cur.iterate();
                while (try it.next(iohelp.io())) |entry| {
                    if (entry.name.len == 0 or entry.name[0] == '.') continue;
                    if (entry.kind == .directory) {
                        if (!recursive) continue;
                        const sub = try std.fs.path.join(self.allocator, &.{ cur_dir_path, entry.name });
                        dirs.append(self.allocator, sub) catch |err| {
                            self.allocator.free(sub);
                            return err;
                        };
                        continue;
                    }
                    if (entry.kind != .file) continue;
                    if (!isImageFile(entry.name)) continue;
                    const full = try std.fs.path.join(self.allocator, &.{ cur_dir_path, entry.name });
                    var mtime: i128 = 0;
                    if (iohelp.statPath(full)) |st| mtime = st.mtime_ns;
                    try appendWallpaperItem(&items, self.allocator, full, mtime);
                }
            }
            if (opened_dir) {
                saw_dir = true;
            } else {
                // Not a directory: treat as a direct file path (or an
                // inaccessible path, which decode will report cleanly).
                var mtime: i128 = 0;
                if (iohelp.statPath(resolved)) |st| mtime = st.mtime_ns;
                try appendWallpaperItem(&items, self.allocator, try self.allocator.dupe(u8, resolved), mtime);
            }
        }
        if (items.items.len == 0) return if (saw_dir) error.NoWallpapersInDir else error.NoWallpapers;

        switch (order) {
            .descending => std.mem.sort(WallpaperItem, items.items, {}, wallpaperItemLessDesc),
            .newest => std.mem.sort(WallpaperItem, items.items, {}, wallpaperItemLessNewest),
            .oldest => std.mem.sort(WallpaperItem, items.items, {}, wallpaperItemLessOldest),
            else => std.mem.sort(WallpaperItem, items.items, {}, wallpaperItemLessAsc),
        }

        const n = items.items.len;
        const seed = wallpaperSeed(sources, context_key);
        const pick: usize = switch (order) {
            .ascending, .descending, .newest, .oldest => index % n,
            .random_shuffle => blk: {
                // Deterministic full-cycle shuffle (Fisher-Yates seeded per
                // session/source/context/cycle), reshuffled each cycle.
                const cycle = index / n;
                const pos = index % n;
                const cycle_seed = seed ^ (@as(u64, @intCast(cycle)) *% 0x9E37_79B9_7F4A_7C15);
                var prng = std.Random.DefaultPrng.init(cycle_seed);
                var i: usize = n - 1;
                while (i > 0) : (i -= 1) {
                    const j = prng.random().uintLessThan(usize, i + 1);
                    std.mem.swap(WallpaperItem, &items.items[i], &items.items[j]);
                }
                break :blk pos;
            },
            .random, .default => randomNonRepeat(seed, index, n),
        };
        return try self.allocator.dupe(u8, items.items[pick].name);
    }

    fn isImageFile(name: []const u8) bool {
        const ext = std.fs.path.extension(name);
        const e = ext;
        return std.ascii.eqlIgnoreCase(e, ".jpg") or std.ascii.eqlIgnoreCase(e, ".jpeg") or
            std.ascii.eqlIgnoreCase(e, ".png") or std.ascii.eqlIgnoreCase(e, ".webp") or
            std.ascii.eqlIgnoreCase(e, ".bmp");
    }

    fn uploadWallpaperImage(self: *Renderer, path: []const u8, context_key: []const u8, img: CachedImage) !void {
        // Allocate the new path/context before touching live state so an OOM
        // leaves the current wallpaper intact.
        const new_path = try self.allocator.dupe(u8, path);
        errdefer self.allocator.free(new_path);
        const new_ctx = try self.allocator.dupe(u8, context_key);
        errdefer self.allocator.free(new_ctx);

        var tex: c.GLuint = 0;
        c.glGenTextures(1, &tex);
        if (tex == 0) return error.TextureCreateFailed;
        c.glBindTexture(c.GL_TEXTURE_2D, tex);
        c.glTexParameteri(c.GL_TEXTURE_2D, c.GL_TEXTURE_MIN_FILTER, c.GL_LINEAR);
        c.glTexParameteri(c.GL_TEXTURE_2D, c.GL_TEXTURE_MAG_FILTER, c.GL_LINEAR);
        const wrap: c_int = if (self.wallpaper_fit == 3) c.GL_REPEAT else c.GL_CLAMP_TO_EDGE;
        c.glTexParameteri(c.GL_TEXTURE_2D, c.GL_TEXTURE_WRAP_S, wrap);
        c.glTexParameteri(c.GL_TEXTURE_2D, c.GL_TEXTURE_WRAP_T, wrap);
        c.glTexImage2D(c.GL_TEXTURE_2D, 0, c.GL_RGBA, img.w, img.h, 0, c.GL_RGBA, c.GL_UNSIGNED_BYTE, img.pixels.ptr);
        c.glBindTexture(c.GL_TEXTURE_2D, 0);

        // Commit: replace the old texture and path/context. Pending state is
        // owned by the caller and cleared after a successful upload.
        if (self.wallpaper_tex != 0) c.glDeleteTextures(1, &self.wallpaper_tex);
        self.wallpaper_tex = tex;
        self.wallpaper_w = @floatFromInt(img.w);
        self.wallpaper_h = @floatFromInt(img.h);
        if (self.wallpaper_path) |old| self.allocator.free(old);
        self.wallpaper_path = new_path;
        if (self.wallpaper_context) |old| self.allocator.free(old);
        self.wallpaper_context = new_ctx;
    }

    /// `path` must already be a concrete image path (resolved by
    /// `resolveWallpaperCandidate`); directories are handled there so every
    /// caller/preload uses the same selection.
    fn loadWallpaper(self: *Renderer, path: []const u8, context_key: []const u8) !void {
        if (path.len == 0) {
            self.clearWallpaper();
            return;
        }
        // Same resolved image already displayed: keep the texture even if
        // the call came from a different workspace/context key. Keep a
        // pending decode only when it belongs to the same workspace (an
        // effect rotation on that workspace must not cancel its deferred
        // wallpaper); a different workspace's pending state is stale.
        if (self.wallpaper_path) |p| {
            if (std.mem.eql(u8, p, path) and self.wallpaper_tex != 0) {
                self.clearDecodeFailure(path);
                // This request is already satisfied; any in-flight decode is
                // stale and must not replace the displayed image later.
                self.clearPendingWallpaper();
                return;
            }
        }
        // A previous background decode failed: retry this path now instead
        // of leaving the pending state stuck forever.
        if (self.hasDecodeFailure(path)) {
            self.clearDecodeFailure(path);
            self.clearPendingWallpaper();
        } else if (self.pending_wallpaper_actual) |ap| {
            // Same image already decoding in the background: don't restart it.
            if (std.mem.eql(u8, ap, path)) return;
        }

        // Fast path: already decoded/shared-ready
        if (self.getCachedImageIfReady(path)) |img| {
            try self.uploadWallpaperImage(path, context_key, img);
            self.clearPendingWallpaper();
            log.info("wallpaper loaded: {s} ({d}x{d})", .{ path, img.w, img.h });
            return;
        }

        // Not ready: remember pending and decode in background.
        self.clearPendingWallpaper();
        const p = try self.allocator.dupe(u8, path);
        errdefer self.allocator.free(p);
        const ck = try self.allocator.dupe(u8, context_key);
        errdefer self.allocator.free(ck);
        const actual = try self.allocator.dupe(u8, path);
        errdefer self.allocator.free(actual);
        self.pending_wallpaper_path = p;
        self.pending_wallpaper_context = ck;
        self.pending_wallpaper_actual = actual;

        if (self.decodeAsync(path)) return;
        // Thread spawn failed: decode synchronously rather than leaving the
        // workspace without a wallpaper.
        const img = self.getOrDecodeImage(path) catch |err| {
            self.clearPendingWallpaper();
            return err;
        };
        self.uploadWallpaperImage(path, context_key, img) catch |err| {
            self.clearPendingWallpaper();
            return err;
        };
        self.clearPendingWallpaper();
    }

    pub fn setWallpaperFit(self: *Renderer, fit: []const u8) void {
        const v: c_int = if (std.ascii.eqlIgnoreCase(fit, "cover"))
            1
        else if (std.ascii.eqlIgnoreCase(fit, "contain"))
            2
        else if (std.ascii.eqlIgnoreCase(fit, "tile"))
            3
        else
            0; // fill
        if (v == self.wallpaper_fit) return;
        self.wallpaper_fit = v;
        if (self.gl_live and self.wallpaper_tex != 0) {
            c.glBindTexture(c.GL_TEXTURE_2D, self.wallpaper_tex);
            const wrap: c_int = if (v == 3) c.GL_REPEAT else c.GL_CLAMP_TO_EDGE;
            c.glTexParameteri(c.GL_TEXTURE_2D, c.GL_TEXTURE_WRAP_S, wrap);
            c.glTexParameteri(c.GL_TEXTURE_2D, c.GL_TEXTURE_WRAP_T, wrap);
            c.glBindTexture(c.GL_TEXTURE_2D, 0);
        }
    }

    pub fn setWallpaper(self: *Renderer, path: ?[]const u8, context_key: []const u8) void {
        if (path) |p| {
            if (p.len == 0) {
                self.clearWallpaper();
                return;
            }
            self.loadWallpaper(p, context_key) catch |err| {
                log.warn("wallpaper load failed for '{s}': {}", .{ p, err });
            };
        } else {
            self.clearWallpaper();
        }
    }

    pub fn tickWallpaper(self: *Renderer) void {
        const p = self.pending_wallpaper_path orelse return;
        const ck = self.pending_wallpaper_context orelse return;
        const actual = self.pending_wallpaper_actual orelse return;
        // The background decoder inserts into the in-memory cache when done;
        // polling that avoids an SHM open/stat syscall per frame.
        const img = self.cacheGet(actual) orelse {
            if (self.hasDecodeFailure(actual)) {
                log.warn("wallpaper decode failed: {s}", .{actual});
                self.clearPendingWallpaper();
            }
            return;
        };
        self.uploadWallpaperImage(p, ck, img) catch return;
        log.info("wallpaper ready: {s}", .{actual});
        self.clearPendingWallpaper();
    }

    /// Apply the renderer half of a config reload: theme, effect (always
    /// re-initialised, so per-effect params apply even when the effect name
    /// is unchanged), and shader. `old` is the config still in force, `new`
    /// the one being loaded; the caller commits `new` only on success.
    /// Everything fallible (palette load, effect init, shader compile) is
    /// prepared before any live state is replaced, so a failed reload leaves
    /// the running pipeline intact.
    pub fn applyConfig(self: *Renderer, old: *const config_mod.Config, new: *const config_mod.Config, force: bool) !void {
        // Build the replacement effect first; this is the most likely
        // failure point (bad name/params).
        var fresh = effects.Effect.init(new.effect, self.allocator, self.width, self.height, new) catch |err| {
            log.warn("effect '{s}' failed: {} — keeping the current effect", .{ new.effect, err });
            return err;
        };
        errdefer fresh.deinit();

        var new_pal = self.pal;
        const theme_changed = force or !strEql(old.theme, new.theme);
        if (theme_changed) {
            if (new.theme) |theme_name| {
                new_pal = palette_mod.loadTheme(self.allocator, theme_name) catch |err| {
                    log.warn("theme '{s}' failed: {} — keeping the current theme", .{ theme_name, err });
                    return err;
                };
            } else {
                new_pal = null;
            }
        }

        // Shader — explicit config, else the new effect's default.
        const desired = if (new.shader.len > 0) new.shader else fresh.defaultShader();
        const new_path = try config_mod.expandHome(self.allocator, desired);
        errdefer self.allocator.free(new_path);

        var new_prog: ?shader_mod.ShaderProgram = null;
        const shader_changed = force or !std.mem.eql(u8, new_path, self.shader_path);
        if (shader_changed) {
            new_prog = try compileShader(self.allocator, new_path);
            if (new_pal) |*p| new_prog.?.setPalette(p);
        } else {
            if (new_pal) |*p| self.prog.setPalette(p);
        }

        // Commit. From here on nothing can fail.
        const name_changed = !std.mem.eql(u8, old.effect, new.effect);
        self.install(fresh);
        log.info("effect {s}: {s}", .{ if (name_changed) "switched" else "reloaded", new.effect });
        if (theme_changed) {
            self.pal = new_pal;
            log.info("theme reloaded: {s}", .{new.theme orelse "(none)"});
        }
        if (new_prog) |prog| {
            self.prog.deinit();
            self.prog = prog;
            self.allocator.free(self.shader_path);
            self.shader_path = new_path;
            log.info("shader reloaded: {s}", .{new_path});
        } else {
            self.allocator.free(new_path);
        }
    }

};

const WallpaperItem = struct {
    name: []u8,
    mtime: i128 = 0,
};

fn appendWallpaperItem(items: *std.ArrayList(WallpaperItem), allocator: std.mem.Allocator, name: []u8, mtime: i128) !void {
    for (items.items) |it| {
        if (std.mem.eql(u8, it.name, name)) {
            allocator.free(name);
            return;
        }
    }
    items.append(allocator, .{ .name = name, .mtime = mtime }) catch |err| {
        allocator.free(name);
        return err;
    };
}

fn wallpaperPathOrder(a: []const u8, b: []const u8) std.math.Order {
    const folded = std.ascii.orderIgnoreCase(a, b);
    if (folded != .eq) return folded;
    return std.mem.order(u8, a, b);
}

fn wallpaperItemLessAsc(_: void, a: WallpaperItem, b: WallpaperItem) bool {
    return wallpaperPathOrder(a.name, b.name) == .lt;
}

fn wallpaperItemLessDesc(_: void, a: WallpaperItem, b: WallpaperItem) bool {
    return wallpaperPathOrder(b.name, a.name) == .lt;
}

fn wallpaperItemLessNewest(_: void, a: WallpaperItem, b: WallpaperItem) bool {
    if (a.mtime != b.mtime) return a.mtime > b.mtime;
    return wallpaperPathOrder(a.name, b.name) == .lt;
}

fn wallpaperItemLessOldest(_: void, a: WallpaperItem, b: WallpaperItem) bool {
    if (a.mtime != b.mtime) return a.mtime < b.mtime;
    return wallpaperPathOrder(a.name, b.name) == .lt;
}

fn strEql(a: ?[]const u8, b: ?[]const u8) bool {
    if (a == null and b == null) return true;
    if (a == null or b == null) return false;
    return std.mem.eql(u8, a.?, b.?);
}

fn compileShader(allocator: std.mem.Allocator, path: []const u8) !shader_mod.ShaderProgram {
    const source = try loadShaderFile(allocator, path);
    defer allocator.free(source);
    return shader_mod.ShaderProgram.init(source);
}

/// Read a fragment shader: CWD-relative or absolute, else from the system
/// data dir (see `iohelp.resolveDataPath`).
pub fn loadShaderFile(allocator: std.mem.Allocator, path: []const u8) ![:0]const u8 {
    var resolve_buf: [512]u8 = undefined;
    const resolved = iohelp.resolveDataPath(path, &resolve_buf) orelse path;
    return iohelp.readFileAlloc0(allocator, resolved, 1024 * 1024);
}
