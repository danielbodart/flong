// wbagent: guest side of the "owned copy" write-back (prototype).
//
// Watches one guest file system with a fanotify FILESYSTEM mark
// (FAN_REPORT_DFID_NAME_TARGET), collects changed paths, debounces them,
// then reconciles each dirty path against the guest view and streams ops
// (write/delete/mkdir/symlink/chmod/rename) over vsock to the host writer.
//
// Usage: wbagent [opts] <markdir> <prefix> <view> <cid> <port>
//   markdir  any dir on the fs to watch (the overlay upper tmpfs, or the tmpfs/ext4 copy)
//   prefix   absolute path that maps to the workspace root on that fs
//            (overlay: <rw>/upper; plain copy: same as view)
//   view     where the agent reads the current state (overlay merged dir, or the copy)
//   cid port vsock address of the host writer (CHV hybrid vsock: cid 2)
// Opts: -d <ms> debounce (quiet time, default 20)  -m <ms> max wait (default 50)
//       -x <rel> exclude a path prefix (repeat)      -n no FAN_MODIFY (close-write only)
//       -r <bytes> renames of files >= this become RENAME ops (default 1 MiB; dirs always)
//       -v verbose (batch stats on stderr)
// SIGUSR1 or SIGTERM: drain, send END, wait for the host ACK, print it, exit.
#define _GNU_SOURCE
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <poll.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/fanotify.h>
#include <sys/signalfd.h>
#include <sys/socket.h>
#include <linux/vm_sockets.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>

#ifndef FAN_RENAME
#define FAN_RENAME 0x10000000
#endif
#ifndef FAN_REPORT_TARGET_FID
#define FAN_REPORT_TARGET_FID 0x00001000
#endif
#ifndef FAN_EVENT_INFO_TYPE_OLD_DFID_NAME
#define FAN_EVENT_INFO_TYPE_OLD_DFID_NAME 10
#define FAN_EVENT_INFO_TYPE_NEW_DFID_NAME 12
#endif

struct hdr { uint8_t op; uint8_t pad[3]; uint32_t mode; uint32_t plen; uint32_t p2len; uint64_t dlen; int64_t mtime; };

static int sock, fan, mountfd;
static const char *prefix, *view;
static size_t prefixlen;
static char *excl[64]; static int nexcl;
static int debounce = 20, maxwait = 50, verbose, nomodify;
static long long renthresh = 1 << 20;
static long long st_ops, st_bytes, st_batches, st_events, st_stale, st_errs;

static double now_ms(void) { struct timespec t; clock_gettime(CLOCK_MONOTONIC, &t); return t.tv_sec * 1e3 + t.tv_nsec / 1e6; }
static void die(const char *m) { perror(m); exit(1); }

// ---- output buffer to the socket ----
static char obuf[1 << 18]; static size_t olen;
static void oflush(void) {
  size_t o = 0;
  while (o < olen) { ssize_t n = write(sock, obuf + o, olen - o); if (n < 0) { if (errno == EINTR) continue; die("write sock"); } o += n; }
  olen = 0;
}
static void oput(const void *p, size_t n) {
  if (n > sizeof obuf) { oflush(); size_t o = 0; while (o < n) { ssize_t k = write(sock, (const char *)p + o, n - o); if (k < 0) { if (errno == EINTR) continue; die("write sock"); } o += k; } return; }
  if (olen + n > sizeof obuf) oflush();
  memcpy(obuf + olen, p, n); olen += n;
}
static void op_send(char op, uint32_t mode, int64_t mtime, const char *p, const char *p2, const void *d, uint64_t dlen) {
  struct hdr h = { .op = op, .mode = mode, .plen = p ? strlen(p) : 0, .p2len = p2 ? strlen(p2) : 0, .dlen = dlen, .mtime = mtime };
  oput(&h, sizeof h); if (h.plen) oput(p, h.plen); if (h.p2len) oput(p2, h.p2len); if (dlen && d) oput(d, dlen);
  st_ops++; st_bytes += sizeof h + h.plen + h.p2len + dlen;
}

