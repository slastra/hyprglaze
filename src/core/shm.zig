const std = @import("std");
const iohelp = @import("io_helper.zig");

const c = struct {
    extern "c" fn shm_open(name: [*:0]const u8, oflag: c_int, mode: c_uint) c_int;
    extern "c" fn shm_unlink(name: [*:0]const u8) c_int;
    extern "c" fn ftruncate(fd: c_int, length: i64) c_int;
    extern "c" fn mmap(addr: ?*anyopaque, len: usize, prot: c_int, flags: c_int, fd: c_int, offset: i64) ?*anyopaque;
    extern "c" fn munmap(addr: *anyopaque, len: usize) c_int;
    extern "c" fn close(fd: c_int) c_int;

    const O_RDWR: c_int = 2;
    const O_CREAT: c_int = 64;
    const O_EXCL: c_int = 128;
    const PROT_READ: c_int = 1;
    const PROT_WRITE: c_int = 2;
    const MAP_SHARED: c_int = 1;
};

fn mapFailed(p: ?*anyopaque) bool {
    return p == @as(?*anyopaque, @ptrFromInt(std.math.maxInt(usize)));
}

const Header = extern struct {
    magic: u32 = 0x4857474c, // HWGL
    version: u32 = 1,
    w: i32 = 0,
    h: i32 = 0,
    bytes: u64 = 0,
    ready: u32 = 0,
    refcount: u32 = 0,
};

const header_size = @sizeOf(Header);

pub const SharedImage = struct {
    base: [*]u8,
    ptr: [*]u8,
    len: usize,
    total: usize,
    fd: c_int,
    name: [64]u8,
    name_len: u8,

    pub fn bytes(self: *const SharedImage) []u8 {
        return self.ptr[0..self.len];
    }

    pub fn close(self: *SharedImage) void {
        const hdr: *Header = @ptrCast(@alignCast(self.base));
        const old = @atomicRmw(u32, &hdr.refcount, .Sub, 1, .acq_rel);
        if (old == 1) {
            // last user: remove name
            if (self.name_len > 0) {
                self.name[self.name_len] = 0;
                const name_z: [*:0]const u8 = @ptrCast(&self.name);
                _ = c.shm_unlink(name_z);
            }
        }
        _ = c.munmap(@ptrCast(self.base), self.total);
        _ = c.close(self.fd);
        self.fd = -1;
        self.len = 0;
    }
};

fn shmName(buf: []u8, hash: u64) ![:0]const u8 {
    const name = try std.fmt.bufPrint(buf, "/hyprglaze-img-{x}", .{hash});
    if (name.len >= buf.len) return error.NoSpaceLeft;
    buf[name.len] = 0;
    return buf[0..name.len :0];
}

fn copyName(dst: *[64]u8, src: [:0]const u8) u8 {
    const n: usize = @min(src.len, dst.len - 1);
    @memcpy(dst[0..n], src[0..n]);
    dst[n] = 0;
    return @intCast(n);
}

fn fileSizeAtLeast(fd: c_int, need: usize) bool {
    const st = iohelp.statFd(fd) orelse return false;
    return st.size >= need;
}

/// Expected pixel byte count for a header, or null if the dimensions are
/// invalid/overflow.
fn expectedBytes(w: i32, h: i32) ?u64 {
    if (w <= 0 or h <= 0) return null;
    const ww: u64 = @intCast(w);
    const hh: u64 = @intCast(h);
    const m1 = @mulWithOverflow(ww, hh);
    if (m1[1] != 0) return null;
    const m2 = @mulWithOverflow(m1[0], @as(u64, 4));
    if (m2[1] != 0) return null;
    return m2[0];
}

fn headerValid(hdr: *const Header) bool {
    if (hdr.magic != 0x4857474c or hdr.version != 1) return false;
    const expected = expectedBytes(hdr.w, hdr.h) orelse return false;
    return expected > 0 and expected == hdr.bytes;
}

