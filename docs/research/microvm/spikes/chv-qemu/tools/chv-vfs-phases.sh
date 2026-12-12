#!/usr/bin/env bash
# Like chv-phases.sh but starts a fresh virtiofsd per run. Usage: chv-vfs-phases.sh N label -- <chv args> (use @SOCK@ for socket)
set -u
N=$1; label=$2; shift 3
D=/tmp/claude-1000/s/399488573919/scratchpad/microvm/chv-qemu
VFS=/nix/store/id6aapqvdg7x73qja8vjnwp5ssiwg5m7-virtiofsd-1.13.3/bin/virtiofsd
CHV=/nix/store/x8y21drd4pwn2sy3v4pg06rn1hjd5zxn-cloud-hypervisor-53.1/bin/cloud-hypervisor
S=$D/run/pv.sock; log=$D/run/pv.log
args=(); for a in "$@"; do args+=("${a//@SOCK@/$S}"); done
for i in $(seq 1 "$N"); do
  rm -f "$S"; : > "$log"
  $VFS --socket-path=$S --shared-dir=$D/ws --sandbox=namespace --log-level=error & while [ ! -S $S ]; do :; done
  $CHV -vv --log-file "$log" "${args[@]}" >/dev/null 2>&1; wait
  awk '/Starting vCPUs/{sv=$2+0} /core scheduling cookie|vCPU 0: /{if(!b)b=$2+0} /event = booted/{bt=$2+0} /ACPI Shutdown signalled/{sd=$2+0} /event = deleted/{del=$2+0} /exited successfully/{ex=$2+0}
    END{printf "%.2f %.2f %.2f %.2f %.2f\n", sv*1000, (bt-sv)*1000, (sd-bt)*1000, (del-sd)*1000, ex*1000}' "$log"
done | awk -v L="$label" '{for(i=1;i<=5;i++) v[NR,i]=$i} END{m=int((NR+1)/2); split("setup vcpu_start guest teardown chv_total",n," "); printf "%-28s", L; for(i=1;i<=5;i++){delete a; for(r=1;r<=NR;r++) a[r]=v[r,i]; asort(a); printf " %s=%.1f", n[i], a[m]} printf "\n"}'
