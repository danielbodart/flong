// launch: time one microVM launch end to end with CLOCK_MONOTONIC.
//
// Usage:
//   launch [--vfs-sock PATH --vfs CMD... ---] [--memfile PATH SIZE_MB] [--vfs-only] -- VMM ARGS...
//
// Timing starts before virtiofsd (if any) is spawned, and stops when the VMM
// process has exited (waitpid). virtiofsd is then reaped outside the timed
// region. --memfile creates and sizes a fresh backing file inside the timed
// region and unlinks it after the run. --vfs-only measures virtiofsd start
// until its socket exists, then kills it.
// Output on stdout: "<elapsed_us> <vmm_exit_status>".
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

static long long now_us(void) {
  struct timespec t;
  clock_gettime(CLOCK_MONOTONIC, &t);
  return (long long)t.tv_sec * 1000000LL + t.tv_nsec / 1000;
}

static pid_t spawn(char **argv, int quiet) {
  pid_t p = fork();
  if (p == 0) {
    if (quiet) {
      int fd = open("/dev/null", O_RDWR);
      dup2(fd, 0); dup2(fd, 1); dup2(fd, 2);
    }
    execv(argv[0], argv);
    perror("execv");
    _exit(127);
  }
  return p;
}

int main(int argc, char **argv) {
  const char *sock = NULL, *memfile = NULL;
  long memmb = 0;
  char **vfs = NULL, **vmm = NULL;
  int vfs_only = 0, quiet = getenv("LAUNCH_VERBOSE") == NULL;
  for (int i = 1; i < argc; i++) {
    if (!strcmp(argv[i], "--vfs-sock")) sock = argv[++i];
    else if (!strcmp(argv[i], "--memfile")) { memfile = argv[++i]; memmb = atol(argv[++i]); }
    else if (!strcmp(argv[i], "--vfs-only")) vfs_only = 1;
    else if (!strcmp(argv[i], "--vfs")) {
      vfs = &argv[i + 1];
      while (i < argc && strcmp(argv[i], "---")) i++;
      if (i < argc) argv[i] = NULL;
    } else if (!strcmp(argv[i], "--")) { vmm = &argv[i + 1]; break; }
  }
  if (!vmm && !vfs_only) { fprintf(stderr, "usage: see source\n"); return 2; }
  if (sock) unlink(sock);
  if (memfile) unlink(memfile);

  long long t0 = now_us();
  pid_t vp = 0;
  if (vfs) {
    vp = spawn(vfs, quiet);
    struct stat st;
    // Busy-poll for the socket: lowest latency; the wait is a few ms at most.
    while (stat(sock, &st) != 0) {
      int status;
      if (waitpid(vp, &status, WNOHANG) == vp) { fprintf(stderr, "virtiofsd died\n"); return 1; }
    }
  }
  if (vfs_only) {
    long long t1 = now_us();
    kill(vp, SIGTERM);
    waitpid(vp, NULL, 0);
    printf("%lld 0\n", t1 - t0);
    return 0;
  }
  if (memfile) {
    int fd = open(memfile, O_RDWR | O_CREAT | O_TRUNC | O_CLOEXEC, 0600);
    if (fd < 0 || ftruncate(fd, memmb << 20) != 0) { perror("memfile"); return 1; }
    close(fd);
  }
  pid_t mp = spawn(vmm, quiet);
  int status = 0;
  // Hang guard for the benchmark only: kill a VMM that runs over 20 s.
  for (;;) {
    pid_t r = waitpid(mp, &status, WNOHANG);
    if (r == mp) break;
    if (now_us() - t0 > 20000000LL) { kill(mp, SIGKILL); waitpid(mp, &status, 0); break; }
    struct timespec ts = {0, 50000}; nanosleep(&ts, NULL);
  }
  long long t1 = now_us();
  if (memfile) unlink(memfile);
  if (vp) {
    // virtiofsd exits by itself when the VMM disconnects. Give it 2 s.
    for (int i = 0; i < 2000; i++) {
      if (waitpid(vp, NULL, WNOHANG) == vp) { vp = 0; break; }
      usleep(1000);
    }
    if (vp) { kill(vp, SIGKILL); waitpid(vp, NULL, 0); }
  }
  printf("%lld %d\n", t1 - t0, WIFEXITED(status) ? WEXITSTATUS(status) : 128 + WTERMSIG(status));
  return 0;
}
