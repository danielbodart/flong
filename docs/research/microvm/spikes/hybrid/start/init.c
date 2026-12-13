// Guest PID 1 for the hybrid start-time bench. Based on remeasure/chvq/init.c
// (serial marker "@FLRC=<n>" after the entrypoint), plus layout mounts.
// Env (kernel cmdline): HY_LAYOUT=vfs|tmpfs|blk-ext4|blk-xfs|vfs2|overlay|none,
//   HY_BRIDGE=1 (start gbridge-like vsock listener: here only bind+listen, the cost of the guest side)
// Layouts (output dir = /ws/out):
//   vfs      mount virtiofs "ws" on /ws
//   tmpfs    + tmpfs on /ws/out
//   ext4/xfs + mount /dev/vda on /run/s, bind /run/s on /ws/out
//   vfs2     + mount virtiofs "out" on /run/o, bind on /ws/out
//   overlay  virtiofs on /run/l, tmpfs on /run/rw, overlay on /ws
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <sys/mount.h>
#include <sys/reboot.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/sysmacros.h>
#include <sys/wait.h>
#include <linux/vm_sockets.h>

static int bad;
static void m(const char *src, const char *dst, const char *type, unsigned long fl, const char *opt) {
  mkdir(dst, 0755);
  if (mount(src, dst, type, fl, opt) != 0) { bad = 1; perror(dst); }
}
int main(void) {
  const char *l = getenv("HY_LAYOUT"); if (!l) l = "vfs";
  if (!strcmp(l, "overlay")) {
    m("ws", "/run/l", "virtiofs", 0, "");
    m("tmpfs", "/run/rw", "tmpfs", 0, "mode=755");
    mkdir("/run/rw/u", 0755); mkdir("/run/rw/w", 0755);
    m("overlay", "/ws", "overlay", 0, "lowerdir=/run/l,upperdir=/run/rw/u,workdir=/run/rw/w");
  } else if (strcmp(l, "none")) {
    m("ws", "/ws", "virtiofs", 0, "");
    if (!strcmp(l, "tmpfs")) m("tmpfs", "/ws/out", "tmpfs", 0, "mode=755");
    else if (!strncmp(l, "blk-", 4)) {
      mkdir("/run/s", 0755);
      m("devtmpfs", "/dev", "devtmpfs", 0, NULL);
      if (mount("/dev/vda", "/run/s", l + 4, MS_NOATIME, NULL)) { bad = 1; perror("mount vda"); }
      m("/run/s", "/ws/out", NULL, MS_BIND, NULL);
    } else if (!strcmp(l, "vfs2")) {
      m("out", "/run/o", "virtiofs", 0, "");
      m("/run/o", "/ws/out", NULL, MS_BIND, NULL);
    }
  }
  int ls = -1;
  if (getenv("HY_BRIDGE")) {
    ls = socket(AF_VSOCK, SOCK_STREAM | SOCK_CLOEXEC, 0);
    struct sockaddr_vm a = { .svm_family = AF_VSOCK, .svm_port = 7000, .svm_cid = VMADDR_CID_ANY };
    if (ls < 0 || bind(ls, (void *)&a, sizeof a) || listen(ls, 1)) { bad = 1; perror("vsock"); }
  }
  pid_t p = fork();
  if (p == 0) { execl("/bin/true", "true", (char *)NULL); _exit(127); }
  int st = 0; waitpid(p, &st, 0);
  int rc = WIFEXITED(st) ? WEXITSTATUS(st) : 128 + WTERMSIG(st);
  if (bad && !rc) rc = 99;
  int fd = open("/dev/ttyS0", O_WRONLY | O_NOCTTY | O_CLOEXEC);
  if (fd < 0) { mknod("/dev/ttyS0", S_IFCHR | 0600, makedev(4, 64)); fd = open("/dev/ttyS0", O_WRONLY | O_NOCTTY | O_CLOEXEC); }
  if (fd >= 0) { char b[32]; int k = snprintf(b, sizeof b, "\n@FLRC=%d\n", rc); write(fd, b, k); close(fd); }
  sync();
  reboot(RB_POWER_OFF);
  for (;;) pause();
}
