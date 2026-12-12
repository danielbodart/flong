#!/usr/bin/env bash
# Firecracker spike benchmark. No sudo. Needs rw /dev/kvm.
# Scenarios (entrypoint /bin/true from a coreutils Nix closure on erofs, fresh tmpfs overlay per run):
#   fc-cold-true                    firecracker --no-api --config-file, cold kernel boot, virtio-blk erofs root
#   fc-cold-pmem-true               same, root on virtio-pmem (DAX) instead of virtio-blk
#   fc-snapshot-restore-true        restore a Full snapshot taken just before the entrypoint; the entrypoint path is
#                                   sent over vsock after restore and the exit status comes back; timed to VMM exit
#   fc-snapshot-restore-true-status same runs as above, timed only until the guest exit status reaches the host
#                                   (VMM teardown excluded; measured inside the launcher from its own start)
# Usage: bench.sh [runs]   (default 20, plus 2 warm-up runs per scenario)
set -u
RUNS=${1:-20}; WARM=2
FC=/nix/store/4vphlcwl1g888y3i4l5ksfrmbx60gm0v-firecracker-1.15.1/bin/firecracker
KERNEL=/nix/store/67f93ihsyg43awhpx0ppc932x76yk0la-fc-tiny-vmlinux-6.12.120/vmlinux
KERNEL_PMEM=/nix/store/c7qn4chw7vrjiy9zl3xb7wczpm2znzi7-fc-tiny-vmlinux-6.12.120/vmlinux
ROOTFS=/nix/store/5kk573g9wpr65sr7n1spypapmi4v4bjz-fc-rootfs/rootfs.erofs
LAUNCHER=/nix/store/1qycq4haz1zhn2ziijanqlin6zxdnc5v-fcrestore-x86_64-unknown-linux-musl/bin/fcrestore
PY=/nix/store/9qkpw9669q6w9nl6bmh2k35nq76i52nf-python3-3.13.18/bin/python3
MKSNAP=/tmp/claude-1000/s/399488573919/scratchpad/microvm/firecracker/mksnap.py
B=/tmp/claude-1000/s/399488573919/scratchpad/microvm/firecracker/benchrun
ARGS="reboot=k panic=-1 ro init=/init quiet 8250.nr_uarts=0 noxsaves FLOV=1"
# noxsaves: Firecracker 1.15.1 does not save IA32_XSS; with a CET-capable host (KVM 6.18) the guest
# enables the CET_U xstate and crashes in XRSTORS after restore. noxsaves keeps supervisor xstate off.

rm -rf "$B"; mkdir -p "$B/snap"
cat > "$B/cold.json" <<EOF
{ "boot-source": { "kernel_image_path": "$KERNEL", "boot_args": "$ARGS root=/dev/vda rootfstype=erofs" },
  "drives": [{ "drive_id": "rootfs", "path_on_host": "$ROOTFS", "is_root_device": false, "is_read_only": true }],
  "machine-config": { "vcpu_count": 1, "mem_size_mib": 128 } }
EOF
cat > "$B/pmem.json" <<EOF
{ "boot-source": { "kernel_image_path": "$KERNEL_PMEM", "boot_args": "$ARGS root=/dev/pmem0 rootfstype=erofs rootflags=dax" },
  "drives": [], "pmem": [{ "id": "pmem0", "path_on_host": "$ROOTFS", "root_device": false, "read_only": true }],
  "machine-config": { "vcpu_count": 1, "mem_size_mib": 128 } }
EOF
cat > "$B/snap/cfg.json" <<EOF
{ "boot-source": { "kernel_image_path": "$KERNEL", "boot_args": "$ARGS root=/dev/vda rootfstype=erofs FLMODE=snapc" },
  "drives": [{ "drive_id": "rootfs", "path_on_host": "$ROOTFS", "is_root_device": false, "is_read_only": true }],
  "machine-config": { "vcpu_count": 1, "mem_size_mib": 128 },
  "vsock": { "guest_cid": 3, "uds_path": "$B/snap/v.sock" } }
EOF
# Snapshot creation is setup, not timed.
"$PY" -I "$MKSNAP" "$B/snap" "$B/snap/cfg.json" >"$B/mksnap.out" 2>&1 || { echo "snapshot creation failed, see $B/mksnap.out" >&2; exit 1; }

stats() { # name, then values in ms
  local name=$1; shift
  printf '%s\n' "$@" | sort -g | awk -v name="$name" '{a[NR]=$1} END {
    n=NR; med=(n%2)?a[(n+1)/2]:(a[n/2]+a[n/2+1])/2; i=int(0.9*n+0.999); if(i<1)i=1;
    printf "%s median_ms=%.1f p90_ms=%.1f runs=%d\n", name, med, a[i], n }'
}

cold() { # name cfg
  local t=() i s e rc
  for ((i = 0; i < WARM + RUNS; i++)); do
    s=$(date +%s%N); "$FC" --no-api --config-file "$2" >/dev/null 2>&1 </dev/null; rc=$?; e=$(date +%s%N)
    [ $rc -eq 0 ] || echo "$1: run $i exit $rc" >&2
    ((i >= WARM)) && t+=("$(awk -v a=$s -v b=$e 'BEGIN{printf "%.3f", (b-a)/1e6}')")
  done
  stats "$1" "${t[@]}"
}

restore() {
  local t=() u=() i s e rc st
  for ((i = 0; i < WARM + RUNS; i++)); do
    s=$(date +%s%N); st=$(FCCMD=/bin/true FCTIME=1 "$LAUNCHER" "$FC" "$B/snap" 2>&1 >/dev/null); rc=$?; e=$(date +%s%N)
    [ $rc -eq 0 ] || echo "restore: run $i exit $rc ($st)" >&2
    if ((i >= WARM)); then
      t+=("$(awk -v a=$s -v b=$e 'BEGIN{printf "%.3f", (b-a)/1e6}')")
      u+=("$(echo "$st" | sed -n 's/.*status=\([0-9.]*\).*/\1/p')")
    fi
  done
  stats fc-snapshot-restore-true "${t[@]}"
  stats fc-snapshot-restore-true-status "${u[@]}"
}

cold fc-cold-true "$B/cold.json"
cold fc-cold-pmem-true "$B/pmem.json"
restore
