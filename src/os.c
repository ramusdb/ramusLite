/*
 * The few OS calls the base file needs (and getentropy for the registry
 * nonce), in portable POSIX C. Zig 0.17's std
 * exposes them only through std.Io (no device id in File.Stat) or per-OS
 * (std.c.fstat is not available on Linux), so they live here and are bound in
 * src/os.zig. Errors are returned as -errno.
 */
#define _FILE_OFFSET_BITS 64
#include <errno.h>
#include <fcntl.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>
#if defined(__APPLE__)
#include <sys/random.h> /* getentropy */
#endif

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

/* --- writing a new file (ramus_flatten) ------------------------------------ */

/* Creates path, which must not exist (O_EXCL), for writing. */
int ramus_os_create_excl(const char *path) {
  int fd;
  do {
    fd = open(path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0644);
  } while (fd < 0 && errno == EINTR);
  return fd < 0 ? -errno : fd;
}

/* Writes exactly n bytes at off. 0 or -errno. */
int ramus_os_pwrite_all(int fd, const void *buf, size_t n, int64_t off) {
  size_t done = 0;
  while (done < n) {
    ssize_t r = pwrite(fd, (const char *)buf + done, n - done, (off_t)(off + (int64_t)done));
    if (r < 0) {
      if (errno == EINTR) continue;
      return -errno;
    }
    done += (size_t)r;
  }
  return 0;
}

/* Flushes the file to stable storage (F_FULLFSYNC on macOS, as SQLite's
 * fullfsync does; plain fsync elsewhere). */
int ramus_os_fsync(int fd) {
#if defined(__APPLE__)
  if (fcntl(fd, F_FULLFSYNC, 0) == 0) return 0;
#endif
  return fsync(fd) == 0 ? 0 : -errno;
}

int ramus_os_rename(const char *from, const char *to) { return rename(from, to) == 0 ? 0 : -errno; }

int ramus_os_unlink(const char *path) { return unlink(path) == 0 ? 0 : -errno; }

/* fsync of the directory holding path, so that a rename into it is durable. */
int ramus_os_fsync_dir_of(const char *path) {
  char dir[4096];
  size_t len = strlen(path);
  const char *slash = strrchr(path, '/');
  int fd, rc;
  if (len >= sizeof dir) return -ENAMETOOLONG;
  if (slash == NULL) {
    strcpy(dir, ".");
  } else if (slash == path) {
    strcpy(dir, "/");
  } else {
    memcpy(dir, path, (size_t)(slash - path));
    dir[slash - path] = 0;
  }
  fd = open(dir, O_RDONLY | O_CLOEXEC);
  if (fd < 0) return -errno;
  rc = fsync(fd) == 0 ? 0 : -errno;
  close(fd);
  return rc;
}

/* stat by path: 0, -ENOENT if missing, or another -errno. */
int ramus_os_stat_path(const char *path, ramus_os_stat *out) {
  struct stat st;
  if (stat(path, &st) != 0) return -errno;
  fill(&st, out);
  return 0;
}

/* --- process --------------------------------------------------------------- */

/* Fills buf with n random bytes from the OS (getentropy, at most 256 bytes
 * per call). 0 or -errno. */
int ramus_os_random(void *buf, size_t n) {
  if (n > 256) return -EINVAL;
  return getentropy(buf, n) == 0 ? 0 : -errno;
}
