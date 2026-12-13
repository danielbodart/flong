#!/usr/bin/env bash
# Remeasure of the round 1 microVM options with TWO numbers per scenario:
#   status = from the spawn of the VMM (or of virtiofsd, if any) until the host knows the exit status
#            of the guest entrypoint;
#   exit   = from the same start until the VMM process has exited (waitpid).
# For flong and the host floor, status = exit (the exit status is the process exit status).
# Each scenario: 2 warm-up runs, then RUNS (20) timed runs. One output line per scenario:
#   <scenario> status_median_ms=<n> status_p90_ms=<n> exit_median_ms=<n> exit_p90_ms=<n> runs=20
# A run fails when no status arrives, the guest status is not 0, or the VMM exit code is not the expected one.
# Timer: tools/vmt (static C, CLOCK_MONOTONIC, fork/execv, pidfd + poll). Source: tools/vmt.c.
# Status signals (see NOTES.md):
#   serial marker  guest init writes "@FLRC=<n>" to ttyS0; vmt reads the VMM stdout (CHV, QEMU, Unikraft).
#   vsock          guest init connects to the host, reads the command, sends one status byte (Firecracker
#                  cold and restore; *-vsock variants of CHV and QEMU).
# Needs: rw /dev/kvm and /dev/vhost-vsock, unprivileged user namespaces. No sudo.
# Env: RUNS (default 20), WARMUP (default 2), ONLY=<regex> to select scenarios.
set -u
R=/tmp/claude-1000/s/399488573919/scratchpad/microvm/remeasure
VMT=$R/tools/vmt
RUNS=${RUNS:-20}
WARMUP=${WARMUP:-2}
ONLY=${ONLY:-}

# --- Round 1 artifacts (unchanged) -------------------------------------------
CHVK=/tmp/claude-1000/s/399488573919/scratchpad/microvm/chv-qemu/out/vmlinux   # trimmed 6.18.66, PVH
INITRD=$R/chvq/initramfs.cpio        # round 1 rootfs (static busybox) + chvq/init (adds FLONG_SIG)
WS=$R/chvq/ws                        # shared host workspace for virtiofs
CHV=/nix/store/x8y21drd4pwn2sy3v4pg06rn1hjd5zxn-cloud-hypervisor-53.1/bin/cloud-hypervisor
VFS=/nix/store/id6aapqvdg7x73qja8vjnwp5ssiwg5m7-virtiofsd-1.13.3/bin/virtiofsd
QTINY=/nix/store/3npcp2zh8p4kkmc58mz9y81a3pp622cz-qemu-tiny-10.2.4/bin/qemu-system-x86_64
QSHARE=/nix/store/4y4zn1kls8bn0s3ivjc3nphjrlrvf8rf-qemu-host-cpu-only-10.2.4/share/qemu
QBOOT=$QSHARE/qboot.rom
FC=/nix/store/4vphlcwl1g888y3i4l5ksfrmbx60gm0v-firecracker-1.15.1/bin/firecracker
FCK=/nix/store/67f93ihsyg43awhpx0ppc932x76yk0la-fc-tiny-vmlinux-6.12.120/vmlinux
FCK_PMEM=/nix/store/c7qn4chw7vrjiy9zl3xb7wczpm2znzi7-fc-tiny-vmlinux-6.12.120/vmlinux
FCROOT=/nix/store/b126yz09578ax9s56198jjjd0mx13xs3-fc-rootfs/rootfs.erofs   # fc/rootfs.nix: round 1 closure + fc/init (adds FLMODE=coldv)
PY=/nix/store/9qkpw9669q6w9nl6bmh2k35nq76i52nf-python3-3.13.18/bin/python3
MKSNAP=$R/fc/mksnap.py               # copy of firecracker/mksnap.py
UKK=$R/uk/elfloader-fc.kernel        # round 1 elfloader build + uk/flrc-marker.diff
UKCPIO=$R/uk/rootfs.cpio             # copy of unikraft/artifacts/rootfs.cpio
FLONG=/nix/store/nfdpws643rska864df82rg5x5814p95v-flong-launcher-0-unstable-2026-11-30/bin/flong

INNER=${1:-}
RUN=$R/run/bench.$$
[ "$INNER" = --inner-huge ] && RUN=$R/run/bench-huge.$$
mkdir -p "$RUN" "$WS"
[ -e "$WS/hello.txt" ] || echo hello > "$WS/hello.txt"
trap 'rm -rf "$RUN"' EXIT

