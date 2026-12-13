#!/usr/bin/env bash
# bench-hybrid.sh: real workloads on HYBRID workspace layouts in Cloud Hypervisor.
#
# The source tree is always live on virtiofs (virtiofsd --cache=auto, plus --writeback
# when SRC_WB=1). Default SRC_WB=0: every VM layout name then gets "-nowb".
# NOTE: --writeback breaks liveness: the guest keeps its cached file size, so a host
# in-place edit that changes the size is never seen (bridge/wbcheck.sh). Use SRC_WB=0 for live.
# The heavy output dirs of each workload get a different backing per layout:
#   host     bash on the host (reference)
#   vfs      no hybrid: outputs on the same live share (round 2 chv-auto-wb)
#   tmpfs    (a) guest tmpfs mounted over each output dir
#   ext4     (b) sparse raw image (ext4nj: ext4 without a journal), new per run (mkfs on the host, not timed),
#   xfs          virtio-blk /dev/vdb, mounted in the guest, bind-mounted over each output dir
#   vfs2     (c) second virtiofsd (--cache=always --writeback) on a host dir
#                outside the workspace, bind-mounted over each output dir
#   overlay  (d) guest overlayfs over the WHOLE workspace: lower = live share,
#                upper = guest tmpfs. Guest writes never reach the host.
#
# Output dirs per workload group:
#   zig   flong/.zig-cache flong/zig-out
#   cargo crate/target
#   npm   npmproj/node_modules
#   git   (none: the git rows show what a hybrid does NOT fix)
#
# Metrics (in-guest wall time of the command only; VM boot and mounts not included):
#   zig_build cargo_build npm_ci npm_rm git_status git_status_warm
# npm_rm is "remove the CONTENTS of node_modules" on every layout (also host),
# because a mount point itself cannot be removed.
#
# Env: RUNS=5 WORKLOADS="zig cargo npm git" LAYOUTS="host vfs tmpfs ext4 xfs vfs2 overlay"
#      LOAD=1 (stress-ng -c 12 for the whole bench) CPUS=4 MEM_MIB=8192 KEEP_LOGS=1 VERBOSE=1
#      IMG_GIB=32 (sparse scratch image size)
# Output: "<workload> <layout> median_s=<n> min_s=<n> runs=<n>" (+ " fail=<n>")
set -u
HB=/tmp/claude-1000/s/399488573919/scratchpad/microvm/hybrid
R2=/tmp/claude-1000/s/399488573919/scratchpad/microvm/workspace
WS=$HB/ws
OUT2=$HB/run/out2
OUT=${OUT:-$HB/run/bench}
RUNS=${RUNS:-5}
WORKLOADS=${WORKLOADS:-zig cargo npm git}
LAYOUTS=${LAYOUTS:-host vfs tmpfs ext4 xfs vfs2 overlay}
CPUS=${CPUS:-4}
MEM_MIB=${MEM_MIB:-8192}
IMG_GIB=${IMG_GIB:-32}
SRC_WB=${SRC_WB:-0}
SFX=; [ "$SRC_WB" = 1 ] || SFX=-nowb
SRCWB=(--writeback); [ "$SRC_WB" = 1 ] || SRCWB=()
HANG=${HANG:-900}   # hang guard per run (benchmark only)

ENV=/nix/store/i44fa3973szclz8zzqsqb56c1xkljj86-ws-guest-env
KERNEL=$HB/out/vmlinux               # round 2 workload kernel + ext4 + xfs (kconf/hybrid.config)
ROOTIMG=$R2/guest/root.erofs          # round 2 guest root (read only)
CHV=/nix/store/x8y21drd4pwn2sy3v4pg06rn1hjd5zxn-cloud-hypervisor-53.1/bin/cloud-hypervisor
VFSD=/nix/store/id6aapqvdg7x73qja8vjnwp5ssiwg5m7-virtiofsd-1.13.3/bin/virtiofsd
STRESS=/nix/store/a36iyw0ak8lqvpaqxnbs7v4v50pn4p79-stress-ng-0.21.01/bin/stress-ng
MKEXT4=/run/current-system/sw/bin/mkfs.ext4
MKXFS=/nix/store/lbvz6sf0l1y3abgv158z9ywpb117s2wc-xfsprogs-6.19.0-bin/bin/mkfs.xfs
CMDLINE_BASE="console=ttyS0 quiet root=/dev/vda rootfstype=erofs ro init=/init WS_FS=virtiofs WS_OPTS= WS_RUN=.hybrid/layout.sh"

for f in "$ENV/bin/bash" "$KERNEL" "$ROOTIMG" "$CHV" "$VFSD" "$STRESS" "$MKEXT4" "$MKXFS"; do
  [ -e "$f" ] || { echo "missing: $f (see NOTES.md)" >&2; exit 1; }
done
mkdir -p "$OUT" "$OUT2" "$WS/.hybrid"

STRESS_PID=
cleanup() { [ -n "$STRESS_PID" ] && kill "$STRESS_PID" 2>/dev/null; wait 2>/dev/null; }
trap cleanup EXIT
if [ "${LOAD:-0}" = 1 ]; then
  "$STRESS" -c 12 --quiet &
  STRESS_PID=$!
  sleep 1
  echo "# LOAD=1: stress-ng -c 12 running (pid $STRESS_PID)"
