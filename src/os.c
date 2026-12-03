/*
 * The few OS calls the base file needs, in portable POSIX C. Zig 0.17's std
 * exposes them only through std.Io (no device id in File.Stat) or per-OS
 * (std.c.fstat is not available on Linux), so they live here and are bound in
 * src/os.zig. Errors are returned as -errno.
 */
#define _FILE_OFFSET_BITS 64
#include <errno.h>
#include <fcntl.h>
#include <stdint.h>
#include <sys/stat.h>
#include <unistd.h>

typedef struct ramus_os_stat {
  uint64_t dev;
  uint64_t ino;
  uint64_t size;
  int64_t mtime_ns;
  int64_t ctime_ns;
} ramus_os_stat;

int ramus_os_open_readonly(const char *path) {
  int fd;
  do {
    fd = open(path, O_RDONLY | O_CLOEXEC);
  } while (fd < 0 && errno == EINTR);
  return fd < 0 ? -errno : fd;
}

int ramus_os_close(int fd) { return close(fd) == 0 ? 0 : -errno; }

#if defined(__APPLE__)
#define MTIME(st) ((int64_t)(st).st_mtimespec.tv_sec * 1000000000 + (st).st_mtimespec.tv_nsec)
#define CTIME(st) ((int64_t)(st).st_ctimespec.tv_sec * 1000000000 + (st).st_ctimespec.tv_nsec)
#else
#define MTIME(st) ((int64_t)(st).st_mtim.tv_sec * 1000000000 + (st).st_mtim.tv_nsec)
#define CTIME(st) ((int64_t)(st).st_ctim.tv_sec * 1000000000 + (st).st_ctim.tv_nsec)
#endif

static void fill(const struct stat *st, ramus_os_stat *out) {
  out->dev = (uint64_t)st->st_dev;
  out->ino = (uint64_t)st->st_ino;
  out->size = (uint64_t)st->st_size;
  out->mtime_ns = MTIME(*st);
  out->ctime_ns = CTIME(*st);
}

int ramus_os_fstat(int fd, ramus_os_stat *out) {
  struct stat st;
  if (fstat(fd, &st) != 0) return -errno;
  fill(&st, out);
  return 0;
}

/* 1 if the path exists, 0 if it does not, -errno on another error. */
int ramus_os_exists(const char *path) {
  struct stat st;
  if (stat(path, &st) == 0) return 1;
  return errno == ENOENT ? 0 : -errno;
}

/* Reads exactly n bytes unless end of file comes first. Returns the number of
 * bytes read (less than n only at end of file) or -errno. */
int64_t ramus_os_pread(int fd, void *buf, size_t n, int64_t off) {
  size_t done = 0;
  while (done < n) {
    ssize_t r = pread(fd, (char *)buf + done, n - done, (off_t)(off + (int64_t)done));
    if (r < 0) {
      if (errno == EINTR) continue;
      return -errno;
    }
    if (r == 0) break;
    done += (size_t)r;
  }
  return (int64_t)done;
}
