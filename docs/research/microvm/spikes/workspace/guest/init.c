// Guest PID 1 for the live-workspace workload spike.
// Mounts the basic file systems, runs /init.sh with bash, then powers off.
// When it is not PID 1 (libkrun: init.krun is PID 1), it only runs /init.sh
// and returns its exit status.
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <sys/mount.h>
#include <sys/reboot.h>
#include <sys/stat.h>
#include <sys/wait.h>

static void m(const char *src, const char *dst, const char *type, unsigned long fl, const char *opt) {
  mkdir(dst, 0755);
  if (mount(src, dst, type, fl, opt) != 0) { fprintf(stderr, "init: mount %s on %s: ", type, dst); perror(""); }
}

int main(void) {
  int pid1 = getpid() == 1;
  if (pid1) {
    m("proc", "/proc", "proc", 0, NULL);
    m("sysfs", "/sys", "sysfs", 0, NULL);
    m("devtmpfs", "/dev", "devtmpfs", 0, NULL);
    m("tmpfs", "/dev/shm", "tmpfs", 0, NULL);
    m("tmpfs", "/run", "tmpfs", 0, NULL);
  }
  m("tmpfs", "/tmp", "tmpfs", 0, "mode=1777");
  pid_t p = fork();
  if (p == 0) {
    execl("/bin/bash", "bash", "/init.sh", (char *)NULL);
    perror("exec /init.sh");
    _exit(127);
  }
  int st = 0;
  waitpid(p, &st, 0);
  int rc = WIFEXITED(st) ? WEXITSTATUS(st) : 128 + WTERMSIG(st);
  if (!pid1) return rc;
  sync();
  reboot(RB_POWER_OFF);
  for (;;) pause();
}
