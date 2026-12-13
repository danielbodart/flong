// remeasure copy of firecracker/init/init.c (adds FLMODE=coldv).
// Tiny PID 1 for a Firecracker microVM spike.
// Env (from kernel cmdline "k=v" params): FLMODE=cold|snap, FLOV=1 (tmpfs overlay), FLCMD=/path (entrypoint).
// snap mode: connect to host vsock port 1000, send "R", block on read. A snapshot is taken here.
// After restore the vsock transport resets, read() returns, then the entrypoint runs.
#define _GNU_SOURCE
#include <fcntl.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/mount.h>
#include <sys/stat.h>
#include <sys/reboot.h>
#include <sys/socket.h>
#include <sys/wait.h>
#include <unistd.h>
#include <linux/vm_sockets.h>

static volatile unsigned char *bt;
static void boot_mark(unsigned char v) {   // Firecracker --boot-timer magic MMIO (0xc0000000), logs guest time
  if (bt) { *bt = v; }
}
static void say(const char *s) { int fd = open("/dev/ttyS0", O_WRONLY|O_NOCTTY); if (fd >= 0) { write(fd, s, strlen(s)); close(fd);} }

int main(void) {
  const char *mode = getenv("FLMODE"); if (!mode) mode = "cold";
  const char *cmd = getenv("FLCMD"); if (!cmd) cmd = "/bin/true";
  const char *ov = getenv("FLOV");
  int memfd = open("/dev/mem", O_RDWR|O_SYNC|O_CLOEXEC);
  if (memfd >= 0) { void *p = mmap(0, 4096, PROT_WRITE, MAP_SHARED, memfd, 0xc0000000); if (p != MAP_FAILED) bt = p; }
  if (getenv("FLDEBUG")) say("init: start\n");

  if (ov && ov[0] == '1') {
    // Fresh writable layer in RAM over the read-only erofs root, like flong's per-run overlay.
    mount("tmpfs", "/run", "tmpfs", 0, "mode=0755");
    mkdir("/run/u", 0755); mkdir("/run/w", 0755); mkdir("/run/m", 0755);
    if (mount("overlay", "/run/m", "overlay", 0, "lowerdir=/,upperdir=/run/u,workdir=/run/w") == 0) {
      mount("/dev", "/run/m/dev", 0, MS_MOVE, 0);
      chdir("/run/m"); chroot("."); chdir("/");
    } else if (getenv("FLDEBUG")) say("init: overlay failed\n");
  }

  const char *ws = getenv("FLWS");
  if (ws && ws[0] == '1') {   // writable workspace on a second virtio-blk drive (ext4)
    if (mount("/dev/vdb", "/workspace", "ext4", 0, 0) != 0 && getenv("FLDEBUG")) say("init: ws mount failed\n");
  }
  char cmdbuf[256]; int ctl = -1;
  // remeasure: FLMODE=coldv (cold boot) uses the same control channel as snapc after restore: connect to
  // host port 1001, read the entrypoint, send the status byte back. Only the port-1000 snapshot step is skipped.
  int coldv = strcmp(mode, "coldv") == 0;
  if (strcmp(mode, "snapc") == 0 || coldv) {
    // Signal readiness, block until restore resets the vsock link, then connect back (guest-initiated, no race
    // with the reset) to fetch the entrypoint. The exit status goes back on the same connection.
    struct sockaddr_vm a = { .svm_family = AF_VSOCK, .svm_cid = VMADDR_CID_HOST, .svm_port = 1000 };
    if (!coldv) {
      int s = socket(AF_VSOCK, SOCK_STREAM, 0);
      if (connect(s, (struct sockaddr*)&a, sizeof a) == 0) { char c; write(s, "R", 1); read(s, &c, 1); close(s); }
    }
    a.svm_port = 1001;
    for (int tries = 0; tries < 2000; tries++) {
      ctl = socket(AF_VSOCK, SOCK_STREAM, 0);
      if (connect(ctl, (struct sockaddr*)&a, sizeof a) == 0) break;
      close(ctl); ctl = -1; usleep(500);
    }
    int n = 0; while (ctl >= 0 && n < (int)sizeof cmdbuf - 1 && read(ctl, cmdbuf + n, 1) == 1 && cmdbuf[n] != '\n') n++;
    cmdbuf[n] = 0; if (n) cmd = cmdbuf;
  }
  if (strcmp(mode, "snap") == 0) {
    int s = socket(AF_VSOCK, SOCK_STREAM, 0);
    struct sockaddr_vm a = { .svm_family = AF_VSOCK, .svm_cid = VMADDR_CID_HOST, .svm_port = 1000 };
    if (s >= 0 && connect(s, (struct sockaddr*)&a, sizeof a) == 0) {
      char c; write(s, "R", 1);
      read(s, &c, 1);           // snapshot point; returns on host reply or transport reset after restore
      close(s);
    } else if (getenv("FLDEBUG")) say("init: vsock connect failed\n");
  }

  boot_mark(123);
  pid_t pid = fork();
  if (pid == 0) {
    char *argv[] = { (char*)cmd, 0 };
    char *envp[] = { "PATH=/bin", 0 };
    execve(cmd, argv, envp);
    _exit(127);
  }
  int st = 0; waitpid(pid, &st, 0);
  if (ctl >= 0) { unsigned char rc = WIFEXITED(st) ? WEXITSTATUS(st) : 128; write(ctl, &rc, 1); close(ctl); }
  if (ws && ws[0] == '1') { sync(); umount("/workspace"); }
  if (getenv("FLDEBUG")) say(WIFEXITED(st) && WEXITSTATUS(st) == 0 ? "init: rc=0\n" : "init: rc!=0\n");
  reboot(RB_AUTOBOOT);          // with reboot=k this hits the i8042 reset, Firecracker exits
  return 0;
}
