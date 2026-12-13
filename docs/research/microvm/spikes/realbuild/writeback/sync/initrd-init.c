// PID 1 from the initramfs for the "initrd" mode: the workspace is in rootfs (tmpfs) at /ws.
// Mount the erofs root, bind rootfs at <root>/hostws, switch root, exec the normal /init.
#include <stdio.h>
#include <sys/mount.h>
#include <sys/stat.h>
#include <unistd.h>
int main(void) {
  mkdir("/dev", 0755); mount("devtmpfs", "/dev", "devtmpfs", 0, NULL);
  mkdir("/r", 0755);
  if (mount("/dev/vda", "/r", "erofs", MS_RDONLY, NULL)) { perror("mount root"); return 1; }
  if (mount("/", "/r/hostws", NULL, MS_BIND, NULL)) { perror("bind rootfs"); return 1; }
  umount2("/dev", MNT_DETACH);
  if (chdir("/r") || mount(".", "/", NULL, MS_MOVE, NULL) || chroot(".") || chdir("/")) { perror("switch"); return 1; }
  execl("/init", "/init", (char *)NULL);
  perror("exec /init"); return 1;
}
