# Time from fork+exec of virtiofsd (listening socket on fd 4, connection queued) to its
# GET_FEATURES reply. Usage: python3 -I vfsd-ready.py N virtiofsd-args...
import os, socket, struct, sys, time, statistics
n = int(sys.argv[1]); args = sys.argv[2:]
res = []
for i in range(n):
    l = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    name = b"\0vfsd-ready-%d-%d" % (os.getpid(), i)
    l.bind(name); l.listen(1)
    c = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM); c.connect(name)
    t0 = time.monotonic_ns()
    pid = os.fork()
    if pid == 0:
        os.dup2(l.fileno(), 4)
        devnull = os.open("/dev/null", os.O_RDWR); os.dup2(devnull, 2)
        os.execv(args[0], args + ["--fd=4"])
    l.close()
    c.sendall(struct.pack("<III", 1, 1, 0))
    hdr = c.recv(12); feat = c.recv(8)
    t1 = time.monotonic_ns()
    c.close(); os.waitpid(pid, 0)
    t2 = time.monotonic_ns()
    res.append(((t1 - t0) / 1e6, (t2 - t0) / 1e6))
r = sorted(x[0] for x in res); e = sorted(x[1] for x in res)
print("ready_median_ms=%.2f ready_min_ms=%.2f ready_p90_ms=%.2f gone_median_ms=%.2f" % (statistics.median(r), r[0], r[int(len(r) * 0.9)], statistics.median(e)))
