#!/usr/bin/env bash
# bench-workload.sh (zigkvm-vfs copy of round 2's workspace/bench-workload.sh): real workloads on a
# LIVE workspace, per transport. New here: the zvfs-* transports (zigkvm-vfs + virtiofsd) and CHV
# controls with the same virtiofsd flags (writeback + uid squash), so both run in one session.
# The workspace is a private copy in zigkvm-vfs/ws. The guest root image and CHV kernel are round 2's (read only).
#
# Workload groups and the metrics they print:
#   zig    zig_build          zig build -Dset=launcher of a flong copy (warm global cache)
#   git    git_status         git status on a nixpkgs clone, cold guest caches
#          git_status_warm    the same again in the same VM
#          git_log_stat       git log --stat -200
#   cargo  cargo_build        offline cargo build (debug) of a crate with 33 vendored deps
#   npm    npm_ci             npm ci --offline --ignore-scripts (378 packages, ~13k files)
#          npm_rm             rm -rf node_modules
#
# Transports:
#   host host4 bwrap
#   chv-auto chv-always chv-never chv-metadata chv-auto-wb chv-always-wb chv-auto-tp8 chv-tmpfs
#   chv-auto-squash (not in the default list: cache=auto + uid squash, so non-root guest users can write)
#   chv-auto-wb-sq       CHV, cache=auto --writeback + uid squash, memfd RAM (as round 2)
#   chv-auto-wb-sq-huge  the same with guest RAM on a huge=always tmpfs (in unshare -Urm)
#   zvfs-auto-wb-sq      zigkvm-vfs, virtiofsd cache=auto --writeback + squash, huge-tmpfs RAM, erofs root
#                        on the VMM's read-only virtio-blk, initramfs init (out/winit.cpio) mounts it
#   zvfs-always-wb-sq    the same with cache=always
#   zvfs-auto-wb-sec     the "secure" mode: VMM and virtiofsd in one unshare -Urm (dan = uid 0),
#                        --modcaps=-dac_override:-dac_read_search --inode-file-handles=never, squash to dan
#   krun krun-dax
#   qemu-9p-mmap qemu-9p-loose qemu-9p-none (not in the default list: zig and git hang on 9p, see NOTES.md)
#
# Each VM run boots a fresh VM (cold guest caches, warm host page cache). The
# time is measured INSIDE the guest around the workload command (bash
# EPOCHREALTIME), so VM boot and teardown are not in the numbers.
#
# Env (all optional):
#   RUNS=5            measured runs per workload x transport
#   WARMUP=1          1: one untimed run of each group on host and chv-auto first
#   WORKLOADS="zig git cargo npm"
#   TRANSPORTS="..."  default: all of the above
#   LOAD=1            run "stress-ng -c 12" on the host for the whole bench
#   CPUS=4 MEM_MIB=8192   guest size
#   ZK_EXTRA="..."   extra zigkvm-vfs flags for the zvfs-* transports (e.g. --no-ack-ioeventfd)
#   KEEP_LOGS=1       keep per-run logs in $OUT
#
# Output, one line per metric x transport:
#   <workload> <transport> median_s=<n> min_s=<n> runs=<n>
# A failed run is not counted; "fail=<n>" is added to the line when any run failed.
set -u
B=/tmp/claude-1000/s/399488573919/scratchpad/microvm/workspace   # round 2 (read only: image, kernel, tools)
D=/tmp/claude-1000/s/399488573919/scratchpad/microvm/zigkvm-vfs
WS=$D/ws
OUT=${OUT:-$D/run/bench}
RUNS=${RUNS:-5}
WARMUP=${WARMUP:-1}
WORKLOADS=${WORKLOADS:-zig git cargo npm}
TRANSPORTS=${TRANSPORTS:-host chv-auto-wb-sq chv-auto-wb-sq-huge zvfs-auto-wb-sq zvfs-always-wb-sq zvfs-auto-wb-sec}
CPUS=${CPUS:-4}
MEM_MIB=${MEM_MIB:-8192}

