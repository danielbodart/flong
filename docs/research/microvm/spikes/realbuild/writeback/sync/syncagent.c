// syncagent: guest side of the two-way "synced copy" (prototype, round 4).
//
// Guest -> host: a fanotify FILESYSTEM mark (FID + DFID_NAME + RENAME) on the
// guest copy collects changed paths. After a debounce, each dirty path is
// reconciled against the guest view and sent as one op (write, delete, mkdir,
// symlink, chmod, rename) over vsock.
// Host -> guest: the host sends ops on the same stream. The agent applies them
// atomically (temp file + rename) and records the result in the "known" table.
// Echo suppression: a dirty path whose current lstat key equals known[path]
// is not sent. known[] holds the last state both sides agree on: the start
// snapshot (-S), the last state sent, or the last host op applied.
// Conflicts: every guest op carries hseen = the seq of the last host op the
// agent applied. The host arbitrates (see synchost.py). If a host op arrives
// for a path that has an unsent local change, the agent sends the local
// version first, so the host can save it aside.
//
// Usage: syncagent [opts] <markdir> <prefix> <view> <cid> <port>
//   markdir  dir on the fs to mark (copy fs, or the overlay upper fs)
//   prefix   path on that fs that maps to the workspace root
//   view     where the agent reads and writes the workspace (copy root or overlay merged dir)
// Opts: -d ms debounce (20)  -m ms max wait (50)  -x rel exclude (repeat)
//       -t dir temp dir for host ops (same mount as view; default <view>/.flong-sync.tmp)
//       -S take a start snapshot of <prefix> into known[] (enables the scans below)
//       -P ms periodic rescan of <prefix> (catches mmap writes; 0 = off)
//       -r bytes renames of files >= this become RENAME ops (1 MiB; dirs always)
//       -h ms hold time for files open for write (1000)  -v verbose
// SIGUSR1/SIGTERM: drain, final rescan (if -S), send END, wait for the host ACK, print it, exit.
#define _GNU_SOURCE
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <ftw.h>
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
#include <sys/un.h>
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

struct __attribute__((packed)) hdr { uint8_t op, flags; uint16_t pad; uint32_t mode, plen, p2len; uint64_t dlen; int64_t mtime; uint64_t seq; };
_Static_assert(sizeof(struct hdr) == 40, "hdr");

static int sock, fan, mountfd;
static const char *prefix, *view; static char tmpdir[PATH_MAX];
static size_t prefixlen;
static char *excl[64]; static int nexcl;
static int debounce = 20, maxwait = 50, verbose, snapshot, scanms, fullsnap;
static long long renthresh = 1 << 20;
static uint64_t hseen;
static long long st_ops, st_bytes, st_batches, st_events, st_stale, st_errs, st_echo, st_hops, st_hbytes, st_hflush, st_scan_found;
static double st_apply_ms;

static double now_ms(void) { struct timespec t; clock_gettime(CLOCK_MONOTONIC, &t); return t.tv_sec * 1e3 + t.tv_nsec / 1e6; }
static void die(const char *m) { perror(m); exit(1); }