/// Seconds before an unfinished (`ready == 0`) or partial SHM object is
/// considered abandoned by a crashed creator. A live creator writes the
/// object within milliseconds; the generous threshold avoids unlinking an
/// object another process is still publishing.
const stale_after_ns: i128 = 60 * @as(i128, std.time.ns_per_s);

/// Remove an existing SHM object only when it is provably unusable (ready=1
/// but corrupt) or old enough that its creator must have died. Never touches
/// a fresh in-progress object.
fn unlinkIfStale(name: [:0]const u8) bool {
    const fd = c.shm_open(name.ptr, c.O_RDWR, @as(c_uint, 0));
    if (fd < 0) return false;
    defer _ = c.close(fd);

    const st = iohelp.statFd(fd) orelse return false;
    const age_ns = iohelp.nowRealtimeNs() - st.mtime_ns;
    const too_old = age_ns > stale_after_ns;

    var bad = false;
    if (st.size < header_size) {
        bad = too_old;
    } else {
        const mapped = c.mmap(null, header_size, c.PROT_READ | c.PROT_WRITE, c.MAP_SHARED, fd, 0);
        if (mapFailed(mapped)) return false;
        defer _ = c.munmap(mapped.?, header_size);
        const hdr: *Header = @ptrCast(@alignCast(@as([*]u8, @ptrCast(mapped.?))));
        const ready = @atomicLoad(u32, &hdr.ready, .acquire);
        if (ready == 1) {
            if (!headerValid(hdr)) {
                bad = true;
            } else {
                const need = std.math.add(usize, header_size, @as(usize, @intCast(hdr.bytes))) catch std.math.maxInt(usize);
                if (st.size < need) bad = true;
            }
        } else {
            bad = too_old;
        }
    }

    if (!bad) return false;
    // Another cleaner may have won the race and a creator may have already
    // replaced the name; only unlink when the name still resolves.
    if (c.shm_unlink(name.ptr) == 0) return true;
    return false;
}

pub fn openReady(hash: u64) ?struct { img: SharedImage, w: i32, h: i32 } {
    var name_buf: [64]u8 = undefined;
    const name = shmName(&name_buf, hash) catch return null;
    const fd = c.shm_open(name.ptr, c.O_RDWR, @as(c_uint, 0o600));
    if (fd < 0) return null;

    // A creator may still be between shm_open and ftruncate; never mmap a
    // file smaller than the header (accessing it would SIGBUS).
    if (!fileSizeAtLeast(fd, header_size)) {
        _ = c.close(fd);
        return null;
    }

    const mapped_hdr = c.mmap(null, header_size, c.PROT_READ | c.PROT_WRITE, c.MAP_SHARED, fd, 0);
    if (mapFailed(mapped_hdr)) {
        _ = c.close(fd);
        return null;
    }
    const hdr0: *Header = @ptrCast(@alignCast(@as([*]u8, @ptrCast(mapped_hdr.?))));
    // `ready` is the synchronization flag: the creator writes the rest of
    // the header and pixels before publishing it with a release store.
    // Anything not ready is either in progress or stale; leave it alone so
    // we never unlink an object another process is still publishing.
    if (@atomicLoad(u32, &hdr0.ready, .acquire) != 1) {
        _ = c.munmap(mapped_hdr.?, header_size);
        _ = c.close(fd);
        return null;
    }
    const valid_header = headerValid(hdr0);
    if (!valid_header or hdr0.bytes > std.math.maxInt(usize) - header_size) {
        _ = c.munmap(mapped_hdr.?, header_size);
        _ = c.close(fd);
        return null;
    }
    const bytes: usize = @intCast(hdr0.bytes);
    const w = hdr0.w;
    const hh = hdr0.h;
    _ = c.munmap(mapped_hdr.?, header_size);

    const total: usize = header_size + bytes;
    if (!fileSizeAtLeast(fd, total)) {
        _ = c.close(fd);
        return null;
    }
    const mapped = c.mmap(null, total, c.PROT_READ | c.PROT_WRITE, c.MAP_SHARED, fd, 0);
    if (mapFailed(mapped)) {
        _ = c.close(fd);
        return null;
    }
    const base: [*]u8 = @ptrCast(mapped.?);
    const hdr: *Header = @ptrCast(@alignCast(base));
    // recheck after full map
    if (@atomicLoad(u32, &hdr.ready, .acquire) != 1 or !headerValid(hdr) or hdr.bytes != bytes) {
        _ = c.munmap(mapped.?, total);
        _ = c.close(fd);
        return null;
    }
    _ = @atomicRmw(u32, &hdr.refcount, .Add, 1, .acq_rel);

    var out_name: [64]u8 = undefined;
    const nlen = copyName(&out_name, name);
    return .{ .img = .{
        .base = base,
        .ptr = base + header_size,
        .len = bytes,
        .total = total,
        .fd = fd,
        .name = out_name,
        .name_len = nlen,
    }, .w = w, .h = hh };
}

