"""gdrv2.py <root> <listen>: guest test driver for the synced-copy spike (round 4).

<listen> is a vsock port number, or unix:<path> (local test mode).
One connection; one command per line; one reply line per command:
  G <kind> <args...>    guest edit (see do_edit), reply "DONE"
  HW <rel> <expect>     arm an inotify watch on the nearest existing parent of rel,
                        reply "ARMED", then wait until state(rel) == expect,
                        reply "SEEN events=<n>" or "TIMEOUT state=<s>" (5 s)
  STATE <rel>           reply "STATE <s>"
  RUNBG <id> <cmd...>   start a shell command in <root>, reply "STARTED"
  WAITBG <id>           reply "RC <rc> <secs>"
  MANIFEST              reply the manifest lines, then "END"
  QUIT                  close
State strings: "-" absent, "f:<mode>:<sha256>", "l:<target>", "d:<mode>".
"""
import base64, ctypes, hashlib, mmap, os, select, socket, stat, struct, subprocess, sys, time

root, listen = sys.argv[1], sys.argv[2]
excl = [e.strip("/") for e in os.environ.get("WB_EXCL", "").split(",") if e]
libc = ctypes.CDLL(None, use_errno=True)


def state(rel):
    p = os.path.join(root, rel)
    try: st = os.lstat(p)
    except (FileNotFoundError, NotADirectoryError): return "-"
    if stat.S_ISLNK(st.st_mode): return "l:" + os.readlink(p)
    if stat.S_ISDIR(st.st_mode): return f"d:{st.st_mode & 0o7777:o}"
    h = hashlib.sha256()
    try:
        with open(p, "rb") as f:
            for b in iter(lambda: f.read(1 << 20), b""): h.update(b)
    except OSError:
        return "?"
    return f"f:{st.st_mode & 0o7777:o}:{h.hexdigest()}"


def manifest():
    out = []
    for dp, dns, fns in os.walk(root):
        rd = os.path.relpath(dp, root); rd = "" if rd == "." else rd
        keep = []
        for d in sorted(dns):
            r = f"{rd}/{d}" if rd else d
            if any(r == e or r.startswith(e + "/") for e in excl): continue
            s = state(r); out.append(f"{r}\t{s}")
            if s.startswith("d:"): keep.append(d)
        dns[:] = keep
        for f in sorted(fns):
            r = f"{rd}/{f}" if rd else f
            if any(r == e or r.startswith(e + "/") for e in excl): continue
            out.append(f"{r}\t{state(r)}")
    return out


def bigdata(n, seed):
    blk = hashlib.sha256(seed.encode()).digest() * 32768  # 1 MiB
    return blk, n // len(blk)


def do_edit(a):
    k = a[0]; p = lambda r: os.path.join(root, r)
    if k == "W":    # in-place write (truncate + write)
        with open(p(a[1]), "wb") as fh: fh.write(base64.b64decode(a[2]))
    elif k == "A":  # atomic save
        with open(p(a[1]) + ".tmp~", "wb") as fh: fh.write(base64.b64decode(a[2]))
        os.rename(p(a[1]) + ".tmp~", p(a[1]))
    elif k == "D": os.unlink(p(a[1]))
    elif k == "X": os.chmod(p(a[1]), int(a[2], 8))
    elif k == "S": os.symlink(a[2], p(a[1]))
    elif k == "R": os.rename(p(a[1]), p(a[2]))
    elif k == "K":
        blk, cnt = bigdata(int(a[2]), a[3])
        with open(p(a[1]), "wb") as fh:
            for _ in range(cnt): fh.write(blk)
    elif k == "T":
        with open(p(a[1]), "wb") as fh: fh.write(b"temporary")
        os.unlink(p(a[1]))
    elif k == "MD":
        os.mkdir(p(a[1]))
        with open(p(a[1]) + "/inner", "wb") as fh: fh.write(base64.b64decode(a[2]))
    elif k == "MM":  # linker style: size, map, close the fd, write through the map
        data = base64.b64decode(a[2])
        fd = os.open(p(a[1]), os.O_RDWR | os.O_CREAT | os.O_TRUNC, 0o644)
        os.ftruncate(fd, len(data))
        m = mmap.mmap(fd, len(data)); os.close(fd)
        m[:] = data; m.flush(); m.close()
    elif k == "RMRF":
        subprocess.run(["rm", "-rf", p(a[1])])


