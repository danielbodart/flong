// vmt: time one microVM (or flong) launch with CLOCK_MONOTONIC and report TWO numbers:
//   status = from t0 until the host knows the guest entrypoint's exit status;
//   exit   = from t0 until the VMM process has exited (waitpid).
// t0 is taken before any per-run setup (sockets, virtiofsd spawn, memfile), as in round 1's launch.c.
//
// Usage:
//   vmt [--vfs-sock PATH --vfs CMD... ---] [--memfile PATH SIZE_MB]
//       [--marker]                  read the VMM stdout; status = time the line "@FLRC=<n>" is complete
//       [--uds-listen PATH]         listen on a unix socket (Firecracker/CHV hybrid vsock "<uds>_<port>");
//                                   on accept send "<cmd>\n", status = time one status byte is read
//       [--vsock-listen PORT]       same over AF_VSOCK (QEMU vhost-vsock); guest connects to CID 2
//       [--cmd STR]                 command line to send over the socket (default "/bin/true")
//       [--fc-restore SNAPDIR]      Firecracker: connect to SNAPDIR/api.sock and PUT /snapshot/load (resume)
//       [--no-status]               no guest signal: status = exit, guest rc = process rc (flong)
//       [--unlink PATH]             remove PATH before t0 (Firecracker refuses to bind an existing vsock uds)
//       -- PROG ARGS...
// hybrid additions (copy of remeasure/tools/vmt.c):
//       [--vfs2-sock PATH] [--vfs2 PROG ARGS... ---]   a second virtiofsd, spawned with the first
//       [--pre PROG ARGS... ---]   run PROG and wait for it inside the timed region, before the VMM
// Output on stdout: "<status_us> <exit_us> <guest_rc> <vmm_rc>". status_us is -1 when no status arrived.
// VMM stdio: stdin /dev/null; stdout a pipe with --marker, else /dev/null; stderr /dev/null
// unless VMT_VERBOSE is set. Hang guard: SIGKILL the VMM after 20 s.
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/syscall.h>
#include <sys/un.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>
#include <linux/vm_sockets.h>

static long long now_us(void) {
  struct timespec t;
  clock_gettime(CLOCK_MONOTONIC, &t);
  return (long long)t.tv_sec * 1000000LL + t.tv_nsec / 1000;
}

static int verbose;
static pid_t spawn(char **argv, int out_fd) {
  pid_t p = fork();
  if (p == 0) {
    int nul = open("/dev/null", O_RDWR);
    dup2(nul, 0);
    dup2(out_fd >= 0 ? out_fd : (verbose ? 1 : nul), 1);
    if (!verbose) dup2(nul, 2);
    execv(argv[0], argv);
    perror("execv");
    _exit(127);
  }
  return p;
}