// ---- dirty set and rename list for one batch ----
#define F_CONTENT 1
#define F_ATTR 2
#define F_OPENW 4   /* last event on the path was MODIFY without CLOSE_WRITE */
#define F_CLOSED 8
struct dirty { char *path; int flags; unsigned char *fh; char *name; char *readpath; long seq; double since; };
static long seqno; static int draining, carried; static int holdms = 1000; static long long st_deferred;
static struct dirty *dv; static size_t dn, dcap;
struct ren { char *from, *to; };
static struct ren *rv; static size_t rn, rcap;

static int excluded(const char *rel) {
  for (int i = 0; i < nexcl; i++) {
    size_t l = strlen(excl[i]);
    if (!strncmp(rel, excl[i], l) && (rel[l] == 0 || rel[l] == '/')) return 1;
  }
  return 0;
}
// absolute path on the watched fs -> workspace-relative path ("" = root), or NULL if outside
static const char *relof(const char *abs) {
  if (strncmp(abs, prefix, prefixlen)) return NULL;
  if (abs[prefixlen] == 0) return "";
  if (abs[prefixlen] != '/') return NULL;
  return abs + prefixlen + 1;
}
static int fhpath(struct file_handle *fh, char *out, size_t outsz) {
  int fd = open_by_handle_at(mountfd, fh, O_PATH | O_CLOEXEC);
  if (fd < 0) return -1;
  char l[64]; snprintf(l, sizeof l, "/proc/self/fd/%d", fd);
  ssize_t n = readlink(l, out, outsz - 1); close(fd);
  if (n < 0) return -1; out[n] = 0;
  if (n >= 10 && !strcmp(out + n - 10, " (deleted)")) return -1;
  return 0;
}
static int touched(const char *rel) { // was rel (or an ancestor) dirtied earlier in this batch?
  for (size_t i = 0; i < dn; i++) {
    const char *p = dv[i].readpath ? dv[i].readpath : "";
    size_t l = strlen(p);
    if (!strcmp(p, rel)) return 1;
    if (l && !strncmp(rel, p, l) && rel[l] == '/' && (dv[i].flags & F_CONTENT)) return 1;
  }
  return 0;
}
static void add_dirty(const char *rel, int flags, struct file_handle *fh, const char *name) {
  if (!rel || excluded(rel) || !*rel) return;
  if (dn == dcap) { dcap = dcap ? dcap * 2 : 1024; dv = realloc(dv, dcap * sizeof *dv); }
  struct dirty *d = &dv[dn++];
  d->readpath = strdup(rel); d->path = NULL; d->flags = flags; d->fh = NULL; d->name = NULL;
  d->seq = seqno++; d->since = now_ms();
  if (fh && name) {
    size_t sz = sizeof *fh + fh->handle_bytes;
    d->fh = malloc(sz); memcpy(d->fh, fh, sz); d->name = strdup(name);
  }
}
static void add_ren(const char *from, const char *to) {
  if (rn == rcap) { rcap = rcap ? rcap * 2 : 64; rv = realloc(rv, rcap * sizeof *rv); }
  rv[rn].from = strdup(from); rv[rn].to = strdup(to); rn++;
  // keep order relative to dirty entries: a marker in the dirty list
}

