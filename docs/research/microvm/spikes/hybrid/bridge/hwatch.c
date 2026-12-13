// hwatch: host side of the inotify bridge (prototype).
// Watches a tree with inotify (recursive, skips .git and the given names) and
// sends changed paths to the guest over Cloud Hypervisor's hybrid vsock socket.
// Usage: hwatch <root> <chv-vsock-unix-socket> <port> [skip-name...]
// Lines sent: "M <rel>" (written and closed, or moved in), "C <rel>" (created),
//             "D <rel>" (deleted or moved away), "A <rel>" (new dir).
// Echo rule: a CLOSE_WRITE is forwarded only after a MODIFY on the same file.
// The guest helper opens files for write and closes them; that gives the host
// OPEN + CLOSE_WRITE without MODIFY, so it does not loop back.
#define _GNU_SOURCE
#include <dirent.h>
#include <errno.h>
#include <limits.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/inotify.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/un.h>
#include <time.h>
#include <unistd.h>

static int ifd, sfd;
static char **wdpath; static int wdcap;
static char **skip; static int nskip;
static long nwatch;
#define MASK (IN_MODIFY | IN_CLOSE_WRITE | IN_CREATE | IN_DELETE | IN_MOVED_FROM | IN_MOVED_TO | IN_EXCL_UNLINK | IN_DONT_FOLLOW)

static int skipped(const char *n) {
  if (!strcmp(n, ".git")) return 1;
  for (int i = 0; i < nskip; i++) if (!strcmp(n, skip[i])) return 1;
  return 0;
}
static void addtree(const char *root, const char *rel) {
  char p[PATH_MAX];
  snprintf(p, sizeof p, "%s%s%s", root, *rel ? "/" : "", rel);
  int wd = inotify_add_watch(ifd, p, MASK | IN_ONLYDIR);
  if (wd < 0) { if (errno != ENOENT && errno != ENOTDIR) perror("inotify_add_watch"); return; }
  nwatch++;
  if (wd >= wdcap) { int n = wd * 2 + 64; wdpath = realloc(wdpath, n * sizeof *wdpath); memset(wdpath + wdcap, 0, (n - wdcap) * sizeof *wdpath); wdcap = n; }
  free(wdpath[wd]); wdpath[wd] = strdup(rel);
  DIR *d = opendir(p); if (!d) return;
  struct dirent *e;
  while ((e = readdir(d))) {
    if (e->d_type != DT_DIR || !strcmp(e->d_name, ".") || !strcmp(e->d_name, "..") || skipped(e->d_name)) continue;
    char r[PATH_MAX]; snprintf(r, sizeof r, "%s%s%s", rel, *rel ? "/" : "", e->d_name);
    addtree(root, r);
  }
  closedir(d);
}

// tiny set of "modified, not yet closed" files: key = wd + name
#define NMOD 4096
static struct { int wd; char name[NAME_MAX + 1]; } mod[NMOD]; static int nmod;
static int modidx(int wd, const char *n) { for (int i = 0; i < nmod; i++) if (mod[i].wd == wd && !strcmp(mod[i].name, n)) return i; return -1; }

static double now(void) { struct timespec t; clock_gettime(CLOCK_MONOTONIC, &t); return t.tv_sec + t.tv_nsec / 1e9; }

int main(int argc, char **argv) {
  if (argc < 4) { fprintf(stderr, "usage: hwatch <root> <vsock-socket> <port> [skip...]\n"); return 2; }
  const char *root = argv[1]; skip = argv + 4; nskip = argc - 4;
  int verbose = getenv("HW_VERBOSE") != NULL;
  sfd = socket(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0);
  struct sockaddr_un a = { .sun_family = AF_UNIX }; snprintf(a.sun_path, sizeof a.sun_path, "%s", argv[2]);
  // the guest helper may not listen yet: retry
  for (int i = 0;; i++) {
    if (connect(sfd, (void *)&a, sizeof a) == 0) {
      char c[64]; int n = snprintf(c, sizeof c, "CONNECT %s\n", argv[3]); write(sfd, c, n);
      char r[64]; int k = 0; while (k < 63 && read(sfd, r + k, 1) == 1 && r[k] != '\n') k++; r[k] = 0;
      if (!strncmp(r, "OK", 2)) break;
    }
    close(sfd); sfd = socket(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0);
    if (i > 3000) { fprintf(stderr, "hwatch: no guest listener\n"); return 1; }
    usleep(5000);
  }
  ifd = inotify_init1(IN_CLOEXEC);
  double t0 = now();
  addtree(root, "");
  fprintf(stderr, "hwatch: %ld watches in %.1f ms\n", nwatch, (now() - t0) * 1e3);
  printf("READY\n"); fflush(stdout);
  char buf[65536] __attribute__((aligned(8)));
  char out[262144];
  for (;;) {
    ssize_t n = read(ifd, buf, sizeof buf);
    if (n <= 0) { if (errno == EINTR) continue; perror("read inotify"); return 1; }
    size_t o = 0;
    for (char *p = buf; p < buf + n;) {
      struct inotify_event *e = (void *)p; p += sizeof *e + e->len;
      if (e->mask & IN_Q_OVERFLOW) { o += snprintf(out + o, sizeof out - o, "O .\n"); continue; }
      if (e->wd >= wdcap || !wdpath[e->wd] || !e->len) continue;
      const char *dir = wdpath[e->wd];
      char rel[PATH_MAX]; snprintf(rel, sizeof rel, "%s%s%s", dir, *dir ? "/" : "", e->name);
      char op = 0;
      if (e->mask & IN_ISDIR) {
        if (skipped(e->name)) continue;
        if (e->mask & (IN_CREATE | IN_MOVED_TO)) { addtree(root, rel); op = 'A'; }
        else if (e->mask & (IN_DELETE | IN_MOVED_FROM)) op = 'D';
      } else if (e->mask & IN_MODIFY) {
        if (modidx(e->wd, e->name) < 0 && nmod < NMOD) { mod[nmod].wd = e->wd; snprintf(mod[nmod].name, sizeof mod[nmod].name, "%s", e->name); nmod++; }
      } else if (e->mask & IN_CLOSE_WRITE) {
        int i = modidx(e->wd, e->name);
        if (i >= 0) { mod[i] = mod[--nmod]; op = 'M'; }
      } else if (e->mask & IN_CREATE) op = 'C';
      else if (e->mask & IN_MOVED_TO) op = 'M';
      else if (e->mask & (IN_DELETE | IN_MOVED_FROM)) op = 'D';
      if (op && o + strlen(rel) + 4 < sizeof out) o += snprintf(out + o, sizeof out - o, "%c %s\n", op, rel);
    }
    if (o) {
      if (verbose) fprintf(stderr, "hwatch: %.6f send %.*s", now(), (int)o, out);
      for (size_t w = 0; w < o;) { ssize_t k = write(sfd, out + w, o - w); if (k <= 0) { perror("write vsock"); return 1; } w += k; }
    }
  }
}
