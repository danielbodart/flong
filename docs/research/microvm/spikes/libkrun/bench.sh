#!/usr/bin/env bash
# libkrun spike benchmark. No sudo. Needs /dev/kvm rw.
# For each scenario: 2 warm-up runs, then RUNS timed runs of a guest whose entrypoint is `true`.
# Timing: process start of the VMM (or its wrapper) until it exits, date +%s%N.
# Output: "<scenario> median_ms=<n> p90_ms=<n> runs=<RUNS>"
# Usage: bench.sh [scenario...]   (default: all). RUNS=3 bench.sh for a smoke test.
set -u
D=/tmp/claude-1000/s/399488573919/scratchpad/microvm/libkrun
RUNS=${RUNS:-20}
WARM=2
ROOT=$D/rootA                       # Nix closure (bash+coreutils) copied with nix copy, plus /bin symlink
ROOTC=$D/rootC                      # copy of rootA for crun (crun writes /.krun_config.json into it)
WS=$D/ws                            # host workspace dir
ENVP=/nix/store/k5y3qr5h8rgflm3z0a551m1vvswbcmmy-krun-guest-env
BWRAP=/nix/store/dk88liwfgr1c3zgv1ic54kd01x58if5q-bubblewrap-0.13.1/bin/bwrap
CRUN=/nix/store/nkj6sr1g782zssq1v42yz86rmafninwx-crun-1.27.1/bin/krun
MUVM=/nix/store/fc9n6g0ksg2h1qfs536paj1dvdsnm4g4-muvm-0.6.0/bin/muvm
PASST_BIN=/nix/store/sxwdx65n3c5klblpy3l3mc7g4zanb04b-passt-2025_09_19.623dbf6/bin

run_krun_true()      { "$D/krun-run" "$ROOT" -c 1 -m 512 -- /bin/true; }
run_krun_ws()        { "$D/krun-run" "$ROOT" -c 1 -m 512 -v "work=$WS" -- /krun-mnt work:/work + /bin/true; }
run_krun_zig()       { "$D/krun-zig" "$ROOT" /bin/true; }
run_krun_bwrap_ws()  { "$BWRAP" --ro-bind /nix /nix --dev /dev --dev-bind /dev/kvm /dev/kvm --proc /proc --tmpfs /tmp \
                         --overlay-src "$ROOT" --tmp-overlay /vmroot --bind "$WS" /vmroot/work \
                         --ro-bind "$D/krun-run" /krun-run --unshare-all --die-with-parent \
                         /krun-run /vmroot -c 1 -m 512 -- /bin/true; }
run_krun_erofs()     { "$D/krun-disk" "$D/root.erofs" erofs -- /bin/true; }
run_krun_erofs_ws()  { "$D/krun-disk" "$D/root.erofs" erofs "$WS" -- /krun-mnt work:/root + /bin/true; }
run_crun_krun()      { rm -f "$ROOTC/.krun_config.json"; "$CRUN" --root "$D/crunstate" run --bundle "$D/bundle-true" "b$$-$RANDOM$RANDOM"; }
run_muvm()           { PATH=$PASST_BIN:$PATH "$MUVM" -c 0 --mem=512 -- "$ENVP/bin/true" >/dev/null 2>&1; }

# name:function
ALL="krun-true:run_krun_true krun-true-virtiofs-workspace:run_krun_ws krun-zig-true:run_krun_zig krun-bwrap-overlay-workspace:run_krun_bwrap_ws krun-erofs-root:run_krun_erofs krun-erofs-root-virtiofs-workspace:run_krun_erofs_ws crun-krun-true:run_crun_krun muvm-true:run_muvm"

bench() {
  local name=$1 fn=$2 i t0 t1 rc fail=0
  local -a ts=()
  for ((i = 0; i < WARM; i++)); do $fn >/dev/null 2>&1 </dev/null; done
  for ((i = 0; i < RUNS; i++)); do
    t0=$(date +%s%N)
    $fn >/dev/null 2>&1 </dev/null; rc=$?
    t1=$(date +%s%N)
    [ $rc -ne 0 ] && fail=$((fail + 1))
    ts+=($(( (t1 - t0) / 1000 )))   # microseconds
  done
  local sorted; sorted=$(printf '%s\n' "${ts[@]}" | sort -n)
  local n=${#ts[@]}
  local med p90
  if (( n % 2 )); then med=$(sed -n "$(( n / 2 + 1 ))p" <<<"$sorted")
  else local a b; a=$(sed -n "$(( n / 2 ))p" <<<"$sorted"); b=$(sed -n "$(( n / 2 + 1 ))p" <<<"$sorted"); med=$(( (a + b) / 2 )); fi
  p90=$(sed -n "$(( (9 * n + 9) / 10 ))p" <<<"$sorted")
  printf '%s median_ms=%s p90_ms=%s runs=%d' "$name" \
    "$(awk -v u="$med" 'BEGIN{printf "%.1f", u/1000}')" "$(awk -v u="$p90" 'BEGIN{printf "%.1f", u/1000}')" "$n"
  [ $fail -gt 0 ] && printf ' failures=%d' "$fail"
  printf '\n'
}

mkdir -p "$D/crunstate"
want=" $* "
for entry in $ALL; do
  name=${entry%%:*}; fn=${entry#*:}
  if [ $# -eq 0 ] || [[ $want == *" $name "* ]]; then bench "$name" "$fn"; fi
done
