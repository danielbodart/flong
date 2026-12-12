// Minimal guest PID 1 for the flong microVM spike.
// Env (from kernel cmdline): FLONG_FS=virtiofs|none, FLONG_DAX=1, FLONG_TRACE=1,
// FLONG_EXIT=poweroff|reboot. Runs /bin/true (or FLONG_CMD) and powers off.
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>
#include <sys/mount.h>
#include <sys/reboot.h>
#include <sys/wait.h>
#include <sys/stat.h>
#include <sys/klog.h>

static int trace;
static void t(const char *what) {
  if (!trace) return;
  struct timespec ts; clock_gettime(CLOCK_MONOTONIC, &ts);
  fprintf(stderr, "[init %ld.%06ld] %s\n", (long)ts.tv_sec, ts.tv_nsec / 1000, what);
}

int main(int argc, char **argv) {
  const char *fs = getenv("FLONG_FS");
  const char *dax = getenv("FLONG_DAX");
  const char *cmd = getenv("FLONG_CMD");
  const char *ex = getenv("FLONG_EXIT");
  trace = getenv("FLONG_TRACE") != NULL;
  t("start");
  if (trace) {
    mount("proc", "/proc", "proc", 0, NULL);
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
    if (cmd && *cmd) execl("/bin/sh", "sh", "-c", cmd, (char *)NULL);
    else execl("/bin/true", "true", (char *)NULL);
    _exit(127);
  }
  int status = 0;
  waitpid(p, &status, 0);
  t("entrypoint exited");
  if (trace) fprintf(stderr, "entrypoint status=%d\n", WEXITSTATUS(status));
  if (getenv("FLONG_DMESG")) {
    static char buf[1<<20]; int n = klogctl(3, buf, sizeof buf);
    if (n > 0) fwrite(buf, 1, n, stderr);
  }
  sync();
  if (ex && strcmp(ex, "reboot") == 0) reboot(RB_AUTOBOOT);
  reboot(RB_POWER_OFF);
  for (;;) pause();
}
