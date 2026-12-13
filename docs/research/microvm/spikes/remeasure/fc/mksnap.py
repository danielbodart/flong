# mksnap.py <dir> <cfg.json> : boot a snap-mode guest, wait for its vsock "R", pause, Full snapshot, kill.
import json, os, socket, subprocess, sys, time
d, cfg = sys.argv[1], sys.argv[2]
FC = "/nix/store/4vphlcwl1g888y3i4l5ksfrmbx60gm0v-firecracker-1.15.1/bin/firecracker"
api, vs = f"{d}/api.sock", f"{d}/v.sock"
for p in (api, vs, vs + "_1000"):
    if os.path.exists(p): os.unlink(p)
lst = socket.socket(socket.AF_UNIX); lst.bind(vs + "_1000"); lst.listen(1)
t0 = time.monotonic()
fc = subprocess.Popen([FC, "--api-sock", api, "--config-file", cfg, "--level", "Info"], stdout=open(f"{d}/mksnap.log", "w"), stderr=subprocess.STDOUT)
conn, _ = lst.accept(); assert conn.recv(1) == b"R"
print(f"guest ready after {(time.monotonic()-t0)*1000:.1f} ms")
def req(method, path, body):
    s = socket.socket(socket.AF_UNIX); s.connect(api)
    b = json.dumps(body).encode()
    s.sendall(f"{method} {path} HTTP/1.1\r\nHost: x\r\nContent-Type: application/json\r\nContent-Length: {len(b)}\r\n\r\n".encode() + b)
    r = s.recv(4096).decode(); s.close(); print(method, path, r.split("\r\n")[0]); return r
req("PATCH", "/vm", {"state": "Paused"})
t1 = time.monotonic()
req("PUT", "/snapshot/create", {"snapshot_type": "Full", "snapshot_path": f"{d}/vm.snap", "mem_file_path": f"{d}/vm.mem"})
print(f"snapshot create {(time.monotonic()-t1)*1000:.1f} ms")
fc.kill(); fc.wait(); conn.close()
for p in (api, vs, vs + "_1000"):
    if os.path.exists(p): os.unlink(p)