// ---- known[]: path -> lstat key ----
enum { K_NONE, K_ABSENT, K_FILE, K_DIR, K_LINK };
struct key { int kind; uint32_t mode; uint64_t ino, size; int64_t mt, ct; };
struct ent { char *p; struct key k; unsigned gen; };
static struct ent *ht; static size_t hcap, hn; static unsigned scangen;
static uint64_t hs(const char *s) { uint64_t h = 1469598103934665603ULL; while (*s) h = (h ^ (unsigned char)*s++) * 1099511628211ULL; return h; }
static struct ent *hget(const char *p, int create) {
  if (create && (hn + 1) * 2 > hcap) {
    size_t oc = hcap; struct ent *o = ht; hcap = hcap ? hcap * 2 : 8192; ht = calloc(hcap, sizeof *ht); hn = 0;
    for (size_t i = 0; i < oc; i++) if (o[i].p) { struct ent *e = hget(o[i].p, 1); e->k = o[i].k; e->gen = o[i].gen; free(o[i].p); }
    free(o);
  }
  if (!hcap) return NULL;
  for (size_t i = hs(p) & (hcap - 1);; i = (i + 1) & (hcap - 1)) {
    if (!ht[i].p) { if (!create) return NULL; ht[i].p = strdup(p); hn++; return &ht[i]; }
    if (!strcmp(ht[i].p, p)) return &ht[i];
  }
}
static struct key keyof(const char *vp) {
  struct stat st; struct key k = { 0 };
  if (lstat(vp, &st) != 0) { k.kind = K_ABSENT; return k; }
  k.mode = st.st_mode & 07777;
  if (S_ISDIR(st.st_mode)) { k.kind = K_DIR; return k; }
  if (S_ISCHR(st.st_mode) && st.st_rdev == 0) { k.kind = K_ABSENT; return k; } // overlay whiteout seen via upper
  k.kind = S_ISLNK(st.st_mode) ? K_LINK : K_FILE;
  k.ino = st.st_ino; k.size = st.st_size;
  k.mt = (int64_t)st.st_mtim.tv_sec * 1000000000LL + st.st_mtim.tv_nsec;
  k.ct = (int64_t)st.st_ctim.tv_sec * 1000000000LL + st.st_ctim.tv_nsec;
  return k;
}
static int keyeq(struct key a, struct key b) {
  if (a.kind != b.kind) return 0;
  if (a.kind == K_ABSENT) return 1;
  if (a.kind == K_DIR) return a.mode == b.mode;
  return a.mode == b.mode && a.ino == b.ino && a.size == b.size && a.mt == b.mt && a.ct == b.ct;
}
static void vpath(char *out, const char *rel) { if (*rel) snprintf(out, PATH_MAX, "%s/%s", view, rel); else snprintf(out, PATH_MAX, "%s", view); }
static void known_set(const char *rel) { char vp[PATH_MAX]; vpath(vp, rel); struct ent *e = hget(rel, 1); e->k = keyof(vp); }
static void known_absent(const char *rel) { struct ent *e = hget(rel, 1); memset(&e->k, 0, sizeof e->k); e->k.kind = K_ABSENT; }
static int is_echo(const char *rel, struct key cur) {
  struct ent *e = hget(rel, 0);
  if (e && e->k.kind != K_NONE && keyeq(e->k, cur)) return 1;
  if (!e && cur.kind == K_ABSENT && fullsnap) return 1; // never existed (created+deleted inside one batch, or never known)
  return 0;
}

// ---- output buffer to the socket ----
static char obuf[1 << 18]; static size_t olen;
static void wr_all(const void *p, size_t n);
static void oflush(void) { if (olen) wr_all(obuf, olen); olen = 0; }
static void oput(const void *p, size_t n) {
  if (n > sizeof obuf) { oflush(); wr_all(p, n); return; }
  if (olen + n > sizeof obuf) oflush();
  memcpy(obuf + olen, p, n); olen += n;
}
static void op_send(char op, uint32_t mode, int64_t mtime, const char *p, const char *p2, const void *d, uint64_t dlen) {
  struct hdr h = { .op = op, .mode = mode, .plen = p ? strlen(p) : 0, .p2len = p2 ? strlen(p2) : 0, .dlen = dlen, .mtime = mtime, .seq = hseen };
  oput(&h, sizeof h); if (h.plen) oput(p, h.plen); if (h.p2len) oput(p2, h.p2len); if (dlen && d) oput(d, dlen);
  st_ops++; st_bytes += sizeof h + h.plen + h.p2len + dlen;
}

// ---- dirty set for one batch ----
#define F_CONTENT 1
#define F_ATTR 2
#define F_OPENW 4
#define F_CLOSED 8
#define F_RMDIR 16  /* the dir at this path was deleted (it may exist again: replace) */
struct dirty { char *path; int flags; unsigned char *fh; char *name; char *readpath; long seq; double since; };
static long seqno; static int draining, carried; static int holdms = 1000; static long long st_deferred;
static struct dirty *dv; static size_t dn, dcap;