// ---- event reading ----
static char ebuf[1 << 16] __attribute__((aligned(8)));
static int read_events(void) { // returns number of events read (0 = EAGAIN)
  ssize_t len = read(fan, ebuf, sizeof ebuf);
  if (len < 0) { if (errno == EAGAIN || errno == EINTR) return 0; die("read fanotify"); }
  int n = 0;
  for (struct fanotify_event_metadata *m = (void *)ebuf; FAN_EVENT_OK(m, len); m = FAN_EVENT_NEXT(m, len)) {
    n++; st_events++;
    if (m->mask & FAN_Q_OVERFLOW) { fprintf(stderr, "wbagent: QUEUE OVERFLOW\n"); st_errs++; continue; }
    struct file_handle *dfh = NULL, *ofh = NULL, *nfh = NULL; const char *dname = NULL, *oname = NULL, *nname = NULL;
    for (char *p = (char *)(m + 1); p < (char *)m + m->event_len;) {
      struct fanotify_event_info_header *ih = (void *)p;
      if (ih->len == 0) break;
      struct fanotify_event_info_fid *fi = (void *)p;
      struct file_handle *fh = (void *)fi->handle;
      const char *nm = (const char *)fh->f_handle + fh->handle_bytes;
      switch (ih->info_type) {
      case FAN_EVENT_INFO_TYPE_DFID_NAME: dfh = fh; dname = nm; break;
      case FAN_EVENT_INFO_TYPE_OLD_DFID_NAME: ofh = fh; oname = nm; break;
      case FAN_EVENT_INFO_TYPE_NEW_DFID_NAME: nfh = fh; nname = nm; break;
      }
      p += ih->len;
    }
    char a[PATH_MAX], b[PATH_MAX];
    if (m->mask & FAN_RENAME) {
      const char *from = NULL, *to = NULL;
      char fa[PATH_MAX], ta[PATH_MAX];
      if (ofh && fhpath(ofh, a, sizeof a) == 0) { snprintf(fa, sizeof fa, "%s/%s", a, oname); from = relof(fa); }
      if (nfh && fhpath(nfh, b, sizeof b) == 0) { snprintf(ta, sizeof ta, "%s/%s", b, nname); to = relof(ta); }
      if (from && excluded(from)) from = NULL;
      if (to && excluded(to)) to = NULL;
      int big = 0;
      if (from && to) { // decide: RENAME op (dir or big file, not touched in this batch) or delete+write
        struct stat st; char vp[PATH_MAX]; snprintf(vp, sizeof vp, "%s/%s", view, to);
        if (lstat(vp, &st) == 0 && (S_ISDIR(st.st_mode) || st.st_size >= renthresh)) big = 1;
        if (touched(from)) big = 0;
      }
      if (big) {
        // marker entry: flags 0, path = "\x01from\x01to" handled in process()
        char mk[2 * PATH_MAX + 4]; snprintf(mk, sizeof mk, "\x01%s", from);
        if (dn == dcap) { dcap = dcap ? dcap * 2 : 1024; dv = realloc(dv, dcap * sizeof *dv); }
        struct dirty *d = &dv[dn++];
        d->readpath = strdup(mk); d->path = strdup(to); d->flags = 0; d->fh = NULL; d->name = NULL;
      } else {
        if (from) add_dirty(from, F_CONTENT, ofh, oname);
        if (to) add_dirty(to, F_CONTENT, nfh, nname);
      }
      continue;
    }
    if (!dfh) continue;
    if (fhpath(dfh, a, sizeof a) != 0) { st_stale++; continue; }
    const char *rel;
    if (!strcmp(dname, ".")) { rel = relof(a); }
    else { snprintf(b, sizeof b, "%s/%s", a, dname); rel = relof(b); }
    if (!rel) continue;
    int fl = (m->mask & (FAN_CREATE | FAN_DELETE | FAN_MODIFY | FAN_CLOSE_WRITE)) ? F_CONTENT : F_ATTR;
    if (m->mask & FAN_CLOSE_WRITE) fl |= F_CLOSED;
    else if (m->mask & FAN_MODIFY) fl |= F_OPENW;
    add_dirty(rel, fl, strcmp(dname, ".") ? dfh : NULL, strcmp(dname, ".") ? dname : NULL);
  }
  return n;
}

