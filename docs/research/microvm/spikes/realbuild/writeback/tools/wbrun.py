#!/usr/bin/env python3
"""wbrun.py: one CHV run of the owned-copy spike.

  wbrun.py --src <dir> --mode <overlay|tar|cpioblk|ext4|erofs|copyshare> --test <lat|build|none>
           [--agent] [--excl a,b] [--aopts "-d,20"] [--n 20] [--build script] [--cpus 4] [--mem 4096]
           [--keep] [--conflict] [--kinds modify,create,...]

Makes a fresh work copy of <src> (not timed), prepares the snapshot on the host
(timed: "host_prep_ms"), starts wbhost (the manifest walk is the snapshot point),
boots CHV, runs the test and prints "@@"-style result lines.
"""
import argparse, base64, hashlib, os, shutil, socket, stat, statistics, subprocess, sys, time

W = "/tmp/claude-1000/s/399488573919/scratchpad/microvm/realbuild/writeback"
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
ap.add_argument("--test", default="none"); ap.add_argument("--agent", action="store_true")
ap.add_argument("--excl", default=""); ap.add_argument("--aopts", default="")
ap.add_argument("--n", type=int, default=20); ap.add_argument("--build", default="")
ap.add_argument("--cpus", type=int, default=4); ap.add_argument("--mem", type=int, default=4096)
ap.add_argument("--keep", action="store_true"); ap.add_argument("--conflict", action="store_true")
ap.add_argument("--kinds", default="modify,create,atomic,delete,chmod,symlink,rename,mkdir,writedel,renamedir,big,mmap")
ap.add_argument("--extra-share", default="")  # tag=dir:cache,... read-only-ish helper shares
args = ap.parse_args()

rd = f"{W}/run/r.{os.getpid()}"
os.makedirs(rd)
name = os.path.basename(args.src.rstrip("/"))
ws = f"{rd}/{name}"
subprocess.run(["cp", "-a", args.src, ws], check=True)
excl = [e for e in args.excl.split(",") if e]
procs = []

def ms(t0): return (time.monotonic() - t0) * 1e3
def out(s): print(s, flush=True)

# ---- host-side snapshot prep (timed) ----
t0 = time.monotonic()
disk = []
if args.mode in ("ext4", "erofs", "cpioblk"):
    img = f"{rd}/snap.img"
    if args.mode == "ext4":
        du = int(subprocess.run(["du", "-sk", ws], capture_output=True, text=True).stdout.split()[0])
        size_mb = du * 3 // 2048 + 256 + (2048 if args.test == "build" else 0)
        subprocess.run([MKEXT4, "-q", "-F", "-d", ws, "-E", "lazy_itable_init=1,lazy_journal_init=1,root_owner=0:0", img, f"{size_mb}M"], check=True)
    elif args.mode == "erofs":
        subprocess.run([MKEROFS, "-q", "--all-root", img, ws], check=True, stdout=subprocess.DEVNULL)
    else:
        with open(img, "wb") as f:
            find = subprocess.Popen(["find", ".", "-mindepth", "1", "-print0"], cwd=ws, stdout=subprocess.PIPE)
            subprocess.run(["cpio", "-0o", "-H", "newc", "--quiet"], cwd=ws, stdin=find.stdout, stdout=f, check=True)
            find.wait()
    disk = ["--disk", f"path={img},image_type=raw" + (",readonly=on" if args.mode != "ext4" else "")]
out(f"@@H host_prep_ms {ms(t0):.2f} mode={args.mode}")

# ---- wbhost (the manifest walk is the snapshot point) ----
vs = f"{rd}/v.sock"
wbh = None
if args.agent:
    cmd = [sys.executable, f"{W}/tools/wbhost.py", ws, vs + "_7002", "--log", f"{rd}/wbhost.log"]
    for e in excl: cmd += ["--exclude", e]
    wbh = subprocess.Popen(cmd, stdout=subprocess.PIPE, text=True)
    l = wbh.stdout.readline().strip()
    out(f"@@H {l}")

# ---- virtiofsd ----
def vfsd(tag, d, cache):
    s = f"{rd}/{tag}.sock"
    p = subprocess.Popen([VFSD, f"--socket-path={s}", f"--shared-dir={d}", f"--cache={cache}", "--sandbox=namespace", "--log-level=error"])
    procs.append(p)
    return s
fs = ["--fs", f"tag=ws,socket={vfsd('ws', W + '/guest', 'auto')}"]
if args.mode in ("overlay", "copyshare"):
    fs += ["--fs", f"tag=lower,socket={vfsd('lower', ws, 'always')}"]
for es in [x for x in args.extra_share.split(",") if x]:
    tag, rest = es.split("=", 1); d, cache = rest.split(":")
    fs += ["--fs", f"tag={tag},socket={vfsd(tag, d, cache)}"]
for a in fs[1::2]:
    s = a.split("socket=")[1]
    while not os.path.exists(s): time.sleep(0.002)

if args.build:
    shutil.copy(args.build, W + "/guest/build.sh")

