#!/usr/bin/env bash
# check-correctness.sh: live-workspace semantics per transport (one run each).
# Uses the transports of bench-workload.sh. Env: TRANSPORTS="..." (default below).
# Prints "<transport> <check> <result>" lines.
set -u
B=/tmp/claude-1000/s/399488573919/scratchpad/microvm/workspace
BW_LIB=1 source "$B/bench-workload.sh"
TRANSPORTS=${CT_TRANSPORTS:-host bwrap chv-auto chv-always chv-never chv-metadata chv-auto-wb chv-always-wb chv-tmpfs krun krun-dax qemu-9p-mmap qemu-9p-loose}
CT=$WS/.vmbench/ct
PY=$ENV/bin/python3

cat > "$WS/.vmbench/run.sh" <<EOF
export PATH=$ENV/bin
W=\${W:-/ws}
# chv-tmpfs copies nothing for this check; the share is still on /hostws
[ -d /hostws/.vmbench ] && W=/hostws
python3 -I $B/guest/correct.py "\$W" 2>&1 || python3 -I "\$W/.vmbench/correct.py" "\$W"
EOF
cp "$B/guest/correct.py" "$WS/.vmbench/correct.py"
# In a guest $B is not visible, so the || branch runs the copy in the share.

for t in $TRANSPORTS; do
  rm -rf "$CT"; mkdir -p "$CT"
  : > "$CT/mode000"; chmod 000 "$CT/mode000"; : > "$CT/hostlock"
  log=$B/run/ct.$t.log
  t0=$(date +%s.%N)
  ( run_one ct "$t" "$log" ) &
  rp=$!
  done_steps=" "
  while kill -0 $rp 2>/dev/null; do
    if [ -f "$log" ]; then
      for step in guest_wrote host_edit host_lock; do
        case $done_steps in *" $step "*) continue ;; esac
        grep -aq "@@C READY $step" "$log" || continue
        done_steps+="$step "
        case $step in
          guest_wrote) echo "$t guest_write_visible_on_host_before_close at_ready='$(cat "$CT/guest_unflushed" 2>/dev/null)'"
            ( sleep 1; echo "$t guest_write_visible_on_host_before_close after_1s='$(cat "$CT/guest_unflushed" 2>/dev/null)'" ) & ;;
          host_edit) printf v2 >> "$CT/host_edit" ;;
          host_lock) "$PY" -I -c 'import fcntl,sys,time; f=open(sys.argv[1]); g=open(sys.argv[1],"r+"); fcntl.flock(f,fcntl.LOCK_EX); fcntl.lockf(g,fcntl.LOCK_EX); time.sleep(4)' "$CT/hostlock" & ;;
        esac
      done
    fi
    sleep 0.05
  done
  wait $rp 2>/dev/null
  grep -a '^@@C' "$log" | tr -d '\r' | sed "s/^@@C /$t /"
  # host-side view of what the guest wrote
  hs() { stat -c "$2" "$CT/$1" 2>/dev/null || echo missing; }
  echo "$t host_view_created uid:gid=$(hs created %u:%g) mode=$(hs created %a) mtime=$(hs created %.3Y) ino=$(hs created %i) (run started $t0)"
  echo "$t host_view_utime mtime=$(hs utime %.3Y) (guest set 1000000000.5)"
  echo "$t host_view_chmod mode=$(hs chmod %a) chown_file=$(hs chown %u:%g)"
  echo "$t host_view_other_uid as1000=$(hs as1000 %u:%g) as4321=$(hs as4321 %u:%g)"
  echo "$t host_view_links sl_rel=$(readlink "$CT/sl_rel") sl_abs=$(readlink "$CT/sl_abs") hl_nlink=$(hs hl_a %h)"
  echo "$t host_view_mmap content='$(head -c 5 "$CT/mmap" 2>/dev/null)'"
  echo "$t host_view_special fifo=$(hs fifo %F) sock=$(hs sock %F)"
  grep -aq '@@C' "$log" || { echo "$t NO OUTPUT; log tail:"; tail -5 "$log"; }
done
chmod -R u+rwX "$CT" 2>/dev/null
