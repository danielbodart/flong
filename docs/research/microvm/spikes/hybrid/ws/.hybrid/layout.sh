# Runs as root in the guest from /init.sh, with the live share on /ws.
L=$HY_LAYOUT
s=$EPOCHREALTIME
bindall() { # $1 = local root
  local i=0 d
  for d in ${HY_DIRS//,/ }; do
    mkdir -p "$1/o$i" "/ws/$d" && mount --bind "$1/o$i" "/ws/$d" || echo "@@FAIL bind $d"
    i=$((i+1))
  done
}
case $L in
  vfs) ;;
  tmpfs) for d in ${HY_DIRS//,/ }; do mkdir -p "/ws/$d" && mount -t tmpfs -o mode=755 tmpfs "/ws/$d" || echo "@@FAIL tmpfs $d"; done ;;
  ext4|ext4nj|xfs) mkdir -p /run/scratch && mount -t ${L%nj} -o noatime /dev/vdb /run/scratch || echo "@@FAIL mount vdb"; bindall /run/scratch ;;
  vfs2) mkdir -p /run/out && mount -t virtiofs out /run/out || echo "@@FAIL mount out"; bindall /run/out ;;
  overlay)
    mkdir -p /run/ovl/lower /run/ovl/rw
    mount --move /ws /run/ovl/lower || echo "@@FAIL move"
    mount -t tmpfs -o mode=755 tmpfs /run/ovl/rw
    mkdir -p /run/ovl/rw/upper /run/ovl/rw/work
    mount -t overlay overlay -o lowerdir=/run/ovl/lower,upperdir=/run/ovl/rw/upper,workdir=/run/ovl/rw/work /ws || echo "@@FAIL overlay" ;;
esac
awk -v s=$s -v e=$EPOCHREALTIME 'BEGIN{printf "@@T setup %.4f\n", e-s}'
W=/ws bash /ws/.hybrid/run.sh
