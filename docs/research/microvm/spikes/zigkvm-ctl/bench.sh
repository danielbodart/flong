#!/usr/bin/env bash
# zigkvm-ctl start bench: the zigkvm VMM with a control channel (vsock protocol + guest agent).
# Every row: 1 vCPU, 256 MiB anon THP RAM, in-kernel irqchip without PIT (--irq nopit: vsock
# needs an IOAPIC, so all rows use the same mode), round 2's trimmed 6.18 PVH kernel.
# status = tlaunch fork until it reads the 4-byte guest status from the VMM's fd 3 (pipe).
#   For the vsock rows the VMM writes it when the EXIT frame has come AND every output
#   stream is at EOF and written to the host fd (what a launcher needs before it returns).
# exit   = tlaunch fork until the VMM process is gone (pidfd).
# stdin is /dev/null (the guest still gets an IN stream, at EOF at once).
# Scenarios:
#   r2-true-port              round 2's init (no agent), status on port 0xf4 (reference)
#   r2-true-vsock             round 2's init, status as 4 bytes over vhost-vsock, fixed port (reference)
#   zctl-true-port            agent reads /start, mounts devtmpfs, runs true, status on port 0xf4
#   zctl-true-vsock           agent + streams (CTL, IN, OUT, ERR) over vhost-vsock
#   zctl-true-vsock-novhost   same, over the virtio-vsock device in the VMM (no vhost)
#   zctl-echo                 `echo hi` over vhost-vsock; stdout is a pipe tlaunch drains ("hi\n" checked)
#   zctl-echo-novhost         same, no vhost
#   zctl-true-vsock-deferclose          vhost + CLONE_VM close helper at the status
#   zctl-true-vsock-ownerhelper         vhost; helper cloned before VHOST_SET_OWNER owns the vhost worker
#   zctl-true-vsock-novhost-deferclose  no vhost + close helper
# Env: RUNS (20), WARMUP (2), ONLY=<regex>. No sudo. Builds if needed.
set -euo pipefail
D=/tmp/claude-1000/s/399488573919/scratchpad/microvm/zigkvm-ctl
O=$D/out
RUNS=${RUNS:-20}
WARMUP=${WARMUP:-2}
ONLY=${ONLY:-.}
[ -x $O/zigkvm ] && [ -x $O/tlaunch ] && [ -f $O/ctl.cpio ] && [ -f $O/initramfs.cpio ] && [ -f $O/kernel/vmlinux.stripped ] || $D/build.sh >&2
K=$O/kernel/vmlinux.stripped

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

scenario() { # name, initrd, expected stdout bytes ("-" = not captured), zigkvm args...
  local name=$1 rd=$2 want=$3; shift 3
  [[ $name =~ $ONLY ]] || return 0
  local tl=($O/tlaunch)
  [ "$want" != - ] && tl+=(--stdout-pipe)
  local pre=() post=() seen=0 a
  for a in "$@"; do if [ "$a" = -- ]; then seen=1; fi; if [ $seen = 0 ]; then pre+=("$a"); else post+=("$a"); fi; done
  local cmd=("${tl[@]}" -- $O/zigkvm "${pre[@]}" $K $rd "${post[@]}")
  local f; f=$(mktemp)
  local i bad=0 s e g c fo ob
  for ((i = 0; i < WARMUP; i++)); do "${cmd[@]}" > /dev/null; done
  for ((i = 0; i < RUNS; i++)); do
    read -r s e g c fo ob < <("${cmd[@]}")
    if [ "$g" != 0 ] || { [ "$want" != - ] && [ "$ob" != "$want" ]; }; then bad=$((bad + 1)); fi
    echo "$s $e" >> "$f"
  done
  stat_line "$name" "$f"
  [ $bad -eq 0 ] || echo "WARNING: $name: $bad runs without guest status 0 (or wrong output size)" >&2
  rm -f "$f" "$f.s" "$f.e"
}

R2=$O/initramfs.cpio
C=$O/ctl.cpio
scenario r2-true-port                        $R2 - --irq nopit
scenario r2-true-vsock                       $R2 - --irq nopit --vsock 7777
scenario zctl-true-port                      $C - --irq nopit --ctl port
scenario zctl-true-vsock                     $C - --irq nopit --ctl vhost
scenario zctl-true-vsock-novhost             $C - --irq nopit --ctl novhost
scenario zctl-echo                           $C 3 --irq nopit --ctl vhost -- echo hi
scenario zctl-echo-novhost                   $C 3 --irq nopit --ctl novhost -- echo hi
scenario zctl-true-vsock-deferclose          $C - --irq nopit --ctl vhost --defer-close
scenario zctl-true-vsock-ownerhelper         $C - --irq nopit --ctl vhost --owner-helper
scenario zctl-true-vsock-novhost-deferclose  $C - --irq nopit --ctl novhost --defer-close