IN_ALL = 0x2 | 0x4 | 0x8 | 0x40 | 0x80 | 0x100 | 0x200
EV = struct.Struct("iIII")


def hw(rel, expect, reply):
    fd = libc.inotify_init1(0o4000)
    d = os.path.dirname(rel); name = os.path.basename(rel)
    while d and not os.path.isdir(os.path.join(root, d)):
        name = os.path.basename(d); d = os.path.dirname(d)
    libc.inotify_add_watch(fd, os.path.join(root, d).encode(), IN_ALL)
    reply("ARMED")
    events = 0; end = time.monotonic() + 5
    s = state(rel)
    while s != expect and time.monotonic() < end:
        r, _, _ = select.select([fd], [], [], 0.001)
        if r:
            try: data = os.read(fd, 65536)
            except BlockingIOError: data = b""
            off = 0
            while off < len(data):
                wd, mask, cookie, ln = EV.unpack_from(data, off)
                nm = data[off + 16: off + 16 + ln].split(b"\0", 1)[0].decode()
                off += 16 + ln
                if nm == name or nm.startswith(name + ".tmp"): events += 1
        s = state(rel)
    # count events that are already queued
    try:
        data = os.read(fd, 65536); off = 0
        while off < len(data):
            wd, mask, cookie, ln = EV.unpack_from(data, off)
            nm = data[off + 16: off + 16 + ln].split(b"\0", 1)[0].decode(); off += 16 + ln
            if nm == name: events += 1
    except BlockingIOError:
        pass
    os.close(fd)
    reply(f"SEEN events={events} t={time.clock_gettime(time.CLOCK_MONOTONIC)*1e3:.3f}" if s == expect else f"TIMEOUT state={s}")


if listen.startswith("unix:"):
    ls = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    path = listen[5:]
    try: os.unlink(path)
    except FileNotFoundError: pass
    ls.bind(path)
else:
    ls = socket.socket(socket.AF_VSOCK, socket.SOCK_STREAM)
    ls.bind((socket.VMADDR_CID_ANY, int(listen)))
ls.listen(1)
print("GDRV READY", flush=True)
c, _ = ls.accept()
f = c.makefile("rb")
reply = lambda s: c.sendall((s + "\n").encode())
bg = {}
for line in f:
    a = line.decode().rstrip("\n").split(" ")
    k = a[0]
    try:
        if k == "QUIT": break
        elif k == "G": do_edit(a[1:]); reply("DONE")
        elif k == "HW": hw(a[1], a[2], reply)
        elif k == "STATE": reply("STATE " + state(a[1]))
        elif k == "MS": reply("MS " + hashlib.sha256("\n".join(state(r) for r in a[1:]).encode()).hexdigest())
        elif k == "RUNBG":
            bg[a[1]] = (subprocess.Popen(["bash", "-c", " ".join(a[2:])], cwd=root, stdout=subprocess.DEVNULL, stderr=open(f"/tmp/bg.{a[1]}.log", "w")), time.monotonic())
            reply("STARTED")
        elif k == "WAITBG":
            pr, t0 = bg.pop(a[1]); rc = pr.wait(); el = time.monotonic() - t0
            tl = [l.strip() for l in open(f"/tmp/bg.{a[1]}.log", errors="replace") if l.startswith("@@T")]
            tail = "" if rc == 0 else " | ".join(l.strip() for l in open(f"/tmp/bg.{a[1]}.log", errors="replace").readlines()[-4:])
            reply(f"RC {rc} {el:.3f} {tl[-1] if tl else '-'}{' TAIL ' + tail if tail else ''}")
        elif k == "MANIFEST":
            c.sendall(("\n".join(manifest()) + "\nEND\n").encode())
        else: reply("ERR unknown")
    except Exception as e:  # report and go on
        reply(f"ERR {type(e).__name__}: {e}")
c.close()