static int excluded(const char *rel) {
  // git lock files are per-side: syncing them lets one side delete the other side's live lock
  size_t rl = strlen(rel);
  if (!strncmp(rel, ".git/", 5) && rl > 5 && !strcmp(rel + rl - 5, ".lock")) return 1;
  for (int i = 0; i < nexcl; i++) {
    size_t l = strlen(excl[i]);
    if (!strncmp(rel, excl[i], l) && (rel[l] == 0 || rel[l] == '/')) return 1;
  }
  return 0;
}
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
static int touched(const char *rel) {
  for (size_t i = 0; i < dn; i++) {
    const char *p = dv[i].readpath ? dv[i].readpath : "";
    size_t l = strlen(p);
    if (!strcmp(p, rel)) return 1;
    if (l && !strncmp(rel, p, l) && rel[l] == '/' && (dv[i].flags & F_CONTENT)) return 1;
  }
  return 0;
}
static struct dirty *dpush(void) { if (dn == dcap) { dcap = dcap ? dcap * 2 : 1024; dv = realloc(dv, dcap * sizeof *dv); } return &dv[dn++]; }
static void add_dirty(const char *rel, int flags, struct file_handle *fh, const char *name) {
  if (!rel || excluded(rel) || !*rel) return;
  struct dirty *d = dpush();
  d->readpath = strdup(rel); d->path = NULL; d->flags = flags; d->fh = NULL; d->name = NULL;
  d->seq = seqno++; d->since = now_ms();
  if (fh && name) {
    size_t sz = sizeof *fh + fh->handle_bytes;
    d->fh = malloc(sz); memcpy(d->fh, fh, sz); d->name = strdup(name);
  }
}

// ---- event reading ----
static char ebuf[1 << 16] __attribute__((aligned(8)));
static int read_events(void) {
  ssize_t len = read(fan, ebuf, sizeof ebuf);
  if (len < 0) { if (errno == EAGAIN || errno == EINTR) return 0; die("read fanotify"); }
  int n = 0;
  for (struct fanotify_event_metadata *m = (void *)ebuf; FAN_EVENT_OK(m, len); m = FAN_EVENT_NEXT(m, len)) {
    n++; st_events++;
    if (m->mask & FAN_Q_OVERFLOW) { fprintf(stderr, "syncagent: QUEUE OVERFLOW\n"); st_errs++; continue; }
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
      if (from && to) {
        struct stat st; char vp[PATH_MAX]; vpath(vp, to);
        if (lstat(vp, &st) == 0 && (S_ISDIR(st.st_mode) || st.st_size >= renthresh)) big = 1;
        if (touched(from)) big = 0;
      }
      if (big) {
        char mk[PATH_MAX + 2]; snprintf(mk, sizeof mk, "\x01%s", from);
        struct dirty *d = dpush();
        d->readpath = strdup(mk); d->path = strdup(to); d->flags = 0; d->fh = NULL; d->name = NULL; d->seq = seqno++; d->since = now_ms();
      } else {
        if (from) add_dirty(from, F_CONTENT, ofh, oname);
        if (to) add_dirty(to, F_CONTENT, nfh, nname);
      }
      continue;
    }
    if (!dfh) continue;
    if (fhpath(dfh, a, sizeof a) != 0) { st_stale++; continue; }
    const char *rel;
    if (!strcmp(dname, ".")) rel = relof(a);
    else { snprintf(b, sizeof b, "%s/%s", a, dname); rel = relof(b); }
    if (!rel) continue;
    int fl = (m->mask & (FAN_CREATE | FAN_DELETE | FAN_MODIFY | FAN_CLOSE_WRITE)) ? F_CONTENT : F_ATTR;
    if ((m->mask & FAN_DELETE) && (m->mask & FAN_ONDIR)) fl |= F_RMDIR;
    if (m->mask & FAN_CLOSE_WRITE) fl |= F_CLOSED;
    else if (m->mask & FAN_MODIFY) fl |= F_OPENW;
    add_dirty(rel, fl, strcmp(dname, ".") ? dfh : NULL, strcmp(dname, ".") ? dname : NULL);
  }
  return n;
}

