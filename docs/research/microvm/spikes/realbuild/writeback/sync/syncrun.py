#!/usr/bin/env python3
"""syncrun.py: one run of the two-way synced-copy spike (round 4).

  syncrun.py --src DIR --mode MODE [--tests t1,t2] [--n 20] [--policy host-wins]
             [--excl a,b] [--local a,b] [--cpus 4] [--mem 4096] [--aopts "-d,20"] [--keep]

MODE: local         guest = a user namespace on the host with a private tmpfs (debug only)
      overlay       VM: overlay, lower = virtiofs share of the work copy (cache=always), upper = tmpfs
      tar           VM: tmpfs copy, tar stream over vsock at boot
      tarblk        VM: tmpfs copy, tar archive on a virtio-blk disk, extracted at boot
      initrd        VM: tmpfs copy, the workspace is in the initramfs (kernel unpacks it)
      ext4          VM: mkfs.ext4 -d image of the work copy, mounted rw
      erofs         VM: mkfs.erofs image as lower of an overlay, tmpfs upper
      none          VM: no workspace (boot reference)
--local: guest-local output dirs (own tmpfs in the guest, never synced, excluded on both sides).
Tests: ready (time to synced workspace), g2h, h2g, conflict, echo, checkout, exitflush, build:<script>.
Output lines: "@@L <test> <kind> median_ms=.. p90_ms=.. ok=a/b", "@@C ..." (correctness), "@@H ..." (host info).
"""
import argparse, base64, hashlib, os, random, shutil, socket, stat, statistics, subprocess, sys, threading, time

S = os.path.dirname(os.path.abspath(__file__))
W = os.path.dirname(S)
HB = "/tmp/claude-1000/s/399488573919/scratchpad/microvm/hybrid"
R2 = "/tmp/claude-1000/s/399488573919/scratchpad/microvm/workspace"
CHV = "/nix/store/x8y21drd4pwn2sy3v4pg06rn1hjd5zxn-cloud-hypervisor-53.1/bin/cloud-hypervisor"
VFSD = "/nix/store/id6aapqvdg7x73qja8vjnwp5ssiwg5m7-virtiofsd-1.13.3/bin/virtiofsd"
MKEXT4 = "/run/current-system/sw/bin/mkfs.ext4"
MKEROFS = "/nix/store/11b0spnwvxvp66lr4v4aa70pc6sk299p-erofs-utils-1.9.1/bin/mkfs.erofs"
KERNEL = HB + "/out/vmlinux"
ROOT = R2 + "/guest/root.erofs"

ap = argparse.ArgumentParser()
ap.add_argument("--src", required=True); ap.add_argument("--mode", required=True)
ap.add_argument("--tests", default="ready"); ap.add_argument("--n", type=int, default=20)
ap.add_argument("--policy", default="host-wins"); ap.add_argument("--excl", default="")
ap.add_argument("--local", default=""); ap.add_argument("--cpus", type=int, default=4)
ap.add_argument("--mem", type=int, default=4096); ap.add_argument("--aopts", default="-S")
ap.add_argument("--hopts", default=""); ap.add_argument("--keep", action="store_true")
ap.add_argument("--noagent", action="store_true"); ap.add_argument("--ws", default="")
ap.add_argument("--nocompare", action="store_true")
args = ap.parse_args()

rd = f"{W}/run/s.{os.getpid()}"
os.makedirs(rd)
name = os.path.basename(args.src.rstrip("/"))
ws = os.path.abspath(args.ws) if args.ws else f"{rd}/{name}"
if not args.ws:
    subprocess.run(["cp", "-a", args.src, ws], check=True)
localdirs = [e for e in args.local.split(",") if e]
excl = [e for e in args.excl.split(",") if e] + localdirs
procs = []
tests = [t for t in args.tests.split(",") if t]


def ms(t0): return (time.monotonic() - t0) * 1e3
def out(s): print(s, flush=True)
def p90(v):
    v = sorted(v); return v[min(len(v) - 1, int(round(0.9 * (len(v) - 1))))]


def hstate(rel):
    p = os.path.join(ws, rel)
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