// ---- reconcile and send ----
static char fbuf[1 << 20];
static void send_path(const char *rel, int flags) {
  char vp[PATH_MAX]; snprintf(vp, sizeof vp, "%s/%s", view, rel);
  struct stat st;
  if (lstat(vp, &st) != 0) { op_send('D', 0, 0, rel, NULL, NULL, 0); return; }
  int64_t mt = (int64_t)st.st_mtim.tv_sec * 1000000000LL + st.st_mtim.tv_nsec;
  uint32_t mode = st.st_mode & 07777;
  if (S_ISDIR(st.st_mode)) { op_send('M', mode, mt, rel, NULL, NULL, 0); return; }
  if (S_ISLNK(st.st_mode)) {
    char t[PATH_MAX]; ssize_t n = readlink(vp, t, sizeof t);
    if (n >= 0) op_send('L', 0, mt, rel, NULL, t, n);
    return;
  }
  if (!S_ISREG(st.st_mode)) return; // fifos, devices, overlay whiteouts are not copied
  if (!(flags & F_CONTENT)) { op_send('C', mode, mt, rel, NULL, NULL, 0); return; }
  int fd = open(vp, O_RDONLY | O_CLOEXEC | O_NOFOLLOW);
  if (fd < 0) { op_send('D', 0, 0, rel, NULL, NULL, 0); return; }
  if (fstat(fd, &st) != 0) { close(fd); return; }
  uint64_t size = st.st_size;
  struct hdr h = { .op = 'W', .mode = mode, .plen = strlen(rel), .dlen = size, .mtime = mt };
  oput(&h, sizeof h); oput(rel, h.plen);
  uint64_t sent = 0;
  while (sent < size) {
    size_t want = size - sent > sizeof fbuf ? sizeof fbuf : size - sent;
    ssize_t n = read(fd, fbuf, want);
    if (n <= 0) { // the file shrank under us: pad with zeros, a later event resends it
      memset(fbuf, 0, want); n = want; st_errs++;
    }
    oput(fbuf, n); sent += n;
  }
  close(fd);
  st_ops++; st_bytes += sizeof h + h.plen + size;
}
static int cmp_asc(const void *a, const void *b) { return strcmp(*(char *const *)a, *(char *const *)b); }
static int depth(const char *p) { int d = 0; for (; *p; p++) d += *p == '/'; return d; }
static int cmp_del(const void *a, const void *b) {
  const char *x = *(char *const *)a, *y = *(char *const *)b;
  int dx = depth(x), dy = depth(y); if (dx != dy) return dy - dx; return strcmp(x, y);
}
struct pf { char *p; int f; long seq; int last; double since; };
static int cmp_pf(const void *a, const void *b) {
  const struct pf *x = a, *y = b; int c = strcmp(x->p, y->p);
  return c ? c : (x->seq < y->seq ? -1 : x->seq > y->seq);
}

