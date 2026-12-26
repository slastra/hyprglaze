const std = @import("std");
const c = @import("c");

const shader_log = std.log.scoped(.shader);
const palette_mod = @import("palette.zig");
const hypr = @import("hypr.zig");
const particles_mod = @import("../effects/particles/system.zig");

pub const max_windows = hypr.max_visible_windows;
pub const max_particles = particles_mod.max_particles;

const vertex_shader_source: [*:0]const u8 =
    \\#version 300 es
    \\precision highp float;
    \\void main() {
    \\    // Fullscreen triangle via gl_VertexID trick
    \\    // 3 vertices cover the entire clip space [-1,1]
    \\    vec2 pos = vec2(
    \\        float((gl_VertexID & 1) * 4 - 1),
    \\        float((gl_VertexID & 2) * 2 - 1)
    \\    );
    \\    gl_Position = vec4(pos, 0.0, 1.0);
    \\}
;

pub const ShaderProgram = struct {
    program: c.GLuint,
    vao: c.GLuint,

    // Uniform locations
    i_resolution: c.GLint,
    i_time: c.GLint,
    i_mouse: c.GLint,
    i_window: c.GLint,
    i_windows: [max_windows]c.GLint,
    i_window_count: c.GLint,
    i_transition: c.GLint,
    i_focused_index: c.GLint,
    i_prev_index: c.GLint,
    i_particles: [max_particles]c.GLint,
    i_particle_count: c.GLint,
    i_palette: [palette_mod.max_palette_colors]c.GLint,
    i_palette_size: c.GLint,
    i_palette_bg: c.GLint,
    i_palette_fg: c.GLint,
    i_wallpaper: c.GLint,
    i_wallpaper_size: c.GLint,
    i_has_wallpaper: c.GLint,
    i_wallpaper_fit: c.GLint,

    pub fn init(frag_source: [:0]const u8) !ShaderProgram {
        // Compile vertex shader
        const vert = c.glCreateShader(c.GL_VERTEX_SHADER);
        if (vert == 0) return error.CreateVertexShaderFailed;
        defer c.glDeleteShader(vert);

        const vert_src: [*c]const [*c]const u8 = @ptrCast(&vertex_shader_source);
        c.glShaderSource(vert, 1, vert_src, null);
        c.glCompileShader(vert);
        try checkShaderCompile(vert, "vertex");

        // Compile fragment shader
        const frag = c.glCreateShader(c.GL_FRAGMENT_SHADER);
        if (frag == 0) return error.CreateFragmentShaderFailed;
        defer c.glDeleteShader(frag);

        // Inject wallpaper uniforms after precision line (or after #version).
        const wallpaper_prelude = @embedFile("wallpaper_prelude.glsl");
        const frag_full = blk: {
            if (std.mem.indexOf(u8, frag_source, "uniform sampler2D iWallpaper;") != null) {
                const out = try std.heap.page_allocator.alloc(u8, frag_source.len + 1);
                @memcpy(out[0..frag_source.len], frag_source);
                out[out.len - 1] = 0;
                break :blk out;
            }
            const insert_pos: usize = pos: {
                if (std.mem.indexOf(u8, frag_source, "#version")) |ver_pos| {
                    const ver_nl = std.mem.indexOfPos(u8, frag_source, ver_pos, "\n") orelse break :pos 0;
                    // Prefer after precision declaration (GLES requires precision before float types).
                    if (std.mem.indexOfPos(u8, frag_source, ver_nl + 1, "precision")) |p_pos| {
                        if (std.mem.indexOfPos(u8, frag_source, p_pos, "\n")) |p_nl| {
                            break :pos p_nl + 1;
                        }
                    }
                    break :pos ver_nl + 1;
                }
                break :pos 0;
            };
            const out = try std.heap.page_allocator.alloc(u8, frag_source.len + wallpaper_prelude.len + 1);
            @memcpy(out[0..insert_pos], frag_source[0..insert_pos]);
            @memcpy(out[insert_pos .. insert_pos + wallpaper_prelude.len], wallpaper_prelude);
            @memcpy(out[insert_pos + wallpaper_prelude.len .. out.len - 1], frag_source[insert_pos..]);
            out[out.len - 1] = 0;
            break :blk out;
        };
        defer std.heap.page_allocator.free(frag_full);
        const frag_src_z: [*:0]const u8 = @ptrCast(frag_full.ptr);
        const frag_src: [*c]const [*c]const u8 = @ptrCast(&frag_src_z);
        c.glShaderSource(frag, 1, frag_src, null);
        c.glCompileShader(frag);
        try checkShaderCompile(frag, "fragment");

        // Link program. errdefer matters in a long-lived daemon: failed
        // shader hot-reloads recur, and each would otherwise leak a
        // program object.
        const program = c.glCreateProgram();
        if (program == 0) return error.CreateProgramFailed;
        errdefer c.glDeleteProgram(program);

        c.glAttachShader(program, vert);
        c.glAttachShader(program, frag);
        c.glLinkProgram(program);
        try checkProgramLink(program);

        // Create empty VAO (required for GLES 3.0 even with no vertex attribs)
        var vao: c.GLuint = 0;
        c.glGenVertexArrays(1, &vao);

        // Look up palette uniform locations
        var palette_locs: [palette_mod.max_palette_colors]c.GLint = undefined;
        var name_buf: [32]u8 = undefined;
        for (0..palette_mod.max_palette_colors) |i| {
            const name = std.mem.printSentinel(&name_buf, "iPalette[{d}]", .{i}, 0) catch unreachable;
            palette_locs[i] = c.glGetUniformLocation(program, name.ptr);
        }

        return .{
            .program = program,
            .vao = vao,
            .i_resolution = c.glGetUniformLocation(program, "iResolution"),
            .i_time = c.glGetUniformLocation(program, "iTime"),
            .i_mouse = c.glGetUniformLocation(program, "iMouse"),
            .i_window = c.glGetUniformLocation(program, "iWindow"),
            .i_windows = blk: {
                var locs: [max_windows]c.GLint = undefined;
                var win_name_buf: [32]u8 = undefined;
                for (0..max_windows) |i| {
                    const n = std.mem.printSentinel(&win_name_buf, "iWindows[{d}]", .{i}, 0) catch unreachable;
                    locs[i] = c.glGetUniformLocation(program, n.ptr);
                }
                break :blk locs;
            },
            .i_window_count = c.glGetUniformLocation(program, "iWindowCount"),
            .i_transition = c.glGetUniformLocation(program, "iTransition"),
            .i_focused_index = c.glGetUniformLocation(program, "iFocusedIndex"),
            .i_prev_index = c.glGetUniformLocation(program, "iPrevIndex"),
            .i_particles = blk2: {
                var locs2: [max_particles]c.GLint = undefined;
                var p_name_buf: [32]u8 = undefined;
                for (0..max_particles) |i| {
                    const n2 = std.mem.printSentinel(&p_name_buf, "iParticles[{d}]", .{i}, 0) catch unreachable;
                    locs2[i] = c.glGetUniformLocation(program, n2.ptr);
                }
                break :blk2 locs2;
            },
            .i_particle_count = c.glGetUniformLocation(program, "iParticleCount"),
            .i_palette = palette_locs,
            .i_palette_size = c.glGetUniformLocation(program, "iPaletteSize"),
            .i_palette_bg = c.glGetUniformLocation(program, "iPaletteBg"),
            .i_palette_fg = c.glGetUniformLocation(program, "iPaletteFg"),
            .i_wallpaper = c.glGetUniformLocation(program, "iWallpaper"),
            .i_wallpaper_size = c.glGetUniformLocation(program, "iWallpaperSize"),
            .i_has_wallpaper = c.glGetUniformLocation(program, "iHasWallpaper"),
            .i_wallpaper_fit = c.glGetUniformLocation(program, "iWallpaperFit"),
        };
    }


    pub fn setPalette(self: *const ShaderProgram, pal: *const palette_mod.Palette) void {
        c.glUseProgram(self.program);

        for (0..pal.color_count) |i| {
            if (self.i_palette[i] >= 0) {
                c.glUniform3f(self.i_palette[i], pal.colors[i].r, pal.colors[i].g, pal.colors[i].b);
            }
        }
        if (self.i_palette_size >= 0)
            c.glUniform1i(self.i_palette_size, @intCast(pal.color_count));
        if (self.i_palette_bg >= 0)
            c.glUniform3f(self.i_palette_bg, pal.background.r, pal.background.g, pal.background.b);
        if (self.i_palette_fg >= 0)
            c.glUniform3f(self.i_palette_fg, pal.foreground.r, pal.foreground.g, pal.foreground.b);
    }

    pub const WindowRect = struct {
        x: f32,
        y: f32,
        w: f32,
        h: f32,
        address: u64 = 0,
        /// Stays put through a workspace slide (Hyprland's pinned windows).
        pinned: bool = false,
    };

    pub const FrameUniforms = struct {
        width: f32,
        height: f32,
        time: f32,
        mouse_x: f32,
        mouse_y: f32,
        win_x: f32 = 0,
        win_y: f32 = 0,
        win_w: f32 = 0,
        win_h: f32 = 0,
        transition: f32 = 1.0,
        windows: [max_windows]WindowRect = undefined,
        window_count: u8 = 0,
        focused_index: i32 = -1,
        prev_index: i32 = -1,
        /// Launch fade, 0..1. Below 1 the frame is blended over `fade_bg`
        /// with a constant alpha, so every shader fades without knowing.
        fade: f32 = 1.0,
        fade_bg: [3]f32 = .{ 0.02, 0.02, 0.02 },
        has_wallpaper: bool = false,
        wallpaper_tex: c.GLuint = 0,
        wallpaper_w: f32 = 0,
        wallpaper_h: f32 = 0,
        wallpaper_fit: c_int = 0,
    };

    pub fn draw(self: *const ShaderProgram, u: FrameUniforms) void {
        c.glViewport(0, 0, @intFromFloat(u.width), @intFromFloat(u.height));
        // The fullscreen triangle covers every pixel, so the clear only
        // matters while fading: it is the background the frame is blended
        // onto. Alpha 1 — the EGL config has an alpha channel and a
        // translucent clear would show the compositor's own color through.
        const fading = u.fade < 1.0;
        if (fading) c.glClearColor(u.fade_bg[0], u.fade_bg[1], u.fade_bg[2], 1.0);
        c.glClear(c.GL_COLOR_BUFFER_BIT);

        c.glUseProgram(self.program);
        c.glBindVertexArray(self.vao);

        if (self.i_resolution >= 0)
            c.glUniform3f(self.i_resolution, u.width, u.height, 1.0);
        if (self.i_time >= 0)
            c.glUniform1f(self.i_time, u.time);
        if (self.i_mouse >= 0)
            c.glUniform4f(self.i_mouse, u.mouse_x, u.mouse_y, 0.0, 0.0);
        if (self.i_window >= 0)
            c.glUniform4f(self.i_window, u.win_x, u.win_y, u.win_w, u.win_h);
        if (self.i_transition >= 0)
            c.glUniform1f(self.i_transition, u.transition);
        if (self.i_focused_index >= 0)
            c.glUniform1i(self.i_focused_index, u.focused_index);
        if (self.i_prev_index >= 0)
            c.glUniform1i(self.i_prev_index, u.prev_index);

        // Upload all visible windows
        for (0..u.window_count) |i| {
            if (self.i_windows[i] >= 0) {
                c.glUniform4f(self.i_windows[i], u.windows[i].x, u.windows[i].y, u.windows[i].w, u.windows[i].h);
            }
        }
        if (self.i_window_count >= 0)
            c.glUniform1i(self.i_window_count, @intCast(u.window_count));

        // Wallpaper (optional): bind to texture unit 3.
        if (self.i_wallpaper >= 0) {
            c.glActiveTexture(c.GL_TEXTURE3);
            c.glBindTexture(c.GL_TEXTURE_2D, if (u.has_wallpaper) u.wallpaper_tex else 0);
            c.glUniform1i(self.i_wallpaper, 3);
        }
        if (self.i_wallpaper_size >= 0)
            c.glUniform2f(self.i_wallpaper_size, u.wallpaper_w, u.wallpaper_h);
        if (self.i_has_wallpaper >= 0)
            c.glUniform1i(self.i_has_wallpaper, if (u.has_wallpaper) @as(c_int, 1) else @as(c_int, 0));
        if (self.i_wallpaper_fit >= 0)
            c.glUniform1i(self.i_wallpaper_fit, u.wallpaper_fit);

        // Constant-alpha blend rather than SRC_ALPHA: the fragment alpha is
        // whatever the shader wrote (buddy passes a sprite's through), and
        // the fade must not depend on it. Effects that blend in their own
        // offscreen passes (milkdrop) do so in `upload`, before this, and
        // leave GL_BLEND off, which is the state this expects.
        if (fading) {
            c.glEnable(c.GL_BLEND);
            c.glBlendColor(0.0, 0.0, 0.0, u.fade);
            c.glBlendFunc(c.GL_CONSTANT_ALPHA, c.GL_ONE_MINUS_CONSTANT_ALPHA);
        }
        c.glDrawArrays(c.GL_TRIANGLES, 0, 3);
        if (fading) c.glDisable(c.GL_BLEND);

        if (self.i_wallpaper >= 0) {
            c.glActiveTexture(c.GL_TEXTURE3);
            c.glBindTexture(c.GL_TEXTURE_2D, 0);
            c.glActiveTexture(c.GL_TEXTURE0);
        }
    }

    /// Idempotent: glDelete* on handle 0 is a spec'd no-op, and handles
    /// are zeroed after deletion so a double deinit (e.g. deferred cleanup
    /// after a failed graphics rebuild) is harmless.
    pub fn deinit(self: *ShaderProgram) void {
        c.glDeleteVertexArrays(1, &self.vao);
        c.glDeleteProgram(self.program);
        self.vao = 0;
        self.program = 0;
    }
};

fn checkShaderCompile(shader: c.GLuint, label: []const u8) !void {
    var success: c.GLint = 0;
    c.glGetShaderiv(shader, c.GL_COMPILE_STATUS, &success);
    if (success == 0) {
        var log_buf: [2048]u8 = undefined;
        var log_len: c.GLsizei = 0;
        c.glGetShaderInfoLog(shader, 2048, &log_len, &log_buf);
        const msg: []const u8 = log_buf[0..@intCast(log_len)];
        shader_log.err("{s} shader compile error:\n{s}", .{ label, msg });
        return error.ShaderCompileFailed;
    }
}

fn checkProgramLink(program: c.GLuint) !void {
    var success: c.GLint = 0;
    c.glGetProgramiv(program, c.GL_LINK_STATUS, &success);
    if (success == 0) {
        var log_buf: [2048]u8 = undefined;
        var log_len: c.GLsizei = 0;
        c.glGetProgramInfoLog(program, 2048, &log_len, &log_buf);
        const msg: []const u8 = log_buf[0..@intCast(log_len)];
        shader_log.err("program link error:\n{s}", .{msg});
        return error.ProgramLinkFailed;
    }
}