def hmanifest():
    res = {}
    for dp, dns, fns in os.walk(ws):
        rr = os.path.relpath(dp, ws); rr = "" if rr == "." else rr
        keep = []
        for d in sorted(dns):
            r = f"{rr}/{d}" if rr else d
            if any(r == e or r.startswith(e + "/") for e in excl): continue
            if r.startswith(".git/") and r.endswith(".lock"): continue
            s = hstate(r); res[r] = s
            if s.startswith("d:"): keep.append(d)
        dns[:] = keep
        for f in fns:
            r = f"{rr}/{f}" if rr else f
            if any(r == e or r.startswith(e + "/") for e in excl): continue
            if r.startswith(".git/") and r.endswith(".lock"): continue
            res[r] = hstate(r)
    return res


# ---- host-side snapshot prep (timed) ----
t0 = time.monotonic()
disk = []; initrd = None
if args.mode in ("ext4", "erofs", "tarblk"):
    img = f"{rd}/snap.img"
    if args.mode == "ext4":
        du = int(subprocess.run(["du", "-sk", ws], capture_output=True, text=True).stdout.split()[0])
        size_mb = du * 3 // 2048 + 512
        subprocess.run([MKEXT4, "-q", "-F", "-d", ws, "-E", "lazy_itable_init=1,lazy_journal_init=1,root_owner=0:0", img, f"{size_mb}M"], check=True)
    elif args.mode == "erofs":
        subprocess.run([MKEROFS, "--quiet", "--all-root", img, ws], check=True, stdout=subprocess.DEVNULL)
    else:  # tarblk: a tar archive on a raw disk
        subprocess.run(["tar", "-cf", img, "-C", ws, "."], check=True)
    disk = ["--disk", f"path={img},image_type=raw" + (",readonly=on" if args.mode != "ext4" else "")]
elif args.mode == "initrd":
    initrd = f"{rd}/initrd.cpio"
    with open(initrd, "wb") as f:
        f.write(open(f"{S}/initrd-base.cpio", "rb").read())
        # second archive: the workspace under /<basename> (the guest binds /hostws/<basename> to the host path)
        f.flush()
        find = subprocess.Popen(["find", os.path.basename(ws), "-print0"], cwd=os.path.dirname(ws), stdout=subprocess.PIPE)
        subprocess.run(["cpio", "-0o", "-H", "newc", "--quiet", "--owner=0:0"], cwd=os.path.dirname(ws), stdin=find.stdout, stdout=f, check=True)
        find.wait()
out(f"@@H host_prep_ms {ms(t0):.2f} mode={args.mode}")

# ---- synchost (its walk is the snapshot point) ----
hsock = f"{rd}/h.sock" if args.mode == "local" else f"{rd}/v.sock_7002"
sh = None
if not args.noagent and args.mode != "none":
    cmd = [sys.executable, f"{S}/synchost.py", ws, hsock, "--log", f"{rd}/synchost.log", "--policy", args.policy,
           "--conflicts", f"{rd}/conflicts"] + [x for x in args.hopts.split(",") if x]
    for e in excl: cmd += ["--exclude", e]
    sh = subprocess.Popen(cmd, stdout=subprocess.PIPE, text=True)
    out(f"@@H {sh.stdout.readline().strip()}")
    sh_lines = []
    def sh_reader():
        for l in sh.stdout: sh_lines.append(l.rstrip("\n"))
    threading.Thread(target=sh_reader, daemon=True).start()

