//! Bindings for `src/os.c`: reading the base file (open, fstat, pread,
//! existence check) and writing a flattened file (create, pwrite, fsync,
//! rename), plus random bytes for the registry's nonce. Errors come back as
//! negative errno values.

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
pub extern fn ramus_os_create_excl(path: [*:0]const u8) c_int;
pub extern fn ramus_os_pwrite_all(fd: c_int, buf: [*]const u8, n: usize, off: i64) c_int;
pub extern fn ramus_os_fsync(fd: c_int) c_int;
pub extern fn ramus_os_rename(from: [*:0]const u8, to: [*:0]const u8) c_int;
pub extern fn ramus_os_unlink(path: [*:0]const u8) c_int;
pub extern fn ramus_os_fsync_dir_of(path: [*:0]const u8) c_int;
pub extern fn ramus_os_stat_path(path: [*:0]const u8, out: *Stat) c_int;
pub extern fn ramus_os_random(buf: [*]u8, n: usize) c_int;