# bench <scenario> <expected vmm rc> <vmt args...>
bench() {
  local name=$1 okrc=$2; shift 2
  if [ -n "$ONLY" ] && ! [[ $name =~ $ONLY ]]; then return; fi
  local i out st ex grc vrc s=() e=() fails=0
  for ((i = 0; i < WARMUP + RUNS; i++)); do
    out=$("$VMT" "$@") || { fails=$((fails + 1)); continue; }
    read -r st ex grc vrc <<<"$out"
    if [ "$st" = -1 ] || [ "$grc" != 0 ] || [ "$vrc" != "$okrc" ]; then
      fails=$((fails + 1)); [ -n "${BENCH_DEBUG:-}" ] && echo "$name: run $i: $out" >&2; continue
    fi
    ((i >= WARMUP)) && { s+=("$st"); e+=("$ex"); }
  done
  if [ ${#s[@]} -eq 0 ]; then echo "$name status_median_ms=NA status_p90_ms=NA exit_median_ms=NA exit_p90_ms=NA runs=0 FAILED"; return; fi
  local sm ep
  sm=$(printf '%s\n' "${s[@]}" | sort -n | awk '{v[NR]=$1} END{m=(NR%2)?v[(NR+1)/2]:(v[NR/2]+v[NR/2+1])/2; p=v[int(0.9*NR+0.999999)]; printf "status_median_ms=%.1f status_p90_ms=%.1f", m/1000, p/1000}')
  ep=$(printf '%s\n' "${e[@]}" | sort -n | awk '{v[NR]=$1} END{m=(NR%2)?v[(NR+1)/2]:(v[NR/2]+v[NR/2+1])/2; p=v[int(0.9*NR+0.999999)]; printf "exit_median_ms=%.1f exit_p90_ms=%.1f runs=%d", m/1000, p/1000, NR}')
  echo "$name $sm $ep$([ $fails -gt 0 ] && echo " failures=$fails")"
}

VFSARGS=(--vfs "$VFS" --socket-path="$RUN/vfs.sock" --shared-dir="$WS" --sandbox=namespace --cache=auto --log-level=error ---)
# Round 1 CHV base: PVH vmlinux, 1 vCPU, 256 MiB, ACPI poweroff, no console device.
# Change for the status signal: --serial tty (round 1: off), so the guest has a ttyS0 for the marker.
CHVSER=(--kernel "$CHVK" --initramfs "$INITRD" --serial tty --console off)
CHVVS=(--kernel "$CHVK" --initramfs "$INITRD" --serial off --console off)
# Round 1 QEMU base: tiny build, qboot, no option ROMs, no ACPI, PVH, exit by reboot (-no-reboot).
# Change for the status signal: isa-serial on + -serial stdio (round 1: isa-serial=off).
QM=(-L "$QSHARE" -enable-kvm -cpu host -m 256M -smp 1 -nodefaults -no-user-config -display none -no-reboot -initrd "$INITRD")
QMSER=microvm,acpi=off,x-option-roms=off,pit=off,pic=off,rtc=off
QMVS=microvm,acpi=off,x-option-roms=off,pit=off,pic=off,rtc=off,isa-serial=off
QAPP="quiet FLONG_EXIT=reboot reboot=t"
QCID=4711   # vhost-vsock guest CID; must be unique on the host while the bench runs
VPORT=52001

if [ "$INNER" = --inner-huge ]; then
  # Inside "unshare -Urm": guest RAM is a fresh file on a private tmpfs mounted with huge=always.
  HM=$RUN/hugemnt; mkdir -p "$HM"
  mount -t tmpfs -o huge=always,size=2G none "$HM" || { echo "huge tmpfs mount failed" >&2; exit 1; }
  bench chv-true-virtiofs-hugetmpfs-nocoresched 0 --marker --vfs-sock "$RUN/vfs.sock" "${VFSARGS[@]}" --memfile "$HM/mem" 256 -- \
    "$CHV" "${CHVSER[@]}" --cpus boot=1,core_scheduling=off \
    --memory size=0 --memory-zone id=m0,size=256M,file="$HM/mem",shared=on --fs tag=ws,socket="$RUN/vfs.sock" \
    --cmdline "quiet FLONG_FS=virtiofs FLONG_SIG=serial"
  bench chv-true-virtiofs-hugetmpfs-nocoresched-vsock 0 --uds-listen "$RUN/v.sock_$VPORT" --vfs-sock "$RUN/vfs.sock" "${VFSARGS[@]}" --memfile "$HM/mem" 256 -- \
    "$CHV" "${CHVVS[@]}" --cpus boot=1,core_scheduling=off \
    --memory size=0 --memory-zone id=m0,size=256M,file="$HM/mem",shared=on --fs tag=ws,socket="$RUN/vfs.sock" \
    --vsock cid=3,socket="$RUN/v.sock" --cmdline "quiet FLONG_FS=virtiofs FLONG_SIG=vsock"
  bench qemu-microvm-true-virtiofs-hugetmpfs 0 --marker --vfs-sock "$RUN/vfs.sock" "${VFSARGS[@]}" --memfile "$HM/mem" 256 -- \
    "$QTINY" -M $QMSER,memory-backend=mem -bios "$QBOOT" "${QM[@]}" -serial stdio \
    -object memory-backend-file,id=mem,size=256M,mem-path="$HM/mem",share=on,align=2M \
    -chardev socket,id=vfs,path="$RUN/vfs.sock" -device vhost-user-fs-device,chardev=vfs,tag=ws \
    -kernel "$CHVK" -append "$QAPP FLONG_FS=virtiofs FLONG_SIG=serial"
  bench qemu-microvm-true-virtiofs-hugetmpfs-vsock 0 --vsock-listen $VPORT --vfs-sock "$RUN/vfs.sock" "${VFSARGS[@]}" --memfile "$HM/mem" 256 -- \
    "$QTINY" -M $QMVS,memory-backend=mem -bios "$QBOOT" "${QM[@]}" -device vhost-vsock-device,guest-cid=$QCID \
    -object memory-backend-file,id=mem,size=256M,mem-path="$HM/mem",share=on,align=2M \
    -chardev socket,id=vfs,path="$RUN/vfs.sock" -device vhost-user-fs-device,chardev=vfs,tag=ws \
    -kernel "$CHVK" -append "$QAPP FLONG_FS=virtiofs FLONG_SIG=vsock"
  umount "$HM"
  exit 0
fi

# --- flong today (status = exit) ---------------------------------------------
# Same configs as the round 1 baseline (baseline/plain.json, baseline/net.json), run from an empty dir.
(cd "$R/flong/ws" &&
  bench flong-true-nonet 0 --no-status -- "$FLONG" launch "$R/flong/plain.json" &&
  bench flong-true-net 0 --no-status -- "$FLONG" launch "$R/flong/net.json" &&
  bench host-fork-exec-true 0 --no-status -- /run/current-system/sw/bin/true)

# --- Cloud Hypervisor 53.1 ---------------------------------------------------
bench chv-true 0 --marker -- "$CHV" "${CHVSER[@]}" --cpus boot=1 --memory size=256M --cmdline "quiet FLONG_SIG=serial"
bench chv-true-nocoresched 0 --marker -- "$CHV" "${CHVSER[@]}" --cpus boot=1,core_scheduling=off --memory size=256M \
  --cmdline "quiet FLONG_SIG=serial"
bench chv-true-vsock 0 --uds-listen "$RUN/v.sock_$VPORT" -- "$CHV" "${CHVVS[@]}" --cpus boot=1 --memory size=256M \
  --vsock cid=3,socket="$RUN/v.sock" --cmdline "quiet FLONG_SIG=vsock"
bench chv-true-virtiofs 0 --marker --vfs-sock "$RUN/vfs.sock" "${VFSARGS[@]}" -- \
  "$CHV" "${CHVSER[@]}" --cpus boot=1 --memory size=256M,shared=on --fs tag=ws,socket="$RUN/vfs.sock" \
  --cmdline "quiet FLONG_FS=virtiofs FLONG_SIG=serial"
bench chv-true-virtiofs-nocoresched 0 --marker --vfs-sock "$RUN/vfs.sock" "${VFSARGS[@]}" -- \
  "$CHV" "${CHVSER[@]}" --cpus boot=1,core_scheduling=off --memory size=256M,shared=on --fs tag=ws,socket="$RUN/vfs.sock" \
  --cmdline "quiet FLONG_FS=virtiofs FLONG_SIG=serial"

# --- QEMU 10.2.4 microvm, tiny build -----------------------------------------
bench qemu-microvm-true 0 --marker -- "$QTINY" -M $QMSER -bios "$QBOOT" "${QM[@]}" -serial stdio \
  -kernel "$CHVK" -append "$QAPP FLONG_SIG=serial"
bench qemu-microvm-true-vsock 0 --vsock-listen $VPORT -- "$QTINY" -M $QMVS -bios "$QBOOT" "${QM[@]}" \
  -device vhost-vsock-device,guest-cid=$QCID -kernel "$CHVK" -append "$QAPP FLONG_SIG=vsock"
bench qemu-microvm-true-virtiofs 0 --marker --vfs-sock "$RUN/vfs.sock" "${VFSARGS[@]}" -- \
  "$QTINY" -M $QMSER,memory-backend=mem -bios "$QBOOT" "${QM[@]}" -serial stdio \
  -object memory-backend-memfd,id=mem,size=256M,share=on \
  -chardev socket,id=vfs,path="$RUN/vfs.sock" -device vhost-user-fs-device,chardev=vfs,tag=ws \
  -kernel "$CHVK" -append "$QAPP FLONG_FS=virtiofs FLONG_SIG=serial"

# --- Firecracker 1.15.1 --------------------------------------------------------
# Round 1 config (1 vCPU, 128 MiB, tiny 6.12 kernel, erofs root, tmpfs overlay) plus a vsock device.
# The guest (FLMODE=coldv) connects to host port 1001, reads the entrypoint, sends the status byte.
FCARGS="reboot=k panic=-1 ro init=/init quiet 8250.nr_uarts=0 noxsaves FLOV=1"
cat > "$RUN/cold.json" <<EOF
{ "boot-source": { "kernel_image_path": "$FCK", "boot_args": "$FCARGS root=/dev/vda rootfstype=erofs FLMODE=coldv" },
  "drives": [{ "drive_id": "rootfs", "path_on_host": "$FCROOT", "is_root_device": false, "is_read_only": true }],
  "machine-config": { "vcpu_count": 1, "mem_size_mib": 128 },
  "vsock": { "guest_cid": 3, "uds_path": "$RUN/fcv.sock" } }
EOF
cat > "$RUN/pmem.json" <<EOF
{ "boot-source": { "kernel_image_path": "$FCK_PMEM", "boot_args": "$FCARGS root=/dev/pmem0 rootfstype=erofs rootflags=dax FLMODE=coldv" },
  "drives": [], "pmem": [{ "id": "pmem0", "path_on_host": "$FCROOT", "root_device": false, "read_only": true }],
  "machine-config": { "vcpu_count": 1, "mem_size_mib": 128 },
  "vsock": { "guest_cid": 3, "uds_path": "$RUN/fcv.sock" } }
EOF
fccold() { local name=$1 cfg=$2
  # --unlink: Firecracker refuses to bind an existing vsock uds; vmt removes it before t0.
  bench "$name" 0 --unlink "$RUN/fcv.sock" --uds-listen "$RUN/fcv.sock_1001" -- "$FC" --no-api --config-file "$cfg"
}
fccold fc-cold-true "$RUN/cold.json"
fccold fc-cold-pmem-true "$RUN/pmem.json"

if [ -z "$ONLY" ] || [[ fc-snapshot-restore-true =~ $ONLY ]]; then
  S=$RUN/snap; mkdir -p "$S"
  cat > "$S/cfg.json" <<EOF
{ "boot-source": { "kernel_image_path": "$FCK", "boot_args": "$FCARGS root=/dev/vda rootfstype=erofs FLMODE=snapc" },
  "drives": [{ "drive_id": "rootfs", "path_on_host": "$FCROOT", "is_root_device": false, "is_read_only": true }],
  "machine-config": { "vcpu_count": 1, "mem_size_mib": 128 },
  "vsock": { "guest_cid": 3, "uds_path": "$S/v.sock" } }
EOF
  # Snapshot creation is setup, not timed (as round 1).
  if "$PY" -I "$MKSNAP" "$S" "$S/cfg.json" >"$RUN/mksnap.out" 2>&1; then
    # Same protocol as round 1's fcrestore: API PUT /snapshot/load (resume), guest connects to port 1001.
    bench fc-snapshot-restore-true 0 --fc-restore "$S" --uds-listen "$S/v.sock_1001" -- "$FC" --api-sock "$S/api.sock" --level Error
  else
    echo "fc-snapshot-restore-true status_median_ms=NA status_p90_ms=NA exit_median_ms=NA exit_p90_ms=NA runs=0 FAILED (snapshot creation, see $RUN/mksnap.out)"
  fi
fi

# --- Unikraft app-elfloader on Firecracker -------------------------------------
# Round 1 kernel config and rootfs; ukboot prints "@FLRC=<status>" on the console before shutdown.
cat > "$RUN/uk.json" <<EOF
{ "boot-source": { "kernel_image_path": "$UKK", "initrd_path": "$UKCPIO", "boot_args": "uk vfs.fstab=initrd0:/:extract::: -- /true" }, "drives": [],
  "machine-config": { "vcpu_count": 1, "mem_size_mib": 128 } }
EOF
bench uk-elfloader-true 0 --marker -- "$FC" --no-api --config-file "$RUN/uk.json" --level Error

# --- Shared guest RAM on tmpfs huge=always (needs a user+mount namespace) -----
if [ -z "$ONLY" ] || [[ chv-true-virtiofs-hugetmpfs-nocoresched =~ $ONLY ]] || [[ chv-true-virtiofs-hugetmpfs-nocoresched-vsock =~ $ONLY ]] \
   || [[ qemu-microvm-true-virtiofs-hugetmpfs =~ $ONLY ]] || [[ qemu-microvm-true-virtiofs-hugetmpfs-vsock =~ $ONLY ]]; then
  RUNS=$RUNS WARMUP=$WARMUP ONLY=$ONLY unshare -Urm "$0" --inner-huge
fi