tb = time.monotonic()
aopts = [x for x in args.aopts.split(",") if x]
# ---- start the guest ----
if args.mode == "local":
    g = f"{rd}/g"; os.makedirs(g)
    xs = " ".join(f"-x {e}" for e in excl)
    lmount = " ".join(f"mkdir -p {g}/ws/{d}; mount -t tmpfs tmpfs {g}/ws/{d};" for d in localdirs)
    script = f"""
set -e
mount -t tmpfs tmpfs {g}; mkdir {g}/ws {g}/.tmp
cp -a {ws}/. {g}/ws/
{lmount}
SYNC_NOUNLIMITED=1 {S}/syncagent {' '.join(aopts)} {xs} -t {g}/.tmp {g} {g}/ws {g}/ws 0 {hsock} > {rd}/agent.out 2> {rd}/agent.err &
AP=$!
for i in $(seq 1 500); do grep -q READY {rd}/agent.out 2>/dev/null && break; sleep 0.002; done
WB_EXCL={','.join(excl)} python3 {S}/gdrv2.py {g}/ws unix:{rd}/gd.sock > /dev/null
kill -USR1 $AP; wait $AP || true
sed 's/^/@@A /' {rd}/agent.out; tail -5 {rd}/agent.err | sed 's/^/@@AE /'
WB_EXCL={','.join(excl)} python3 {S}/gdrv2.py {g}/ws unix:{rd}/gd2.sock > /dev/null
"""
    guest = subprocess.Popen(["unshare", "-Urm", "bash", "-c", script], stdout=subprocess.PIPE, text=True)
    gport = {7003: f"{rd}/gd.sock", 7004: f"{rd}/gd2.sock"}

    def gconnect(port, tmo=30):
        end = time.monotonic() + tmo
        while time.monotonic() < end:
            try:
                s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM); s.connect(gport[port]); return s
            except OSError:
                time.sleep(0.005)
        raise SystemExit(f"no guest listener {port}")
else:
    def vfsd(tag, d, cache):
        s = f"{rd}/{tag}.sock"
        p = subprocess.Popen([VFSD, f"--socket-path={s}", f"--shared-dir={d}", f"--cache={cache}", "--sandbox=namespace", "--log-level=error"])
        procs.append(p)
        return s
    fs = ["--fs", f"tag=ctl,socket={vfsd('ctl', S + '/guest', 'auto')}"]
    if args.mode in ("overlay", "sharecp"):
        fs += ["--fs", f"tag=lower,socket={vfsd('lower', ws, 'always')}"]
    for a in fs[1::2]:
        s = a.split("socket=")[1]
        while not os.path.exists(s): time.sleep(0.002)
    shutil.copy(f"{S}/syncagent", f"{S}/guest/syncagent"); shutil.copy(f"{S}/gdrv2.py", f"{S}/guest/gdrv2.py")
    rootarg = "root=/dev/vda rootfstype=erofs ro init=/init" if args.mode != "initrd" else "rdinit=/init"
    cmdline = (f"console=ttyS0 quiet {rootarg} WS_FS=virtiofs WS_TAG=ctl WS_OPTS= WS_RUN=srun.sh "
               f"WB_MODE={args.mode} WB_PATH={ws} WB_AGENT={0 if args.noagent else 1} WB_EXCL={','.join(excl)} "
               f"WB_CMP={0 if args.nocompare else 1} WB_LOCAL={','.join(localdirs)} WB_AOPTS={','.join(aopts)} WB_TESTS={args.tests.replace(' ', '')}")
    serial = f"{rd}/serial.log"
    vs = f"{rd}/v.sock"
    cmd = [CHV, "--kernel", KERNEL, "--cmdline", cmdline, "--disk", f"path={ROOT},readonly=on,image_type=raw", *disk,
           *fs, "--vsock", f"cid=3,socket={vs}", "--cpus", f"boot={args.cpus}", "--memory", f"size={args.mem}M,shared=on",
           "--serial", f"file={serial}", "--console", "off"]
    if initrd: cmd += ["--initramfs", initrd]
    tb = time.monotonic()
    guest = subprocess.Popen(cmd, stdout=subprocess.DEVNULL, stderr=open(f"{rd}/chv.err", "w"))

    def gconnect(port, tmo=60):
        end = time.monotonic() + tmo
        while time.monotonic() < end:
            if guest.poll() is not None: raise SystemExit("chv exited")
            try:
                s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM); s.connect(vs)
                s.sendall(f"CONNECT {port}\n".encode())
                r = b""
                while not r.endswith(b"\n"):
                    d = s.recv(1)
                    if not d: break
                    r += d
                if r.startswith(b"OK"): return s
                s.close()
            except OSError:
                pass
            time.sleep(0.002)
        raise SystemExit(f"no vsock listener on {port}")

    if args.mode == "tar":
        s = gconnect(5000)
        t1 = time.monotonic()
        tar = subprocess.Popen(["tar", "-c", "-C", ws, "."], stdout=subprocess.PIPE)
        while True:
            b = tar.stdout.read(1 << 20)
            if not b: break
            s.sendall(b)
        tar.wait(); s.close()
        out(f"@@H tar_stream_ms {ms(t1):.2f}")