static void process(void) {
  carried = 0;
  if (!dn) return;
  double t0 = now_ms();
  st_batches++;
  // pass 1: renames in order; resolve current paths of dirty entries
  struct pf *all = malloc(dn * sizeof *all); size_t na = 0;
  for (size_t i = 0; i < dn; i++) {
    struct dirty *d = &dv[i];
    if (d->flags == 0 && d->readpath[0] == '\x01') { op_send('R', 0, 0, d->readpath + 1, d->path, NULL, 0); continue; }
    const char *rel = d->readpath;
    char a[PATH_MAX], b[PATH_MAX];
    if (d->fh && fhpath((struct file_handle *)d->fh, a, sizeof a) == 0) {
      snprintf(b, sizeof b, "%s/%s", a, d->name);
      const char *r = relof(b);
      if (r && *r && !excluded(r)) rel = r;
    }
    all[na].p = strdup(rel); all[na].f = d->flags; all[na].seq = d->seq; all[na].since = d->since;
    all[na].last = d->flags & (F_OPENW | F_CLOSED); na++;
  }
  qsort(all, na, sizeof *all, cmp_pf);
  size_t u = 0;
  for (size_t i = 0; i < na; i++) {
    if (u && !strcmp(all[u - 1].p, all[i].p)) {
      all[u - 1].f |= all[i].f; if (all[i].last) all[u - 1].last = all[i].last;
      if (all[i].since < all[u - 1].since) all[u - 1].since = all[i].since;
      free(all[i].p); continue;
    }
    all[u++] = all[i];
  }
  // files still open for write (MODIFY, no CLOSE_WRITE yet) wait for the close, up to holdms
  static struct dirty *carry; static size_t ncarry, ccap; ncarry = 0;
  if (!draining) {
    double n = now_ms(); size_t k = 0;
    for (size_t i = 0; i < u; i++) {
      if (all[i].last == F_OPENW && n - all[i].since < holdms) {
        if (ncarry == ccap) { ccap = ccap ? ccap * 2 : 64; carry = realloc(carry, ccap * sizeof *carry); }
        carry[ncarry++] = (struct dirty){ .path = NULL, .flags = (all[i].f & ~(F_OPENW | F_CLOSED)) | F_OPENW, .readpath = all[i].p, .seq = all[i].seq, .since = all[i].since };
        st_deferred++; continue;
      }
      all[k++] = all[i];
    }
    u = k;
  }
  // pass 2: deletes deepest first, then the rest in ascending order (parents first)
  char **dels = malloc(u * sizeof *dels); size_t nd = 0;
  struct stat st; char vp[PATH_MAX];
  int *gone = calloc(u, sizeof *gone);
  for (size_t i = 0; i < u; i++) {
    snprintf(vp, sizeof vp, "%s/%s", view, all[i].p);
    if (lstat(vp, &st) != 0) { gone[i] = 1; dels[nd++] = all[i].p; }
  }
  qsort(dels, nd, sizeof *dels, cmp_del);
  for (size_t i = 0; i < nd; i++) op_send('D', 0, 0, dels[i], NULL, NULL, 0);
  for (size_t i = 0; i < u; i++) if (!gone[i]) send_path(all[i].p, all[i].f);
  op_send('B', 0, 0, NULL, NULL, NULL, 0);
  oflush();
  if (verbose) fprintf(stderr, "wbagent: batch %lld paths=%zu dels=%zu carried=%zu %.2f ms\n", st_batches, u, nd, ncarry, now_ms() - t0);
  for (size_t i = 0; i < u; i++) free(all[i].p);
  free(all); free(dels); free(gone);
  for (size_t i = 0; i < dn; i++) { free(dv[i].path); free(dv[i].readpath); free(dv[i].fh); free(dv[i].name); }
  dn = 0;
  for (size_t i = 0; i < ncarry; i++) {
    if (dn == dcap) { dcap = dcap ? dcap * 2 : 1024; dv = realloc(dv, dcap * sizeof *dv); }
    dv[dn++] = carry[i];
  }
  if (ncarry) carried = 1;
  (void)cmp_asc;
}