int main(int argc, char **argv) {
  const char *sock = NULL, *memfile = NULL, *uds = NULL, *cmd = "/bin/true", *snapdir = NULL;
  long memmb = 0; int vport = -1, marker = 0, nostatus = 0;
  char **vfs = NULL, **vmm = NULL, **vfs2 = NULL, **pre = NULL; const char *sock2 = NULL;
  verbose = getenv("VMT_VERBOSE") != NULL;
  for (int i = 1; i < argc; i++) {
    if (!strcmp(argv[i], "--vfs-sock")) sock = argv[++i];
    else if (!strcmp(argv[i], "--memfile")) { memfile = argv[++i]; memmb = atol(argv[++i]); }
    else if (!strcmp(argv[i], "--marker")) marker = 1;
    else if (!strcmp(argv[i], "--uds-listen")) uds = argv[++i];
    else if (!strcmp(argv[i], "--vsock-listen")) vport = atoi(argv[++i]);
    else if (!strcmp(argv[i], "--cmd")) cmd = argv[++i];
    else if (!strcmp(argv[i], "--fc-restore")) snapdir = argv[++i];
    else if (!strcmp(argv[i], "--no-status")) nostatus = 1;
    else if (!strcmp(argv[i], "--unlink")) unlink(argv[++i]);   // before t0: a stale VMM socket
    else if (!strcmp(argv[i], "--vfs2-sock")) sock2 = argv[++i];
    else if (!strcmp(argv[i], "--vfs2") || !strcmp(argv[i], "--pre")) {
      char ***dst = !strcmp(argv[i], "--pre") ? &pre : &vfs2;
      *dst = &argv[i + 1];
      while (i < argc && strcmp(argv[i], "---")) i++;
      if (i < argc) argv[i] = NULL;
    }
    else if (!strcmp(argv[i], "--vfs")) {
      vfs = &argv[i + 1];
      while (i < argc && strcmp(argv[i], "---")) i++;
      if (i < argc) argv[i] = NULL;
    } else if (!strcmp(argv[i], "--")) { vmm = &argv[i + 1]; break; }
    else { fprintf(stderr, "vmt: unknown option %s\n", argv[i]); return 2; }
  }
  if (!vmm || !vmm[0]) { fprintf(stderr, "usage: see source\n"); return 2; }
  if (sock) unlink(sock);
  if (sock2) unlink(sock2);
  if (memfile) unlink(memfile);
  if (uds) unlink(uds);
  char api[600] = "";
  char vsk[600] = "";
  if (snapdir) {  // as round 1's fcrestore.c: remove the API socket and the vsock uds left by the last run
    snprintf(api, sizeof api, "%s/api.sock", snapdir); unlink(api);
    snprintf(vsk, sizeof vsk, "%s/v.sock", snapdir); unlink(vsk);
  }

  long long t0 = now_us(), tstat = -1;
  int guest_rc = -1;

  // Control channel listener (bound before the VMM starts, inside the timed region).
  int lst = -1;
  if (uds) {
    struct sockaddr_un a = { .sun_family = AF_UNIX };
    strncpy(a.sun_path, uds, sizeof a.sun_path - 1);
    lst = socket(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0);
    if (bind(lst, (struct sockaddr *)&a, sizeof a) || listen(lst, 1)) { perror("uds listen"); return 1; }
  } else if (vport >= 0) {
    struct sockaddr_vm a = { .svm_family = AF_VSOCK, .svm_cid = VMADDR_CID_ANY, .svm_port = (unsigned)vport };
    lst = socket(AF_VSOCK, SOCK_STREAM | SOCK_CLOEXEC, 0);
    if (lst < 0 || bind(lst, (struct sockaddr *)&a, sizeof a) || listen(lst, 1)) { perror("vsock listen"); return 1; }
  }

  if (pre) {
    pid_t pp = spawn(pre, -1); int pst;
    waitpid(pp, &pst, 0);
    if (!WIFEXITED(pst) || WEXITSTATUS(pst)) { fprintf(stderr, "pre failed\n"); return 1; }
  }
  pid_t vp = 0, vp2 = 0;
  if (vfs2) vp2 = spawn(vfs2, -1);
  if (vfs) {
    vp = spawn(vfs, -1);
    struct stat st;
    // Busy-poll for the socket, as round 1: lowest latency; the wait is about 1 ms.
    while (stat(sock, &st) != 0) {
      int status;
      if (waitpid(vp, &status, WNOHANG) == vp) { fprintf(stderr, "virtiofsd died\n"); return 1; }
    }
  }
  if (vfs2) {
    struct stat st;
    while (stat(sock2, &st) != 0) {
      int status;
      if (waitpid(vp2, &status, WNOHANG) == vp2) { fprintf(stderr, "virtiofsd 2 died\n"); return 1; }
    }
  }
  if (memfile) {
    int fd = open(memfile, O_RDWR | O_CREAT | O_TRUNC | O_CLOEXEC, 0600);
    if (fd < 0 || ftruncate(fd, memmb << 20) != 0) { perror("memfile"); return 1; }
    close(fd);
  }
  int pfd[2] = { -1, -1 };
  if (marker && pipe2(pfd, O_CLOEXEC)) { perror("pipe"); return 1; }
  pid_t mp = spawn(vmm, pfd[1]);
  if (pfd[1] >= 0) close(pfd[1]);
  int pidfd = (int)syscall(SYS_pidfd_open, mp, 0);
  if (pidfd < 0) { perror("pidfd_open"); return 1; }

  if (snapdir) {
    // Same protocol as round 1's fcrestore.c: busy-poll the API socket, then one PUT.
    struct sockaddr_un a = { .sun_family = AF_UNIX };
    strncpy(a.sun_path, api, sizeof a.sun_path - 1);
    int s;
    for (;;) {
      s = socket(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0);
      if (connect(s, (struct sockaddr *)&a, sizeof a) == 0) break;
      close(s);
      if (waitpid(mp, NULL, WNOHANG) == mp) { fprintf(stderr, "vmm died before API\n"); return 1; }
      struct timespec ts = { 0, 50000 }; nanosleep(&ts, 0);
    }
    char body[2048], req[4096], resp[1024];
    int n = snprintf(body, sizeof body,
      "{\"snapshot_path\":\"%s/vm.snap\",\"mem_backend\":{\"backend_type\":\"File\",\"backend_path\":\"%s/vm.mem\"},\"resume_vm\":true}",
      snapdir, snapdir);
    int m = snprintf(req, sizeof req,
      "PUT /snapshot/load HTTP/1.1\r\nHost: x\r\nContent-Type: application/json\r\nContent-Length: %d\r\n\r\n%s", n, body);
    if (write(s, req, m) != m) perror("api write");
    ssize_t r = read(s, resp, sizeof resp - 1);
    if (r <= 0 || !strstr(resp, " 204")) {
      if (r > 0) { resp[r] = 0; fprintf(stderr, "load failed: %s\n", resp); }
      kill(mp, SIGKILL);
    }
    close(s);
  }

  // Event loop: VMM exit (pidfd), marker pipe, control socket.
  int conn = -1, status = 0, exited = 0;
  long long texit = -1;
  char mbuf[256]; int mlen = 0;
  while (!exited) {
    struct pollfd p[4]; int np = 0, ipid, ipipe = -1, ilst = -1, iconn = -1;
    p[np].fd = pidfd; p[np].events = POLLIN; ipid = np++;
    if (pfd[0] >= 0) { p[np].fd = pfd[0]; p[np].events = POLLIN; ipipe = np++; }
    if (lst >= 0 && conn < 0) { p[np].fd = lst; p[np].events = POLLIN; ilst = np++; }
    if (conn >= 0) { p[np].fd = conn; p[np].events = POLLIN; iconn = np++; }
    long long left = 20000000LL - (now_us() - t0);
    if (left <= 0) { kill(mp, SIGKILL); waitpid(mp, &status, 0); texit = now_us(); break; }
    int r = poll(p, np, (int)(left / 1000) + 1);
    if (r < 0) { if (errno == EINTR) continue; perror("poll"); return 1; }
    if (ipipe >= 0 && (p[ipipe].revents & (POLLIN | POLLHUP))) {
      char b[512]; ssize_t k = read(pfd[0], b, sizeof b);
      if (k <= 0) { close(pfd[0]); pfd[0] = -1; }
      for (ssize_t j = 0; j < k && tstat < 0; j++) {
        // Keep the tail of the stream; look for "@FLRC=<digits>" followed by a non-digit.
        if (mlen == (int)sizeof mbuf - 1) { memmove(mbuf, mbuf + 128, mlen - 128); mlen -= 128; }
        mbuf[mlen++] = b[j]; mbuf[mlen] = 0;
        char *q = strstr(mbuf, "@FLRC=");
        if (q) {
          char *d = q + 6, *e = d;
          while (*e >= '0' && *e <= '9') e++;
          if (*e && e > d) { tstat = now_us(); guest_rc = atoi(d); }
        }
      }
      if (verbose && k > 0) fwrite(b, 1, k, stderr);
    }
    if (ilst >= 0 && (p[ilst].revents & POLLIN)) {
      conn = accept4(lst, NULL, NULL, SOCK_CLOEXEC);
      if (verbose) fprintf(stderr, "vmt: accept at %lld us\n", now_us() - t0);
      if (conn >= 0) {
        char line[600]; int k = snprintf(line, sizeof line, "%s\n", cmd);
        if (write(conn, line, k) != k) perror("cmd write");
      }
    }
    if (iconn >= 0 && (p[iconn].revents & (POLLIN | POLLHUP))) {
      unsigned char b;
      if (read(conn, &b, 1) == 1 && tstat < 0) { tstat = now_us(); guest_rc = b; }
      close(conn); conn = -2;   // one connection per run
    }
    if (p[ipid].revents & POLLIN) {
      waitpid(mp, &status, 0);
      texit = now_us();
      exited = 1;
    }
  }
  int vmm_rc = WIFEXITED(status) ? WEXITSTATUS(status) : 128 + WTERMSIG(status);
  if (memfile) unlink(memfile);
  if (lst >= 0) close(lst);
  if (uds) unlink(uds);
  if (snapdir) { unlink(api); unlink(vsk); }
  if (vp) {
    // virtiofsd exits by itself when the VMM disconnects. Give it 2 s.
    for (int i = 0; i < 2000; i++) {
      if (waitpid(vp, NULL, WNOHANG) == vp) { vp = 0; break; }
      usleep(1000);
    }
    if (vp) { kill(vp, SIGKILL); waitpid(vp, NULL, 0); }
  }
  if (vp2) {
    for (int i = 0; i < 2000; i++) {
      if (waitpid(vp2, NULL, WNOHANG) == vp2) { vp2 = 0; break; }
      usleep(1000);
    }
    if (vp2) { kill(vp2, SIGKILL); waitpid(vp2, NULL, 0); }
  }
  if (nostatus) { tstat = texit; guest_rc = vmm_rc; }
  printf("%lld %lld %d %d\n", tstat < 0 ? -1 : tstat - t0, texit - t0, guest_rc, vmm_rc);
  return 0;
}
