const std = @import("std");

/// Returns the process-global synchronous Io. Cheap; safe to call per-op.
/// Used by every site that touches the new std.Io.File / std.Io.Dir APIs
/// to avoid threading an Io parameter through every function signature.
pub fn io() std.Io {
    return std.Io.Threaded.global_single_threaded.io();
}

const Timespec = extern struct { sec: i64, nsec: i64 };
extern "c" fn clock_gettime(clk_id: i32, tp: *Timespec) c_int;
extern "c" fn nanosleep(req: *const Timespec, rem: ?*Timespec) c_int;

/// Sleep `ns` nanoseconds.
pub fn sleepNs(ns: u64) void {
    const sec: i64 = @intCast(ns / std.time.ns_per_s);
    const nsec: i64 = @intCast(ns % std.time.ns_per_s);
    _ = nanosleep(&.{ .sec = sec, .nsec = nsec }, null);
}

/// Monotonic-clock nanoseconds.
pub fn nowNs() u64 {
    var ts: Timespec = .{ .sec = 0, .nsec = 0 };
    _ = clock_gettime(1, &ts); // CLOCK_MONOTONIC
    return @as(u64, @intCast(ts.sec)) * std.time.ns_per_s + @as(u64, @intCast(ts.nsec));
}

/// Wall-clock nanoseconds (CLOCK_REALTIME), comparable to file mtimes.
pub fn nowRealtimeNs() i128 {
    var ts: Timespec = .{ .sec = 0, .nsec = 0 };
    _ = clock_gettime(0, &ts); // CLOCK_REALTIME
    return @as(i128, ts.sec) * std.time.ns_per_s + @as(i128, ts.nsec);
}

pub const StatInfo = struct {
    size: u64,
    mtime_ns: i128,
};

/// Thread-safe path stat (statx). Used by background decode/preload workers
/// so they never touch the process-global single-threaded Io instance.
pub fn statPath(path: []const u8) ?StatInfo {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    if (path.len >= buf.len) return null;
    @memcpy(buf[0..path.len], path);
    buf[path.len] = 0;
    const path_z: [*:0]const u8 = @ptrCast(&buf);
    var stx: std.os.linux.Statx = undefined;
    const mask = std.os.linux.STATX{ .SIZE = true, .MTIME = true };
    if (std.c.statx(std.os.linux.AT.FDCWD, path_z, 0, mask, &stx) != 0) return null;
    return .{
        .size = stx.size,
        .mtime_ns = @as(i128, stx.mtime.sec) * std.time.ns_per_s + @as(i128, stx.mtime.nsec),
    };
}

/// Thread-safe fd stat (statx with AT_EMPTY_PATH).
pub fn statFd(fd: c_int) ?StatInfo {
    var stx: std.os.linux.Statx = undefined;
    const mask = std.os.linux.STATX{ .SIZE = true, .MTIME = true };
    if (std.c.statx(fd, "", std.os.linux.AT.EMPTY_PATH, mask, &stx) != 0) return null;
    return .{
        .size = stx.size,
        .mtime_ns = @as(i128, stx.mtime.sec) * std.time.ns_per_s + @as(i128, stx.mtime.nsec),
    };
}

/// Minimal monotonic timer.
pub const Timer = struct {
    start_ns: u64,

    pub fn start() !Timer {
        return .{ .start_ns = nowNs() };
    }

    pub fn read(self: *const Timer) u64 {
        return nowNs() - self.start_ns;
    }

    pub fn reset(self: *Timer) void {
        self.start_ns = nowNs();
    }
};

// File helpers. Paths may be absolute or relative to the CWD: std's
// `*Absolute` variants only assert the path is absolute before opening it
// from the CWD, and that assert is a crash on a user-supplied relative path
// (`--config ./foo.toml`, a relative shader in the config).

