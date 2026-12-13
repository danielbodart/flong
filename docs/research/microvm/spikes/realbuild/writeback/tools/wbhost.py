#!/usr/bin/env python3
"""wbhost: host side of the "owned copy" write-back (prototype).

Listens on a unix socket (CHV hybrid vsock: <vsock.sock>_<port>), accepts one
connection from the guest wbagent and applies its ops to <root>:
  W write file (temp file + fchmod + futimens + rename)   D delete (recursive for dirs)
  M mkdir / chmod dir   L symlink (temp + rename)   C chmod + mtime   R rename
  B batch end           E end: syncfs(root), reply with a report, close.
Conflict check: a manifest (lstat of every path at snapshot time) is taken
at start. Before an op touches a path, the current host lstat must equal the
manifest entry (absent = absent; dirs: type only). If not, the op is skipped
and reported as a conflict. After an op, the manifest takes the new lstat.

Usage: wbhost.py <root> <socket-path> [--exclude rel]... [--log file] [--manifest-only]
Prints "WBHOST READY manifest_ms=<n> entries=<n>" when it listens.
"""
import ctypes, os, socket, stat, struct, sys, time

HDR = struct.Struct("<B3xIIIQq")
libc = ctypes.CDLL(None, use_errno=True)

def main():
    a = sys.argv[1:]
    root = os.path.abspath(a[0]); spath = a[1]
    excl, log, monly = [], None, False
    i = 2
    while i < len(a):
        if a[i] == "--exclude": excl.append(a[i + 1].strip("/")); i += 2
        elif a[i] == "--log": log = open(a[i + 1], "w"); i += 2
        elif a[i] == "--manifest-only": monly = True; i += 1
        else: sys.exit(f"bad arg {a[i]}")

    def excluded(rel):
        return any(rel == e or rel.startswith(e + "/") for e in excl)

    def key(st, full):
        m = st.st_mode
        if stat.S_ISDIR(m): return ("d",)
        if stat.S_ISLNK(m): return ("l", os.readlink(full))
        return ("f", st.st_ino, st.st_size, st.st_mtime_ns)

    t0 = time.monotonic()
    man = {}
    for dp, dns, fns in os.walk(root):
        rd = os.path.relpath(dp, root)
        rd = "" if rd == "." else rd
        keep = []
        for d in dns:
            r = f"{rd}/{d}" if rd else d
            if excluded(r): continue
            full = os.path.join(dp, d)
            st = os.lstat(full)
            man[r] = key(st, full)
            if stat.S_ISDIR(st.st_mode): keep.append(d)
        dns[:] = keep
        for f in fns:
            r = f"{rd}/{f}" if rd else f
            if excluded(r): continue
            full = os.path.join(dp, f)
            man[r] = key(os.lstat(full), full)
    mms = (time.monotonic() - t0) * 1e3
    if monly:
        print(f"WBHOST manifest_ms={mms:.2f} entries={len(man)}"); return

    try: os.unlink(spath)
    except FileNotFoundError: pass
    ls = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    ls.bind(spath); ls.listen(1)
    print(f"WBHOST READY manifest_ms={mms:.2f} entries={len(man)}", flush=True)
    c, _ = ls.accept()
    rf = c.makefile("rb", buffering=1 << 20)

    conflicts = []; bad = set()
    SINK = os.environ.get("WBHOST_SINK") == "1"
    buf = bytearray(1 << 20); mv = memoryview(buf)
    st_ops = st_bytes = st_batches = 0
    tmpn = [0]

    def cur(rel):
        full = os.path.join(root, rel)
        try: st = os.lstat(full)
        except FileNotFoundError: return None
        return key(st, full)

    def ok(op, rel):
        if rel in bad:
            return False
        exp = man.get(rel); act = cur(rel)
        if exp == act or (exp and act and exp[0] == "d" and act[0] == "d"):
            return True
        bad.add(rel)
        conflicts.append(f"CONFLICT {op} {rel} snapshot={exp} host={act}")
        return False

    def ensure_parent(rel):
        d = os.path.dirname(rel)
        if d and cur(d) is None:
            ensure_parent(d)
            os.mkdir(os.path.join(root, d)); man[d] = ("d",)

    def rm_tree(rel):  # delete with per-entry conflict checks; returns True if fully removed
        full = os.path.join(root, rel)
        k = cur(rel)
        if k is None: man.pop(rel, None); return True
        if k[0] != "d":
            if not ok("delete", rel): return False
            os.unlink(full); man.pop(rel, None); return True
        if not ok("delete", rel): return False
        clean = True
        for n in os.listdir(full):
            clean &= rm_tree(f"{rel}/{n}")
        if clean:
            os.rmdir(full); man.pop(rel, None)
        return clean

    # temp files live in a sibling dir on the same fs, outside the shared tree,
    # so a guest overlay lower never lists them; rename() across dirs is still atomic
    tdir = os.path.join(os.path.dirname(root), f".wbtmp.{os.path.basename(root)}.{os.getpid()}")
    os.makedirs(tdir, exist_ok=True)
    def tmpname(rel):
        tmpn[0] += 1
        return os.path.join(tdir, f"t{tmpn[0]}")

    def readn(n):
        b = rf.read(n)
        if len(b) != n: raise EOFError
        return b

    def logop(op, rel):
        if log: log.write(f"{time.monotonic():.6f} {op} {rel}\n")

    while True:
        h = rf.read(HDR.size)
        if len(h) < HDR.size: break
        op, mode, plen, p2len, dlen, mtime = HDR.unpack(h)
        op = chr(op)
        rel = readn(plen).decode("utf-8", "surrogateescape") if plen else ""
        rel2 = readn(p2len).decode("utf-8", "surrogateescape") if p2len else ""
        st_ops += 1; st_bytes += HDR.size + plen + p2len + dlen
        if op == "W":
            full = os.path.join(root, rel)
            doit = ok("write", rel)
            if doit:
                k = man.get(rel)
                if k and k[0] == "d":
                    doit = rm_tree(rel)
            if not doit:
                left = dlen
                while left: left -= len(readn(min(left, 1 << 20)))
                continue
            ensure_parent(rel)
            if SINK:
                left = dlen
                while left:
                    n = rf.readinto(mv[:min(left, len(buf))])
                    if not n: raise EOFError
                    left -= n
                continue
            tmp = tmpname(rel)
            fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_CLOEXEC, 0o600)
            left = dlen
            while left:
                n = rf.readinto(mv[:min(left, len(buf))])
                if not n: raise EOFError
                os.write(fd, mv[:n]); left -= n
            os.fchmod(fd, mode)
            os.utime(fd, ns=(mtime, mtime))
            os.close(fd)
            os.rename(tmp, full)
            man[rel] = cur(rel); logop("W", rel)
        elif op == "D":
            if rm_tree(rel): logop("D", rel)
        elif op == "M":
            k = cur(rel)
            if k and k[0] != "d":
                if not rm_tree(rel): continue
                k = None
            if k is None:
                if not ok("mkdir", rel): continue
                ensure_parent(rel)
                os.mkdir(os.path.join(root, rel), mode)
            os.chmod(os.path.join(root, rel), mode)
            man[rel] = ("d",); logop("M", rel)
        elif op == "L":
            target = readn(dlen).decode("utf-8", "surrogateescape")
            if not ok("symlink", rel): continue
            if man.get(rel, ("x",))[0] == "d" and not rm_tree(rel): continue
            ensure_parent(rel)
            tmp = tmpname(rel)
            os.symlink(target, tmp); os.rename(tmp, os.path.join(root, rel))
            man[rel] = cur(rel); logop("L", rel)
        elif op == "C":
            if not ok("chmod", rel): continue
            full = os.path.join(root, rel)
            if cur(rel) is None:
                conflicts.append(f"MISSING chmod {rel}"); continue
            os.chmod(full, mode); os.utime(full, ns=(mtime, mtime))
            man[rel] = cur(rel); logop("C", rel)
        elif op == "R":
            if not ok("rename-from", rel) or not ok("rename-to", rel2): continue
            if cur(rel) is None:
                conflicts.append(f"MISSING rename {rel} -> {rel2}"); continue
            ensure_parent(rel2)
            os.rename(os.path.join(root, rel), os.path.join(root, rel2))
            moved = {k: v for k, v in man.items() if k == rel or k.startswith(rel + "/")}
            for k in moved: del man[k]
            for k, v in moved.items(): man[rel2 + k[len(rel):]] = v
            man[rel2] = cur(rel2); logop("R", f"{rel} {rel2}")
        elif op == "B":
            st_batches += 1
            if log: log.flush()
        elif op == "E":
            t1 = time.monotonic()
            fd = os.open(root, os.O_RDONLY | os.O_DIRECTORY)
            libc.syncfs(fd); os.close(fd)
            sms = (time.monotonic() - t1) * 1e3
            rep = f"WBHOST ACK ops={st_ops} batches={st_batches} bytes={st_bytes} conflicts={len(conflicts)} syncfs_ms={sms:.2f}\n"
            rep += "".join(x + "\n" for x in conflicts[:50]) + "END\n"
            c.sendall(rep.encode())
            print(rep, end="", flush=True)
            break
    c.close()
    try: os.rmdir(tdir)
    except OSError: pass

if __name__ == "__main__":
    main()
