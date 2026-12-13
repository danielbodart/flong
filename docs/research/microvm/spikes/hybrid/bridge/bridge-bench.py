"""bridge-bench.py: edit-to-guest-event latency of the host inotify -> vsock -> guest bridge.

Boots one Cloud Hypervisor VM with the live share (virtiofsd cache=auto, optional
--writeback) and a vsock device. In the guest, gbridge listens on vsock 7000 and
gwatch (a plain inotify watcher on /ws/t) reports each event and the file content
it reads at that moment to the host on vsock 7001.
On the host, hwatch watches the share and forwards changes to gbridge.

Per edit kind it prints:
  bridge <kind> <mode> lat_median_ms=<n> lat_p90_ms=<n> ok=<n>/<N> stale=<n> miss=<n>
"lat" = host edit syscall done -> gwatch report received on the host (includes the
guest->host report hop; the "rtt" line gives the vsock round trip for that hop).
"stale" = the first event arrived but the content gwatch read was not the new
content (lat then counts until a later event shows the new content).
Env: N=20 WB=1 (virtiofsd --writeback) BRIDGE=0 (no hwatch: control) EXTRA_SKIP
"""
import os, socket, subprocess, sys, time, statistics, select

HB = "/tmp/claude-1000/s/399488573919/scratchpad/microvm/hybrid"
R2 = "/tmp/claude-1000/s/399488573919/scratchpad/microvm/workspace"
BWS = HB + "/bws"
CHV = "/nix/store/x8y21drd4pwn2sy3v4pg06rn1hjd5zxn-cloud-hypervisor-53.1/bin/cloud-hypervisor"
VFSD = "/nix/store/id6aapqvdg7x73qja8vjnwp5ssiwg5m7-virtiofsd-1.13.3/bin/virtiofsd"
N = int(os.environ.get("N", "20"))
WB = os.environ.get("WB", "1") == "1"
BRIDGE = os.environ.get("BRIDGE", "1") == "1"
MODE = ("wb" if WB else "nowb") + ("" if BRIDGE else "-nobridge")
TMO = 3.0 if BRIDGE else 1.5

rd = f"{HB}/run/br.{os.getpid()}"
os.makedirs(rd, exist_ok=True)
for f in os.listdir(BWS + "/t"):
    os.unlink(os.path.join(BWS, "t", f))
for b in ("gbridge", "gwatch"):
    subprocess.run(["cp", f"{HB}/bridge/{b}", f"{BWS}/.bridge/{b}"], check=True)
with open(BWS + "/.bridge/guest.sh", "w") as f:
    f.write("/ws/.bridge/gbridge /ws 7000 2>/tmp/gb.err &\n/ws/.bridge/gwatch /ws/t 7001\nsleep 0.2; kill %1; wait; cat /tmp/gb.err\n")

vs = rd + "/vsock.sock"
ls = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
ls.bind(vs + "_7001")
ls.listen(1)
vargs = [VFSD, f"--socket-path={rd}/vfs.sock", f"--shared-dir={BWS}", "--cache=auto", "--sandbox=namespace", "--log-level=error"]
if WB:
    vargs.append("--writeback")
vfsd = subprocess.Popen(vargs)
while not os.path.exists(rd + "/vfs.sock"):
    time.sleep(0.01)