fn createFresh(fd: c_int, name: [:0]const u8, pixels: []const u8, w: i32, h: i32, total: usize) ?SharedImage {
    if (c.ftruncate(fd, @intCast(total)) != 0) {
        _ = c.close(fd);
        _ = c.shm_unlink(name.ptr);
        return null;
    }

    const mapped = c.mmap(null, total, c.PROT_READ | c.PROT_WRITE, c.MAP_SHARED, fd, 0);
    if (mapFailed(mapped)) {
        _ = c.close(fd);
        _ = c.shm_unlink(name.ptr);
        return null;
    }
    const base: [*]u8 = @ptrCast(mapped.?);
    const hdr: *Header = @ptrCast(@alignCast(base));

    hdr.magic = 0x4857474c;
    hdr.version = 1;
    hdr.w = w;
    hdr.h = h;
    hdr.bytes = pixels.len;
    hdr.refcount = 1;
    @atomicStore(u32, &hdr.ready, 0, .release);
    @memcpy((base + header_size)[0..pixels.len], pixels);
    @atomicStore(u32, &hdr.ready, 1, .release);

    var out_name: [64]u8 = undefined;
    const nlen = copyName(&out_name, name);
    return .{
        .base = base,
        .ptr = base + header_size,
        .len = pixels.len,
        .total = total,
        .fd = fd,
        .name = out_name,
        .name_len = nlen,
    };
}

fn objectExists(name: [:0]const u8) bool {
    const fd = c.shm_open(name.ptr, c.O_RDWR, @as(c_uint, 0));
    if (fd < 0) return false;
    _ = c.close(fd);
    return true;
}

pub fn createAndWrite(hash: u64, pixels: []const u8, w: i32, h: i32) ?SharedImage {
    const expected = expectedBytes(w, h) orelse return null;
    if (expected != pixels.len or pixels.len == 0) return null;
    const total = std.math.add(usize, header_size, pixels.len) catch return null;
    if (total > std.math.maxInt(i64)) return null;

    var name_buf: [64]u8 = undefined;
    const name = shmName(&name_buf, hash) catch return null;

    var attempt: usize = 0;
    while (attempt < 3) : (attempt += 1) {
        const fd = c.shm_open(name.ptr, c.O_RDWR | c.O_CREAT | c.O_EXCL, @as(c_uint, 0o600));
        if (fd >= 0) return createFresh(fd, name, pixels, w, h, total);

        // Someone else owns creation. If they already finished, share their
        // image.
        if (openReady(hash)) |hit| return hit.img;
        if (unlinkIfStale(name)) continue;
        if (!objectExists(name)) continue;

        // A concurrent creator is still publishing (typically another
        // monitor instance decoding the same image at startup). Wait briefly
        // so both processes share one copy instead of falling back to a
        // duplicate local buffer. A fresh abandoned object is left alone.
        if (attempt == 0) {
            var waits: usize = 0;
            while (waits < 100) : (waits += 1) {
                iohelp.sleepNs(5 * std.time.ns_per_ms);
                if (openReady(hash)) |hit| return hit.img;
                if (!objectExists(name)) break;
            }
        }
        return null;
    }
    return null;
}
