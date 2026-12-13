# Guest-side correctness checks for the live workspace. Run with python3 -I.
# argv[1] = workspace dir (the share). Writes into <ws>/.vmbench/ct/.
# Prints "@@C <name> <result>" lines. Host-side parts are in check-correctness.sh:
# it waits for "@@READY <step>" on the console and then acts on the host.
import fcntl, mmap, os, socket, subprocess, sys, time

ws = sys.argv[1]
d = os.path.join(ws, ".vmbench", "ct")
os.makedirs(d, exist_ok=True)
def p(*a): print("@@C", *a, flush=True)
def path(n): return os.path.join(d, n)
def tryit(name, f):
    try: p(name, f())
    except Exception as e: p(name, "ERROR", type(e).__name__, str(e).replace("\n", " ")[:120])

def mounts():
    try: return " | ".join(l.strip() for l in open("/proc/mounts") if " /ws " in l or " /hostws " in l) or "host"
    except Exception: return "n/a"
tryit("mount", mounts)

# 1. create file, report what the guest sees; host compares
def create():
    fn = path("created")
    with open(fn, "w") as f: f.write("x")
    st = os.stat(fn)
    return f"uid={st.st_uid} gid={st.st_gid} mode={oct(st.st_mode & 0o7777)} mtime={st.st_mtime:.3f} now={time.time():.3f} ino={st.st_ino}"
tryit("create", create)

def utime():
    fn = path("utime"); open(fn, "w").close()
    os.utime(fn, (1000000000.5, 1000000000.5))
    return f"guest_mtime={os.stat(fn).st_mtime}"
tryit("utime_set", utime)

def chmod():
    fn = path("chmod"); open(fn, "w").close(); os.chmod(fn, 0o750); return oct(os.stat(fn).st_mode & 0o777)
tryit("chmod", chmod)
def chown():
    fn = path("chown"); open(fn, "w").close(); os.chown(fn, 1234, 1234); st = os.stat(fn); return f"ok uid={st.st_uid}"
tryit("chown_1234", chown)
def setuid_write():
    # write as uid 1000 (dan) and as uid 4321 in the guest
    out = []
    for u in (1000, 4321):
        r = subprocess.run(["setpriv", f"--reuid={u}", f"--regid={u}", "--clear-groups", "sh", "-c", f"echo hi > {path('as%d' % u)}"], capture_output=True, text=True)
        out.append(f"uid{u}:rc={r.returncode}:{(r.stderr or '').strip()[-60:]}")
    return " ".join(out)
tryit("write_as_other_uid", setuid_write)

def root_reads_000():
    fn = path("mode000")  # host created it with mode 000
    try:
        open(fn).read(); return "guest root CAN read a host mode-000 file"
    except PermissionError: return "EACCES (host DAC applies to guest root)"
tryit("root_read_mode000", root_reads_000)

def symlinks():
    for n in ("sl_rel", "sl_abs"):
        try: os.unlink(path(n))
        except FileNotFoundError: pass
    os.symlink("created", path("sl_rel")); os.symlink("/etc/passwd", path("sl_abs"))
    return f"rel->{os.readlink(path('sl_rel'))} abs_reads_guest_file={open(path('sl_abs')).read().startswith('root:x:0:0:root:/tmp/home')}"
tryit("symlink", symlinks)

def hardlink():
    a, b = path("hl_a"), path("hl_b")
    for x in (a, b):
        try: os.unlink(x)
        except FileNotFoundError: pass
    open(a, "w").write("h"); os.link(a, b)
    sa, sb = os.stat(a), os.stat(b)
    return f"nlink={sa.st_nlink} same_ino={sa.st_ino == sb.st_ino}"
tryit("hardlink", hardlink)

def mmap_shared():
    fn = path("mmap"); open(fn, "wb").write(b"\0" * 4096)
    with open(fn, "r+b") as f:
        m = mmap.mmap(f.fileno(), 4096, mmap.MAP_SHARED, mmap.PROT_READ | mmap.PROT_WRITE)
        m[:5] = b"MMAP!"; m.flush(); m.close()
    return "ok"
tryit("mmap_shared_write", mmap_shared)
def mmap_private():
    with open(path("created"), "rb") as f:
        m = mmap.mmap(f.fileno(), 1, mmap.MAP_PRIVATE, mmap.PROT_READ); v = m[:1]; m.close()
    return f"ok {v!r}"
tryit("mmap_private_read", mmap_private)