class G:
    def __init__(self, s):
        self.s = s; self.f = s.makefile("rb")
    def cmd(self, line):
        self.s.sendall((line + "\n").encode())
    def rl(self):
        l = self.f.readline().decode().rstrip("\n")
        if not l: raise SystemExit("guest driver closed")
        return l
    def call(self, line):
        self.cmd(line); return self.rl()


b64 = lambda b: base64.b64encode(b).decode()
res = {}


def record(test, kind, v):
    res.setdefault((test, kind), []).append(v)


def wait_host(rel, want, tmo=5.0):
    end = time.monotonic() + tmo
    while time.monotonic() < end:
        if hstate(rel) == want: return True
        time.sleep(0.0002)
    return False


def pick_files(n):
    files = []
    for dp, dns, fns in os.walk(ws):
        r = os.path.relpath(dp, ws); r = "" if r == "." else r
        dns[:] = sorted(d for d in dns if d != ".git" and not any((f"{r}/{d}" if r else d) == e or (f"{r}/{d}" if r else d).startswith(e + "/") for e in excl))
        for f in sorted(fns):
            full = os.path.join(dp, f)
            if stat.S_ISREG(os.lstat(full).st_mode) and os.lstat(full).st_size < (1 << 20):
                files.append(os.path.relpath(full, ws))
    random.Random(42).shuffle(files)
    return iter(files[:n])


gd = None
if "ready" in tests or len(tests) > 0:
    s = gconnect(7003)
    gd = G(s)
    out(f"@@L ready boot_to_driver median_ms={ms(tb):.2f} p90_ms={ms(tb):.2f} ok=1/1")
if sh:
    for l in list(sh_lines):
        if l.startswith("SYNCHOST CONNECTED"):
            tc = float(l.split("t=")[1]); out(f"@@H boot_to_agent_ms {(tc - tb) * 1e3:.2f}")

N = args.n
picker = pick_files(40 * N + 400)
fsha = lambda b, mode=0o644: f"f:{mode:o}:{hashlib.sha256(b).hexdigest()}"

