// krun-ws <root.erofs> <wsdir> <cpus> <mib> <dax_mib> -- NAME=VAL...
// libkrun microVM: erofs root on virtio-blk (read-only), workspace on an
// in-process virtiofs device with tag "ws" (DAX window dax_mib MiB; 0 = libkrun default).
// Runs /init (not PID 1 here; init.krun is) with the given env.
#include <libkrun.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
static void chk(int r, const char *w) { if (r < 0) { fprintf(stderr, "%s: %s\n", w, strerror(-r)); exit(1); } }
int main(int argc, char **argv) {
  if (argc < 7 || strcmp(argv[6], "--")) { fprintf(stderr, "usage: krun-ws img ws cpus mib dax_mib -- ENV...\n"); return 2; }
  chk(krun_set_log_level(getenv("KRUN_LOG") ? atoi(getenv("KRUN_LOG")) : 0), "log");
  int ctx = krun_create_ctx(); chk(ctx, "ctx");
  chk(krun_set_vm_config(ctx, atoi(argv[3]), atoi(argv[4])), "cfg");
  chk(krun_add_disk(ctx, "root", argv[1], true), "disk");
  chk(krun_set_root_disk_remount(ctx, "/dev/vda", "erofs", "ro"), "remount");
  if (atol(argv[5]) > 0) chk(krun_add_virtiofs2(ctx, "ws", argv[2], (unsigned long long)atol(argv[5]) << 20), "virtiofs");
  else chk(krun_add_virtiofs(ctx, "ws", argv[2]), "virtiofs");
  const char *av[] = { NULL };
  chk(krun_set_exec(ctx, "/init", av, (const char *const *)&argv[7]), "exec");
  chk(krun_start_enter(ctx), "start");
  return 1;
}
