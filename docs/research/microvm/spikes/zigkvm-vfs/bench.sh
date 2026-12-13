#!/usr/bin/env bash
# zigkvm-vfs start bench: zigkvm (round 2) + a vhost-user virtio-fs device (virtio-mmio) to nixpkgs virtiofsd.
# The guest init mounts the share (tag ws) on /ws, runs the entrypoint there and writes the
# status to I/O port 0xf4. 1 vCPU, 256 MiB, in-kernel irqchip without PIT (virtio needs an IOAPIC).
# status = tlaunch fork until it reads the 4-byte status from the VMM's fd 3 (pipe).
# exit   = tlaunch fork until the VMM process is gone (pidfd). virtiofsd may still be exiting.
# Guest RAM: a file on a huge=always tmpfs. The whole bench re-runs itself inside `unshare -Urm`
# to mount that tmpfs (not timed). virtiofsd runs inside that user namespace (dan = uid 0).
#
# Scenarios (all: huge-tmpfs RAM unless the name says otherwise):
#   zvfs-true-nodev            no virtio-fs device (the round 2 huge-tmpfs row, with --irq nopit)
#   zvfs-true-dev              device; the VMM spawns virtiofsd per run (in the time); guest does not mount
#   zvfs-true-mount            device + spawn; guest mounts /ws and runs /ws/true (a static true in the share)
#   zvfs-true-mount-warmd      the same, virtiofsd started before the timer and already waiting on its socket
#   zvfs-true-dev-warmd        device, warm virtiofsd, no mount
#   zvfs-true-mount-bintrue    spawn + mount, but the entrypoint is /bin/true from the initramfs (cwd /ws)
#   zvfs-true-mount-memfd      spawn + mount, memfd RAM (no tmpfs; 4 KiB pages here)
#   zvfs-true-mount-chroot     spawn + mount, virtiofsd --sandbox=chroot
#   zvfs-true-mount-secure     spawn + mount, --sandbox=namespace --modcaps=-dac_override:-dac_read_search
#                              --inode-file-handles=never (guest root gets EACCES on mode-000 files; tools/security2.sh)
#   zvfs-true-mount-secure-chroot   the same with --sandbox=chroot
#   zvfs-true-mount-deferclose spawn + mount + round 2's CLONE_VM close helper (v2 idea): exit without the KVM close
#   zvfs-true-anon-nodev       reference: anonymous THP RAM, no device (round 2 default RAM)
# Env: RUNS (20), WARMUP (2), ONLY=<regex>. No sudo. Builds if needed.
set -euo pipefail
D=/tmp/claude-1000/s/399488573919/scratchpad/microvm/zigkvm-vfs
O=$D/out
RUNS=${RUNS:-20}
WARMUP=${WARMUP:-2}
ONLY=${ONLY:-.}
HUGE=$O/hugemnt
if [ "${1:-}" != __inner ]; then
  [ -x $O/zigkvm ] && [ -x $O/tlaunch ] && [ -f $O/initramfs.cpio ] && [ -f $O/share/true ] && [ -e $O/virtiofsd ] || $D/build.sh >&2
  exec unshare -Urm bash -c "mkdir -p $HUGE && mount -t tmpfs -o huge=always,size=8g,mode=0700 none $HUGE && exec bash $0 __inner"
fi
V=$O/virtiofsd/bin/virtiofsd
K="$O/kernel/vmlinux.stripped $O/initramfs.cpio"
R=$HUGE/run
mkdir -p $R

stat_line() { # name, file with "status_us exit_us" lines
  sort -n -k1,1 "$2" | awk '{print $1}' > "$2.s"
  sort -n -k2,2 "$2" | awk '{print $2}' > "$2.e"
  awk -v n="$1" -v r="$RUNS" '
    FNR==1 { f++ } f==1 { s[FNR]=$1 } f==2 { e[FNR]=$1 }
    END {
      m = (r % 2) ? int(r/2)+1 : 0; p = int(r*0.9 + 0.999999)
      sm = m ? s[m] : (s[r/2]+s[r/2+1])/2; em = m ? e[m] : (e[r/2]+e[r/2+1])/2
      printf "%s status_median_ms=%.2f status_p90_ms=%.2f exit_median_ms=%.2f exit_p90_ms=%.2f runs=%d\n",
        n, sm/1000, s[p]/1000, em/1000, e[p]/1000, r }' "$2.s" "$2.e"
}