int main(int argc, char **argv) {
  int o;
  while ((o = getopt(argc, argv, "d:m:x:nr:vh:")) != -1) switch (o) {
    case 'd': debounce = atoi(optarg); break;
    case 'm': maxwait = atoi(optarg); break;
    case 'x': if (nexcl < 64) excl[nexcl++] = optarg; break;
    case 'n': nomodify = 1; break;
    case 'r': renthresh = atoll(optarg); break;
    case 'v': verbose = 1; break;
    case 'h': holdms = atoi(optarg); break;
    default: fprintf(stderr, "usage: wbagent [-d ms] [-m ms] [-x rel]... [-n] [-r bytes] [-v] <markdir> <prefix> <view> <cid> <port>\n"); return 2;
  }
  if (argc - optind != 5) { fprintf(stderr, "wbagent: need 5 args\n"); return 2; }
  const char *markdir = argv[optind]; prefix = argv[optind + 1]; view = argv[optind + 2];
  prefixlen = strlen(prefix);
  unsigned cid = atoi(argv[optind + 3]), port = atoi(argv[optind + 4]);

  sigset_t ss; sigemptyset(&ss); sigaddset(&ss, SIGUSR1); sigaddset(&ss, SIGTERM);
  sigprocmask(SIG_BLOCK, &ss, NULL);
  int sfd = signalfd(-1, &ss, SFD_CLOEXEC | SFD_NONBLOCK);

  fan = fanotify_init(FAN_CLASS_NOTIF | FAN_CLOEXEC | FAN_NONBLOCK | FAN_UNLIMITED_QUEUE | FAN_REPORT_DFID_NAME | FAN_REPORT_FID | FAN_REPORT_TARGET_FID, O_RDONLY | O_LARGEFILE);
  if (fan < 0) die("fanotify_init");
  uint64_t mask = FAN_CREATE | FAN_DELETE | FAN_RENAME | FAN_CLOSE_WRITE | FAN_ATTRIB | FAN_ONDIR;
  if (!nomodify) mask |= FAN_MODIFY;
  if (fanotify_mark(fan, FAN_MARK_ADD | FAN_MARK_FILESYSTEM, mask, AT_FDCWD, markdir) != 0) die("fanotify_mark");
  mountfd = open(markdir, O_RDONLY | O_DIRECTORY | O_CLOEXEC);
  if (mountfd < 0) die("open markdir");

  sock = socket(AF_VSOCK, SOCK_STREAM | SOCK_CLOEXEC, 0);
  struct sockaddr_vm sa = { .svm_family = AF_VSOCK, .svm_cid = cid, .svm_port = port };
  if (connect(sock, (struct sockaddr *)&sa, sizeof sa) != 0) die("connect vsock");
  printf("WBAGENT READY\n"); fflush(stdout);

  double first = 0, last = 0; int pending = 0, stop = 0;
  for (;;) {
    int to = -1;
    if (pending) {
      double n = now_ms();
      double t1 = last + debounce, t2 = first + maxwait;
      double t = t1 < t2 ? t1 : t2;
      to = t > n ? (int)(t - n + 0.999) : 0;
    }
    struct pollfd p[2] = { { fan, POLLIN, 0 }, { sfd, POLLIN, 0 } };
    int r = poll(p, 2, to);
    if (r < 0 && errno != EINTR) die("poll");
    if (p[1].revents & POLLIN) { struct signalfd_siginfo si; while (read(sfd, &si, sizeof si) > 0) {} stop = 1; }
    if (p[0].revents & POLLIN) {
      int got = 0; while (read_events() > 0) got = 1;
      if (got) { last = now_ms(); if (!pending) { pending = 1; first = last; } }
    }
    if (stop) break;
    if (pending) {
      double n = now_ms();
      if (n >= last + debounce || n >= first + maxwait) {
        process(); pending = carried;
        if (carried) { first = last = now_ms(); }
      }
    }
  }
  // drain: all events of the finished payload are queued already (fsnotify is synchronous)
  double d0 = now_ms();
  draining = 1;
  while (read_events() > 0) {}
  process();
  op_send('E', 0, 0, NULL, NULL, NULL, 0); oflush();
  shutdown(sock, SHUT_WR);
  char rb[65536]; size_t rl = 0; ssize_t n;
  while ((n = read(sock, rb + rl, sizeof rb - 1 - rl)) > 0) rl += n;
  rb[rl] = 0;
  printf("WBAGENT DONE drain_ms=%.2f batches=%lld events=%lld ops=%lld bytes=%lld stale=%lld errs=%lld deferred=%lld\n%s",
         now_ms() - d0, st_batches, st_events, st_ops, st_bytes, st_stale, st_errs, st_deferred, rb);
  fflush(stdout);
  return 0;
}
