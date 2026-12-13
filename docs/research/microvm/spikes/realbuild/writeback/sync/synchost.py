#!/usr/bin/env python3
"""synchost: host side of the two-way "synced copy" (prototype, round 4).

One stream (CHV hybrid vsock: a unix socket <vsock.sock>_<port>) to the guest
syncagent. Two threads:
  reader:  applies guest ops to <root> (temp file + rename), with conflict checks.
  watcher: recursive inotify on <root>, debounce, sends host changes to the guest.

State per path (under one lock):
  base[p]  = host lstat key of the last state both sides agree on.
             Start: a walk of <root> (the snapshot point).
  hsent[p] = seq of the last host op sent for p.
Echo suppression: a host event for p whose current key equals base[p] is not
sent (this covers the reader's own writes, because the reader updates base[p]
under the lock in the same step as the rename).
Conflict: a guest op for p is a conflict if the host changed p since the last
sync (cur != base) or if the host sent a change for p that the guest had not
applied when it made the op (hsent[p] > op.hseen). Policy (--policy):
  host-wins (default): keep the host version, save the guest version under
      <conflicts>/<n>/<p>, resend the host version to the guest, report it.
  guest-wins: apply the guest version, save the host version aside.
  both: keep the host version at p, write the guest version next to it as
      <p>.flong-guest-<n> (visible in the tree; it syncs back to the guest).

Usage: synchost.py <root> <socket-path> [--exclude rel]... [--log file] [--syncfs]
         [--debounce ms] [--maxwait ms] [--policy host-wins|guest-wins|both] [--conflicts dir]
Prints "SYNCHOST READY walk_ms=<n> entries=<n> watches=<n>" when it listens.
Prints a report after the guest END, then exits.
"""
import ctypes, os, select, socket, stat, struct, sys, threading, time

HDR = struct.Struct("<BBHIIIQqQ")
libc = ctypes.CDLL(None, use_errno=True)
IN_MODIFY, IN_ATTRIB, IN_CLOSE_WRITE = 0x2, 0x4, 0x8
IN_MOVED_FROM, IN_MOVED_TO, IN_CREATE, IN_DELETE = 0x40, 0x80, 0x100, 0x200
IN_DELETE_SELF, IN_MOVE_SELF, IN_Q_OVERFLOW, IN_IGNORED, IN_ISDIR = 0x400, 0x800, 0x4000, 0x8000, 0x40000000
IN_DONT_FOLLOW, IN_EXCL_UNLINK, IN_NONBLOCK, IN_CLOEXEC = 0x2000000, 0x4000000, 0o4000, 0o2000000
MASK = (IN_MODIFY | IN_ATTRIB | IN_CLOSE_WRITE | IN_MOVED_FROM | IN_MOVED_TO | IN_CREATE | IN_DELETE
        | IN_DELETE_SELF | IN_MOVE_SELF | IN_DONT_FOLLOW | IN_EXCL_UNLINK)
EV = struct.Struct("iIII")