// ---- send one path (reconcile against the view) ----
static char fbuf[1 << 20];
static void send_path(const char *rel, int flags) {
  char vp[PATH_MAX]; vpath(vp, rel);
  struct stat st;
  if (lstat(vp, &st) != 0) { op_send('D', 0, 0, rel, NULL, NULL, 0); known_absent(rel); return; }
  struct key k = keyof(vp);
  int64_t mt = (int64_t)st.st_mtim.tv_sec * 1000000000LL + st.st_mtim.tv_nsec;
  uint32_t mode = st.st_mode & 07777;
  if (S_ISDIR(st.st_mode)) { op_send('M', mode, mt, rel, NULL, NULL, 0); hget(rel, 1)->k = k; return; }
  if (S_ISLNK(st.st_mode)) {
    char t[PATH_MAX]; ssize_t n = readlink(vp, t, sizeof t);
    if (n >= 0) { op_send('L', 0, mt, rel, NULL, t, n); hget(rel, 1)->k = k; }
    return;
  }
  if (!S_ISREG(st.st_mode)) return;
  if (!(flags & F_CONTENT)) {
    struct ent *e = hget(rel, 0);
    // attribute-only change on a file whose content the host already has
    if (e && e->k.kind == K_FILE && e->k.ino == k.ino && e->k.size == k.size && e->k.mt == k.mt) {
      op_send('C', mode, mt, rel, NULL, NULL, 0); e->k = k; return;
    }
    if (!snapshot) { op_send('C', mode, mt, rel, NULL, NULL, 0); return; }
  }
  int fd = open(vp, O_RDONLY | O_CLOEXEC | O_NOFOLLOW);
  if (fd < 0) { op_send('D', 0, 0, rel, NULL, NULL, 0); known_absent(rel); return; }
  if (fstat(fd, &st) != 0) { close(fd); return; }
  k.ino = st.st_ino; k.size = st.st_size; k.mode = st.st_mode & 07777;
  k.mt = (int64_t)st.st_mtim.tv_sec * 1000000000LL + st.st_mtim.tv_nsec;
  k.ct = (int64_t)st.st_ctim.tv_sec * 1000000000LL + st.st_ctim.tv_nsec;
  uint64_t size = st.st_size;
  struct hdr h = { .op = 'W', .mode = mode, .plen = strlen(rel), .dlen = size, .mtime = k.mt, .seq = hseen };
  oput(&h, sizeof h); oput(rel, h.plen);
  uint64_t sent = 0;
  while (sent < size) {
    size_t want = size - sent > sizeof fbuf ? sizeof fbuf : size - sent;
    ssize_t n = read(fd, fbuf, want);
    if (n <= 0) { memset(fbuf, 0, want); n = want; st_errs++; k.kind = K_NONE; } // shrank: a later event resends
    oput(fbuf, n); sent += n;
  }
  close(fd);
  hget(rel, 1)->k = k;
  st_ops++; st_bytes += sizeof h + h.plen + size;
}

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
  struct pf *all = malloc(dn * sizeof *all); size_t na = 0;
  for (size_t i = 0; i < dn; i++) {
    struct dirty *d = &dv[i];
    if (d->flags == 0 && d->readpath[0] == '\x01') {
      op_send('R', 0, 0, d->readpath + 1, d->path, NULL, 0);
      // the rename moves known state too (only the two roots; children are rare and resent by a scan)
      known_absent(d->readpath + 1); known_set(d->path);
      continue;
    }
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
  // echo filter, then deletes deepest first, then the rest parents first
  char **dels = malloc((u + 1) * sizeof *dels); size_t nd = 0;
  int *skip = calloc(u + 1, sizeof *skip);
  char vp[PATH_MAX];
  for (size_t i = 0; i < u; i++) {
    vpath(vp, all[i].p);
    struct key k = keyof(vp);
    if (!(all[i].f & F_RMDIR) && is_echo(all[i].p, k)) { skip[i] = 1; st_echo++; continue; }
    if (k.kind == K_ABSENT) { skip[i] = 1; dels[nd++] = all[i].p; }
  }
  qsort(dels, nd, sizeof *dels, cmp_del);
  for (size_t i = 0; i < nd; i++) { op_send('D', 0, 0, dels[i], NULL, NULL, 0); known_absent(dels[i]); }
  for (size_t i = 0; i < u; i++) {
    if (skip[i]) continue;
    // a dir that was deleted and made again in this batch: delete the old tree on the host first
    if (all[i].f & F_RMDIR) { op_send('D', 0, 0, all[i].p, NULL, NULL, 0); known_absent(all[i].p); }
    send_path(all[i].p, all[i].f);
  }
  op_send('B', 0, 0, NULL, NULL, NULL, 0);
  oflush();
  if (verbose) fprintf(stderr, "syncagent: batch %lld paths=%zu dels=%zu carried=%zu %.2f ms\n", st_batches, u, nd, ncarry, now_ms() - t0);
  for (size_t i = 0; i < u; i++) free(all[i].p);
  free(all); free(dels); free(skip);
  for (size_t i = 0; i < dn; i++) { free(dv[i].path); free(dv[i].readpath); free(dv[i].fh); free(dv[i].name); }
  dn = 0;
  for (size_t i = 0; i < ncarry; i++) *dpush() = carry[i];
  if (ncarry) carried = 1;
}

