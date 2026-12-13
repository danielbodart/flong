"""gdrv.py <root> <port> [manifest]: guest test driver for the owned-copy spike.

Default mode: listen on vsock <port>, run one edit per command line from the host,
reply "DONE <n>". Mode "manifest": send one line per path of <root>
(path, type, mode, size, sha256 or link target), skipping WB_EXCL, then close.
"""
import base64, hashlib, mmap, os, socket, stat, sys

root, port = sys.argv[1], int(sys.argv[2])
excl = [e.strip("/") for e in os.environ.get("WB_EXCL", "").split(",") if e]

def bigdata(n, seed):
    blk = hashlib.sha256(seed.encode()).digest() * 32768  # 1 MiB
    return blk, n // len(blk)

ls = socket.socket(socket.AF_VSOCK, socket.SOCK_STREAM)
ls.bind((socket.VMADDR_CID_ANY, port)); ls.listen(1)
c, _ = ls.accept()

if len(sys.argv) > 3 and sys.argv[3] == "manifest":
    out = []
    for dp, dns, fns in os.walk(root):
        rd = os.path.relpath(dp, root); rd = "" if rd == "." else rd
        keep = []
        for d in sorted(dns):
            r = f"{rd}/{d}" if rd else d
            if any(r == e or r.startswith(e + "/") for e in excl): continue
            st = os.lstat(os.path.join(dp, d))
            if stat.S_ISLNK(st.st_mode):
                out.append(f"{r}\tl\t0\t0\t{os.readlink(os.path.join(dp, d))}")
            else:
                out.append(f"{r}\td\t{st.st_mode & 0o7777:o}\t0\t-"); keep.append(d)
        dns[:] = keep
        for f in sorted(fns):
            r = f"{rd}/{f}" if rd else f
            if any(r == e or r.startswith(e + "/") for e in excl): continue
            full = os.path.join(dp, f); st = os.lstat(full)
            if stat.S_ISLNK(st.st_mode):
                out.append(f"{r}\tl\t0\t0\t{os.readlink(full)}")
            elif stat.S_ISREG(st.st_mode):
                h = hashlib.sha256()
                with open(full, "rb") as fh:
                    for b in iter(lambda: fh.read(1 << 20), b""): h.update(b)
                out.append(f"{r}\tf\t{st.st_mode & 0o7777:o}\t{st.st_size}\t{h.hexdigest()}")
    c.sendall(("\n".join(out) + "\nEND\n").encode())
    c.close(); sys.exit(0)

f = c.makefile("rb")
n = 0
for line in f:
    a = line.decode().rstrip("\n").split(" ")
    k = a[0]; p = lambda r: os.path.join(root, r)
    if k == "QUIT":
        break
    elif k == "W":
        with open(p(a[1]), "wb") as fh: fh.write(base64.b64decode(a[2]))
    elif k == "A":
        with open(p(a[1]) + ".tmp~", "wb") as fh: fh.write(base64.b64decode(a[2]))
        os.rename(p(a[1]) + ".tmp~", p(a[1]))
    elif k == "D":
        os.unlink(p(a[1]))
    elif k == "X":
        os.chmod(p(a[1]), int(a[2], 8))
    elif k == "S":
        os.symlink(a[2], p(a[1]))
    elif k == "R":
        os.rename(p(a[1]), p(a[2]))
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
    elif k == "RD":
        os.rename(p(a[1]), p(a[2]))
    elif k == "MM":  # linker style: size the file, map it, close the fd, then write through the map
        data = base64.b64decode(a[2])
        fd = os.open(p(a[1]), os.O_RDWR | os.O_CREAT | os.O_TRUNC, 0o644)
        os.ftruncate(fd, len(data))
        m = mmap.mmap(fd, len(data))
        os.close(fd)
        m[:] = data; m.flush(); m.close()
    n += 1
    c.sendall(f"DONE {n}\n".encode())
c.close()
