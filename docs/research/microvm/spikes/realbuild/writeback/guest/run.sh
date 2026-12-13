# Guest side of the owned-copy spike. Runs from /init.sh with the ctl share on /ws.
# Cmdline vars: WB_MODE overlay|tar|cpioblk|ext4|erofs|copyshare|none  WB_PATH (workspace mount path = host path)
#   WB_AGENT 0|1  WB_TEST lat|build|none  WB_EXCL comma list  WB_AOPTS (agent opts, commas -> spaces)
G=/ws
export PATH=/bin:$G HOME=/tmp/home LANG=C
mkdir -p $HOME
P=$WB_PATH
t() { awk -v s=$1 -v e=$EPOCHREALTIME -v n=$2 'BEGIN{printf "@@T %s %.4f\n", n, e-s}'; }
mkdir -p "$P"
s=$EPOCHREALTIME
case $WB_MODE in
  overlay)
    mkdir -p /run/lower /run/ovl
    mount -t virtiofs lower /run/lower || echo "@@FAIL lower"
    mount -t tmpfs -o mode=755 tmpfs /run/ovl; mkdir -p /run/ovl/upper /run/ovl/work
    mount -t overlay overlay -o lowerdir=/run/lower,upperdir=/run/ovl/upper,workdir=/run/ovl/work "$P" || echo "@@FAIL overlay"
    MARK=/run/ovl PFX=/run/ovl/upper ;;
  erofs)
    mkdir -p /run/lower /run/ovl
    mount -t erofs -o ro /dev/vdb /run/lower || echo "@@FAIL erofs"
    mount -t tmpfs -o mode=755 tmpfs /run/ovl; mkdir -p /run/ovl/upper /run/ovl/work
    mount -t overlay overlay -o lowerdir=/run/lower,upperdir=/run/ovl/upper,workdir=/run/ovl/work "$P" || echo "@@FAIL overlay"
    MARK=/run/ovl PFX=/run/ovl/upper ;;
  ext4)
    mount -t ext4 -o noatime /dev/vdb "$P" || echo "@@FAIL ext4"
    MARK=$P PFX=$P ;;
  tar)
    mount -t tmpfs -o mode=755 tmpfs "$P"
    vsrecv 5000 /run/tar.ready | tar -x -C "$P" || echo "@@FAIL tar"
    MARK=$P PFX=$P ;;
  cpioblk)
    mount -t tmpfs -o mode=755 tmpfs "$P"
    (cd "$P" && cpio -idm --quiet < /dev/vdb) || echo "@@FAIL cpio"
    MARK=$P PFX=$P ;;
  copyshare)
    mkdir -p /run/lower
    mount -t virtiofs lower /run/lower || echo "@@FAIL lower"
    mount -t tmpfs -o mode=755 tmpfs "$P"
    (cd /run/lower && cpio -pdm --quiet "$P" < /run/lower/.wblist 2>/dev/null || cp -a /run/lower/. "$P/") || echo "@@FAIL copy"
    MARK=$P PFX=$P ;;
esac
t $s setup_$WB_MODE
[ -n "$WB_SHOWFILES" ] && echo "@@FILES $(find "$P" -type f | wc -l)"
AP=
if [ "${WB_AGENT:-0}" = 1 ]; then
  X=; for e in ${WB_EXCL//,/ }; do X="$X -x $e"; done
  wbagent ${WB_AOPTS//,/ } $X "$MARK" "$PFX" "$P" 2 7002 > /run/agent.out 2>/run/agent.err &
  AP=$!
  for i in $(seq 1 500); do grep -q READY /run/agent.out 2>/dev/null && break; sleep 0.002; done
  grep -q READY /run/agent.out || { echo "@@FAIL agent"; cat /run/agent.err; }
fi
case $WB_TEST in
  lat) python3 $G/gdrv.py "$P" 7003 ;;
  build) cd "$P"; s=$EPOCHREALTIME; bash $G/build.sh > /run/build.log 2>&1; rc=$?; t $s build; [ $rc = 0 ] || { echo "@@FAIL build rc=$rc"; tail -20 /run/build.log; } ;;
  none) ;;
esac
if [ -n "$AP" ]; then
  s=$EPOCHREALTIME; kill -USR1 $AP; wait $AP; t $s agent_exit
  sed 's/^/@@A /' /run/agent.out; sed 's/^/@@AE /' /run/agent.err | tail -20
fi
[ "$WB_TEST" = lat ] && python3 $G/gdrv.py "$P" 7004 manifest
exit 0
