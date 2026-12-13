export PATH=/bin HOME=/tmp/home
ENV=$(cat /etc/ws-env)
export NIX_CFLAGS_COMPILE="-isystem $ENV/include" NIX_LDFLAGS="-L$ENV/lib" ZIG_GLOBAL_CACHE_DIR=/ws/zgc
cd /ws/flong
zig build -Dset=launcher -Dself=/x -Dtini=/x -Dbwrap=/x -Dpasta=/x -Dnewuidmap=/x -Dnewgidmap=/x -Dcache=/x -Dseccomp=/x > /tmp/z.log 2>&1 &
sleep 40
cd /proc
for p in [0-9]*; do
  [ "$p" -gt 50 ] || continue
  read -r comm < $p/comm
  case $comm in bash|sleep|cat) continue;; esac
  for t in $p/task/*; do read -r w < $t/wchan; read -r s < $t/stat; echo "$p ${comm} $(echo $s | awk '{print $3}') $w"; done
done | sort | uniq -c | head -40