def main():
    a = sys.argv[1:]
    root = os.path.abspath(a[0]); spath = a[1]
    excl, log = [], None
    debounce, maxwait, policy, cdir, dosync = 0.020, 0.050, "host-wins", None, False
    i = 2
    while i < len(a):
        if a[i] == "--exclude": excl.append(a[i + 1].strip("/")); i += 2
        elif a[i] == "--log": log = open(a[i + 1], "w", buffering=1); i += 2
        elif a[i] == "--debounce": debounce = float(a[i + 1]) / 1e3; i += 2
        elif a[i] == "--maxwait": maxwait = float(a[i + 1]) / 1e3; i += 2
        elif a[i] == "--policy": policy = a[i + 1]; i += 2
        elif a[i] == "--conflicts": cdir = a[i + 1]; i += 2
        elif a[i] == "--syncfs": dosync = True; i += 1
        else: sys.exit(f"bad arg {a[i]}")
    cdir = cdir or os.path.join(os.path.dirname(root), f".synconflicts.{os.path.basename(root)}")

    def excluded(rel):
        # git lock files are per-side (see syncagent.c)
        if rel.startswith(".git/") and rel.endswith(".lock"): return True
        return any(rel == e or rel.startswith(e + "/") for e in excl)

    def key(st, full):
        m = st.st_mode
        if stat.S_ISDIR(m): return ("d", m & 0o7777)
        if stat.S_ISLNK(m): return ("l", os.readlink(full))
        return ("f", st.st_ino, st.st_size, st.st_mtime_ns, m & 0o7777)

    def cur(rel):
        full = os.path.join(root, rel)
        try: st = os.lstat(full)
        except (FileNotFoundError, NotADirectoryError): return None
        return key(st, full)

    lock = threading.RLock()
    base, hsent = {}, {}
    seq = [0]
    conflicts = []
    stats = dict(g_ops=0, g_bytes=0, g_batches=0, g_echo_noop=0, h_ops=0, h_bytes=0, h_batches=0,
                 h_echo=0, h_events=0, overflow=0, resend=0)
    lat_log = []  # (t_mono, kind, rel) host apply log for the bench

    # ---- inotify setup and the snapshot walk ----
    ifd = libc.inotify_init1(IN_NONBLOCK | IN_CLOEXEC)
    if ifd < 0: sys.exit("inotify_init1")
    wd2rel, rel2wd = {}, {}

    def add_watch(rel):
        wd = libc.inotify_add_watch(ifd, os.path.join(root, rel).encode(), MASK)
        if wd < 0: return False
        old = wd2rel.get(wd)
        if old is not None and old != rel: rel2wd.pop(old, None)
        wd2rel[wd] = rel; rel2wd[rel] = wd
        return True

    def walk_add(rel, into):  # watch dirs first, then list them: no window for missed creates
        stack = [rel]
        while stack:
            d = stack.pop()
            if not add_watch(d): continue
            full = os.path.join(root, d)
            try: names = os.listdir(full)
            except OSError: continue
            for n in names:
                r = f"{d}/{n}" if d else n
                if excluded(r): continue
                try: st = os.lstat(os.path.join(root, r))
                except OSError: continue
                into[r] = key(st, os.path.join(root, r))
                if stat.S_ISDIR(st.st_mode): stack.append(r)

    t0 = time.monotonic()
    walk_add("", base)
    walk_ms = (time.monotonic() - t0) * 1e3

    try: os.unlink(spath)
    except FileNotFoundError: pass
    ls = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    ls.bind(spath); ls.listen(1)
    print(f"SYNCHOST READY walk_ms={walk_ms:.2f} entries={len(base)} watches={len(wd2rel)}", flush=True)
    c, _ = ls.accept()
    t_conn = time.monotonic()
    print(f"SYNCHOST CONNECTED t={t_conn:.6f}", flush=True)
    rf = c.makefile("rb", buffering=1 << 20)
    send_lock = threading.Lock()

    tdir = os.path.join(os.path.dirname(root), f".synctmp.{os.path.basename(root)}.{os.getpid()}")
    os.makedirs(tdir, exist_ok=True)
    tmpn = [0]

    def tmpname():
        tmpn[0] += 1
        return os.path.join(tdir, f"t{tmpn[0]}")

    def logop(op, rel):
        if log: log.write(f"{time.monotonic():.6f} {op} {rel}\n")

    # ---- host -> guest ----
    wake_r, wake_w = os.pipe()
    force = set()   # paths to (re)send regardless of base (conflict resends)
    done = threading.Event()

    def build_ops(paths, forced):
        """Under the lock: compare each path with base, return ops to send."""
        ops = []
        dirs_new = []
        items = []
        for rel in paths:
            if excluded(rel) or not rel: continue
            k = cur(rel)
            if k == base.get(rel) and rel not in forced:
                stats["h_echo"] += 1
                continue
            items.append((rel, k))
        dels = sorted([x for x in items if x[1] is None], key=lambda x: (-x[0].count("/"), x[0]))
        rest = sorted([x for x in items if x[1] is not None], key=lambda x: x[0])
        for rel, k in dels:
            seq[0] += 1
            ops.append((HDR.pack(ord("D"), 0, 0, 0, len(rel.encode("utf-8", "surrogateescape")), 0, 0, 0, seq[0]), rel, b""))
            for p in [p for p in base if p == rel or p.startswith(rel + "/")]: base.pop(p, None)
            base[rel] = None; hsent[rel] = seq[0]
        for rel, k in rest:
            full = os.path.join(root, rel)
            seq[0] += 1
            if k[0] == "d":
                if rel not in rel2wd:
                    dirs_new.append(rel)
                ops.append((HDR.pack(ord("M"), 0, 0, k[1], len(rel.encode("utf-8", "surrogateescape")), 0, 0, 0, seq[0]), rel, b""))
            elif k[0] == "l":
                t = k[1].encode("utf-8", "surrogateescape")
                ops.append((HDR.pack(ord("L"), 0, 0, 0, len(rel.encode("utf-8", "surrogateescape")), 0, len(t), 0, seq[0]), rel, t))
            else:
                old = base.get(rel)
                if old and old[0] == "f" and old[1:4] == k[1:4] and rel not in forced:
                    st = os.lstat(full)
                    ops.append((HDR.pack(ord("C"), 0, 0, k[4], len(rel.encode("utf-8", "surrogateescape")), 0, 0, st.st_mtime_ns, seq[0]), rel, b""))
                else:
                    try:
                        fd = os.open(full, os.O_RDONLY | os.O_NOFOLLOW | os.O_CLOEXEC)
                    except OSError:
                        seq[0] -= 1; continue
                    try:
                        st = os.fstat(fd)
                        data = b""
                        while len(data) < st.st_size:
                            b = os.read(fd, min(st.st_size - len(data), 1 << 24))
                            if not b: break
                            data += b
                    finally:
                        os.close(fd)
                    k = ("f", st.st_ino, st.st_size, st.st_mtime_ns, st.st_mode & 0o7777)
                    if len(data) != st.st_size: k = None  # changed while read: a later event resends
                    ops.append((HDR.pack(ord("W"), 0, 0, st.st_mode & 0o7777, len(rel.encode("utf-8", "surrogateescape")), 0, len(data), st.st_mtime_ns, seq[0]), rel, data))
            base[rel] = k; hsent[rel] = seq[0]
        return ops, dirs_new

    def send_ops(ops):
        if not ops: return
        buf = bytearray()
        for h, rel, data in ops:
            buf += h; buf += rel.encode("utf-8", "surrogateescape"); buf += data
        with send_lock:
            c.sendall(buf)
        stats["h_ops"] += len(ops); stats["h_bytes"] += len(buf); stats["h_batches"] += 1
        if log:
            t = time.monotonic()
            for h, rel, data in ops: log.write(f"{t:.6f} H{chr(h[0])} {rel}\n")

    def watcher():
        dirty = set()
        first = last = None
        pending_moves = {}
        while not done.is_set():
            to = None
            if dirty:
                now = time.monotonic()
                to = max(0.0, min(last + debounce, first + maxwait) - now)
            r, _, _ = select.select([ifd, wake_r], [], [], to)
            now = time.monotonic()
            if wake_r in r:
                os.read(wake_r, 4096)
                with lock:
                    if force:
                        dirty |= force
                        if first is None: first = now
                        last = now - debounce  # send at once
            if ifd in r:
                got = False
                while True:
                    try: data = os.read(ifd, 1 << 16)
                    except BlockingIOError: break
                    off = 0
                    while off < len(data):
                        wd, mask, cookie, ln = EV.unpack_from(data, off)
                        name = data[off + 16: off + 16 + ln].split(b"\0", 1)[0].decode("utf-8", "surrogateescape")
                        off += 16 + ln
                        stats["h_events"] += 1
                        if mask & IN_Q_OVERFLOW:
                            stats["overflow"] += 1
                            with lock:
                                tmp = {}
                                walk_add("", tmp)
                                dirty |= set(tmp) | {p for p in base}
                            continue
                        d = wd2rel.get(wd)
                        if d is None: continue
                        if mask & IN_IGNORED:
                            if rel2wd.get(d) == wd: rel2wd.pop(d, None)
                            wd2rel.pop(wd, None); continue
                        if mask & (IN_DELETE_SELF | IN_MOVE_SELF):
                            if d: dirty.add(d); got = True
                            continue
                        rel = f"{d}/{name}" if d else name
                        if not name or excluded(rel): continue
                        dirty.add(rel); got = True
                        if mask & IN_ISDIR and mask & (IN_CREATE | IN_MOVED_TO):
                            tmp = {}
                            with lock:
                                walk_add(rel, tmp)
                            dirty |= set(tmp)
                if got:
                    last = now
                    if first is None: first = now
            if dirty and (now >= last + debounce or now >= first + maxwait):
                with lock:
                    forced = set(force); force.clear()
                    ops, dirs_new = build_ops(sorted(dirty), forced)
                    for dn in dirs_new:
                        tmp = {}
                        walk_add(dn, tmp)
                        more, _ = build_ops(sorted(tmp), set())
                        ops += more
                dirty.clear(); first = last = None
                try: send_ops(ops)
                except OSError: return

    # ---- guest -> host ----
    def readn(n):
        b = rf.read(n)
        if len(b) != n: raise EOFError
        return b

    def ensure_parent(rel):
        d = os.path.dirname(rel)
        if d and cur(d) is None:
            ensure_parent(d)
            os.mkdir(os.path.join(root, d)); base[d] = cur(d)
            if d not in rel2wd: add_watch(d)
        elif d and cur(d)[0] != "d":
            os.unlink(os.path.join(root, d)); os.mkdir(os.path.join(root, d)); base[d] = cur(d)

    def rm_tree(rel):
        full = os.path.join(root, rel)
        k = cur(rel)
        if k is None:
            base[rel] = None; return
        if k[0] == "d":
            for n in os.listdir(full): rm_tree(f"{rel}/{n}")
            os.rmdir(full)
        else:
            os.unlink(full)
        base[rel] = None

    cn = [0]

    def save_aside(rel, data, why, op):
        cn[0] += 1
        if policy == "both" and data is not None and op == "W":
            alt = f"{rel}.flong-guest-{cn[0]}"
            full = os.path.join(root, alt)
            with open(full, "wb") as f: f.write(data)
            # the watcher sends it to the guest like any host change
            conflicts.append(f"CONFLICT {op} {rel} {why} kept=host guest_copy={alt}")
            return
        dst = os.path.join(cdir, str(cn[0]), rel)
        os.makedirs(os.path.dirname(dst), exist_ok=True)
        if data is not None:
            with open(dst, "wb") as f: f.write(data)
        else:
            open(dst + ".deleted-by-guest", "w").close()
        conflicts.append(f"CONFLICT {op} {rel} {why} kept=host guest_saved={dst}")

    def is_conflict(rel, hseen):
        k = cur(rel)
        b = base.get(rel, "missing")
        if b == "missing": b = None
        if k != b and not (k and b and k[0] == "d" and b[0] == "d"):
            return f"host_changed(base={b},host={k})"
        if hsent.get(rel, 0) > hseen:
            return f"crossed(hsent={hsent.get(rel)},hseen={hseen})"
        return None

    def resend(rel):
        force.add(rel); stats["resend"] += 1
        os.write(wake_w, b"x")

    report = {}

    def reader():
        buf = bytearray(1 << 20); mv = memoryview(buf)
        while True:
            h = rf.read(HDR.size)
            if len(h) < HDR.size: break
            op, flags, _, mode, plen, p2len, dlen, mtime, hseen = HDR.unpack(h)
            op = chr(op)
            rel = readn(plen).decode("utf-8", "surrogateescape") if plen else ""
            rel2 = readn(p2len).decode("utf-8", "surrogateescape") if p2len else ""
            stats["g_ops"] += 1; stats["g_bytes"] += HDR.size + plen + p2len + dlen
            if op in "WL":
                data = bytearray()
                left = dlen
                while left:
                    n = rf.readinto(mv[:min(left, len(buf))])
                    if not n: raise EOFError
                    data += mv[:n]; left -= n
            if op == "B":
                stats["g_batches"] += 1; continue
            if op == "E":
                with lock:
                    t1 = time.monotonic()
                    if dosync:
                        fd = os.open(root, os.O_RDONLY | os.O_DIRECTORY)
                        libc.syncfs(fd); os.close(fd)
                    report["syncfs_ms"] = (time.monotonic() - t1) * 1e3 if dosync else -1
                    report["hseen"] = hseen
                done.set()
                return
            if rel and excluded(rel): continue
            with lock:
                if op == "R":
                    why = is_conflict(rel, hseen) or is_conflict(rel2, hseen)
                    if why or cur(rel) is None:
                        conflicts.append(f"CONFLICT R {rel} -> {rel2} {why or 'missing'} kept=host")
                        resend(rel); resend(rel2); continue
                    ensure_parent(rel2)
                    if cur(rel2) and cur(rel2)[0] == "d" and cur(rel)[0] != "d": rm_tree(rel2)
                    os.rename(os.path.join(root, rel), os.path.join(root, rel2))
                    moved = [p for p in base if p == rel or p.startswith(rel + "/")]
                    for p in moved:
                        base[rel2 + p[len(rel):]] = base.pop(p)
                    base[rel] = None
                    for p in [p for p in rel2wd if p == rel or p.startswith(rel + "/")]:
                        wd = rel2wd.pop(p); np = rel2 + p[len(rel):]; rel2wd[np] = wd; wd2rel[wd] = np
                    base[rel2] = cur(rel2); logop("R", f"{rel} {rel2}")
                    continue
                why = is_conflict(rel, hseen)
                if why:
                    if policy == "guest-wins":
                        hk = cur(rel)
                        if hk and hk[0] == "f":
                            cn[0] += 1
                            dst = os.path.join(cdir, str(cn[0]), rel)
                            os.makedirs(os.path.dirname(dst), exist_ok=True)
                            with open(os.path.join(root, rel), "rb") as f, open(dst, "wb") as g: g.write(f.read())
                            conflicts.append(f"CONFLICT {op} {rel} {why} kept=guest host_saved={dst}")
                        else:
                            conflicts.append(f"CONFLICT {op} {rel} {why} kept=guest")
                    else:
                        if op == "W": save_aside(rel, bytes(data), why, op)
                        elif op == "D": save_aside(rel, None, why, op)
                        else: conflicts.append(f"CONFLICT {op} {rel} {why} kept=host")
                        resend(rel)
                        continue
                full = os.path.join(root, rel)
                if op == "W":
                    if cur(rel) and cur(rel)[0] == "d": rm_tree(rel)
                    ensure_parent(rel)
                    tmp = tmpname()
                    fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_CLOEXEC, 0o600)
                    mvd = memoryview(data); o = 0
                    while o < len(mvd): o += os.write(fd, mvd[o:])
                    os.fchmod(fd, mode)
                    os.utime(fd, ns=(mtime, mtime))
                    st = os.fstat(fd)
                    os.close(fd)
                    os.rename(tmp, full)
                    base[rel] = ("f", st.st_ino, st.st_size, st.st_mtime_ns, st.st_mode & 0o7777)
                    logop("W", rel)
                elif op == "D":
                    rm_tree(rel)
                    for p in [p for p in base if p.startswith(rel + "/")]: base.pop(p, None)
                    logop("D", rel)
                elif op == "M":
                    k = cur(rel)
                    if k and k[0] != "d": rm_tree(rel); k = None
                    if k is None:
                        ensure_parent(rel); os.mkdir(full, mode)
                    os.chmod(full, mode)
                    if rel not in rel2wd: add_watch(rel)
                    base[rel] = cur(rel); logop("M", rel)
                elif op == "L":
                    target = bytes(data).decode("utf-8", "surrogateescape")
                    k = cur(rel)
                    if k and k[0] == "d": rm_tree(rel)
                    ensure_parent(rel)
                    tmp = tmpname()
                    os.symlink(target, tmp); os.rename(tmp, full)
                    base[rel] = cur(rel); logop("L", rel)
                elif op == "C":
                    if cur(rel) is None:
                        conflicts.append(f"MISSING chmod {rel}"); continue
                    os.chmod(full, mode); os.utime(full, ns=(mtime, mtime), follow_symlinks=False)
                    base[rel] = cur(rel); logop("C", rel)

    wt = threading.Thread(target=watcher, daemon=True); wt.start()
    try:
        reader()
    except EOFError:
        report["eof"] = 1
    done.set(); os.write(wake_w, b"x")
    wt.join(2)
    rep = (f"SYNCHOST ACK g_ops={stats['g_ops']} g_batches={stats['g_batches']} g_bytes={stats['g_bytes']} "
           f"h_ops={stats['h_ops']} h_batches={stats['h_batches']} h_bytes={stats['h_bytes']} h_events={stats['h_events']} "
           f"h_echo={stats['h_echo']} resend={stats['resend']} overflow={stats['overflow']} conflicts={len(conflicts)} "
           f"syncfs_ms={report.get('syncfs_ms', -1):.2f}\n")
    rep += "".join(x + "\n" for x in conflicts[:50]) + "END\n"
    rb = rep.encode()
    try:
        with send_lock:
            with lock:
                seq[0] += 1
                c.sendall(HDR.pack(ord("A"), 0, 0, 0, 0, 0, len(rb), 0, seq[0]) + rb)
    except OSError:
        pass
    print(rep, end="", flush=True)
    c.close()
    try: os.rmdir(tdir)
    except OSError: pass


if __name__ == "__main__":
    main()