/// Read up to `max_size` bytes of a file into a new allocation.
pub fn readFileAlloc(
    allocator: std.mem.Allocator,
    path: []const u8,
    max_size: usize,
) ![]u8 {
    return readFileSentinel(allocator, path, max_size, null);
}

/// Read a file into a null-terminated buffer (for GLSL source, etc.).
pub fn readFileAlloc0(
    allocator: std.mem.Allocator,
    path: []const u8,
    max_size: usize,
) ![:0]u8 {
    return readFileSentinel(allocator, path, max_size, 0);
}

fn readFileSentinel(
    allocator: std.mem.Allocator,
    path: []const u8,
    max_size: usize,
    comptime sentinel: ?u8,
) !(if (sentinel) |s| [:s]u8 else []u8) {
    const i = io();
    const file = try std.Io.Dir.cwd().openFile(i, path, .{});
    defer file.close(i);

    const size = try file.length(i);
    if (size > max_size) return error.FileTooLarge;

    const buf = if (sentinel) |s|
        try allocator.allocSentinel(u8, @intCast(size), s)
    else
        try allocator.alloc(u8, @intCast(size));
    errdefer allocator.free(buf);
    _ = try file.readPositionalAll(i, buf, 0);
    return buf;
}

pub fn writeFile(path: []const u8, data: []const u8) !void {
    const i = io();
    const file = try std.Io.Dir.cwd().createFile(i, path, .{});
    defer file.close(i);
    try file.writeStreamingAll(i, data);
}

pub fn rename(old: []const u8, new: []const u8) !void {
    const cwd = std.Io.Dir.cwd();
    try std.Io.Dir.rename(cwd, old, cwd, new, io());
}

/// mkdir -p.
pub fn makePath(path: []const u8) !void {
    try std.Io.Dir.cwd().createDirPath(io(), path);
}

pub fn deleteFile(path: []const u8) !void {
    try std.Io.Dir.cwd().deleteFile(io(), path);
}

pub fn exists(path: []const u8) bool {
    std.Io.Dir.cwd().access(io(), path, .{}) catch return false;
    return true;
}

fn existsJoined(buf: *[512]u8, a: []const u8, b: []const u8, c: []const u8) ?[]const u8 {
    const full = std.fmt.bufPrint(buf, "{s}/{s}/{s}", .{ a, b, c }) catch return null;
    return if (exists(full)) full else null;
}

/// Resolve a shipped data file (shader, sprite): as given if it exists
/// (relative to the CWD, or absolute), else under XDG/system data dirs.
/// Null when neither exists.
pub fn resolveDataPath(path: []const u8, buf: *[512]u8) ?[]const u8 {
    if (exists(path)) return path;
    if (std.fs.path.isAbsolute(path)) return null;

    // Explicit config/CLI overrides
    if (resolveOverrideDir(path, buf)) |p| return p;

    // XDG_DATA_HOME or ~/.local/share
    if (std.c.getenv("XDG_DATA_HOME")) |xdg_z| {
        const xdg = std.mem.span(xdg_z);
        if (xdg.len > 0) {
            if (existsJoined(buf, xdg, "hyprglaze", path)) |p| return p;
        }
    } else if (std.c.getenv("HOME")) |home_z| {
        const home = std.mem.span(home_z);
        const full = std.fmt.bufPrint(buf, "{s}/.local/share/hyprglaze/{s}", .{ home, path }) catch null;
        if (full) |p| if (exists(p)) return p;
    }

    // XDG_DATA_DIRS (default: /usr/local/share:/usr/share)
    const data_dirs_z = std.c.getenv("XDG_DATA_DIRS");
    const data_dirs = if (data_dirs_z) |z| std.mem.span(z) else "/usr/local/share:/usr/share";
    var it = std.mem.splitScalar(u8, data_dirs, ':');
    while (it.next()) |dir| {
        if (dir.len == 0) continue;
        const full = std.fmt.bufPrint(buf, "{s}/hyprglaze/{s}", .{ dir, path }) catch continue;
        if (exists(full)) return full;
    }

    // Explicit fallbacks for common prefixes.
    const fallbacks = [_][]const u8{ "/usr/local/share", "/usr/share" };
    for (fallbacks) |dir| {
        const full = std.fmt.bufPrint(buf, "{s}/hyprglaze/{s}", .{ dir, path }) catch continue;
        if (exists(full)) return full;
    }

    return null;
}

