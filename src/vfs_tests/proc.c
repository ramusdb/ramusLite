/*
 * Process helpers for the multi-process tests (src/vfs_tests/process_test.zig),
 * compiled into the test binary only: posix_spawn of the helper executable,
 * waitpid, and a raw fork() with _exit for the fork-after-open test.
 */
#include <errno.h>
#include <spawn.h>
#include <sys/types.h>
#include <sys/wait.h>
#include <unistd.h>

extern char **environ;

/* Starts path with argv (NULL-terminated) and the current environment.
 * Returns the pid or -errno. */
int ramus_test_spawn(const char *path, char *const argv[]) {
  pid_t pid;
  int rc = posix_spawn(&pid, path, NULL, NULL, argv, environ);
  return rc == 0 ? (int)pid : -rc;
}

/* Waits for pid: its exit status (0-255), 128 + signal if it was killed, or
 * -errno. */
int ramus_test_wait(int pid) {
  int status;
  pid_t r;
  do {
    r = waitpid((pid_t)pid, &status, 0);
  } while (r < 0 && errno == EINTR);
  if (r < 0) return -errno;
  if (WIFEXITED(status)) return WEXITSTATUS(status);
  if (WIFSIGNALED(status)) return 128 + WTERMSIG(status);
  return 255;
}

int ramus_test_fork(void) { return (int)fork(); }

void ramus_test_exit(int code) { _exit(code); }