fi

outdirs() {
  case $1 in
    zig) echo flong/.zig-cache flong/zig-out ;;
    cargo) echo crate/target ;;
    npm) echo npmproj/node_modules ;;
    git) ;;
  esac
}

# ---- guest side: layout.sh sets up the mounts, then runs run.sh ----
cat > "$WS/.hybrid/layout.sh" <<'EOF'
# Runs as root in the guest from /init.sh, with the live share on /ws.
L=$HY_LAYOUT
s=$EPOCHREALTIME
bindall() { # $1 = local root
  local i=0 d
  for d in ${HY_DIRS//,/ }; do
    mkdir -p "$1/o$i" "/ws/$d" && mount --bind "$1/o$i" "/ws/$d" || echo "@@FAIL bind $d"
    i=$((i+1))
  done
}
case $L in
  vfs) ;;
  tmpfs) for d in ${HY_DIRS//,/ }; do mkdir -p "/ws/$d" && mount -t tmpfs -o mode=755 tmpfs "/ws/$d" || echo "@@FAIL tmpfs $d"; done ;;
  ext4|ext4nj|xfs) mkdir -p /run/scratch && mount -t ${L%nj} -o noatime /dev/vdb /run/scratch || echo "@@FAIL mount vdb"; bindall /run/scratch ;;
  vfs2) mkdir -p /run/out && mount -t virtiofs out /run/out || echo "@@FAIL mount out"; bindall /run/out ;;
  overlay)
    mkdir -p /run/ovl/lower /run/ovl/rw
    mount --move /ws /run/ovl/lower || echo "@@FAIL move"
    mount -t tmpfs -o mode=755 tmpfs /run/ovl/rw
    mkdir -p /run/ovl/rw/upper /run/ovl/rw/work
    mount -t overlay overlay -o lowerdir=/run/ovl/lower,upperdir=/run/ovl/rw/upper,workdir=/run/ovl/rw/work /ws || echo "@@FAIL overlay" ;;
esac
awk -v s=$s -v e=$EPOCHREALTIME 'BEGIN{printf "@@T setup %.4f\n", e-s}'
W=/ws bash /ws/.hybrid/run.sh
EOF

write_run() {
  local g=$1
  cat > "$WS/.hybrid/run.sh" <<EOF
W=\${W:-/ws}
export PATH=$ENV/bin HOME=\${HOME:-/tmp/home} LANG=C
mkdir -p "\$HOME"
export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=safe.directory GIT_CONFIG_VALUE_0='*'
export NIX_CFLAGS_COMPILE="-isystem $ENV/include" NIX_LDFLAGS="-L$ENV/lib"
LOG=\${TMPDIR:-/tmp}/wl.\$\$.log
T() {
  local n=\$1; shift
  local s=\$EPOCHREALTIME
  "\$@" >>"\$LOG" 2>&1
  local rc=\$?
  local e=\$EPOCHREALTIME
  if [ \$rc = 0 ]; then awk -v s=\$s -v e=\$e -v n=\$n 'BEGIN{printf "@@T %s %.3f\n", n, e-s}'
  else echo "@@FAIL \$n rc=\$rc"; tail -n 15 "\$LOG"; fi
}
rmc() { find "\$1" -mindepth 1 -maxdepth 1 -exec rm -rf {} +; }
case $g in
  zig)
    cd "\$W/flong" || exit 1
    export ZIG_GLOBAL_CACHE_DIR="\$W/zgc"
    T zig_build zig build -Dset=launcher -Dself=/x -Dtini=/x -Dbwrap=/x -Dpasta=/x -Dnewuidmap=/x -Dnewgidmap=/x -Dcache=/x -Dseccomp=/x ;;
  git)
    cd "\$W/nixpkgs" || exit 1
    T git_status git status
    T git_status_warm git status ;;
  cargo)
    cd "\$W/crate" || exit 1
    export CARGO_HOME="\$W/cargo-home"
    T cargo_build cargo build ;;
  npm)
    cd "\$W/npmproj" || exit 1
    mkdir -p node_modules
    T npm_ci npm ci --offline --cache "\$W/npm-cache" --ignore-scripts --no-audit --no-fund --loglevel=error
    T npm_rm rmc node_modules ;;
esac
exit 0
EOF
}

reset_group() { # host side, not timed
  local d
  for d in $(outdirs $1); do rm -rf "${WS:?}/$d"; done
  rm -rf "${OUT2:?}" && mkdir -p "$OUT2"
}