// ---- scan: compare <prefix> (and known[]) with the view; mark differences dirty ----
static void scan_dir(const char *rel) {
  char pp[PATH_MAX];
  if (*rel) snprintf(pp, sizeof pp, "%s/%s", prefix, rel); else snprintf(pp, sizeof pp, "%s", prefix);
  DIR *d = opendir(pp); if (!d) return;
  struct dirent *de;
  while ((de = readdir(d))) {
    if (!strcmp(de->d_name, ".") || !strcmp(de->d_name, "..")) continue;
    char r[PATH_MAX];
    if (*rel) snprintf(r, sizeof r, "%s/%s", rel, de->d_name); else snprintf(r, sizeof r, "%s", de->d_name);
    if (excluded(r)) continue;
    char vp[PATH_MAX]; vpath(vp, r);
    struct key k = keyof(vp);
    struct ent *e = hget(r, snapshot == 1);
    if (snapshot == 1) { e->k = k; e->gen = scangen; }
    else {
      if (e) e->gen = scangen;
      if (!e || !keyeq(e->k, k)) { add_dirty(r, F_CONTENT, NULL, NULL); st_scan_found++; }
    }
    if (de->d_type == DT_DIR) scan_dir(r);
  }
  closedir(d);
}
static void scan(void) {
  scangen++;
  scan_dir("");
  if (snapshot == 1) return;
  for (size_t i = 0; i < hcap; i++) {
    struct ent *e = &ht[i];
    if (!e->p || e->gen == scangen || e->k.kind == K_ABSENT || e->k.kind == K_NONE) continue;
    char vp[PATH_MAX]; vpath(vp, e->p);
    struct key k = keyof(vp);
    if (!keyeq(e->k, k)) { add_dirty(e->p, F_CONTENT, NULL, NULL); st_scan_found++; }
  }
}

// ---- host ops: apply into the view ----
static void flush_pending(const char *rel) {
  // a local change on rel not sent yet: send it now (with the old hseen), so the host sees the crossing
  for (size_t i = 0; i < dn; i++) {
    if (!dv[i].readpath || strcmp(dv[i].readpath, rel)) continue;
    char vp[PATH_MAX]; vpath(vp, rel);
    struct key k = keyof(vp);
    if (is_echo(rel, k)) return;
    if (k.kind == K_ABSENT) { op_send('D', 0, 0, rel, NULL, NULL, 0); known_absent(rel); }
    else send_path(rel, F_CONTENT);
    oflush(); st_hflush++;
    return;
  }
}
static int rm_cb(const char *fp, const struct stat *sb, int tf, struct FTW *fw) {
  (void)sb; (void)fw;
  const char *r = fp + strlen(view) + 1;
  if (tf == FTW_DP) rmdir(fp); else unlink(fp);
  known_absent(r);
  return 0;
}
static void rm_rf(const char *rel) {
  char vp[PATH_MAX]; vpath(vp, rel);
  struct stat st;
  if (lstat(vp, &st) != 0) { known_absent(rel); return; }
  if (S_ISDIR(st.st_mode)) nftw(vp, rm_cb, 32, FTW_DEPTH | FTW_PHYS);
  else unlink(vp);
  known_absent(rel);
}
static void mkparents(const char *rel) {
  char r[PATH_MAX]; snprintf(r, sizeof r, "%s", rel);
  for (char *s = r; (s = strchr(s, '/')); s++) {
    *s = 0;
    char vp[PATH_MAX]; vpath(vp, r);
    struct stat st;
    if (lstat(vp, &st) != 0) { if (mkdir(vp, 0755) == 0) known_set(r); }
    else if (!S_ISDIR(st.st_mode)) { unlink(vp); if (mkdir(vp, 0755) == 0) known_set(r); }
    *s = '/';
  }
}

