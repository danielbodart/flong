#!/usr/bin/env bash
# Bench: Cloud Hypervisor and QEMU microvm, with and without virtiofs.
# Each scenario: 2 warm-up runs, then 20 timed runs of a guest whose
# entrypoint is /bin/true (static busybox). Time = start of the VMM process
# (or of virtiofsd, for -virtiofs scenarios) until the VMM process exits.
# Timer: tools/launch (CLOCK_MONOTONIC, fork/exec/waitpid, no shell inside).
# Needs: /dev/kvm rw, unprivileged user namespaces. No sudo.
set -u
D=/tmp/claude-1000/s/399488573919/scratchpad/microvm/chv-qemu
LAUNCH=$D/tools/launch
KERNEL=$D/out/vmlinux          # minimal 6.18.66 guest kernel, PVH entry
BZIMAGE=$D/out/bzImage         # same kernel, bzImage (LZ4)
INITRD=$D/out/initramfs.cpio   # uncompressed cpio: /init (static C) + busybox
WS=$D/ws                       # shared host workspace for virtiofs
RUN=$D/run/bench.$$
CHV=/nix/store/x8y21drd4pwn2sy3v4pg06rn1hjd5zxn-cloud-hypervisor-53.1/bin/cloud-hypervisor
VFS=/nix/store/id6aapqvdg7x73qja8vjnwp5ssiwg5m7-virtiofsd-1.13.3/bin/virtiofsd
QTINY=/nix/store/3npcp2zh8p4kkmc58mz9y81a3pp622cz-qemu-tiny-10.2.4/bin/qemu-system-x86_64
QSTOCK=/nix/store/4y4zn1kls8bn0s3ivjc3nphjrlrvf8rf-qemu-host-cpu-only-10.2.4/bin/qemu-system-x86_64
QSHARE=/nix/store/4y4zn1kls8bn0s3ivjc3nphjrlrvf8rf-qemu-host-cpu-only-10.2.4/share/qemu
QBOOT=$QSHARE/qboot.rom
SEABIOS_MICROVM=$QSHARE/bios-microvm.bin
RUNS=${RUNS:-20}
WARMUP=${WARMUP:-2}
ONLY=${ONLY:-}   # optional regex to select scenarios

INNER=${1:-}
if [ "$INNER" = --inner-huge ]; then RUN=$D/run/bench-huge.$$; fi
mkdir -p "$RUN" "$WS"
[ -e "$WS/hello.txt" ] || echo hello > "$WS/hello.txt"
trap 'rm -rf "$RUN"' EXIT

# bench <scenario> <launch args...>
bench() {
  local name=$1; shift
  if [ -n "$ONLY" ] && ! [[ $name =~ $ONLY ]]; then return; fi
  local i out us rc times=() fails=0
  for ((i = 0; i < WARMUP + RUNS; i++)); do
    out=$("$LAUNCH" "$@") || { fails=$((fails + 1)); continue; }
    read -r us rc <<<"$out"
    [ "$rc" = 0 ] || fails=$((fails + 1))
    ((i >= WARMUP)) && times+=("$us")
  done
  printf '%s\n' "${times[@]}" | sort -n | awk -v n="$name" -v f="$fails" '
    { v[NR] = $1 }
    END {
      if (NR == 0) { printf "%s median_ms=NA p90_ms=NA runs=0 FAILED\n", n; exit }
      m = (NR % 2) ? v[(NR + 1) / 2] : (v[NR / 2] + v[NR / 2 + 1]) / 2
      p = v[int(0.9 * NR + 0.999999)]
      printf "%s median_ms=%.1f p90_ms=%.1f runs=%d%s\n", n, m / 1000, p / 1000, NR, (f ? " failures=" f : "")
    }'
}

VFSARGS=(--vfs "$VFS" --socket-path="$RUN/vfs.sock" --shared-dir="$WS" --sandbox=namespace --cache=auto --log-level=error ---)

if [ "$INNER" = --inner-huge ]; then
  # Runs inside "unshare -Urm": guest RAM is a fresh file on a private tmpfs
  # mounted with huge=always (THP for shared memory without host changes).
  HM=$RUN/hugemnt; mkdir -p "$HM"
  mount -t tmpfs -o huge=always,size=2G none "$HM" || { echo "huge tmpfs mount failed" >&2; exit 1; }
  bench chv-true-virtiofs-hugetmpfs-nocoresched --vfs-sock "$RUN/vfs.sock" "${VFSARGS[@]}" --memfile "$HM/mem" 256 -- \
    "$CHV" --kernel "$KERNEL" --initramfs "$INITRD" --cpus boot=1,core_scheduling=off --serial off --console off \
    --memory size=0 --memory-zone id=m0,size=256M,file="$HM/mem",shared=on --fs tag=ws,socket="$RUN/vfs.sock" \
    --cmdline "quiet FLONG_FS=virtiofs"
  bench qemu-microvm-true-virtiofs-hugetmpfs --vfs-sock "$RUN/vfs.sock" "${VFSARGS[@]}" --memfile "$HM/mem" 256 -- \
    "$QTINY" -L "$QSHARE" -M microvm,acpi=off,x-option-roms=off,pit=off,pic=off,rtc=off,isa-serial=off,memory-backend=mem \
    -bios "$QBOOT" -enable-kvm -cpu host -m 256M -smp 1 -nodefaults -no-user-config -display none -no-reboot \
    -object memory-backend-file,id=mem,size=256M,mem-path="$HM/mem",share=on,align=2M \
    -chardev socket,id=vfs,path="$RUN/vfs.sock" -device vhost-user-fs-device,chardev=vfs,tag=ws \
    -initrd "$INITRD" -kernel "$KERNEL" -append "quiet FLONG_EXIT=reboot reboot=t FLONG_FS=virtiofs"
  umount "$HM"
  exit 0