cmdline = (f"console=ttyS0 quiet root=/dev/vda rootfstype=erofs ro init=/init WS_FS=virtiofs WS_OPTS= WS_RUN=run.sh "
           f"WB_MODE={args.mode} WB_PATH={ws} WB_AGENT={int(args.agent)} WB_TEST={args.test} WB_EXCL={','.join(excl)} "
           f"WB_AOPTS={args.aopts}")
serial = f"{rd}/serial.log"
tb = time.monotonic()
chv = subprocess.Popen([CHV, "--kernel", KERNEL, "--cmdline", cmdline, "--disk", f"path={ROOT},readonly=on,image_type=raw", *disk,
                        *fs, "--vsock", f"cid=3,socket={vs}", "--cpus", f"boot={args.cpus}", "--memory", f"size={args.mem}M,shared=on",
                        "--serial", f"file={serial}", "--console", "off"], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)

def vconnect(port, tmo=30):
    end = time.monotonic() + tmo
    while time.monotonic() < end:
        if chv.poll() is not None: raise SystemExit("chv exited")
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
    s = vconnect(5000)
    t0 = time.monotonic()
    tar = subprocess.Popen(["tar", "-c", "-C", ws, "."], stdout=subprocess.PIPE)
    while True:
        b = tar.stdout.read(1 << 20)
        if not b: break
        s.sendall(b)
    tar.wait(); s.close()
    out(f"@@H tar_stream_ms {ms(t0):.2f} boot_to_stream_end_ms {ms(tb):.2f}")

# ---- latency test ----
def p90(v):
    v = sorted(v); return v[min(len(v) - 1, int(round(0.9 * (len(v) - 1))))]
def wait_until(pred, tmo=5.0):
    end = time.monotonic() + tmo
    while time.monotonic() < end:
        try:
            if pred(): return True
        except OSError:
            pass
        time.sleep(0.0001)
    return False
def content(rel, want):
    with open(os.path.join(ws, rel), "rb") as f: return f.read() == want
def bigdata(n, seed):
    blk = hashlib.sha256(seed.encode()).digest() * 32768
    return blk, n // len(blk)