static int draining_done; static char ackbuf[65536]; static size_t acklen;
// input state machine
static char ibuf[1 << 20]; static size_t ilen;
static int ist; // 0 = header, 1 = paths, 2 = data
static struct hdr ih; static char ip1[PATH_MAX], ip2[PATH_MAX]; static uint64_t ileft; static int ifd = -1; static char itmp[PATH_MAX];
static char idata[PATH_MAX];

static void apply_done(void) {
  double t0 = now_ms();
  const char *rel = ip1;
  char vp[PATH_MAX]; vpath(vp, rel);
  if (ih.op == 'A') { hseen = ih.seq; return; }
  if (ih.op == 'X') { hseen = ih.seq; return; } // seq marker only
  flush_pending(rel);
  struct stat st; int have = lstat(vp, &st) == 0;
  switch (ih.op) {
  case 'W': {
    struct timespec ts[2] = { { .tv_sec = ih.mtime / 1000000000LL, .tv_nsec = ih.mtime % 1000000000LL }, { .tv_sec = ih.mtime / 1000000000LL, .tv_nsec = ih.mtime % 1000000000LL } };
    fchmod(ifd, ih.mode); futimens(ifd, ts); close(ifd); ifd = -1;
    mkparents(rel);
    if (have && S_ISDIR(st.st_mode)) rm_rf(rel);
    if (rename(itmp, vp) != 0) { st_errs++; unlink(itmp); fprintf(stderr, "syncagent: rename %s: %s\n", rel, strerror(errno)); }
    known_set(rel);
    break;
  }
  case 'D': rm_rf(rel); break;
  case 'M':
    if (have && !S_ISDIR(st.st_mode)) { unlink(vp); have = 0; }
    mkparents(rel);
    if (!have) mkdir(vp, ih.mode);
    chmod(vp, ih.mode);
    known_set(rel);
    break;
  case 'L': {
    char t[PATH_MAX]; snprintf(t, sizeof t, "%s/l%llu", tmpdir, (unsigned long long)ih.seq);
    unlink(t);
    if (symlink(idata, t) == 0) {
      mkparents(rel);
      if (have && S_ISDIR(st.st_mode)) rm_rf(rel);
      if (rename(t, vp) != 0) { st_errs++; unlink(t); }
    } else st_errs++;
    known_set(rel);
    break;
  }
  case 'C': {
    struct timespec ts[2] = { { .tv_sec = ih.mtime / 1000000000LL, .tv_nsec = ih.mtime % 1000000000LL }, { .tv_sec = ih.mtime / 1000000000LL, .tv_nsec = ih.mtime % 1000000000LL } };
    if (have) { chmod(vp, ih.mode); utimensat(AT_FDCWD, vp, ts, AT_SYMLINK_NOFOLLOW); }
    known_set(rel);
    break;
  }
  }
  hseen = ih.seq;
  st_hops++;
  if (verbose) fprintf(stderr, "syncagent: applied %c %s seq=%llu t=%.3f\n", ih.op, rel, (unsigned long long)ih.seq, now_ms());
  st_apply_ms += now_ms() - t0;
}

static void read_host(void) {
  for (;;) {
    ssize_t n = recv(sock, ibuf + ilen, sizeof ibuf - ilen, MSG_DONTWAIT);
    if (n < 0) { if (errno == EAGAIN || errno == EINTR) break; die("recv"); }
    if (n == 0) { draining_done = 1; break; }
    if (verbose) fprintf(stderr, "syncagent: recv %zd t=%.3f\n", n, now_ms());
    ilen += n; st_hbytes += n;
    size_t off = 0;
    for (;;) {
      if (ist == 0) {
        if (ilen - off < sizeof ih) break;
        memcpy(&ih, ibuf + off, sizeof ih); off += sizeof ih; ist = 1;
      }
      if (ist == 1) {
        if (ilen - off < ih.plen + ih.p2len) break;
        memcpy(ip1, ibuf + off, ih.plen); ip1[ih.plen] = 0; off += ih.plen;
        memcpy(ip2, ibuf + off, ih.p2len); ip2[ih.p2len] = 0; off += ih.p2len;
        ileft = ih.dlen; ist = 2;
        if (ih.op == 'W') {
          snprintf(itmp, sizeof itmp, "%s/h%llu", tmpdir, (unsigned long long)ih.seq);
          ifd = open(itmp, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0600);
          if (ifd < 0) { fprintf(stderr, "syncagent: tmp %s: %s\n", itmp, strerror(errno)); st_errs++; }
        }
        acklen = 0;
      }
      if (ist == 2) {
        size_t take = ilen - off < ileft ? ilen - off : ileft;
        if (ih.op == 'W') { if (ifd >= 0 && take) { if (write(ifd, ibuf + off, take) != (ssize_t)take) st_errs++; } }
        else if (ih.op == 'L') { memcpy(idata + (ih.dlen - ileft), ibuf + off, take); idata[ih.dlen - ileft + take] = 0; }
        else if (ih.op == 'A') { if (acklen + take < sizeof ackbuf) { memcpy(ackbuf + acklen, ibuf + off, take); acklen += take; ackbuf[acklen] = 0; } }
        off += take; ileft -= take;
        if (ileft) break;
        ist = 0;
        if (ih.op == 'A') { draining_done = 2; apply_done(); }
        else if (!draining) apply_done();  // after END the guest no longer applies host changes
        else if (ih.op == 'W' && ifd >= 0) { close(ifd); ifd = -1; unlink(itmp); }
      }
    }
    memmove(ibuf, ibuf + off, ilen - off); ilen -= off;
    if (draining_done) break;
  }
}

