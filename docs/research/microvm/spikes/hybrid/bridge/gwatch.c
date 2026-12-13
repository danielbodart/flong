// gwatch: a plain guest inotify watcher used to measure the bridge.
// Watches <dir> (one level). For each event it reads the file named in the
// event (up to 64 bytes) and reports "E <mask-hex> <name> <content>" to the
// host on vsock (CID 2, <port>). It also answers "PING <x>" with "PONG <x>".
// Usage: gwatch <dir> <port>
#define _GNU_SOURCE
#include <fcntl.h>
#include <sys/socket.h>
#include <linux/vm_sockets.h>
#include <poll.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/inotify.h>
#include <sys/socket.h>
#include <unistd.h>

int main(int argc, char **argv) {
  if (argc < 3) return 2;
  int ifd = inotify_init1(IN_CLOEXEC);
  if (inotify_add_watch(ifd, argv[1], IN_CLOSE_WRITE | IN_MODIFY | IN_ATTRIB | IN_CREATE | IN_DELETE | IN_MOVED_TO | IN_MOVED_FROM) < 0) { perror("watch"); return 1; }
  int s = socket(AF_VSOCK, SOCK_STREAM | SOCK_CLOEXEC, 0);
  struct sockaddr_vm a = { .svm_family = AF_VSOCK, .svm_port = atoi(argv[2]), .svm_cid = 2 };
  if (connect(s, (void *)&a, sizeof a)) { perror("gwatch: connect"); return 1; }
  write(s, "HELLO\n", 6);
  char buf[16384] __attribute__((aligned(8))); char in[4096]; size_t have = 0;
  struct pollfd pf[2] = { { ifd, POLLIN, 0 }, { s, POLLIN, 0 } };
  for (;;) {
    if (poll(pf, 2, -1) < 0) continue;
    if (pf[0].revents & POLLIN) {
      ssize_t n = read(ifd, buf, sizeof buf);
      char out[16384]; size_t o = 0;
      for (char *p = buf; p < buf + n;) {
        struct inotify_event *e = (void *)p; p += sizeof *e + e->len;
        char c[65] = "-";
        if (e->len) {
          char path[4096]; snprintf(path, sizeof path, "%s/%s", argv[1], e->name);
          int fd = open(path, O_RDONLY | O_CLOEXEC | O_NONBLOCK);
          if (fd >= 0) { ssize_t k = read(fd, c, 64); c[k > 0 ? k : 0] = 0; close(fd); if (k <= 0) strcpy(c, "<empty>"); for (char *q = c; *q; q++) if (*q == '\n' || *q == ' ') *q = '_'; }
          else strcpy(c, "<none>");
        }
        o += snprintf(out + o, sizeof out - o, "E %x %s %s\n", e->mask, e->len ? e->name : ".", c);
      }
      write(s, out, o);
    }
    if (pf[1].revents & (POLLIN | POLLHUP)) {
      ssize_t n = read(s, in + have, sizeof in - 1 - have);
      if (n <= 0) return 0;
      have += n; char *b = in, *e;
      while ((e = memchr(b, '\n', in + have - b))) {
        *e = 0;
        if (!strncmp(b, "PING ", 5)) { char r[128]; int k = snprintf(r, sizeof r, "PONG %s\n", b + 5); write(s, r, k); }
        else if (!strcmp(b, "QUIT")) return 0;
        b = e + 1;
      }
      have = in + have - b; memmove(in, b, have);
    }
  }
}
