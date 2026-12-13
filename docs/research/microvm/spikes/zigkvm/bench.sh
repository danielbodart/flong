#!/usr/bin/env bash
# zigkvm bench: a minimal Zig KVM VMM boots a trimmed 6.18 PVH vmlinux + a 10 KB initramfs.
# The guest init runs /bin/true and writes the exit status to I/O port 0xf4.
# status = tlaunch fork until it reads the 4-byte status from the VMM's fd 3 (pipe).
# exit   = tlaunch fork until the VMM process is gone (pidfd).
# Env: RUNS (20), WARMUP (2), ONLY=<regex> (scenario filter). No sudo. Builds if needed.
set -euo pipefail
D=/tmp/claude-1000/s/399488573919/scratchpad/microvm/zigkvm
O=$D/out
RUNS=${RUNS:-20}
WARMUP=${WARMUP:-2}
ONLY=${ONLY:-.}
[ -x $O/zigkvm ] && [ -x $O/tlaunch ] && [ -f $O/initramfs.cpio ] && [ -f $O/kernel/vmlinux.stripped ] || $D/build.sh >&2
KERNEL=${KERNEL:-$O/kernel/vmlinux.stripped}
[ -f $O/kernel-noprintk/vmlinux.stripped ] || (cd $D/kernel && nix build --impure -f kernel.nix --arg fragment ./zigkvm-noprintk.fragment -o ../out/kernel-noprintk) >&2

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

scenario() { # name, zigkvm args...
  local name=$1; shift
  [[ $name =~ $ONLY ]] || return 0
  local K="$KERNEL $O/initramfs.cpio"
  local f; f=$(mktemp)
  local i bad=0
  for ((i = 0; i < WARMUP; i++)); do $O/tlaunch -- $O/zigkvm "$@" $K > /dev/null; done
  for ((i = 0; i < RUNS; i++)); do
    read -r s e g c < <($O/tlaunch -- $O/zigkvm "$@" $K)
    if [ "$g" != 0 ]; then bad=$((bad + 1)); fi
    echo "$s $e" >> "$f"
  done
  stat_line "$name" "$f"
  [ $bad -eq 0 ] || echo "WARNING: $name: $bad runs without guest status 0" >&2
  rm -f "$f" "$f.s" "$f.e"
}

# Same, inside a user+mount namespace with a huge=always tmpfs for shared guest RAM (vhost-user needs
# shared RAM; memfd gets 4 KiB pages here because shmem_enabled=never). The namespace setup is not timed.
scenario_hugetmpfs() { # name, zigkvm args...
  [[ $1 =~ $ONLY ]] || return 0
  unshare -Urm bash "$0" __hugetmpfs "$@"
}
if [ "${1:-}" = __hugetmpfs ]; then
  shift
  mkdir -p $O/hugemnt
  mount -t tmpfs -o huge=always,size=8g,mode=0700 none $O/hugemnt
  name=$1; shift
  scenario "$name" "$@" --memfile $O/hugemnt/guest-ram
  exit 0
fi

# Default: 1 vCPU, 256 MiB anonymous RAM (MADV_HUGEPAGE), in-kernel irqchip + PIT, kernel read with pread.
scenario zigkvm-true
scenario zigkvm-true-nopit           --irq nopit
scenario zigkvm-true-splitirq        --irq split
scenario zigkvm-true-noirqchip       --irq none
scenario zigkvm-true-2cpu            --cpus 2
scenario zigkvm-true-2cpu-splitirq   --cpus 2 --irq split
scenario zigkvm-true-memfd           --memtype memfd
scenario zigkvm-true-nothp           --memtype anon-nothp
scenario zigkvm-true-prefault        --prefault
scenario zigkvm-true-kmmap           --kload mmap
scenario zigkvm-true-128m            --mem 128
scenario zigkvm-true-2g              --mem 2048
scenario zigkvm-true-nomptable       --no-mptable
scenario zigkvm-true-nomsrs          --no-msrs
scenario zigkvm-true-waitshutdown    --wait-shutdown
scenario zigkvm-true-deferclose      --defer-close
scenario_hugetmpfs zigkvm-true-hugetmpfs
scenario zigkvm-true-vsock           --irq nopit --vsock 7777
scenario zigkvm-true-vsock-deferclose --irq nopit --vsock 7777 --defer-close
KERNEL=$O/kernel-noprintk/vmlinux.stripped scenario zigkvm-true-noprintk --irq split
scenario zigkvm-true-fastest         --irq split --defer-close