res = {}
if args.test == "lat":
    files = []
    for dp, dns, fns in os.walk(ws):
        r = os.path.relpath(dp, ws)
        dns[:] = sorted(d for d in dns if d != ".git" and not any((os.path.join(r, d).lstrip("./")) == e or os.path.join(r, d).lstrip("./").startswith(e + "/") for e in excl))
        for f in sorted(fns):
            full = os.path.join(dp, f)
            if stat.S_ISREG(os.lstat(full).st_mode): files.append(os.path.relpath(full, ws))
    N = args.n
    pick = iter(files[:: max(1, len(files) // (6 * N + 10))])
    conflicts_made = []
    if args.conflict:  # host edits during the run: the guest then writes the same files
        for i in range(5):
            r = next(pick)
            with open(os.path.join(ws, r), "ab") as f: f.write(b"\nhost edit\n")
            conflicts_made.append(r)
    c = vconnect(7003)
    cf = c.makefile("rb")
    def cmd(line):
        c.sendall((line + "\n").encode())
    def ack():
        l = cf.readline()
        assert l.startswith(b"DONE"), l
    def edit(kind, line, pred, tmo=5.0):
        time.sleep(0.03)  # let the previous batch settle
        t0 = time.monotonic()
        cmd(line)
        okk = wait_until(pred, tmo)
        lat = ms(t0)
        ack()
        res.setdefault(kind, []).append(lat if okk else None)
    b64 = lambda b: base64.b64encode(b).decode()
    kinds = args.kinds.split(",")
    for i in range(N):
        if "modify" in kinds:
            r = next(pick); want = f"modified {i} ".encode() * (i + 1)
            edit("modify", f"W {r} {b64(want)}", lambda: content(r, want))
        if "create" in kinds:
            r = f"wbnew{i}.txt"; want = f"created {i}".encode()
            edit("create", f"W {r} {b64(want)}", lambda: content(r, want))
        if "atomic" in kinds:
            r = next(pick); want = f"atomic save {i}\n".encode() * 3
            edit("atomic", f"A {r} {b64(want)}", lambda: content(r, want))
        if "delete" in kinds:
            r = next(pick)
            edit("delete", f"D {r}", lambda: not os.path.lexists(os.path.join(ws, r)))
        if "chmod" in kinds:
            r = next(pick); m = 0o755 if i % 2 == 0 else 0o600
            edit("chmod", f"X {r} {m:o}", lambda: stat.S_IMODE(os.lstat(os.path.join(ws, r)).st_mode) == m)
        if "symlink" in kinds:
            r = f"wblink{i}"; tg = f"target/{i}"
            edit("symlink", f"S {r} {tg}", lambda: os.readlink(os.path.join(ws, r)) == tg)
        if "rename" in kinds:  # rename over an existing file
            r = next(pick); r2 = next(pick)
            want = open(os.path.join(ws, r), "rb").read()
            edit("rename", f"R {r} {r2}", lambda: not os.path.lexists(os.path.join(ws, r)) and content(r2, want))
        if "mkdir" in kinds:
            r = f"wbdir{i}"; want = f"inner {i}".encode()
            edit("mkdir", f"MD {r} {b64(want)}", lambda: content(r + "/inner", want))
        if "writedel" in kinds:
            r = f"wbtemp{i}"
            edit("writedel", f"T {r}", lambda: True)
        if "renamedir" in kinds and "mkdir" in kinds:
            r = f"wbdir{i}"; r2 = f"wbdirmoved{i}"
            edit("renamedir", f"RD {r} {r2}", lambda: os.path.exists(os.path.join(ws, r2, "inner")) and not os.path.lexists(os.path.join(ws, r)))
        if "mmap" in kinds:
            r = f"wbmmap{i}.bin"; want = f"mmap-written {i} ".encode() * 50
            edit("mmap", f"MM {r} {b64(want)}", lambda: content(r, want))
    if "big" in kinds:
        for i in range(3):
            r = f"wbbig{i}.bin"; n = 256 << 20
            blk, cnt = bigdata(n, f"s{i}")
            def bigok(r=r, n=n, blk=blk, cnt=cnt):
                full = os.path.join(ws, r)
                if os.lstat(full).st_size != n: return False
                with open(full, "rb") as f:
                    for _ in range(cnt):
                        if f.read(len(blk)) != blk: return False
                return True
            edit("big256M", f"K {r} {n} s{i}", bigok, tmo=30)
    cmd("QUIT"); c.close()
    for k, v in res.items():
        lat = [x for x in v if x is not None]
        miss = len(v) - len(lat)
        if lat:
            out(f"@@L {k} median_ms={statistics.median(lat):.2f} p90_ms={p90(lat):.2f} ok={len(lat)}/{len(v)}")
        else:
            out(f"@@L {k} median_ms=nan p90_ms=nan ok=0/{len(v)}")
    # writedel: the temp files must never have been written on the host
    if "writedel" in kinds:
        logt = open(f"{rd}/wbhost.log").read() if os.path.exists(f"{rd}/wbhost.log") else ""
        leaked = [i for i in range(N) if os.path.lexists(os.path.join(ws, f"wbtemp{i}"))]
        written = sum(1 for l in logt.splitlines() if " W wbtemp" in l)
        out(f"@@C writedel present_on_host={len(leaked)} host_writes={written}")
    # final manifest compare (after the agent drained)
    m = vconnect(7004, 60)
    data = b""
    while True:
        d = m.recv(1 << 20)
        if not d: break
        data += d
    g = {l.split("\t")[0]: l.split("\t", 1)[1] for l in data.decode().splitlines() if l and l != "END"}
    h = {}
    for dp, dns, fns in os.walk(ws):
        rr = os.path.relpath(dp, ws); rr = "" if rr == "." else rr
        keep = []
        for d in sorted(dns):
            r = f"{rr}/{d}" if rr else d
            if any(r == e or r.startswith(e + "/") for e in excl): continue
            st = os.lstat(os.path.join(dp, d))
            if stat.S_ISLNK(st.st_mode): h[r] = f"l\t0\t0\t{os.readlink(os.path.join(dp, d))}"
            else: h[r] = f"d\t{st.st_mode & 0o7777:o}\t0\t-"; keep.append(d)
        dns[:] = keep
        for f in fns:
            r = f"{rr}/{f}" if rr else f
            if any(r == e or r.startswith(e + "/") for e in excl): continue
            full = os.path.join(dp, f); st = os.lstat(full)
            if stat.S_ISLNK(st.st_mode): h[r] = f"l\t0\t0\t{os.readlink(full)}"
            elif stat.S_ISREG(st.st_mode):
                hh = hashlib.sha256()
                with open(full, "rb") as fh:
                    for b in iter(lambda: fh.read(1 << 20), b""): hh.update(b)
                h[r] = f"f\t{st.st_mode & 0o7777:o}\t{st.st_size}\t{hh.hexdigest()}"
    diff = sorted(set(g) ^ set(h)) + sorted(k for k in set(g) & set(h) if g[k] != h[k])
    expected = set(conflicts_made)
    unexpected = [d for d in diff if d not in expected]
    out(f"@@C tree_compare entries={len(g)} differ={len(diff)} unexpected={len(unexpected)} expected_conflicts={len(expected)}")
    for d in unexpected[:15]:
        out(f"@@C   diff {d}: guest={g.get(d)} host={h.get(d)}")

rc = chv.wait()
tot = ms(tb)
if wbh:
    rest = wbh.stdout.read()
    wbh.wait()
    for l in rest.splitlines(): out(f"@@H {l}")
for p in procs:
    try: p.wait(5)
    except subprocess.TimeoutExpired: p.kill()
log = open(serial, errors="replace").read()
for l in log.splitlines():
    if l.startswith("@@") or "FAIL" in l or "rror" in l:
        out(l.rstrip())
out(f"@@H vm_total_ms {tot:.1f}")
if not args.keep:
    shutil.rmtree(rd, ignore_errors=True)
else:
    out(f"@@H kept {rd}")
