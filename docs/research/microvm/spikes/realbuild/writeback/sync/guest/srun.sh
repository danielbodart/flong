# Guest side of the synced-copy spike (round 4). Runs from /init.sh with the ctl share on /ws.
# Cmdline vars: WB_MODE WB_PATH (workspace path = host path) WB_AGENT WB_EXCL WB_LOCAL WB_AOPTS WB_TESTS
G=/ws
export PATH=/bin:$G HOME=/tmp/home LANG=C
export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=safe.directory GIT_CONFIG_VALUE_0='*'
mkdir -p $HOME
P=$WB_PATH
t() { awk -v s=$1 -v e=$EPOCHREALTIME -v n=$2 'BEGIN{printf "@@T %s_ms %.2f\n", n, (e-s)*1000}'; }
mkdir -p "$P"
X=
s=$EPOCHREALTIME
case $WB_MODE in
  overlay|erofs)
    mkdir -p /run/lower /run/ovl
    if [ $WB_MODE = overlay ]; then mount -t virtiofs lower /run/lower || echo "@@FAIL lower"
    else mount -t erofs -o ro /dev/vdb /run/lower || echo "@@FAIL erofs"; fi
    mount -t tmpfs -o mode=755 tmpfs /run/ovl; mkdir -p /run/ovl/upper /run/ovl/work
    mount -t overlay overlay -o lowerdir=/run/lower,upperdir=/run/ovl/upper,workdir=/run/ovl/work "$P" || echo "@@FAIL overlay"
    MARK=/run/ovl PFX=/run/ovl/upper VIEW=$P TMP=$P/.flong-sync.tmp X="-x .flong-sync.tmp" ;;
  ext4)
    mkdir -p /run/e; mount -t ext4 -o noatime /dev/vdb /run/e || echo "@@FAIL ext4"
    mount --bind /run/e "$P"
    MARK=/run/e PFX=/run/e VIEW=/run/e TMP=/run/e/.flong-sync.tmp X="-x .flong-sync.tmp -x lost+found" ;;
  sharecp)
    mkdir -p /run/lower /run/c; mount -t virtiofs lower /run/lower || echo "@@FAIL lower"
    mount -t tmpfs -o mode=755 tmpfs /run/c; mkdir -p /run/c/ws /run/c/.tmp
    cp -a /run/lower/. /run/c/ws/ || echo "@@FAIL sharecp"
    umount /run/lower
    mount --bind /run/c/ws "$P"
    MARK=/run/c PFX=/run/c/ws VIEW=/run/c/ws TMP=/run/c/.tmp ;;
  tar|tarblk)
    mkdir -p /run/c; mount -t tmpfs -o mode=755 tmpfs /run/c; mkdir -p /run/c/ws /run/c/.tmp
    if [ $WB_MODE = tar ]; then vsrecv 5000 | tar -x -C /run/c/ws || echo "@@FAIL tar"
    else tar -x -C /run/c/ws -f /dev/vdb || echo "@@FAIL tarblk"; fi
    mount --bind /run/c/ws "$P"
    MARK=/run/c PFX=/run/c/ws VIEW=/run/c/ws TMP=/run/c/.tmp ;;
  initrd)
    B=/hostws/$(basename "$P"); mkdir -p /hostws/.tmp
    mount --bind "$B" "$P" || echo "@@FAIL initrd bind"
    MARK=/hostws PFX=$B VIEW=$B TMP=/hostws/.tmp ;;
  none) ;;
esac
t $s setup_$WB_MODE
for d in ${WB_LOCAL//,/ }; do mkdir -p "$P/$d"; mount -t tmpfs tmpfs "$P/$d"; done
AP=
if [ "${WB_AGENT:-0}" = 1 ] && [ $WB_MODE != none ]; then
  for e in ${WB_EXCL//,/ }; do X="$X -x $e"; done
  syncagent ${WB_AOPTS//,/ } $X -t "$TMP" "$MARK" "$PFX" "$VIEW" 2 7002 > /run/agent.out 2>/run/agent.err &
  AP=$!
  for i in $(seq 1 1000); do grep -q READY /run/agent.out 2>/dev/null && break; sleep 0.002; done
  grep -q READY /run/agent.out || { echo "@@FAIL agent"; cat /run/agent.err; }
  t $s setup_plus_agent
fi
R=$P; [ $WB_MODE = none ] && R=/tmp
WB_EXCL=$WB_EXCL python3 $G/gdrv2.py "$R" 7003 >/dev/null
if [ -n "$AP" ]; then
  s=$EPOCHREALTIME; kill -USR1 $AP; wait $AP; t $s agent_exit
  sed 's/^/@@A /' /run/agent.out; sed "s/^/@@AE /" /run/agent.err | grep -v " recv " | tail -500
fi
[ $WB_MODE != none ] && [ "${WB_CMP:-1}" = 1 ] && WB_EXCL=$WB_EXCL python3 $G/gdrv2.py "$R" 7004 >/dev/null
exit 0