test "file helpers take relative paths" {
    // The test runner's CWD is the build root.
    const data = try readFileAlloc(std.testing.allocator, "build.zig.zon", 1 << 20);
    defer std.testing.allocator.free(data);
    try std.testing.expect(std.mem.indexOf(u8, data, ".name = .hyprglaze") != null);
    try std.testing.expect(exists("./build.zig"));
    var buf: [512]u8 = undefined;
    try std.testing.expectEqualStrings("shaders/flux.frag", resolveDataPath("shaders/flux.frag", &buf).?);
    try std.testing.expect(resolveDataPath("/nonexistent/x.frag", &buf) == null);
}

// libc shims, shared across modules so each one doesn't redeclare the externs.
var shader_dir_override: ?[]const u8 = null;
var sprite_dir_override: ?[]const u8 = null;

pub fn setAssetDirs(shader_dir: ?[]const u8, sprite_dir: ?[]const u8) void {
    shader_dir_override = shader_dir;
    sprite_dir_override = sprite_dir;
}

fn resolveOverrideDir(path: []const u8, buf: *[512]u8) ?[]const u8 {
    if (std.mem.startsWith(u8, path, "shaders/")) {
        const dir = shader_dir_override orelse return null;
        const rest = path["shaders/".len..];
        const full = std.fmt.bufPrint(buf, "{s}/{s}", .{ dir, rest }) catch return null;
        return if (exists(full)) full else null;
    }
    if (std.mem.startsWith(u8, path, "sprites/")) {
        const dir = sprite_dir_override orelse return null;
        const rest = path["sprites/".len..];
        const full = std.fmt.bufPrint(buf, "{s}/{s}", .{ dir, rest }) catch return null;
        return if (exists(full)) full else null;
    }
    return null;
}

pub const libc = struct {
    pub extern "c" fn close(fd: c_int) c_int;
    pub extern "c" fn socket(domain: c_int, sock_type: c_int, protocol: c_int) c_int;
    pub extern "c" fn connect(fd: c_int, addr: *const anyopaque, addrlen: u32) c_int;
    pub extern "c" fn shutdown(fd: c_int, how: c_int) c_int;
    pub extern "c" fn popen(cmd: [*:0]const u8, mode: [*:0]const u8) ?*anyopaque;
    pub extern "c" fn pclose(stream: *anyopaque) c_int;
    pub extern "c" fn fread(ptr: [*]u8, size: usize, nmemb: usize, stream: *anyopaque) usize;
    pub const SHUT_RDWR: c_int = 2;
};

/// Auto-detect the user's default PulseAudio sink and write its `.monitor`
/// source name into `buf`. Returns the length, or 0 on failure.
/// Used by effects/audio.zig.
pub fn autoDetectPulseMonitor(buf: *[256]u8) u16 {
    const stream = libc.popen("pactl get-default-sink 2>/dev/null", "r") orelse return 0;
    defer _ = libc.pclose(stream);

    var read_buf: [200]u8 = undefined;
    const n = libc.fread(@ptrCast(&read_buf), 1, read_buf.len, stream);
    if (n == 0) return 0;

    var len = n;
    while (len > 0 and (read_buf[len - 1] == '\n' or read_buf[len - 1] == '\r')) len -= 1;
    if (len == 0) return 0;

    const suffix = ".monitor";
    if (len + suffix.len >= buf.len) return 0;
    @memcpy(buf[0..len], read_buf[0..len]);
    @memcpy(buf[len .. len + suffix.len], suffix);
    return @intCast(len + suffix.len);
}