def flock_local():
    fn = path("lock"); open(fn, "a").close()
    f1 = open(fn, "r+"); f2 = open(fn, "r+")
    fcntl.flock(f1, fcntl.LOCK_EX)
    try: fcntl.flock(f2, fcntl.LOCK_EX | fcntl.LOCK_NB); r = "second flock GRANTED (broken)"
    except BlockingIOError: r = "second flock blocked (ok)"
    fcntl.lockf(f1, fcntl.LOCK_EX)
    return r + "; fcntl lock ok"
tryit("flock_in_guest", flock_local)

def fifo_sock():
    out = []
    for n in ("fifo", "sock"):
        try: os.unlink(path(n))
        except FileNotFoundError: pass
    try: os.mkfifo(path("fifo")); out.append("mkfifo ok")
    except Exception as e: out.append(f"mkfifo {type(e).__name__}")
    try:
        s = socket.socket(socket.AF_UNIX); s.bind(path("sock")); s.listen(1)
        c = socket.socket(socket.AF_UNIX); c.connect(path("sock")); out.append("unix socket bind+connect ok")
    except Exception as e: out.append(f"unix socket {type(e).__name__} {e}")
    return "; ".join(out)
tryit("fifo_unixsock", fifo_sock)

def xattr():
    fn = path("created"); os.setxattr(fn, "user.t", b"1"); return f"ok {os.getxattr(fn, 'user.t')!r}"
tryit("xattr", xattr)

def unlink_open():
    fn = path("unl"); f = open(fn, "w+"); f.write("abc"); f.flush(); os.unlink(fn); f.seek(0); return f"read after unlink={f.read()!r}"
tryit("unlink_open_file", unlink_open)

def rename_over():
    a, b = path("ra"), path("rb"); open(a, "w").write("new"); open(b, "w").write("old")
    f = open(b); os.rename(a, b); return f"old fd reads {f.read()!r}, path reads {open(b).read()!r}"
tryit("rename_over_open", rename_over)

# 2. inotify for guest-local changes
def inotify_local():
    pr = subprocess.Popen(["inotifywait", "-q", "-t", "3", "-e", "create", d], stdout=subprocess.PIPE, text=True)
    time.sleep(0.5); open(path("ino_local"), "w").close()
    out = pr.communicate()[0].strip()
    return f"event='{out}'" if out else "NO EVENT"
tryit("inotify_guest_change", inotify_local)

# 3. guest writes without close: does the host see it? (host checks after READY)
wf = open(path("guest_unflushed"), "w"); wf.write("GUESTDATA"); wf.flush()  # in guest page cache / sent
p("READY", "guest_wrote")
time.sleep(2)
wf.close()

# 4. host change visibility: host appends to host_edit after READY host_edit
fn = path("host_edit"); open(fn, "w").write("v1")
os.stat(fn); open(fn).read()   # prime guest caches
pr = subprocess.Popen(["inotifywait", "-q", "-t", "6", "-e", "modify,create,attrib", d], stdout=subprocess.PIPE, text=True)
time.sleep(0.3)
p("READY", "host_edit")
t0 = time.time(); seen_size = seen_data = None
while time.time() - t0 < 5:
    if seen_size is None and os.stat(fn).st_size != 2: seen_size = time.time() - t0
    if seen_data is None and open(fn).read() != "v1": seen_data = time.time() - t0
    if seen_size is not None and seen_data is not None: break
    time.sleep(0.05)
ev = pr.communicate()[0].strip()
p("host_edit_stat_seen", "never(5s)" if seen_size is None else f"{seen_size:.2f}s")
p("host_edit_data_seen", "never(5s)" if seen_data is None else f"{seen_data:.2f}s")
p("inotify_host_change", f"event='{ev}'" if ev else "NO EVENT")

# 5. host holds an flock; can the guest take it?
p("READY", "host_lock")
time.sleep(1.0)
f = open(path("hostlock"))
try: fcntl.flock(f, fcntl.LOCK_EX | fcntl.LOCK_NB); p("flock_vs_host", "GRANTED while host holds it (no cross-boundary flock)")
except BlockingIOError: p("flock_vs_host", "blocked (host lock visible)")
try: fcntl.lockf(f, fcntl.LOCK_SH | fcntl.LOCK_NB); p("posixlock_vs_host", "GRANTED (host fcntl lock not visible)")
except OSError as e: p("posixlock_vs_host", f"blocked {e.errno}")
p("DONE", "x")
