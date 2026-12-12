#!/usr/bin/env bash
# Run CHV N times with -vv logging and print median phase times (ms).
# Usage: chv-phases.sh N label -- <cloud-hypervisor args...>
set -u
N=$1; label=$2; shift 3
CHV=/nix/store/x8y21drd4pwn2sy3v4pg06rn1hjd5zxn-cloud-hypervisor-53.1/bin/cloud-hypervisor
log=$(mktemp -p /tmp/claude-1000/s/399488573919/scratchpad/microvm/chv-qemu/run chvlog.XXXX)
for i in $(seq 1 "$N"); do
  : > "$log"
  s=$(date +%s%N)
  $CHV -vv --log-file "$log" "$@" >/dev/null 2>&1
  wall=$(( ($(date +%s%N)-s)/1000 ))
  awk -v wall=$wall '
    /Booting VM$/{boot=$2+0}
    /Starting vCPUs/{sv=$2+0}
    /event = booted/{bt=$2+0}
    /ACPI Shutdown signalled/{sd=$2+0}
    /source = vm event = shutdown/{vs=$2+0}
    /event = deleted/{del=$2+0}
    /exited successfully/{ex=$2+0}
    END{printf "%.2f %.2f %.2f %.2f %.2f %.2f %.2f\n", boot*1000, (sv-boot)*1000, (bt-sv)*1000, (sd-bt)*1000, (del-sd)*1000, ex*1000, wall/1000}' "$log"
done | sort -n -k7 | awk -v L="$label" '{for(i=1;i<=7;i++) v[NR,i]=$i} END{m=int((NR+1)/2); split("pre_boot setup vcpu_start guest teardown chv_total wall",n," "); printf "%-28s", L; for(i=1;i<=7;i++){ # median per column
  delete a; for(r=1;r<=NR;r++) a[r]=v[r,i]; asort(a); printf " %s=%.1f", n[i], a[m]} printf "\n"}'
rm -f "$log"