chv = subprocess.Popen([CHV, "--kernel", HB + "/out/vmlinux",
    "--cmdline", "console=ttyS0 quiet root=/dev/vda rootfstype=erofs ro init=/init WS_FS=virtiofs WS_OPTS= WS_RUN=.bridge/guest.sh",
    "--disk", f"path={R2}/guest/root.erofs,readonly=on,image_type=raw", "--cpus", "boot=4",
    "--memory", "size=2048M,shared=on", "--fs", f"tag=ws,socket={rd}/vfs.sock", "--vsock", f"cid=3,socket={vs}",
    "--serial", f"file={rd}/serial.log", "--console", "off"], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
ls.settimeout(20)
c, _ = ls.accept()
c.setblocking(False)
buf = b""
def lines(timeout):
    """yield (t, line) until timeout seconds pass without a match request."""
    global buf
    end = time.monotonic() + timeout
    while True:
        while b"\n" in buf:
            l, buf = buf.split(b"\n", 1)
            yield time.monotonic(), l.decode(errors="replace")
        left = end - time.monotonic()
        if left <= 0:
            return
        r, _, _ = select.select([c], [], [], left)
        if r:
            d = c.recv(65536)
            if not d:
                return
            buf += d
def wait_for(pred, timeout):
    for t, l in lines(timeout):
        r = pred(l)
        if r is not None:
            return t, l, r
    return None, None, None

assert wait_for(lambda l: l == "HELLO" or None, 10)[0], "no HELLO"
hw = None
if BRIDGE:
    skip = os.environ.get("EXTRA_SKIP", "").split()
    hw = subprocess.Popen([HB + "/bridge/hwatch", BWS, vs, "7000"] + skip, stdout=subprocess.PIPE, stderr=open(rd + "/hwatch.err", "w"))
    assert hw.stdout.readline().strip() == b"READY"
time.sleep(0.3)

def drain(sec):
    for _ in lines(sec):
        pass

# vsock round trip of the report hop
rtts = []
for i in range(N):
    t0 = time.monotonic()
    c.send(f"PING {i}\n".encode())
    t, _, _ = wait_for(lambda l, i=i: True if l == f"PONG {i}" else None, 2)
    if t:
        rtts.append((t - t0) * 1e3)
res = {}
def record(kind, lat, stale):
    res.setdefault(kind, []).append((lat, stale))

def p90(v):
    v = sorted(v)
    return v[min(len(v) - 1, int(round(0.9 * (len(v) - 1))))]

T = BWS + "/t"
def edit_and_wait(kind, do, name, want):
    """want = expected content, or None (any event on name or on the dir itself)."""
    drain(0.05)
    t0 = time.monotonic()
    do()
    stale = False
    end = t0 + TMO
    while True:
        t, l, r = wait_for(lambda l: l.split(" ", 3) if l.startswith("E ") else None, max(0.0, end - time.monotonic()))
        if t is None:
            record(kind, None, stale)
            return
        _, mask, nm, content = (r + ["", "", "", ""])[:4]
        if want is None:
            if nm in (name, "."):
                record(kind, (t - t0) * 1e3, False)
                return
            continue
        if nm != name:
            continue
        if content == want:
            record(kind, (t - t0) * 1e3, stale)
            return
        if not stale and os.environ.get('SHOW_STALE'):
            print(f'# stale {kind}: want={want!r} got={content!r} mask={mask}', file=sys.stderr)
        stale = True

for i in range(N):
    # modify in place: content grows each time (size changes)
    want = f"m{i}" + "x" * i
    def mod():
        with open(T + "/m", "w") as f:
            f.write(want)
    edit_and_wait("modify", mod, "m", want)
    # create a new file
    wc = f"c{i}"
    def cre():
        with open(f"{T}/c{i}", "w") as f:
            f.write(wc)
    edit_and_wait("create", cre, f"c{i}", wc)
    # atomic save: write a temp file, rename over the target (most editors)
    wa = f"a{i}" + "y" * (i % 3)
    def atom():
        with open(f"{T}/.a.tmp", "w") as f:
            f.write(wa)
        os.rename(f"{T}/.a.tmp", f"{T}/a")
    edit_and_wait("atomic", atom, "a", wa)
    # delete
    edit_and_wait("delete", lambda: os.unlink(f"{T}/c{i}"), f"c{i}", None)

c.send(b"QUIT\n")
try:
    chv.wait(20)
except subprocess.TimeoutExpired:
    chv.kill()
if hw:
    hw.kill()
vfsd.wait(5)
if rtts:
    print(f"rtt {MODE} median_ms={statistics.median(rtts):.3f} p90_ms={p90(rtts):.3f} n={len(rtts)}")
for k, v in res.items():
    lat = [x for x, _ in v if x is not None]
    miss = sum(1 for x, _ in v if x is None)
    st = sum(1 for _, s in v if s)
    if lat:
        print(f"bridge {k} {MODE} lat_median_ms={statistics.median(lat):.3f} lat_p90_ms={p90(lat):.3f} ok={len(lat)}/{len(v)} stale={st} miss={miss}")
    else:
        print(f"bridge {k} {MODE} lat_median_ms=nan lat_p90_ms=nan ok=0/{len(v)} stale={st} miss={miss}")
try:
    print("# guest:", open(rd + "/serial.log", errors="replace").read().strip().replace("\n", " | ")[-300:])
    print("# hwatch:", open(rd + "/hwatch.err").read().strip().replace("\n", " | ")[-300:])
except OSError:
    pass
subprocess.run(["rm", "-rf", rd])
