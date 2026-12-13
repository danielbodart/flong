export PATH=/bin HOME=/tmp/home
ENV=$(cat /etc/ws-env)
export NIX_CFLAGS_COMPILE="-isystem $ENV/include" NIX_LDFLAGS="-L$ENV/lib" ZIG_GLOBAL_CACHE_DIR=/ws/zgc
cd /ws/flong
zig build -Dset=launcher -Dself=/x -Dtini=/x -Dbwrap=/x -Dpasta=/x -Dnewuidmap=/x -Dnewgidmap=/x -Dcache=/x -Dseccomp=/x > /tmp/z.log 2>&1 &
zp=$!
sleep ${DBG_WAIT:-25}
echo "after wait: alive=$(kill -0 $zp 2>/dev/null && echo yes || echo no)"
tail -5 /tmp/z.log
for p in $(pgrep -x zig) $(pgrep build); do echo "pid $p $(tr '\0' ' ' </proc/$p/cmdline | cut -c1-80) state=$(awk '/State/{print $2}' /proc/$p/status)"; for t in /proc/$p/task/*; do echo "  wchan=$(cat $t/wchan) sys=$(cut -d' ' -f1-2 $t/syscall 2>/dev/null)"; done | sort | uniq -c; ls -l /proc/$p/fd 2>/dev/null | grep -v -e pipe -e /dev/ | tail -4; done
cat /proc/locks
