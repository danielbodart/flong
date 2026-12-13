// Guest PID 1 for the realbuild harness.
// Mounts the base file systems and the read-only /nix/store share (tag "nix"),
// then runs /bin/bash /harness/guest.sh (bash comes from the store share).
// After guest.sh exits it syncs and powers off. guest.sh reports the result.
#include <errno.h>
#include <stdio.h>
#include <unistd.h>
#include <sys/mount.h>
#include <sys/reboot.h>
#include <sys/stat.h>
#include <sys/wait.h>

static void m(const char *src, const char *dst, const char *type, unsigned long fl, const char *opt) {
  mkdir(dst, 0755);
  if (mount(src, dst, type, fl, opt) != 0) {
    fprintf(stderr, "init: mount %s on %s: ", type, dst);
    perror("");
  }
}

int main(void) {
  m("proc", "/proc", "proc", 0, NULL);
  m("sysfs", "/sys", "sysfs", 0, NULL);
  m("devtmpfs", "/dev", "devtmpfs", 0, NULL);
  m("devpts", "/dev/pts", "devpts", 0, "mode=620,ptmxmode=666");
  m("tmpfs", "/dev/shm", "tmpfs", 0, "mode=1777");
  m("tmpfs", "/run", "tmpfs", 0, "mode=755");
  m("tmpfs", "/tmp", "tmpfs", 0, "mode=1777");
  mkdir("/nix", 0755);
  m("nix", "/nix/store", "virtiofs", MS_RDONLY, NULL);
  pid_t p = fork();
  if (p == 0) {
    execl("/bin/bash", "bash", "/harness/guest.sh", (char *)NULL);
    perror("init: exec /bin/bash /harness/guest.sh");
    _exit(127);
  }
  // PID 1 must reap every orphan, not only guest.sh: a killed orphan stays a
  // zombie otherwise, and kill(pid, 0) still succeeds on it (chase's devshell
  // test waits for a killed process to be gone).
  int st = 0;
  for (;;) {
    pid_t w = waitpid(-1, &st, 0);
    if (w == p) break;
    if (w < 0 && errno == ECHILD) break;
  }
  sync();
  reboot(RB_POWER_OFF);
  for (;;) pause();
}
