"""zwatch-bench.py: end-to-end "host edit -> guest `zig build --watch` rebuilt the binary".

Guest layout: hybrid (a): live share (virtiofsd cache=auto, no --writeback), with
guest tmpfs on hello/.zig-cache and hello/zig-out. gbridge + hwatch forward host
edits. gwatch watches hello/zig-out/bin (guest-local) and reports the install.
Host reference: the same project and `zig build --watch` on the host, polled.
Prints:
  zigwatch <where> lat_median_ms=<n> lat_p90_ms=<n> ok=<n>/<N>
Env: N=10 BRIDGE=1 HOST=1
"""
import os, socket, subprocess, sys, time, statistics, select, shutil

HB = "/tmp/claude-1000/s/399488573919/scratchpad/microvm/hybrid"
R2 = "/tmp/claude-1000/s/399488573919/scratchpad/microvm/workspace"
BWS = HB + "/bws"
ZIG = "/nix/store/sjn5r6yvsf5s7w6c7viv043i131ynfg9-zig-0.15.2/bin/zig"
CHV = "/nix/store/x8y21drd4pwn2sy3v4pg06rn1hjd5zxn-cloud-hypervisor-53.1/bin/cloud-hypervisor"
VFSD = "/nix/store/id6aapqvdg7x73qja8vjnwp5ssiwg5m7-virtiofsd-1.13.3/bin/virtiofsd"
ENVB = "/nix/store/i44fa3973szclz8zzqsqb56c1xkljj86-ws-guest-env/bin"
N = int(os.environ.get("N", "10"))
BRIDGE = os.environ.get("BRIDGE", "1") == "1"
TMO = 15.0 if BRIDGE else 4.0
MAIN = 'const std = @import("std");\npub fn main() void {\n    std.debug.print("hello %d\\n", .{});\n}\n'

def p90(v):
    v = sorted(v)
    return v[min(len(v) - 1, int(round(0.9 * (len(v) - 1))))]

def report(where, lat):
    ok = [x for x in lat if x is not None]
    if ok:
        print(f"zigwatch {where} lat_median_ms={statistics.median(ok):.1f} lat_p90_ms={p90(ok):.1f} ok={len(ok)}/{len(lat)}")
    else:
        print(f"zigwatch {where} lat_median_ms=nan lat_p90_ms=nan ok=0/{len(lat)}")

rd = f"{HB}/run/zw.{os.getpid()}"
os.makedirs(rd, exist_ok=True)

# ---------- host reference ----------
if os.environ.get("HOST", "1") == "1":
    hp = rd + "/hello"
    shutil.copytree(BWS + "/hello", hp, ignore=shutil.ignore_patterns(".zig-cache", "zig-out"))
    env = dict(os.environ, ZIG_GLOBAL_CACHE_DIR=rd + "/zgc")
    subprocess.run([ZIG, "build"], cwd=hp, env=env, check=True)
    w = subprocess.Popen([ZIG, "build", "--watch"], cwd=hp, env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    time.sleep(2)
    exe = hp + "/zig-out/bin/hello"
    lat = []
    for i in range(1, N + 1):
        m0 = os.stat(exe).st_mtime_ns
        t0 = time.monotonic()
        with open(hp + "/src/main.zig", "w") as f:
            f.write(MAIN % (1000 + i))
        r = None
        while time.monotonic() - t0 < TMO:
            try:
                if os.stat(exe).st_mtime_ns != m0:
                    r = (time.monotonic() - t0) * 1e3
                    break
            except FileNotFoundError:
                pass
            time.sleep(0.001)
        lat.append(r)
        time.sleep(0.5)
    w.kill()
    report("host", lat)

# ---------- guest ----------
with open(BWS + "/hello/src/main.zig", "w") as f:
    f.write(MAIN % 0)
with open(BWS + "/.bridge/zw.sh", "w") as f:
    f.write(f"""export PATH={ENVB} HOME=/tmp/home ZIG_GLOBAL_CACHE_DIR=/tmp/zgc
cd /ws/hello || exit 1
for d in .zig-cache zig-out; do mkdir -p $d && mount -t tmpfs tmpfs $d; done
/ws/.bridge/gbridge /ws 7000 2>/tmp/gb.err &
zig build > /tmp/zb.log 2>&1 || {{ cat /tmp/zb.log; exit 1; }}
zig build --watch > /tmp/zw.log 2>&1 &
sleep 1
/ws/.bridge/gwatch /ws/hello/zig-out/bin 7001
kill %1 %2; sleep 0.2; tail -5 /tmp/zw.log; cat /tmp/gb.err
""")
vs = rd + "/vsock.sock"
ls = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
ls.bind(vs + "_7001")
ls.listen(1)
vfsd = subprocess.Popen([VFSD, f"--socket-path={rd}/vfs.sock", f"--shared-dir={BWS}", "--cache=auto", "--sandbox=namespace", "--log-level=error"])
while not os.path.exists(rd + "/vfs.sock"):
    time.sleep(0.01)
chv = subprocess.Popen([CHV, "--kernel", HB + "/out/vmlinux",
    "--cmdline", "console=ttyS0 quiet root=/dev/vda rootfstype=erofs ro init=/init WS_FS=virtiofs WS_OPTS= WS_RUN=.bridge/zw.sh",
    "--disk", f"path={R2}/guest/root.erofs,readonly=on,image_type=raw", "--cpus", "boot=4",
    "--memory", "size=4096M,shared=on", "--fs", f"tag=ws,socket={rd}/vfs.sock", "--vsock", f"cid=3,socket={vs}",
    "--serial", f"file={rd}/serial.log", "--console", "off"], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
hw = None
if BRIDGE:
    hw = subprocess.Popen([HB + "/bridge/hwatch", BWS, vs, "7000", ".zig-cache", "zig-out"], stdout=subprocess.PIPE, stderr=open(rd + "/hwatch.err", "w"))
ls.settimeout(180)
c, _ = ls.accept()
c.setblocking(False)
buf = b""
def get_line(deadline):
    global buf
    while True:
        if b"\n" in buf:
            l, buf = buf.split(b"\n", 1)
            return time.monotonic(), l.decode(errors="replace")
        left = deadline - time.monotonic()
        if left <= 0:
            return None, None
        r, _, _ = select.select([c], [], [], left)
        if r:
            d = c.recv(65536)
            if not d:
                return None, None
            buf += d
get_line(time.monotonic() + 10)  # HELLO
if hw:
    assert hw.stdout.readline().strip() == b"READY"
time.sleep(1.5)
while get_line(time.monotonic() + 0.2)[0]:
    pass
lat = []
for i in range(1, N + 1):
    t0 = time.monotonic()
    with open(BWS + "/hello/src/main.zig", "w") as f:
        f.write(MAIN % i)
    r = None
    while True:
        t, l = get_line(t0 + TMO)
        if t is None:
            break
        if l.startswith("E ") and l.split(" ")[2] == "hello":
            r = (t - t0) * 1e3
            break
    lat.append(r)
    time.sleep(0.5)
    while get_line(time.monotonic() + 0.05)[0]:
        pass
c.send(b"QUIT\n")
try:
    chv.wait(20)
except subprocess.TimeoutExpired:
    chv.kill()
if hw:
    hw.kill()
vfsd.wait(5)
report("guest-bridge" if BRIDGE else "guest-nobridge", lat)
print("# guest:", open(rd + "/serial.log", errors="replace").read().strip().replace("\n", " | ")[-400:])
subprocess.run(["rm", "-rf", rd])