ENV=/nix/store/i44fa3973szclz8zzqsqb56c1xkljj86-ws-guest-env
export PATH=$ENV/bin:$PATH
KERNEL=$B/out/vmlinux
ROOTIMG=$B/guest/root.erofs
ETC=$B/guest/stage/etc
CHV=/nix/store/x8y21drd4pwn2sy3v4pg06rn1hjd5zxn-cloud-hypervisor-53.1/bin/cloud-hypervisor
VFSD=/nix/store/id6aapqvdg7x73qja8vjnwp5ssiwg5m7-virtiofsd-1.13.3/bin/virtiofsd
QEMUD=/nix/store/4y4zn1kls8bn0s3ivjc3nphjrlrvf8rf-qemu-host-cpu-only-10.2.4
KRUN=$B/tools/krun-ws
BWRAP=/nix/store/1hdv13fdl67zzkjaydylpmnlxvfmcgf2-bubblewrap-0.12.0/bin/bwrap
STRESS=/nix/store/a36iyw0ak8lqvpaqxnbs7v4v50pn4p79-stress-ng-0.21.01/bin/stress-ng
TASKSET=/run/current-system/sw/bin/taskset
HANG=${HANG:-900}   # hang guard per run, seconds (benchmark only)
CMDLINE_BASE="console=ttyS0 quiet root=/dev/vda rootfstype=erofs ro init=/init"

ZK=$D/out/zigkvm
ZKERNEL=$D/out/kernel-workload/vmlinux.stripped
ZINITRD=$D/out/winit.cpio
INHUGE=$D/tools/inhuge.sh
SQ=(--translate-uid=squash-guest:0:1000:65536 --translate-gid=squash-guest:0:100:65536)
SQH="--translate-uid=squash-guest:0:0:65536 --translate-uid=host:0:1000:1 --translate-gid=squash-guest:0:0:65536 --translate-gid=host:0:100:1"
mkdir -p "$OUT" "$D/run"
for f in "$ENV/bin/bash" "$KERNEL" "$ROOTIMG" "$CHV" "$VFSD" "$BWRAP" "$STRESS" "$ZK" "$ZKERNEL" "$ZINITRD"; do
  [ -e "$f" ] || { echo "missing: $f (see NOTES.md, Rebuild)" >&2; exit 1; }
done

STRESS_PID=
cleanup() { [ -n "$STRESS_PID" ] && kill "$STRESS_PID" 2>/dev/null; wait 2>/dev/null; }
trap cleanup EXIT
if [ "${LOAD:-0}" = 1 ] && [ "${BW_LIB:-0}" != 1 ]; then
  "$STRESS" -c 12 --quiet &
  STRESS_PID=$!
  sleep 1
  echo "# LOAD=1: stress-ng -c 12 running (pid $STRESS_PID)"
fi

# ---- the script that runs in the guest (or on the host) ----
# $1 = group. It runs under bash with W set to the workspace root.
write_run() {
  local g=$1
  cat > "$WS/.vmbench/run.sh" <<EOF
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
case $g in
  zig)
    cd "\$W/flong" || exit 1
    export ZIG_GLOBAL_CACHE_DIR="\$W/zgc"
    T zig_build zig build -Dset=launcher -Dself=/x -Dtini=/x -Dbwrap=/x -Dpasta=/x -Dnewuidmap=/x -Dnewgidmap=/x -Dcache=/x -Dseccomp=/x ;;
  git)
    cd "\$W/nixpkgs" || exit 1
    [ -n "\${WS_REFRESH:-}" ] && git update-index -q --refresh >/dev/null 2>&1
    T git_status git status
    T git_status_warm git status
    T git_log_stat git log --stat -200 ;;
  cargo)
    cd "\$W/crate" || exit 1
    export CARGO_HOME="\$W/cargo-home"
    T cargo_build cargo build ;;
  npm)
    cd "\$W/npmproj" || exit 1
    T npm_ci npm ci --offline --cache "\$W/npm-cache" --ignore-scripts --no-audit --no-fund --loglevel=error
    T npm_rm rm -rf node_modules ;;
