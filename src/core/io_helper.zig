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

fn isFile(path: []const u8) bool {
    const st = std.Io.Dir.cwd().statFile(io(), path, .{}) catch return false;
    return st.kind == .file;
}

fn getenvSlice(name: [*:0]const u8) ?[]const u8 {
    const z = std.c.getenv(name) orelse return null;
    return std.mem.span(z);
}

fn absoluteNonEmpty(path: ?[]const u8) ?[]const u8 {
    const p = path orelse return null;
    if (p.len == 0 or !std.fs.path.isAbsolute(p)) return null;
    return p;
}

fn checkDataDir(buf: *[512]u8, dir: []const u8, path: []const u8) ?[]const u8 {
    const full = std.fmt.bufPrint(buf, "{s}/hyprglaze/{s}", .{ dir, path }) catch return null;
    return if (isFile(full)) full else null;
}

const DataPathEnv = struct {
    xdg_data_home: ?[]const u8 = null,
    home: ?[]const u8 = null,
    xdg_data_dirs: ?[]const u8 = null,
};

fn resolveDataPathEnv(path: []const u8, buf: *[512]u8, env: DataPathEnv) ?[]const u8 {
    if (isFile(path)) return path;
    if (std.fs.path.isAbsolute(path)) return null;

    // XDG_DATA_HOME or ~/.local/share. Empty or relative values are invalid
    // per the XDG base directory spec and fall back to the default.
    if (absoluteNonEmpty(env.xdg_data_home)) |xdg| {
        if (checkDataDir(buf, xdg, path)) |p| return p;
    } else if (absoluteNonEmpty(env.home)) |home| {
        const full = std.fmt.bufPrint(buf, "{s}/.local/share/hyprglaze/{s}", .{ home, path }) catch null;
        if (full) |p| if (isFile(p)) return p;
    }

    // XDG_DATA_DIRS (default: /usr/local/share:/usr/share). Relative entries
    // are invalid and ignored.
    const default_data_dirs = "/usr/local/share:/usr/share";
    const data_dirs = if (env.xdg_data_dirs) |z|
        (if (z.len > 0) z else default_data_dirs)
    else
        default_data_dirs;
    var it = std.mem.splitScalar(u8, data_dirs, ':');
    while (it.next()) |dir| {
        if (dir.len == 0 or !std.fs.path.isAbsolute(dir)) continue;
        if (checkDataDir(buf, dir, path)) |p| return p;
    }

    return null;
}

/// Resolve a shipped data file (shader, sprite): as given if it exists
/// (relative to the CWD, or absolute), else under XDG/system data dirs.
/// Null when neither exists.
pub fn resolveDataPath(path: []const u8, buf: *[512]u8) ?[]const u8 {
    return resolveDataPathEnv(path, buf, .{
        .xdg_data_home = getenvSlice("XDG_DATA_HOME"),
        .home = getenvSlice("HOME"),
        .xdg_data_dirs = getenvSlice("XDG_DATA_DIRS"),
    });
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

test "resolveDataPath uses XDG data dirs" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const i = io();
    const rel = "shaders/__hyprglaze_resolve_test__.frag";
    try tmp.dir.createDirPath(i, "xdg/hyprglaze/shaders");
    try tmp.dir.writeFile(i, .{ .sub_path = "xdg/hyprglaze/" ++ rel, .data = "x" });
    try tmp.dir.createDirPath(i, "home/.local/share/hyprglaze/shaders");
    try tmp.dir.writeFile(i, .{ .sub_path = "home/.local/share/hyprglaze/" ++ rel, .data = "x" });
    try tmp.dir.createDirPath(i, "data/hyprglaze/shaders");
    try tmp.dir.writeFile(i, .{ .sub_path = "data/hyprglaze/" ++ rel, .data = "x" });
    try tmp.dir.createDirPath(i, "xdg/hyprglaze/shaders/__hyprglaze_resolve_dir__.frag");

    var parent_buf: [std.fs.max_path_bytes]u8 = undefined;
    const parent_len = try tmp.parent_dir.realPath(i, &parent_buf);
    const parent_abs = parent_buf[0..parent_len];

    var tmp_buf: [std.fs.max_path_bytes]u8 = undefined;
    const tmp_abs = try std.fmt.bufPrint(&tmp_buf, "{s}/{s}", .{ parent_abs, tmp.sub_path[0..] });
    var xdg_buf: [std.fs.max_path_bytes]u8 = undefined;
    const xdg_abs = try std.fmt.bufPrint(&xdg_buf, "{s}/xdg", .{tmp_abs});
    var home_buf: [std.fs.max_path_bytes]u8 = undefined;
    const home_abs = try std.fmt.bufPrint(&home_buf, "{s}/home", .{tmp_abs});
    var data_buf: [std.fs.max_path_bytes]u8 = undefined;
    const data_abs = try std.fmt.bufPrint(&data_buf, "{s}/data", .{tmp_abs});

    var buf: [512]u8 = undefined;
    var expected_buf: [512]u8 = undefined;

    const expected_xdg = try std.fmt.bufPrint(&expected_buf, "{s}/hyprglaze/{s}", .{ xdg_abs, rel });
    try std.testing.expectEqualStrings(expected_xdg, resolveDataPathEnv(rel, &buf, .{
        .xdg_data_home = xdg_abs,
        .home = home_abs,
    }).?);

    const expected_home = try std.fmt.bufPrint(&expected_buf, "{s}/.local/share/hyprglaze/{s}", .{ home_abs, rel });
    try std.testing.expectEqualStrings(expected_home, resolveDataPathEnv(rel, &buf, .{
        .xdg_data_home = "",
        .home = home_abs,
    }).?);
    try std.testing.expectEqualStrings(expected_home, resolveDataPathEnv(rel, &buf, .{
        .xdg_data_home = "relative",
        .home = home_abs,
    }).?);

    var dirs_buf: [512]u8 = undefined;
    const dirs = try std.fmt.bufPrint(&dirs_buf, "relative:{s}", .{data_abs});
    const expected_data = try std.fmt.bufPrint(&expected_buf, "{s}/hyprglaze/{s}", .{ data_abs, rel });
    try std.testing.expectEqualStrings(expected_data, resolveDataPathEnv(rel, &buf, .{
        .xdg_data_dirs = dirs,
    }).?);

    try std.testing.expect(resolveDataPathEnv("shaders/__hyprglaze_resolve_dir__.frag", &buf, .{
        .xdg_data_home = xdg_abs,
    }) == null);
}

// libc shims, shared across modules so each one doesn't redeclare the externs.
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
