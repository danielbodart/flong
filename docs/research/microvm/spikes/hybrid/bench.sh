#!/usr/bin/env bash
# bench.sh: start time of the hybrid workspace layouts on Cloud Hypervisor 53.1.
#   status = spawn of the first host process (mkfs or virtiofsd) until the host reads the guest's
#            "@FLRC=<n>" serial marker after the entrypoint (/bin/true) exits;
#   exit   = same start until the VMM process has exited.
# Guest: out/vmlinux-micro (round 1 micro.config + ext4 + xfs + inotify, PVH), initramfs with
#        start/init (mounts the layout, then runs /bin/true). 1 vCPU, 256 MiB memfd (shared=on),
#        core_scheduling=off. Main share: virtiofsd --cache=auto --sandbox=namespace (no --writeback
#        unless the name says wb). Output dir in the guest: /ws/out.
# Each scenario: 2 warm-ups + RUNS (20) timed runs. One output line per scenario:
#   <scenario> status_median_ms=<n> status_p90_ms=<n> exit_median_ms=<n> exit_p90_ms=<n> runs=20
# Env: RUNS=20 WARMUP=2 ONLY=<regex>
# Timer: tools/vmt (copy of remeasure/tools/vmt.c + --vfs2 and --pre). No sudo.
set -u
HB=/tmp/claude-1000/s/399488573919/scratchpad/microvm/hybrid
VMT=$HB/tools/vmt
RUNS=${RUNS:-20}
WARMUP=${WARMUP:-2}
ONLY=${ONLY:-}
K=$HB/out/vmlinux-micro
INITRD=$HB/start/initramfs.cpio
CHV=/nix/store/x8y21drd4pwn2sy3v4pg06rn1hjd5zxn-cloud-hypervisor-53.1/bin/cloud-hypervisor
VFS=/nix/store/id6aapqvdg7x73qja8vjnwp5ssiwg5m7-virtiofsd-1.13.3/bin/virtiofsd
MKEXT4=/run/current-system/sw/bin/mkfs.ext4
MKXFS=/nix/store/lbvz6sf0l1y3abgv158z9ywpb117s2wc-xfsprogs-6.19.0-bin/bin/mkfs.xfs
for f in "$VMT" "$K" "$INITRD" "$CHV" "$VFS" "$MKEXT4" "$MKXFS"; do [ -e "$f" ] || { echo "missing $f" >&2; exit 1; }; done
RUN=$HB/run/start.$$
WS=$RUN/ws; OUTD=$RUN/out
mkdir -p "$WS/out" "$OUTD"
echo hello > "$WS/hello.txt"
trap 'rm -rf "$RUN"' EXIT

# bench <scenario> <untimed pre-command or ""> <vmt args...>
bench() {
  local name=$1 upre=$2; shift 2
  if [ -n "$ONLY" ] && ! [[ $name =~ $ONLY ]]; then return; fi
  local i out st ex grc vrc s=() e=() fails=0
  for ((i = 0; i < WARMUP + RUNS; i++)); do
    [ -n "$upre" ] && eval "$upre"
    out=$("$VMT" "$@") || { fails=$((fails + 1)); continue; }
    read -r st ex grc vrc <<<"$out"
    if [ "$st" = -1 ] || [ "$grc" != 0 ] || [ "$vrc" != 0 ]; then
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

V1=(--vfs-sock "$RUN/vfs.sock" --vfs "$VFS" --socket-path="$RUN/vfs.sock" --shared-dir="$WS" --sandbox=namespace --cache=auto --log-level=error ---)
V1WB=(--vfs-sock "$RUN/vfs.sock" --vfs "$VFS" --socket-path="$RUN/vfs.sock" --shared-dir="$WS" --sandbox=namespace --cache=auto --writeback --log-level=error ---)
V2=(--vfs2-sock "$RUN/out.sock" --vfs2 "$VFS" --socket-path="$RUN/out.sock" --shared-dir="$OUTD" --sandbox=namespace --cache=always --writeback --log-level=error ---)
C=("$CHV" --kernel "$K" --initramfs "$INITRD" --serial tty --console off --cpus boot=1,core_scheduling=off --memory size=256M,shared=on
   --fs tag=ws,socket="$RUN/vfs.sock")
CL="quiet"
IMG=$RUN/scratch.img
MK_E="rm -f $IMG; truncate -s 32G $IMG; $MKEXT4 -q -F -E lazy_itable_init=1,lazy_journal_init=1 $IMG"
MK_X="rm -f $IMG; truncate -s 32G $IMG; $MKXFS -q -f $IMG"

bench chv-vfs "" --marker "${V1[@]}" -- "${C[@]}" --cmdline "$CL HY_LAYOUT=vfs"
bench chv-vfs-wb "" --marker "${V1WB[@]}" -- "${C[@]}" --cmdline "$CL HY_LAYOUT=vfs"
bench chv-tmpfs "" --marker "${V1[@]}" -- "${C[@]}" --cmdline "$CL HY_LAYOUT=tmpfs"
# blk: image made before the timer (a pool or a parallel mkfs), then the same with mkfs in the timer
bench chv-blk-ext4-premade "$MK_E" --marker "${V1[@]}" -- "${C[@]}" --disk path="$IMG",image_type=raw --cmdline "$CL HY_LAYOUT=blk-ext4"
bench chv-blk-ext4-mkfs "rm -f $IMG; truncate -s 32G $IMG" --marker --pre "$MKEXT4" -q -F -E lazy_itable_init=1,lazy_journal_init=1 "$IMG" --- "${V1[@]}" -- "${C[@]}" --disk path="$IMG",image_type=raw --cmdline "$CL HY_LAYOUT=blk-ext4"
bench chv-blk-xfs-premade "$MK_X" --marker "${V1[@]}" -- "${C[@]}" --disk path="$IMG",image_type=raw --cmdline "$CL HY_LAYOUT=blk-xfs"
bench chv-blk-xfs-mkfs "rm -f $IMG; truncate -s 32G $IMG" --marker --pre "$MKXFS" -q -f "$IMG" --- "${V1[@]}" -- "${C[@]}" --disk path="$IMG",image_type=raw --cmdline "$CL HY_LAYOUT=blk-xfs"
bench chv-vfs2 "rm -rf $OUTD; mkdir -p $OUTD" --marker "${V1[@]}" "${V2[@]}" -- "${C[@]}" --fs tag=out,socket="$RUN/out.sock" --cmdline "$CL HY_LAYOUT=vfs2"
bench chv-overlay "" --marker "${V1[@]}" -- "${C[@]}" --cmdline "$CL HY_LAYOUT=overlay"
# bridge, guest side: vsock device + a listening vsock socket before the entrypoint
bench chv-vfs-vsock "" --marker "${V1[@]}" -- "${C[@]}" --vsock cid=3,socket="$RUN/v.sock" --cmdline "$CL HY_LAYOUT=vfs HY_BRIDGE=1"
bench chv-tmpfs-vsock "" --marker "${V1[@]}" -- "${C[@]}" --vsock cid=3,socket="$RUN/v.sock" --cmdline "$CL HY_LAYOUT=tmpfs HY_BRIDGE=1"
