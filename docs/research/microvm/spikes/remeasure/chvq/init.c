// Guest PID 1 for the CHV and QEMU microvm remeasure. Copy of chv-qemu/init/init.c (round 1)
// plus an exit-status signal to the host.
// Env (from kernel cmdline): FLONG_FS=virtiofs|none, FLONG_DAX=1, FLONG_TRACE=1, FLONG_CMD,
// FLONG_EXIT=poweroff|reboot (as round 1) and new:
//   FLONG_SIG=serial  write "\n@FLRC=<status>\n" to /dev/ttyS0 after the entrypoint exits.
//   FLONG_SIG=vsock   connect to host CID 2, port FLONG_VPORT (default 52001) before the entrypoint,
//                     read one command line ("\n" alone = /bin/true), run it, send one status byte.
// The host timing helper (remeasure/tools/vmt.c) timestamps the marker or the byte.
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>
#include <sys/mount.h>
#include <sys/reboot.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/sysmacros.h>
#include <sys/wait.h>
#include <sys/klog.h>
#include <linux/vm_sockets.h>

static int trace;
static void t(const char *what) {
  if (!trace) return;
  struct timespec ts; clock_gettime(CLOCK_MONOTONIC, &ts);
  fprintf(stderr, "[init %ld.%06ld] %s\n", (long)ts.tv_sec, ts.tv_nsec / 1000, what);
}

static int vsock_connect(unsigned port) {
  struct sockaddr_vm a = { .svm_family = AF_VSOCK, .svm_cid = VMADDR_CID_HOST, .svm_port = port };
  for (int tries = 0; tries < 2000; tries++) {
    int s = socket(AF_VSOCK, SOCK_STREAM | SOCK_CLOEXEC, 0);
    if (s < 0) return -1;
    if (connect(s, (struct sockaddr *)&a, sizeof a) == 0) return s;
    if (trace) perror("vsock connect try");
    close(s); usleep(500);
  }
  return -1;
}

int main(int argc, char **argv) {
  (void)argc; (void)argv;
  const char *fs = getenv("FLONG_FS");
  const char *dax = getenv("FLONG_DAX");
  const char *cmd = getenv("FLONG_CMD");
  const char *ex = getenv("FLONG_EXIT");
  const char *sig = getenv("FLONG_SIG");
  int sig_serial = sig && !strcmp(sig, "serial");
  int sig_vsock = sig && !strcmp(sig, "vsock");
  trace = getenv("FLONG_TRACE") != NULL;
  if (trace) {  // debug only: send the trace to the serial port
    int fd = open("/dev/ttyS0", O_WRONLY | O_NOCTTY);
    if (fd < 0) { mknod("/dev/ttyS0", S_IFCHR | 0600, makedev(4, 64)); fd = open("/dev/ttyS0", O_WRONLY | O_NOCTTY); }
    if (fd >= 0) dup2(fd, 2);
  }
  t("start");
  if (trace) mount("proc", "/proc", "proc", 0, NULL);
  int ctl = -1;
  static char cmdbuf[512];
  if (sig_vsock) {
    const char *vp = getenv("FLONG_VPORT");
    ctl = vsock_connect(vp ? (unsigned)atoi(vp) : 52001u);
    if (ctl < 0) perror("vsock connect");
    int n = 0;
    while (ctl >= 0 && n < (int)sizeof cmdbuf - 1 && read(ctl, cmdbuf + n, 1) == 1 && cmdbuf[n] != '\n') n++;
    cmdbuf[n] = 0;
    if (n) cmd = cmdbuf;
    t("vsock command read");
  }
  if (fs && strcmp(fs, "virtiofs") == 0) {
    const char *opts = (dax && *dax == '1') ? "dax=always" : "";
    if (mount("ws", "/ws", "virtiofs", 0, opts) != 0) { perror("mount virtiofs"); }
    else t("virtiofs mounted");
    if (trace) {
      struct stat st;
      if (stat("/ws/hello.txt", &st) == 0) fprintf(stderr, "ws/hello.txt size=%ld\n", (long)st.st_size);
      else perror("stat /ws/hello.txt");
    }
  }
  pid_t p = fork();
  if (p == 0) {
    if (ctl >= 0) close(ctl);
    if (cmd && *cmd) execl("/bin/sh", "sh", "-c", cmd, (char *)NULL);
    else execl("/bin/true", "true", (char *)NULL);
    _exit(127);
  }
  int status = 0;
  waitpid(p, &status, 0);
  int rc = WIFEXITED(status) ? WEXITSTATUS(status) : 128 + WTERMSIG(status);
  t("entrypoint exited");
  if (sig_serial) {
    int fd = open("/dev/ttyS0", O_WRONLY | O_NOCTTY | O_CLOEXEC);
    if (fd < 0) { mknod("/dev/ttyS0", S_IFCHR | 0600, makedev(4, 64)); fd = open("/dev/ttyS0", O_WRONLY | O_NOCTTY | O_CLOEXEC); }
    if (fd >= 0) {
      char m[32]; int k = snprintf(m, sizeof m, "\n@FLRC=%d\n", rc);
      if (write(fd, m, k) < 0) perror("write ttyS0");
      close(fd);
    } else perror("open ttyS0");
  }
  if (ctl >= 0) { unsigned char b = (unsigned char)rc; if (write(ctl, &b, 1) < 0) perror("vsock write"); close(ctl); }
  if (trace) fprintf(stderr, "entrypoint status=%d\n", rc);
  if (getenv("FLONG_DMESG")) {
    static char buf[1 << 20]; int n = klogctl(3, buf, sizeof buf);
    if (n > 0) fwrite(buf, 1, n, stderr);
  }
  sync();
  if (ex && strcmp(ex, "reboot") == 0) reboot(RB_AUTOBOOT);
  reboot(RB_POWER_OFF);
  for (;;) pause();
}
