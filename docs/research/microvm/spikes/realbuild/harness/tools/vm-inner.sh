#!/usr/bin/env bash
# vm-inner.sh: runs in "unshare -Urm" (uid 0 = the user, private mounts).
# Starts the virtiofsd daemons and Cloud Hypervisor. Env from run-in-vm.sh.
set -u
# Guest RAM: a file on a private huge=always tmpfs (round 2: faster than memfd).
mkdir -p "$RD/huge"
mount -t tmpfs -o huge=always,size=$((MEM_MIB + 64))M,mode=0700 none "$RD/huge" || exit 90
truncate -s "${MEM_MIB}M" "$RD/huge/mem"

# virtiofsd in the round 3 secure mode: uid 0 in a user namespace, without
# dac_override/dac_read_search; guest uids squash to the user, the user shows as uid 1000.
# The host-side owner is uid 0 here (the user). It maps to guest uid GUEST_UID.
SEC=(--sandbox=chroot --modcaps=-dac_override:-dac_read_search --inode-file-handles=never
  --translate-uid=squash-guest:0:0:65536 --translate-uid=host:0:${GUEST_UID:-1000}:1
  --translate-gid=squash-guest:0:0:65536 --translate-gid=host:0:${GUEST_GID:-100}:1
  --log-level=error)
PIDS=()
vfsd() { # <tag> <dir> <extra args...>
  local tag=$1 dir=$2; shift 2
  "$VFSD" --socket-path="$RD/$tag.sock" --shared-dir="$dir" "${SEC[@]}" "$@" 2>"$RD/vfsd-$tag.log" &
  PIDS+=($!)
  DEVS+=(--fs tag=$tag,socket="$RD/$tag.sock")
  SOCKS+=("$RD/$tag.sock")
}
DEVS=() SOCKS=()
vfsd nix /nix/store --readonly --cache=always
[ -n "$MISEDIR" ] && vfsd mise "$MISEDIR" --readonly --cache=always
case $MODE in
  synced) vfsd ws "$WS" --cache=always ;;
  *) vfsd ws "$WS" --cache=auto ;;
esac
case $MODE in
  plain|hybrid|hybrid-nm) vfsd cache "$CDIR" --cache=auto ;;
  hybrid-cache|synced) DEVS+=(--disk path="$CACHE_IMAGE",image_type=raw) ;;
esac
for s in "${SOCKS[@]}"; do while [ ! -S "$s" ]; do sleep 0.002; done; done

"$CHV" --kernel "$KERNEL" --initramfs "$RD/initramfs.cpio" \
  --cmdline "console=ttyS0 loglevel=$LOGLEVEL rdinit=/init" \
  --cpus "$CPUS" --memory size=0 --memory-zone id=m0,size=${MEM_MIB}M,file="$RD/huge/mem",shared=on \
  "${DEVS[@]}" --serial file="$RD/serial.fifo" --console file="$RD/out.fifo"
rc=$?
for p in "${PIDS[@]}"; do kill $p 2>/dev/null; done
wait "${PIDS[@]}" 2>/dev/null
for f in "$RD"/vfsd-*.log; do [ -s "$f" ] && { echo "== $f"; cat "$f"; }; done
exit $rc