VBASE=(--shared-dir=$O/share --log-level=error)
WARM_PID=
# one_run <warm vfsd args or "-"> zigkvm args... : prints "status_us exit_us guest_status vmm_code"
one_run() {
  local warm=$1; shift
  if [ "$warm" = - ]; then
    $O/tlaunch -- $O/zigkvm "$@" $K
  else
    local sock=$R/warm.sock
    rm -f $sock $sock.pid
    # shellcheck disable=SC2086
    $V --socket-path=$sock "${VBASE[@]}" $warm 2>/dev/null &
    WARM_PID=$!
    while [ ! -S $sock ]; do sleep 0.002; done
    sleep 0.02 # let it reach accept()
    $O/tlaunch -- $O/zigkvm "$@" --fs-socket $sock $K
    wait $WARM_PID 2>/dev/null || true
  fi
  rm -f $HUGE/ram
}

scenario() { # name, warm ("-" = none), zigkvm args...
  local name=$1 warm=$2; shift 2
  [[ $name =~ $ONLY ]] || return 0
  local f; f=$(mktemp -p $R)
  local i bad=0 s e g c
  for ((i = 0; i < WARMUP; i++)); do one_run "$warm" "$@" > /dev/null; done
  for ((i = 0; i < RUNS; i++)); do
    read -r s e g c < <(one_run "$warm" "$@")
    if [ "$g" != 0 ]; then bad=$((bad + 1)); fi
    echo "$s $e" >> "$f"
  done
  stat_line "$name" "$f"
  [ $bad -eq 0 ] || echo "WARNING: $name: $bad runs without guest status 0" >&2
  rm -f "$f" "$f.s" "$f.e"
}

MEMH=(--irq nopit --memfile $HUGE/ram)
SPAWN=(--virtiofsd $V --vfsd-arg --shared-dir=$O/share --vfsd-arg --log-level=error)
MOUNT=(--cmdline "zk_ws=ws zk_entry=/ws/true")
SEC="--modcaps=-dac_override:-dac_read_search --inode-file-handles=never"
sec_args() { local a; for a in $SEC "$@"; do printf -- '--vfsd-arg\n%s\n' "$a"; done; }
mapfile -t SECNS < <(sec_args --sandbox=namespace)
mapfile -t SECCH < <(sec_args --sandbox=chroot)

scenario zvfs-true-nodev           - "${MEMH[@]}"
scenario zvfs-true-dev             - "${MEMH[@]}" "${SPAWN[@]}"
scenario zvfs-true-mount           - "${MEMH[@]}" "${SPAWN[@]}" "${MOUNT[@]}"
scenario zvfs-true-mount-warmd     "--sandbox=namespace" "${MEMH[@]}" "${MOUNT[@]}"
scenario zvfs-true-dev-warmd       "--sandbox=namespace" "${MEMH[@]}"
scenario zvfs-true-mount-bintrue   - "${MEMH[@]}" "${SPAWN[@]}" --cmdline "zk_ws=ws"
scenario zvfs-true-mount-memfd     - --irq nopit --memtype memfd "${SPAWN[@]}" "${MOUNT[@]}"
scenario zvfs-true-mount-chroot    - "${MEMH[@]}" "${SPAWN[@]}" --vfsd-arg --sandbox=chroot "${MOUNT[@]}"
scenario zvfs-true-mount-secure    - "${MEMH[@]}" "${SPAWN[@]}" "${SECNS[@]}" "${MOUNT[@]}"
scenario zvfs-true-mount-secure-chroot - "${MEMH[@]}" "${SPAWN[@]}" "${SECCH[@]}" "${MOUNT[@]}"
scenario zvfs-true-mount-deferclose - "${MEMH[@]}" "${SPAWN[@]}" "${MOUNT[@]}" --defer-close
scenario zvfs-true-anon-nodev      - --irq nopit