fi

# --- Cloud Hypervisor (PVH vmlinux, 1 vCPU, 256 MiB, ACPI poweroff) -------
CHVBASE=(--kernel "$KERNEL" --initramfs "$INITRD" --cpus boot=1 --serial off --console off)
bench chv-true -- "$CHV" "${CHVBASE[@]}" --memory size=256M --cmdline "quiet"
bench chv-true-virtiofs --vfs-sock "$RUN/vfs.sock" "${VFSARGS[@]}" -- \
  "$CHV" "${CHVBASE[@]}" --memory size=256M,shared=on --fs tag=ws,socket="$RUN/vfs.sock" \
  --cmdline "quiet FLONG_FS=virtiofs"
# Variants
bench chv-true-nocoresched -- "$CHV" "${CHVBASE[@]/boot=1/boot=1,core_scheduling=off}" --memory size=256M --cmdline "quiet"
bench chv-true-virtiofs-nocoresched --vfs-sock "$RUN/vfs.sock" "${VFSARGS[@]}" -- \
  "$CHV" "${CHVBASE[@]/boot=1/boot=1,core_scheduling=off}" --memory size=256M,shared=on --fs tag=ws,socket="$RUN/vfs.sock" \
  --cmdline "quiet FLONG_FS=virtiofs"
bench chv-true-noseccomp -- "$CHV" "${CHVBASE[@]}" --memory size=256M --seccomp false --cmdline "quiet"
bench chv-true-sharedmem -- "$CHV" "${CHVBASE[@]}" --memory size=256M,shared=on --cmdline "quiet"

# --- QEMU microvm (minimal "qemu-tiny" build: 10 shared libs) -------------
QM=(-L "$QSHARE" -enable-kvm -cpu host -m 256M -smp 1 -nodefaults -no-user-config -display none -no-reboot -initrd "$INITRD")
QMACH=microvm,acpi=off,x-option-roms=off,pit=off,pic=off,rtc=off,isa-serial=off
# Fastest found: qboot, no option ROMs, no ACPI, PVH vmlinux, exit by reboot (-no-reboot).
bench qemu-microvm-true -- "$QTINY" -M $QMACH -bios "$QBOOT" "${QM[@]}" \
  -kernel "$KERNEL" -append "quiet FLONG_EXIT=reboot reboot=t"
bench qemu-microvm-true-virtiofs --vfs-sock "$RUN/vfs.sock" "${VFSARGS[@]}" -- \
  "$QTINY" -M $QMACH,memory-backend=mem -bios "$QBOOT" "${QM[@]}" \
  -object memory-backend-memfd,id=mem,size=256M,share=on \
  -chardev socket,id=vfs,path="$RUN/vfs.sock" -device vhost-user-fs-device,chardev=vfs,tag=ws \
  -kernel "$KERNEL" -append "quiet FLONG_EXIT=reboot reboot=t FLONG_FS=virtiofs"
# Variants: firmware and machine options
bench qemu-microvm-qboot-acpi-true -- "$QTINY" -M microvm,x-option-roms=off,pit=off,pic=off,rtc=off,isa-serial=off \
  -bios "$QBOOT" "${QM[@]}" -kernel "$KERNEL" -append "quiet"
bench qemu-microvm-seabios-true -- "$QTINY" -M microvm -bios "$SEABIOS_MICROVM" "${QM[@]}" \
  -kernel "$BZIMAGE" -append "quiet"
bench qemu-microvm-seabios-trimmed-true -- "$QTINY" -M microvm,pit=off,pic=off,rtc=off,isa-serial=off \
  -bios "$SEABIOS_MICROVM" "${QM[@]}" -kernel "$BZIMAGE" -append "quiet"
# Stock nixpkgs qemu_kvm (170 shared libs) with its default microvm firmware (SeaBIOS).
bench qemu-stock-microvm-default-true -- "$QSTOCK" -M microvm "${QM[@]}" -kernel "$BZIMAGE" -append "quiet"
bench qemu-stock-microvm-fast-true -- "$QSTOCK" -M $QMACH -bios "$QBOOT" "${QM[@]}" \
  -kernel "$KERNEL" -append "quiet FLONG_EXIT=reboot reboot=t"

# --- virtiofsd alone: spawn until the vhost-user socket exists -------------
bench virtiofsd-start-namespace --vfs-only --vfs-sock "$RUN/vfs.sock" "${VFSARGS[@]}"
bench virtiofsd-start-none --vfs-only --vfs-sock "$RUN/vfs.sock" \
  --vfs "$VFS" --socket-path="$RUN/vfs.sock" --shared-dir="$WS" --sandbox=none --log-level=error ---

# --- Shared guest RAM on tmpfs huge=always (needs a user+mount namespace) ---
if [ -z "$ONLY" ] || [[ chv-true-virtiofs-hugetmpfs-nocoresched =~ $ONLY ]] || [[ qemu-microvm-true-virtiofs-hugetmpfs =~ $ONLY ]]; then
  RUNS=$RUNS WARMUP=$WARMUP ONLY=$ONLY unshare -Urm "$0" --inner-huge
fi