esac
exit 0
EOF
}

# Host-side reset before each run (not timed).
reset_group() {
  case $1 in
    zig) rm -rf "$WS/flong/.zig-cache" "$WS/flong/zig-out" ;;
    git) : ;;
    cargo) rm -rf "$WS/crate/target" ;;
    npm) rm -rf "$WS/npmproj/node_modules" ;;
  esac
}

copy_list() {
  case $1 in
    zig) echo flong,zgc ;;
    git) echo nixpkgs ;;
    cargo) echo crate,cargo-home ;;
    npm) echo npmproj,npm-cache ;;
  esac
}

# run_one <group> <transport> <logfile>: runs once; the @@ lines end up in logfile.
run_one() {
  local g=$1 t=$2 log=$3 rd=$D/run/r.$$
  mkdir -p "$rd"; rm -f "$rd"/*.sock "$log"
  local hostenv=(env -i PATH="$ENV/bin" HOME="$rd/home" TMPDIR="$rd")
  case $t in
    host)  "${hostenv[@]}" W="$WS" timeout $HANG "$ENV/bin/bash" "$WS/.vmbench/run.sh" > "$log" 2>&1 ;;
    host4) "${hostenv[@]}" W="$WS" timeout $HANG "$TASKSET" -c 0,2,4,6 "$ENV/bin/bash" "$WS/.vmbench/run.sh" > "$log" 2>&1 ;;
    bwrap)
      timeout $HANG "$BWRAP" --unshare-all --die-with-parent --ro-bind /nix /nix --ro-bind "$ETC" /etc \
        --symlink "$ENV/bin" /bin --symlink "$ENV/bin/env" /usr/bin/env --bind "$WS" /ws \
        --tmpfs /tmp --proc /proc --dev /dev --chdir /ws \
        "$ENV/bin/env" -i PATH="$ENV/bin" HOME=/tmp/home W=/ws "$ENV/bin/bash" /ws/.vmbench/run.sh > "$log" 2>&1 ;;
    chv-auto-wb-sq|chv-auto-wb-sq-huge)
      # A unique socket per run: a killed virtiofsd's sandbox child can still hold the old pid-file lock.
      local vs=$rd/v$RANDOM.sock
      "$VFSD" --socket-path="$vs" --shared-dir="$WS" --cache=auto --writeback "${SQ[@]}" --sandbox=namespace --log-level=error 2>"$rd/vfsd.err" &
      local vp=$!
      while [ ! -S "$vs" ]; do kill -0 $vp 2>/dev/null || { echo "@@FAIL virtiofsd" > "$log"; return 1; }; sleep 0.01; done
      if [ $t = chv-auto-wb-sq ]; then
        timeout $HANG "$CHV" --kernel "$KERNEL" --cmdline "$CMDLINE_BASE WS_FS=virtiofs" \
          --disk path="$ROOTIMG",readonly=on,image_type=raw --cpus boot=$CPUS --memory size=${MEM_MIB}M,shared=on \
          --fs tag=ws,socket="$vs" --serial file="$log" --console off > "$rd/vmm.out" 2>&1
      else
        HUGE=$rd/hugemnt MKFILE=mem SIZE_MIB=$MEM_MIB timeout $HANG unshare -Urm "$INHUGE" "$CHV" --kernel "$KERNEL" --cmdline "$CMDLINE_BASE WS_FS=virtiofs" \
          --disk path="$ROOTIMG",readonly=on,image_type=raw --cpus boot=$CPUS \
          --memory size=0 --memory-zone id=m0,size=${MEM_MIB}M,file="$rd/hugemnt/mem",shared=on \
          --fs tag=ws,socket="$vs" --serial file="$log" --console off > "$rd/vmm.out" 2>&1
      fi
      kill $vp 2>/dev/null; wait $vp 2>/dev/null ;;  # kill: no hang when the VMM failed before it connected
    zvfs-auto-wb-sq|zvfs-always-wb-sq)
      local cache=auto vs=$rd/v$RANDOM.sock
      [ $t = zvfs-always-wb-sq ] && cache=always
      "$VFSD" --socket-path="$vs" --shared-dir="$WS" --cache=$cache --writeback "${SQ[@]}" --sandbox=namespace --log-level=error 2>"$rd/vfsd.err" &
      local vp=$!
      while [ ! -S "$vs" ]; do kill -0 $vp 2>/dev/null || { echo "@@FAIL virtiofsd" > "$log"; return 1; }; sleep 0.01; done
      HUGE=$rd/hugemnt timeout $HANG unshare -Urm "$INHUGE" "$ZK" --cpus $CPUS --mem $MEM_MIB --irq nopit --memfile "$rd/hugemnt/ram" \
        --blk "$ROOTIMG" --fs-socket "$vs" ${ZK_EXTRA:-} --cmdline "WS_FS=virtiofs" "$ZKERNEL" "$ZINITRD" > "$rd/vmm.out" 3>/dev/null 2>"$log"
      kill $vp 2>/dev/null; wait $vp 2>/dev/null ;;
    zvfs-auto-wb-sec)
      local va=() a
      for a in --shared-dir="$WS" --cache=auto --writeback --sandbox=namespace --modcaps=-dac_override:-dac_read_search \
               --inode-file-handles=never $SQH --log-level=error; do va+=(--vfsd-arg "$a"); done
      HUGE=$rd/hugemnt timeout $HANG unshare -Urm "$INHUGE" "$ZK" --cpus $CPUS --mem $MEM_MIB --irq nopit --memfile "$rd/hugemnt/ram" \
        --blk "$ROOTIMG" --virtiofsd "$VFSD" "${va[@]}" ${ZK_EXTRA:-} --cmdline "WS_FS=virtiofs" "$ZKERNEL" "$ZINITRD" > "$rd/vmm.out" 3>/dev/null 2>"$log" ;;
    chv-*)
      local cache=auto extra=() fsenv="WS_FS=virtiofs"
      case $t in
        chv-auto) ;;
        chv-always) cache=always ;;
        chv-never) cache=never; extra=(--allow-mmap) ;;
        chv-metadata) cache=metadata; extra=(--allow-mmap) ;;
        chv-auto-wb) extra=(--writeback) ;;
        chv-always-wb) cache=always; extra=(--writeback) ;;
        chv-auto-tp8) extra=(--thread-pool-size=8) ;;
        chv-auto-squash) extra=(--translate-uid=squash-guest:0:1000:65536 --translate-gid=squash-guest:0:100:65536) ;;
        chv-tmpfs) fsenv="WS_FS=virtiofs-copy WS_COPY=$(copy_list "$g") WS_REFRESH=1" ;;
        *) echo "unknown transport $t" >&2; return 1 ;;
      esac
      "$VFSD" --socket-path="$rd/vfs.sock" --shared-dir="$WS" --cache=$cache --sandbox=namespace --log-level=error "${extra[@]}" 2>"$rd/vfsd.err" &
      local vp=$!
      while [ ! -S "$rd/vfs.sock" ]; do kill -0 $vp 2>/dev/null || { echo "@@FAIL virtiofsd" > "$log"; return 1; }; sleep 0.01; done
      timeout $HANG "$CHV" --kernel "$KERNEL" --cmdline "$CMDLINE_BASE $fsenv" \
        --disk path="$ROOTIMG",readonly=on,image_type=raw --cpus boot=$CPUS --memory size=${MEM_MIB}M,shared=on \
        --fs tag=ws,socket="$rd/vfs.sock" --serial file="$log" --console off > "$rd/vmm.out" 2>&1
      wait $vp 2>/dev/null ;;
    krun|krun-dax)
      local dax=0 opts=dax=never
      [ $t = krun-dax ] && { dax=2048; opts=dax=always; }
      timeout $HANG "$KRUN" "$ROOTIMG" "$WS" $CPUS $MEM_MIB $dax -- WS_FS=virtiofs WS_OPTS=$opts > "$log" 2>&1 ;;
    qemu-9p-*)
      local c=${t#qemu-9p-}
      timeout $HANG "$QEMUD/bin/qemu-system-x86_64" -M microvm -enable-kvm -cpu host -smp $CPUS -m ${MEM_MIB}M \
        -nodefaults -no-user-config -display none -bios "$QEMUD/share/qemu/qboot.rom" \
        -kernel "$KERNEL" -append "$CMDLINE_BASE WS_FS=9p WS_OPTS=trans=virtio,version=9p2000.L,msize=${MSIZE:-512000},cache=$c" \
        -drive id=r,file="$ROOTIMG",format=raw,if=none,readonly=on -device virtio-blk-device,drive=r \
        -fsdev local,id=f0,path="$WS",security_model=none -device virtio-9p-device,fsdev=f0,mount_tag=ws \
        -serial file:"$log" -no-reboot > "$rd/vmm.out" 2>&1 ;;
    *) echo "unknown transport $t" >&2; return 1 ;;
  esac
}

# check-correctness.sh sources this file with BW_LIB=1 for the functions only.
[ "${BW_LIB:-0}" = 1 ] && return 0
declare -A VALS FAILS
stat_line() { # values... -> "median min"
  printf '%s\n' "$@" | sort -g | awk '{a[NR]=$1} END{ if (NR==0) {print "nan nan"; exit}
    m = (NR%2) ? a[(NR+1)/2] : (a[NR/2]+a[NR/2+1])/2; printf "%.3f %.3f\n", m, a[1] }'
}

metrics_of() {
  case $1 in
    zig) echo zig_build ;; git) echo git_status git_status_warm git_log_stat ;;
    cargo) echo cargo_build ;; npm) echo npm_ci npm_rm ;;
  esac
}

for g in $WORKLOADS; do
  write_run $g
  if [ "$WARMUP" = 1 ]; then
    for t in host zvfs-auto-wb-sq; do reset_group $g; run_one $g $t "$OUT/warm.$g.$t.log"; done
  fi
  for ((i = 1; i <= RUNS; i++)); do
    for t in $TRANSPORTS; do
      reset_group $g
      log="$OUT/$g.$t.$i.log"
      run_one $g $t "$log"
      for m in $(metrics_of $g); do
        v=$(awk -v m=$m '$1=="@@T" && $2==m {print $3}' "$log" | tr -d '\r' | tail -n 1)
        if [ -n "$v" ]; then VALS[$m.$t]+="$v "; else FAILS[$m.$t]=$(( ${FAILS[$m.$t]:-0} + 1 )); fi
      done
      [ "${VERBOSE:-0}" = 1 ] && grep -a '@@' "$log" | sed "s/^/# $g $t run $i: /"
    done
  done
  reset_group $g
  for m in $(metrics_of $g); do
    for t in $TRANSPORTS; do
      vals=${VALS[$m.$t]:-}
      n=$(wc -w <<< "$vals")
      read -r med min <<< "$(stat_line $vals)"
      line="$m $t median_s=$med min_s=$min runs=$n"
      [ -n "${FAILS[$m.$t]:-}" ] && line+=" fail=${FAILS[$m.$t]}"
      echo "$line"
    done
  done
done
[ "${KEEP_LOGS:-0}" = 1 ] || rm -f "$OUT"/*.log
rm -rf "$D/run/r.$$"