run_one() { # <group> <layout> <log>
  local g=$1 l=$2 log=$3 rd=$HB/run/r.$$
  mkdir -p "$rd"; rm -f "$rd/vfs.sock" "$rd/out.sock" "$rd/scratch.img" "$log"
  local dirs; dirs=$(outdirs $g | tr ' ' ',')
  if [ $l = host ]; then
    env -i PATH="$ENV/bin" HOME="$rd/home" TMPDIR="$rd" W="$WS" timeout $HANG "$ENV/bin/bash" "$WS/.hybrid/run.sh" > "$log" 2>&1
    return
  fi
  local devs=() pids=()
  "$VFSD" --socket-path="$rd/vfs.sock" --shared-dir="$WS" --cache=auto "${SRCWB[@]}" --sandbox=namespace --log-level=error 2>"$rd/vfsd.err" &
  pids+=($!)
  devs+=(--fs tag=ws,socket="$rd/vfs.sock")
  case $l in
    ext4|ext4nj|xfs)
      truncate -s ${IMG_GIB}G "$rd/scratch.img"
      local s=$EPOCHREALTIME
      if [ $l = ext4 ]; then "$MKEXT4" -q -F -E lazy_itable_init=1,lazy_journal_init=1 "$rd/scratch.img"
      elif [ $l = ext4nj ]; then "$MKEXT4" -q -F -O ^has_journal -E lazy_itable_init=1 "$rd/scratch.img"
      else "$MKXFS" -q -f "$rd/scratch.img"; fi
      awk -v s=$s -v e=$EPOCHREALTIME -v l=$l 'BEGIN{printf "@@MKFS %s %.4f\n", l, e-s}' >> "$OUT/mkfs.txt"
      devs+=(--disk path="$rd/scratch.img",image_type=raw) ;;
    vfs2)
      "$VFSD" --socket-path="$rd/out.sock" --shared-dir="$OUT2" --cache=always --writeback --sandbox=namespace --log-level=error 2>"$rd/vfsd2.err" &
      pids+=($!)
      devs+=(--fs tag=out,socket="$rd/out.sock") ;;
  esac
  while [ ! -S "$rd/vfs.sock" ] || { [ $l = vfs2 ] && [ ! -S "$rd/out.sock" ]; }; do sleep 0.01; done
  timeout $HANG "$CHV" --kernel "$KERNEL" --cmdline "$CMDLINE_BASE HY_LAYOUT=$l HY_DIRS=$dirs" \
    --disk path="$ROOTIMG",readonly=on,image_type=raw "${devs[@]}" --cpus boot=$CPUS --memory size=${MEM_MIB}M,shared=on \
    --serial file="$log" --console off > "$rd/vmm.out" 2>&1
  wait "${pids[@]}" 2>/dev/null
  rm -f "$rd/scratch.img"
}

declare -A VALS FAILS
stat_line() {
  printf '%s\n' "$@" | sort -g | awk '{a[NR]=$1} END{ if (NR==0) {print "nan nan"; exit}
    m = (NR%2) ? a[(NR+1)/2] : (a[NR/2]+a[NR/2+1])/2; printf "%.3f %.3f\n", m, a[1] }'
}
metrics_of() {
  case $1 in
    zig) echo zig_build ;; git) echo git_status git_status_warm ;;
    cargo) echo cargo_build ;; npm) echo npm_ci npm_rm ;;
  esac
}

for g in $WORKLOADS; do
  write_run $g
  # one untimed warm-up of the host page cache
  reset_group $g; run_one $g host "$OUT/warm.$g.log"
  for ((i = 1; i <= RUNS; i++)); do
    for l in $LAYOUTS; do
      reset_group $g
      log="$OUT/$g.$l.$i.log"
      run_one $g $l "$log"
      for m in $(metrics_of $g) setup; do
        v=$(awk -v m=$m '$1=="@@T" && $2==m {print $3}' "$log" | tr -d '\r' | tail -n 1)
        [ $m = setup ] && { [ -n "$v" ] && VALS[setup.$g.$l]+="$v "; continue; }
        if [ -n "$v" ]; then VALS[$m.$l]+="$v "; else FAILS[$m.$l]=$(( ${FAILS[$m.$l]:-0} + 1 )); fi
      done
      [ "${VERBOSE:-0}" = 1 ] && grep -a '@@' "$log" | sed "s/^/# $g $l run $i: /"
    done
  done
  reset_group $g
  for m in $(metrics_of $g); do
    for l in $LAYOUTS; do
      vals=${VALS[$m.$l]:-}
      read -r med min <<< "$(stat_line $vals)"
      ln=$l; [ $l = host ] || ln=$l$SFX
      line="$m $ln median_s=$med min_s=$min runs=$(wc -w <<< "$vals")"
      [ -n "${FAILS[$m.$l]:-}" ] && line+=" fail=${FAILS[$m.$l]}"
      echo "$line"
    done
  done
  for l in $LAYOUTS; do
    [ -n "${VALS[setup.$g.$l]:-}" ] && echo "# setup $g $l$SFX median_s=$(stat_line ${VALS[setup.$g.$l]} | cut -d' ' -f1)"
  done
done
[ -s "$OUT/mkfs.txt" ] && awk '{n[$2]++; s[$2]+=$3} END{for (k in n) printf "# mkfs %s mean_s=%.4f n=%d\n", k, s[k]/n[k], n[k]}' "$OUT/mkfs.txt" && rm -f "$OUT/mkfs.txt"
[ "${KEEP_LOGS:-0}" = 1 ] || rm -f "$OUT"/*.log
rm -rf "${HB:?}/run/r.$$"
