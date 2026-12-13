// gbridge: guest side of the inotify bridge (prototype).
// Listens on vsock, reads "<op> <rel>" lines and makes the guest kernel emit
// local fsnotify events for <root>/<rel>, so guest inotify/fanotify watchers fire:
//   M, C: statx(FORCE_SYNC) to refresh attributes, then open(O_WRONLY) + close:
//         IN_OPEN + IN_CLOSE_WRITE on the file and its parent dir watchers.
//         The open also drops the stale page cache (virtiofs cache=auto).
//   D:    utimensat(parent, its own times): IN_ATTRIB on the parent dir.
//   A:    utimensat(parent): IN_ATTRIB on the parent (a new dir; recursive
//         watchers cannot get IN_CREATE from us).
// Usage: gbridge <root> <port>
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <sys/socket.h>
#include <linux/vm_sockets.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/syscall.h>
#include <unistd.h>

static long nfail;
static void touch_parent(const char *p) {
  char d[PATH_MAX]; snprintf(d, sizeof d, "%s", p);
  char *s = strrchr(d, '/'); if (!s) return; *s = 0;
  struct statx st;
  if (statx(AT_FDCWD, d, AT_STATX_FORCE_SYNC, STATX_ATIME | STATX_MTIME, &st) != 0) { nfail++; return; }
  struct timespec ts[2] = { { st.stx_atime.tv_sec, st.stx_atime.tv_nsec }, { st.stx_mtime.tv_sec, st.stx_mtime.tv_nsec } };
  if (utimensat(AT_FDCWD, d, ts, 0) != 0) nfail++;
}
// Re-read the parent dir from offset 0: FUSE then uses READDIRPLUS, which
// replaces dentries whose inode changed on the host (rename over a file).
static long nrefresh;
static void refresh_dir(const char *p) {
  char d[PATH_MAX]; snprintf(d, sizeof d, "%s", p);
  char *s = strrchr(d, '/'); if (!s) return; *s = 0;
  int fd = open(d, O_RDONLY | O_DIRECTORY | O_CLOEXEC); if (fd < 0) return;
  char b[32768]; while (syscall(SYS_getdents64, fd, b, sizeof b) > 0) {}
  close(fd); nrefresh++;
}
static void handle(const char *root, char op, const char *rel) {
  char p[PATH_MAX]; snprintf(p, sizeof p, "%s/%s", root, rel);
  struct statx st;
  switch (op) {
  case 'M': case 'C': {
    if (statx(AT_FDCWD, p, AT_STATX_FORCE_SYNC | AT_SYMLINK_NOFOLLOW, STATX_BASIC_STATS, &st) != 0) {
      // maybe a cached negative dentry: poke the parent and retry once
      touch_parent(p);
      if (statx(AT_FDCWD, p, AT_STATX_FORCE_SYNC | AT_SYMLINK_NOFOLLOW, STATX_BASIC_STATS, &st) != 0) { nfail++; return; }
    }
    if (st.stx_nlink == 0) { // cached dentry points to a replaced inode
      refresh_dir(p);
      if (statx(AT_FDCWD, p, AT_STATX_FORCE_SYNC | AT_SYMLINK_NOFOLLOW, STATX_BASIC_STATS, &st) != 0) { nfail++; return; }
    }
    if (!S_ISREG(st.stx_mode)) { touch_parent(p); return; }
    int fd = open(p, O_WRONLY | O_NONBLOCK | O_NOCTTY | O_CLOEXEC | O_NOFOLLOW);
    if (fd >= 0) close(fd);
    else { // read-only file, running executable, ...: fall back to IN_ATTRIB
      struct timespec ts[2] = { { st.stx_atime.tv_sec, st.stx_atime.tv_nsec }, { st.stx_mtime.tv_sec, st.stx_mtime.tv_nsec } };
      if (utimensat(AT_FDCWD, p, ts, AT_SYMLINK_NOFOLLOW) != 0) nfail++;
    }
    break; }
  case 'D': case 'A': touch_parent(p); break;
  default: break;
  }
}
int main(int argc, char **argv) {
  if (argc < 3) { fprintf(stderr, "usage: gbridge <root> <port>\n"); return 2; }
  int ls = socket(AF_VSOCK, SOCK_STREAM | SOCK_CLOEXEC, 0);
  struct sockaddr_vm a = { .svm_family = AF_VSOCK, .svm_port = atoi(argv[2]), .svm_cid = VMADDR_CID_ANY };
  if (bind(ls, (void *)&a, sizeof a) || listen(ls, 1)) { perror("gbridge: vsock listen"); return 1; }
  fprintf(stderr, "gbridge: listening\n");
  int c = accept4(ls, NULL, NULL, SOCK_CLOEXEC);
  if (c < 0) { perror("accept"); return 1; }
  static char buf[262144]; size_t have = 0; long nl = 0;
  for (;;) {
    ssize_t n = read(c, buf + have, sizeof buf - 1 - have);
    if (n <= 0) break;
    have += n;
    char *s = buf, *e;
    while ((e = memchr(s, '\n', buf + have - s))) {
      *e = 0;
      if (e - s >= 2 && s[1] == ' ') { handle(argv[1], s[0], s + 2); nl++; }
      s = e + 1;
    }
    have = buf + have - s; memmove(buf, s, have);
  }
  fprintf(stderr, "gbridge: %ld lines, %ld failed, %ld dir refreshes\n", nl, nfail, nrefresh);
  return 0;
}