// blocking write that keeps reading host ops (so neither side can block the other)
static void wr_all(const void *p, size_t n) {
  size_t o = 0;
  while (o < n) {
    ssize_t k = send(sock, (const char *)p + o, n - o, MSG_DONTWAIT | MSG_NOSIGNAL);
    if (k > 0) { o += k; continue; }
    if (k < 0 && errno != EAGAIN && errno != EINTR) die("send");
    struct pollfd pf = { sock, POLLOUT, 0 };
    poll(&pf, 1, 100);
    // do not apply host ops here: we are inside a batch; the input is buffered by the kernel
  }
}

int main(int argc, char **argv) {
  int o; const char *tdir = NULL;
  while ((o = getopt(argc, argv, "d:m:x:r:vh:t:SP:")) != -1) switch (o) {
    case 'd': debounce = atoi(optarg); break;
    case 'm': maxwait = atoi(optarg); break;
    case 'x': if (nexcl < 64) excl[nexcl++] = optarg; break;
    case 'r': renthresh = atoll(optarg); break;
    case 'v': verbose = 1; break;
    case 'h': holdms = atoi(optarg); break;
    case 't': tdir = optarg; break;
    case 'S': snapshot = 1; break;
    case 'P': scanms = atoi(optarg); break;
    default: fprintf(stderr, "usage: syncagent [-d ms] [-m ms] [-x rel]... [-t tmpdir] [-S] [-P ms] [-r bytes] [-v] <markdir> <prefix> <view> <cid> <port>\n"); return 2;
  }
  if (argc - optind != 5) { fprintf(stderr, "syncagent: need 5 args\n"); return 2; }
  const char *markdir = argv[optind]; prefix = argv[optind + 1]; view = argv[optind + 2];
  prefixlen = strlen(prefix);
  unsigned cid = atoi(argv[optind + 3]), port = atoi(argv[optind + 4]);
  if (tdir) snprintf(tmpdir, sizeof tmpdir, "%s", tdir); else snprintf(tmpdir, sizeof tmpdir, "%s/.flong-sync.tmp", view);
  mkdir(tmpdir, 0700);

  sigset_t ss; sigemptyset(&ss); sigaddset(&ss, SIGUSR1); sigaddset(&ss, SIGTERM);
  sigprocmask(SIG_BLOCK, &ss, NULL);
  int sfd = signalfd(-1, &ss, SFD_CLOEXEC | SFD_NONBLOCK);

  fan = fanotify_init(FAN_CLASS_NOTIF | FAN_CLOEXEC | FAN_NONBLOCK | (getenv("SYNC_NOUNLIMITED") ? 0 : FAN_UNLIMITED_QUEUE) | FAN_REPORT_DFID_NAME | FAN_REPORT_FID | FAN_REPORT_TARGET_FID, O_RDONLY | O_LARGEFILE);
  if (fan < 0) die("fanotify_init");
  uint64_t mask = FAN_CREATE | FAN_DELETE | FAN_RENAME | FAN_CLOSE_WRITE | FAN_ATTRIB | FAN_ONDIR | FAN_MODIFY;
  if (fanotify_mark(fan, FAN_MARK_ADD | FAN_MARK_FILESYSTEM, mask, AT_FDCWD, markdir) != 0) die("fanotify_mark");
  mountfd = open(markdir, O_RDONLY | O_DIRECTORY | O_CLOEXEC);
  if (mountfd < 0) die("open markdir");
  double ts0 = now_ms();
  fullsnap = snapshot && !strcmp(prefix, view);
  if (snapshot) { scan(); snapshot = 2; }
  double snap_ms = now_ms() - ts0;

  if (cid == 0) { // local test mode: <port> is a unix socket path
    sock = socket(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0);
    struct sockaddr_un su = { .sun_family = AF_UNIX };
    snprintf(su.sun_path, sizeof su.sun_path, "%s", argv[optind + 4]);
    if (connect(sock, (struct sockaddr *)&su, sizeof su) != 0) die("connect unix");
  } else {
    sock = socket(AF_VSOCK, SOCK_STREAM | SOCK_CLOEXEC, 0);
    struct sockaddr_vm sa = { .svm_family = AF_VSOCK, .svm_cid = cid, .svm_port = port };
    if (connect(sock, (struct sockaddr *)&sa, sizeof sa) != 0) die("connect vsock");
  }
  printf("SYNCAGENT READY snapshot_ms=%.2f known=%zu\n", snap_ms, hn); fflush(stdout);

  double first = 0, last = 0, lastscan = now_ms(); int pending = 0, stop = 0;
  for (;;) {
    int to = -1;
    if (pending) {
      double n = now_ms();
      double t1 = last + debounce, t2 = first + maxwait;
      double t = t1 < t2 ? t1 : t2;
      to = t > n ? (int)(t - n + 0.999) : 0;
    }
    if (scanms) { double n = now_ms(); int ts = (int)(lastscan + scanms - n + 0.999); if (ts < 0) ts = 0; if (to < 0 || ts < to) to = ts; }
    struct pollfd p[3] = { { fan, POLLIN, 0 }, { sfd, POLLIN, 0 }, { sock, POLLIN, 0 } };
    int r = poll(p, 3, to);
    if (r < 0 && errno != EINTR) die("poll");
    if (p[1].revents & POLLIN) { struct signalfd_siginfo si; while (read(sfd, &si, sizeof si) > 0) {} stop = 1; }
    if (p[0].revents & POLLIN) {
      int got = 0; while (read_events() > 0) got = 1;
      if (got) { last = now_ms(); if (!pending) { pending = 1; first = last; } }
    }
    if (p[2].revents & (POLLIN | POLLHUP)) {
      read_host();
      // our own applies made fanotify events; they are filtered as echoes in process()
    }
    if (stop) break;
    if (scanms && now_ms() >= lastscan + scanms) {
      size_t before = dn; scan(); lastscan = now_ms();
      if (dn > before && !pending) { pending = 1; first = last = now_ms(); }
    }
    if (pending) {
      double n = now_ms();
      if (n >= last + debounce || n >= first + maxwait) {
        // pick up our own apply events first, so they are filtered in this batch
        while (read_events() > 0) {}
        process(); pending = carried;
        if (carried) { first = last = now_ms(); }
      }
    }
  }
  // drain: fsnotify is synchronous, so all events of the finished payload are queued
  double d0 = now_ms();
  read_host();
  draining = 1;
  while (read_events() > 0) {}
  if (snapshot) scan();
  process();
  op_send('E', 0, 0, NULL, NULL, NULL, 0); oflush();
  while (draining_done != 2) {
    struct pollfd pf = { sock, POLLIN, 0 };
    if (poll(&pf, 1, -1) < 0 && errno != EINTR) break;
    read_host();
    if (draining_done == 1) break;  // EOF without ACK
  }
  printf("SYNCAGENT DONE drain_ms=%.2f batches=%lld events=%lld ops=%lld bytes=%lld echo=%lld hops=%lld hbytes=%lld hflush=%lld apply_ms=%.1f scan_found=%lld stale=%lld errs=%lld deferred=%lld\n%s",
         now_ms() - d0, st_batches, st_events, st_ops, st_bytes, st_echo, st_hops, st_hbytes, st_hflush, st_apply_ms, st_scan_found, st_stale, st_errs, st_deferred, ackbuf);
  fflush(stdout);
  return 0;
}
