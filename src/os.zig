//! Bindings for `src/os.c` (open, fstat, pread, existence check of the base
//! file). Errors come back as negative errno values.

pub const Stat = extern struct {
    dev: u64,
    ino: u64,
    size: u64,
    mtime_ns: i64,
    ctime_ns: i64,

    /// Same file, same size, same modification and status-change times.
    pub fn eql(a: Stat, b: Stat) bool {
        return a.dev == b.dev and a.ino == b.ino and a.size == b.size and
            a.mtime_ns == b.mtime_ns and a.ctime_ns == b.ctime_ns;
    }
};

pub extern fn ramus_os_open_readonly(path: [*:0]const u8) c_int;
pub extern fn ramus_os_close(fd: c_int) c_int;
pub extern fn ramus_os_fstat(fd: c_int, out: *Stat) c_int;
pub extern fn ramus_os_exists(path: [*:0]const u8) c_int;
pub extern fn ramus_os_pread(fd: c_int, buf: [*]u8, n: usize, off: i64) i64;
