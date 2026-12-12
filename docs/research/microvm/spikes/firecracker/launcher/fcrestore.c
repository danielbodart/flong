// fcrestore <firecracker> <snapdir> : spawn firecracker with an API socket, PUT /snapshot/load (resume),
// then wait for firecracker to exit. Stands in for what a flong backend would do in-process (no curl, no shell).
#define _GNU_SOURCE
#include <errno.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>
#include <fcntl.h>

static double now(void) { struct timespec t; clock_gettime(CLOCK_MONOTONIC, &t); return t.tv_sec * 1e3 + t.tv_nsec / 1e6; }
int main(int argc, char **argv) {
  double t0 = now(), tload = 0, tstat = 0; int guest_rc = -1;
  if (argc < 3) { fprintf(stderr, "usage: fcrestore <firecracker> <snapdir>\n"); return 2; }
  const char *fc = argv[1], *d = argv[2];
  char api[512], vs[512], body[2048], req[4096];
  snprintf(api, sizeof api, "%s/api.sock", d); snprintf(vs, sizeof vs, "%s/v.sock", d);
  unlink(api); unlink(vs);
  const char *cmd = getenv("FCCMD"); int lst = -1;
  char vsl[520]; snprintf(vsl, sizeof vsl, "%s_1001", vs);
  if (cmd) {  // the guest connects back to host port 1001; firecracker forwards that to <uds>_1001
    unlink(vsl);
    struct sockaddr_un v = { .sun_family = AF_UNIX }; strncpy(v.sun_path, vsl, sizeof v.sun_path - 1);
    lst = socket(AF_UNIX, SOCK_STREAM, 0); bind(lst, (struct sockaddr*)&v, sizeof v); listen(lst, 1);
  }
  pid_t pid = fork();
  if (pid == 0) {
    int nul = open("/dev/null", O_RDWR); dup2(nul, 0);
    if (!getenv("FCVERBOSE")) { dup2(nul, 1); }
    execl(fc, fc, "--api-sock", api, "--level", "Error", (char*)0); _exit(127);
  }
  struct sockaddr_un a = { .sun_family = AF_UNIX }; strncpy(a.sun_path, api, sizeof a.sun_path - 1);
  int s;
  for (;;) {   // busy-poll for the API socket; firecracker binds it within a few ms
    s = socket(AF_UNIX, SOCK_STREAM, 0);
    if (connect(s, (struct sockaddr*)&a, sizeof a) == 0) break;
    close(s);
    struct timespec ts = {0, 50000}; nanosleep(&ts, 0);
  }
  int n = snprintf(body, sizeof body,
    "{\"snapshot_path\":\"%s/vm.snap\",\"mem_backend\":{\"backend_type\":\"File\",\"backend_path\":\"%s/vm.mem\"},\"resume_vm\":true}", d, d);
  int m = snprintf(req, sizeof req, "PUT /snapshot/load HTTP/1.1\r\nHost: x\r\nContent-Type: application/json\r\nContent-Length: %d\r\n\r\n%s", n, body);
  write(s, req, m);
  char resp[1024]; ssize_t r = read(s, resp, sizeof resp - 1);
  if (r <= 0 || !strstr(resp, " 204")) { if (r > 0) { resp[r] = 0; fprintf(stderr, "load failed: %s\n", resp);} kill(pid, 9); }
  close(s); tload = now();
  if (cmd) {
    int c = accept(lst, 0, 0);
    char line[300]; int k = snprintf(line, sizeof line, "%s\n", cmd); write(c, line, k);
    unsigned char rc; if (read(c, &rc, 1) == 1) guest_rc = rc;
    tstat = now(); close(c); close(lst); unlink(vsl);
  }
  int st; waitpid(pid, &st, 0);
  if (getenv("FCTIME")) fprintf(stderr, "load_done=%.2f guest_rc=%d status=%.2f vmm_exit=%.2f ms\n", tload - t0, guest_rc, tstat ? tstat - t0 : 0, now() - t0);
  if (cmd && guest_rc != 0) return guest_rc < 0 ? 125 : guest_rc;
  unlink(api); unlink(vs);
  return WIFEXITED(st) ? WEXITSTATUS(st) : 128 + WTERMSIG(st);
}
