#!/usr/bin/env bash
# Spike 6 benchmark: libkrun with the stock and a trimmed libkrunfw guest kernel. No sudo. Needs /dev/kvm rw.
# For each scenario: 2 warm-up runs, then RUNS timed runs (default 20) of a guest whose entrypoint is /bin/true.
# Timing helper: tlaunch (C, CLOCK_MONOTONIC). Two numbers per run:
#   status = spawn of the VMM (or bwrap) -> host has the guest exit status. krun-st interposes libc _exit:
#            libkrun calls _exit(guest_code) from its VMM thread; krun-st first writes "S <code>" to a pipe.
#   exit   = spawn -> waitpid() of the VMM (or bwrap) returns.
# Output: "<scenario> status_median_ms=<n> status_p90_ms=<n> exit_median_ms=<n> exit_p90_ms=<n> runs=<RUNS>"
# Usage: bench.sh [scenario...]   (default: all). RUNS=3 bench.sh for a smoke test.
set -u
D=/tmp/claude-1000/s/399488573919/scratchpad/microvm/libkrun-trim
RUNS=${RUNS:-20}
WARM=2
ROOT=$D/rootT                       # copy of libkrun/rootA (Nix closure: bash+coreutils) + /krun-mnt + /krun-redir
WS=$D/ws                            # host workspace dir
KRUN=$D/krun-st                     # launcher, linked to nixpkgs libkrun 1.17.4 (RUNPATH has stock libkrunfw 5.3.0)
TL=$D/tlaunch
BWRAP=/nix/store/dk88liwfgr1c3zgv1ic54kd01x58if5q-bubblewrap-0.13.1/bin/bwrap
STOCK=/nix/store/dfzvvrsph1rlvb5cxgiszals2yq812fn-libkrunfw-5.3.0/lib              # nixpkgs libkrunfw (6.12.76, 21 MB)
TRIM=/nix/store/nz774b7gldnan6bb7c7icb9i40chbkm2-libkrunfw-trim-5.3.0/lib          # kconf/krun-trim.config
TRIMND=/nix/store/11nmbl175yhw1shnsd7r1avlkjikfx80-libkrunfw-trim-nodax-5.3.0/lib  # kconf/krun-trim-nodax.config

krun_true() { LD_LIBRARY_PATH=$1 "$TL" -- "$KRUN" "$ROOT" -c 1 -m "${MEM:-512}" -- ${PRE:-} /bin/true; }
krun_ws()   { LD_LIBRARY_PATH=$1 "$TL" -- "$KRUN" "$ROOT" -c 1 -m 512 -v "work=$WS" -- /krun-mnt work:/work + /bin/true; }
krun_bwrap_ws() {
  LD_LIBRARY_PATH=$1 "$TL" -- "$BWRAP" --ro-bind /nix /nix --dev /dev --dev-bind /dev/kvm /dev/kvm --proc /proc --tmpfs /tmp \
    --overlay-src "$ROOT" --tmp-overlay /vmroot --bind "$WS" /vmroot/work \
    --ro-bind "$KRUN" /krun-st --unshare-all --die-with-parent \
    /krun-st /vmroot -c 1 -m 512 -- /bin/true
}

s_stock_true()        { krun_true "$STOCK"; }
s_trim_true()         { krun_true "$TRIM"; }
s_trim_ws()           { krun_ws "$TRIM"; }
s_trim_bwrap_ws()     { krun_bwrap_ws "$TRIM"; }
s_stock_ws()          { krun_ws "$STOCK"; }
s_stock_bwrap_ws()    { krun_bwrap_ws "$STOCK"; }
s_trimnd_true()       { krun_true "$TRIMND"; }
s_trimnd_ws()         { krun_ws "$TRIMND"; }
s_stock_true_nofdpre(){ KRUN_NO_FDPREGROW=1 krun_true "$STOCK"; }
s_trim_true_nofdpre() { KRUN_NO_FDPREGROW=1 krun_true "$TRIM"; }
s_trim_redir_true()   { PRE="/krun-redir 3" krun_true "$TRIM"; }   # stdout-race workaround (see NOTES.md)
s_trimnd_bwrap_ws()   { krun_bwrap_ws "$TRIMND"; }
s_trimnd_true_m128()  { MEM=128 krun_true "$TRIMND"; }

# name:function. The first four are the spike's required scenarios; the rest are comparisons.
ALL="krun-stock-true:s_stock_true krun-trim-true:s_trim_true krun-trim-ws:s_trim_ws krun-trim-bwrap-ws:s_trim_bwrap_ws
krun-stock-ws:s_stock_ws krun-stock-bwrap-ws:s_stock_bwrap_ws krun-trimnd-true:s_trimnd_true krun-trimnd-ws:s_trimnd_ws
krun-stock-true-nofdpre:s_stock_true_nofdpre krun-trim-true-nofdpre:s_trim_true_nofdpre
krun-trim-redir-true:s_trim_redir_true krun-trimnd-bwrap-ws:s_trimnd_bwrap_ws krun-trimnd-true-m128:s_trimnd_true_m128"

pct() { # pct <p> : reads microseconds on stdin, prints ms (nearest-rank; p=50 gives the mean of the two middles for even n)
  sort -n | awk -v p="$1" '{a[NR]=$1} END {
    if (NR == 0) { print "NA"; exit }
    if (p == 50) { m = (NR % 2) ? a[(NR+1)/2] : (a[NR/2] + a[NR/2+1]) / 2 }
    else { i = int((p * NR + 99) / 100); if (i < 1) i = 1; m = a[i] }
    printf "%.1f", m / 1000 }'
}

bench() {
  local name=$1 fn=$2 i out fail=0
  local -a st=() ex=()
  for ((i = 0; i < WARM; i++)); do $fn >/dev/null 2>&1 </dev/null; done
  for ((i = 0; i < RUNS; i++)); do
    out=$($fn 2>/dev/null </dev/null)
    read -r s e sc ec <<<"$out"
    if [ -z "${s:-}" ] || [ "$s" -lt 0 ] || [ "${sc:-1}" != 0 ] || [ "${ec:-1}" != 0 ]; then fail=$((fail + 1)); continue; fi
    st+=("$s"); ex+=("$e")
  done
  printf '%s status_median_ms=%s status_p90_ms=%s exit_median_ms=%s exit_p90_ms=%s runs=%d' "$name" \
    "$(printf '%s\n' "${st[@]}" | pct 50)" "$(printf '%s\n' "${st[@]}" | pct 90)" \
    "$(printf '%s\n' "${ex[@]}" | pct 50)" "$(printf '%s\n' "${ex[@]}" | pct 90)" "${#st[@]}"
  [ $fail -gt 0 ] && printf ' failures=%d' "$fail"
  printf '\n'
}

want=" $* "
for entry in $ALL; do
  name=${entry%%:*}; fn=${entry#*:}
  if [ $# -eq 0 ] || [[ $want == *" $name "* ]]; then bench "$name" "$fn"; fi
done