# ---------------- g2h ----------------
if "g2h" in tests:
    def g2h(kind, line, rel, want, tmo=5.0):
        time.sleep(0.03)
        t0 = time.monotonic()
        r = gd.call(line); assert r == "DONE", r
        okk = wait_host(rel, want, tmo)
        record("g2h", kind, ms(t0) if okk else None)
    for i in range(N):
        r = next(picker); m = stat.S_IMODE(os.lstat(f"{ws}/{r}").st_mode); want = f"g modified {i} ".encode() * (i + 1)
        g2h("modify", f"G W {r} {b64(want)}", r, fsha(want, m))
        r = f"g2hnew{i}.txt"; want = f"created {i}".encode()
        g2h("create", f"G W {r} {b64(want)}", r, fsha(want))
        r = next(picker); m = stat.S_IMODE(os.lstat(f"{ws}/{r}").st_mode); want = f"atomic save {i}\n".encode() * 3
        g2h("atomic", f"G A {r} {b64(want)}", r, fsha(want, m))
        r = next(picker)
        g2h("delete", f"G D {r}", r, "-")
        r = next(picker); m = 0o755 if i % 2 == 0 else 0o600; c0 = open(f"{ws}/{r}", "rb").read()
        g2h("chmod", f"G X {r} {m:o}", r, fsha(c0, m))
        r = f"g2hlink{i}"; tg = f"target/{i}"
        g2h("symlink", f"G S {r} {tg}", r, "l:" + tg)
        r = next(picker); r2 = next(picker); c0 = open(f"{ws}/{r}", "rb").read(); m = stat.S_IMODE(os.lstat(f"{ws}/{r}").st_mode)
        g2h("rename_over", f"G R {r} {r2}", r2, fsha(c0, m))
        r = f"g2hdir{i}"; want = f"inner {i}".encode()
        g2h("mkdir", f"G MD {r} {b64(want)}", r + "/inner", fsha(want))
        r = f"g2htemp{i}"
        time.sleep(0.03); t0 = time.monotonic(); gd.call(f"G T {r}")
        r = f"g2hmmap{i}.bin"; want = f"mmap-written {i} ".encode() * 50
        g2h("mmap", f"G MM {r} {b64(want)}", r, fsha(want), tmo=3.0)
    for i in range(3):
        r = f"g2hbig{i}.bin"; n = 256 << 20
        blk = hashlib.sha256(f"s{i}".encode()).digest() * 32768
        h = hashlib.sha256()
        for _ in range(n // len(blk)): h.update(blk)
        g2h("big256M", f"G K {r} {n} s{i}", r, f"f:644:{h.hexdigest()}", tmo=30)
    time.sleep(0.5)
    leaked = sum(1 for i in range(N) if os.path.lexists(f"{ws}/g2htemp{i}"))
    logt = open(f"{rd}/synchost.log").read() if os.path.exists(f"{rd}/synchost.log") else ""
    written = sum(1 for l in logt.splitlines() if " W g2htemp" in l)
    out(f"@@C g2h writedel present_on_host={leaked} host_writes={written}")

# ---------------- h2g ----------------
if "h2g" in tests:
    def h2g(kind, rel, want, fn, tmo=5.0):
        time.sleep(0.03)
        r = gd.call(f"HW {rel} {want}"); assert r == "ARMED", r
        t0 = time.monotonic()
        fn()
        if os.environ.get("TRACE"): out(f"@@E {t0:.6f} {kind} {rel}")
        r = gd.rl()
        lat = ms(t0)
        if r.startswith("SEEN"):
            record("h2g", kind, lat)
            record("h2g_events", kind, int(r.split("events=")[1].split()[0]))
            if os.environ.get("TRACE"): out(f"@@E2 {kind} {rel} {r}")
        else:
            record("h2g", kind, None); out(f"@@C h2g miss {kind} {rel} {r}")
    def wfile(rel, data, mode=None):
        p = f"{ws}/{rel}"
        with open(p, "wb") as f:
            f.write(data)
            if mode is not None: os.fchmod(f.fileno(), mode)
    def asave(rel, data, mode):
        p = f"{ws}/{rel}"
        with open(p + ".swp~", "wb") as f:
            f.write(data); os.fchmod(f.fileno(), mode)
        os.rename(p + ".swp~", p)
    for i in range(N):
        r = next(picker); m = stat.S_IMODE(os.lstat(f"{ws}/{r}").st_mode); want = f"h modified {i} ".encode() * (i + 2)
        h2g("modify", r, fsha(want, m), lambda: wfile(r, want))
        r = f"h2gnew{i}.txt"; want = f"host created {i}".encode()
        h2g("create", r, fsha(want), lambda: wfile(r, want, 0o644))
        r = next(picker); m = stat.S_IMODE(os.lstat(f"{ws}/{r}").st_mode); want = f"host atomic {i}\n".encode() * 4
        h2g("atomic", r, fsha(want, m), lambda: asave(r, want, m))
        r = next(picker)
        h2g("delete", r, "-", lambda: os.unlink(f"{ws}/{r}"))
        r = next(picker); m = 0o755 if i % 2 == 0 else 0o600; c0 = open(f"{ws}/{r}", "rb").read()
        h2g("chmod", r, fsha(c0, m), lambda: os.chmod(f"{ws}/{r}", m))
        r = f"h2glink{i}"; tg = f"htarget/{i}"
        h2g("symlink", r, "l:" + tg, lambda: os.symlink(tg, f"{ws}/{r}"))
        r = next(picker); r2 = next(picker); c0 = open(f"{ws}/{r}", "rb").read(); m = stat.S_IMODE(os.lstat(f"{ws}/{r}").st_mode)
        h2g("rename_over", r2, fsha(c0, m), lambda: os.rename(f"{ws}/{r}", f"{ws}/{r2}"))
        r = f"h2gdir{i}"; want = f"hinner {i}".encode()
        def mkd(r=r, want=want):
            os.mkdir(f"{ws}/{r}"); wfile(f"{r}/inner", want, 0o644)
        h2g("mkdir", r + "/inner", fsha(want), mkd)
    for i in range(2):
        r = f"h2gbig{i}.bin"; n = 64 << 20; data = os.urandom(n)
        h2g("big64M", r, fsha(data), lambda: wfile(r, data, 0o644), tmo=20)

# ---------------- conflict ----------------
if "conflict" in tests:
    offsets = [-200, -50, -20, -10, -5, 0, 0, 5, 10, 20, 50, 200]
    outcomes = {}
    trials = []
    for i, off in enumerate(offsets * max(1, N // 10)):
        r = next(picker); hv = f"HOST {i}\n".encode(); gv = f"GUEST {i}\n".encode()
        time.sleep(0.15)
        def hedit():
            with open(f"{ws}/{r}", "wb") as f: f.write(hv)
        if off < 0:
            gd.call(f"G W {r} {b64(gv)}"); time.sleep(-off / 1e3); hedit()
        else:
            hedit(); time.sleep(off / 1e3); gd.call(f"G W {r} {b64(gv)}")
        trials.append((i, off, r, hv, gv))
    time.sleep(1.5)
    saved = {}
    if os.path.isdir(f"{rd}/conflicts"):
        for dp, dns, fns in os.walk(f"{rd}/conflicts"):
            for f in fns:
                full = os.path.join(dp, f); rel = os.path.relpath(full, f"{rd}/conflicts").split("/", 1)[1]
                saved.setdefault(rel.replace(".deleted-by-guest", ""), []).append(open(full, "rb").read())
    for i, off, r, hv, gv in trials:
        hs = open(f"{ws}/{r}", "rb").read() if os.path.exists(f"{ws}/{r}") else None
        gs = gd.call(f"STATE {r}")
        conv = gs == "STATE " + hstate(r)
        final = "H" if hs == hv else "G" if hs == gv else "?"
        sv = saved.get(r, [])
        aside = "G" if gv in sv else "H" if hv in sv else "-"
        lost = (final == "H" and aside != "G") or (final == "G" and aside != "H")
        k = f"off={off:+d}ms"
        outcomes.setdefault(k, []).append(f"{final}{'/' + aside if aside != '-' else ''}{'' if conv else '!DIVERGED'}")
    for k in sorted(outcomes, key=lambda x: int(x.split("=")[1][:-2])):
        out(f"@@C conflict {k} outcomes={','.join(outcomes[k])}")
    out("@@C conflict legend: final content (H host, G guest) / version saved aside; !DIVERGED = sides differ after 1.5 s")

# ---------------- echo ----------------
if "echo" in tests:
    gfiles = [next(picker) for _ in range(50)]; hfiles = [next(picker) for _ in range(50)]
    def gside():
        for j in range(5):
            for r in gfiles: gd.call(f"G W {r} {b64(f'g{j}'.encode())}")
    t = threading.Thread(target=gside); t.start()
    for j in range(5):
        for r in hfiles:
            with open(f"{ws}/{r}", "wb") as f: f.write(f"h{j}".encode())
    t.join()
    time.sleep(1.5)
    n0 = sum(1 for _ in open(f"{rd}/synchost.log"))
    time.sleep(1.5)
    n1 = sum(1 for _ in open(f"{rd}/synchost.log"))
    bad = [r for r in gfiles if hstate(r) != gd.call(f"STATE {r}")[6:]] + [r for r in hfiles if hstate(r) != gd.call(f"STATE {r}")[6:]]
    ops = {}
    for l in open(f"{rd}/synchost.log"):
        a = l.split(" ", 2)
        if len(a) == 3: ops.setdefault(a[2].strip(), []).append(a[1])
    gops = sum(len(ops.get(r, [])) for r in gfiles); hops = sum(len(ops.get(r, [])) for r in hfiles)
    bounced = [r for r in gfiles if any(o.startswith("H") for o in ops.get(r, []))] + [r for r in hfiles if any(not o.startswith("H") for o in ops.get(r, []))]
    out(f"@@C echo log_growth_after_quiet={n1 - n0} diverged={len(bad)} bounced={len(bounced)} g_ops_on_gfiles={gops} h_ops_on_hfiles={hops} (250 edits each side)")

# ---------------- checkout (host git checkout during a guest workload) ----------------
if "checkout" in tests:
    rev = os.environ.get("CO_REV", "HEAD~120")
    changed = subprocess.run(["git", "-C", ws, "diff", "--name-only", rev, "HEAD"], capture_output=True, text=True).stdout.split()
    wl = os.environ.get("CO_WL", "for i in $(seq 1 15); do git status >/dev/null 2>&1; tar -cf /tmp/wl.tar --exclude=.git . ; done")
    gd.call(f"RUNBG wl {wl}")
    time.sleep(0.5)
    t0 = time.monotonic()
    subprocess.run(["git", "-C", ws, "checkout", "-q", rev], check=True)
    tco = ms(t0)
    want = hashlib.sha256("\n".join(hstate(r) for r in changed).encode()).hexdigest()
    tlast = None; polls = 0
    end = time.monotonic() + 30
    while time.monotonic() < end:
        polls += 1
        if gd.call("MS " + " ".join(changed))[3:] == want: tlast = ms(t0); break
        time.sleep(0.005)
    pend = set() if tlast else set(r for r in changed if gd.call(f"STATE {r}")[6:] != hstate(r))
    if tlast is None: tlast = float("nan")
    out(f"@@C checkout polls={polls}")
    rc = gd.call("WAITBG wl")
    out(f"@@L checkout converge_{len(changed)}files median_ms={tlast:.1f} p90_ms={tlast:.1f} ok={len(changed) - len(pend)}/{len(changed)}")
    out(f"@@C checkout host_checkout_ms={tco:.1f} guest_workload={rc} pending_after_30s={len(pend)}")

# ---------------- gitindex: does .git/index ping-pong between the two sides? ----------------
if "gitindex" in tests:
    def hgit(cfg):
        t0 = time.monotonic(); subprocess.run(["git", *cfg, "-C", ws, "status", "--porcelain"], capture_output=True); return ms(t0)
    def nidx():
        return sum(1 for l in open(f"{rd}/synchost.log") if l.rstrip().endswith(" .git/index"))
    for label, cfg in (("default", []), ("minimal", ["-c", "core.checkStat=minimal", "-c", "core.trustctime=false"])):
        gcfg = " ".join(cfg)
        hgit(cfg); time.sleep(0.3)
        base_ms = statistics.median([hgit(cfg) for _ in range(3)])
        time.sleep(0.5); i0 = nidx()
        r = gd.call(f"RUNBG gs git {gcfg} status --porcelain >/dev/null"); g1 = gd.call("WAITBG gs").split()[2]
        r = gd.call(f"RUNBG gs git {gcfg} status --porcelain >/dev/null"); g2 = gd.call("WAITBG gs").split()[2]
        time.sleep(0.5); i1 = nidx()
        h1 = hgit(cfg); h2 = hgit(cfg)
        time.sleep(0.5); i2 = nidx()
        r = gd.call(f"RUNBG gs git {gcfg} status --porcelain >/dev/null"); g3 = gd.call("WAITBG gs").split()[2]
        time.sleep(0.5); i3 = nidx()
        out(f"@@C gitindex {label} host_warm_ms={base_ms:.1f} guest_status_s={g1},{g2} index_syncs_after_guest={i1 - i0} "
            f"host_after_guest_ms={h1:.1f},{h2:.1f} index_syncs_after_host={i2 - i1} guest_after_host_s={g3} index_syncs_after_guest2={i3 - i2}")

# ---------------- exitflush ----------------
if "exitflush" in tests:
    gw = [f"exitg{i}.txt" for i in range(200)]
    hw_ = [next(picker) for _ in range(50)]
    both = [next(picker) for _ in range(5)]
    script = " ; ".join(f"echo guest-final-{i} > {r}" for i, r in enumerate(gw + both))
    gd.call(f"RUNBG ef {script}"); gd.call("WAITBG ef")
    for r in hw_ + both:
        with open(f"{ws}/{r}", "wb") as f: f.write(b"host-final\n")
    exit_marks = (gw, hw_, both)

# ---------------- build ----------------
def count_files(d):
    n = 0
    for dp, dns, fns in os.walk(d): n += len(fns)
    return n
for t in tests:
    if t.startswith("build:"):
        a = t.split(":")
        sc = a[1]
        for rep in range(int(os.environ.get("BUILD_REPS", "1"))):
            r = gd.call(f"RUNBG b bash /ws/{sc}")
            rc = gd.call("WAITBG b")
            tend = time.monotonic()
            lag = None
            if len(a) > 3:
                want = int(a[3]); end = time.monotonic() + 30
                while time.monotonic() < end:
                    if count_files(f"{ws}/{a[2]}") >= want: lag = ms(tend); break
                    time.sleep(0.002)
            out(f"@@C build {sc} {rc} host_lag_after_end_ms={lag if lag is None else round(lag, 1)}")

# ---- finish: quit the driver, the agent drains, compare trees ----
tq = time.monotonic()
if gd:
    gd.cmd("QUIT"); gd.s.close()
for (test, kind), v in sorted(res.items()):
    lat = [x for x in v if x is not None]
    if test == "h2g_events":
        out(f"@@C h2g inotify_events {kind} with_event={sum(1 for x in v if x > 0)}/{len(v)}"); continue
    if lat: out(f"@@L {test} {kind} median_ms={statistics.median(lat):.2f} p90_ms={p90(lat):.2f} ok={len(lat)}/{len(v)}")
    else: out(f"@@L {test} {kind} median_ms=nan p90_ms=nan ok=0/{len(v)}")
if tests and args.mode != "none" and not args.nocompare:
    m = gconnect(7004, 120)
    tdrain = ms(tq)
    m.sendall(b"MANIFEST\nQUIT\n")
    data = b""
    while not data.endswith(b"\nEND\n"):
        d = m.recv(1 << 20)
        if not d: break
        data += d
    gm = {l.split("\t")[0]: l.split("\t", 1)[1] for l in data.decode().splitlines() if l and l != "END"}
    hm = hmanifest()
    diff = sorted(set(gm) ^ set(hm)) + sorted(k for k in set(gm) & set(hm) if gm[k] != hm[k])
    out(f"@@C tree_compare entries={len(gm)} differ={len(diff)} quit_to_manifest_ms={tdrain:.1f}")
    for d in diff[:15]:
        out(f"@@C   diff {d}: guest={gm.get(d)} host={hm.get(d)}")
    if "exitflush" in tests:
        gw, hw_, both = exit_marks
        gok = sum(1 for i, r in enumerate(gw) if hstate(r) == fsha(f"guest-final-{i}\n".encode()))
        hok = sum(1 for r in hw_ if open(f"{ws}/{r}", "rb").read() == b"host-final\n")
        bk = [open(f"{ws}/{r}", "rb").read()[:20] for r in both]
        out(f"@@C exitflush guest_files_on_host={gok}/{len(gw)} host_edits_kept={hok}/{len(hw_)} both_edited_final={bk}")

rc = guest.wait()
tot = ms(tb)
if args.mode == "local":
    for l in guest.stdout.read().splitlines():
        if l.startswith("@@"): out(l)
if sh:
    try: sh.wait(10)
    except subprocess.TimeoutExpired: sh.kill()
    time.sleep(0.1)
    for l in sh_lines:
        if not l.startswith("SYNCHOST CONNECTED"): out(f"@@H {l}")
for p in procs:
    try: p.wait(5)
    except subprocess.TimeoutExpired: p.kill()
if args.mode != "local":
    log = open(serial, errors="replace").read()
    for l in log.splitlines():
        if l.startswith("@@") or "FAIL" in l or "rror" in l:
            out(l.rstrip())
out(f"@@H total_ms {tot:.1f}")
if not args.keep:
    shutil.rmtree(rd, ignore_errors=True)
    for x in os.listdir(os.path.dirname(rd)):
        pass
else:
    out(f"@@H kept {rd}")
