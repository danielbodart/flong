#!/usr/bin/env bash
# Functional tests of the zigkvm-ctl control channel, for each vsock mode.
# Env: MODES (default "vhost novhost"). Prints PASS/FAIL lines. No sudo.
set -uo pipefail
D=/tmp/claude-1000/s/399488573919/scratchpad/microvm/zigkvm-ctl
O=$D/out
K=$O/kernel/vmlinux.stripped
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT
pass=0 fail=0
ok() { echo "PASS $*"; pass=$((pass + 1)); }
bad() { echo "FAIL $*"; fail=$((fail + 1)); }
for M in ${MODES:-vhost novhost}; do
  V="${VMM:-$O/zigkvm} --irq nopit --ctl $M $K $O/ctl.cpio"
  # stdin -> guest cat -> stdout, with EOF
  r=$(printf 'abc\ndef\n' | $V -- cat); [ "$r" = $'abc\ndef' ] && ok "$M stdin-cat" || bad "$M stdin-cat: '$r'"
  # exit codes and signal deaths
  $V -- exit 42 </dev/null; c=$?; [ $c = 42 ] && ok "$M exit-42" || bad "$M exit-42: $c"
  $V -- killme 15 </dev/null; c=$?; [ $c = 143 ] && ok "$M killme-15=143" || bad "$M killme-15: $c"
  $V -- killme 9 </dev/null; c=$?; [ $c = 137 ] && ok "$M killme-9=137" || bad "$M killme-9: $c"
  $V -- nosuch </dev/null 2>$T/err; c=$?; [ $c = 127 ] && grep -q 'cannot run nosuch' $T/err && ok "$M exec-fail=127+msg" || bad "$M exec-fail: $c $(cat $T/err)"
  # env and cwd
  r=$($V --env FOO=bar --env PATH=/bin --cwd /tmp -- env </dev/null | tr '\n' ' '); [ "$r" = "FOO=bar PATH=/bin cwd /tmp " ] && ok "$M env-cwd" || bad "$M env-cwd: '$r'"
  # stdout and stderr apart
  $V -- ord 2000 </dev/null >$T/o 2>$T/e
  seq 1 2 2000 | cmp -s - $T/o && seq 2 2 2000 | cmp -s - $T/e && ok "$M ord-split" || bad "$M ord-split"
  # stdout and stderr one file (2>&1): one guest pipe, order holds
  $V -- ord 20000 </dev/null >$T/m 2>&1
  seq 1 20000 | cmp -s - $T/m && ok "$M ord-merged-order" || bad "$M ord-merged-order"
  # stdout and stderr to one pipe via 2>&1 | cat
  $V -- ord 20000 </dev/null 2>&1 | cat >$T/m2
  seq 1 20000 | cmp -s - $T/m2 && ok "$M ord-merged-pipe-order" || bad "$M ord-merged-pipe-order"
  # large stdin through the guest (cat), checksum
  head -c 20000000 /dev/urandom >$T/big
  a=$(sha256sum <$T/big | cut -c1-16); b=$($V -- cat <$T/big | sha256sum | cut -c1-16)
  [ "$a" = "$b" ] && ok "$M stdin-20MB-sha" || bad "$M stdin-20MB-sha"
  # 100 MB out to a pipe
  n=$($V -- gen 100000000 </dev/null | wc -c); [ "$n" = 100000000 ] && ok "$M gen-100MB" || bad "$M gen-100MB: $n"
  # SIGINT / SIGTERM to the VMM in pipe mode -> payload group -> 130 / 143
  (sleep 0.5; kill -INT $$_vmm 2>/dev/null) &
  $V -- sigwait </dev/null >$T/s & vp=$!; sleep 0.5; kill -INT $vp; wait $vp; c=$?
  [ $c = 130 ] && grep -q ready $T/s && ok "$M sigint-forward=130" || bad "$M sigint-forward: $c"
  $V -- sigwait </dev/null >$T/s & vp=$!; sleep 0.5; kill -TERM $vp; wait $vp; c=$?
  [ $c = 143 ] && ok "$M sigterm-forward=143" || bad "$M sigterm-forward: $c"
  # tty mode: pty, window size, SIGWINCH, Ctrl-C byte
  r=$($O/ptydrive --rows 33 --cols 101 -- $V -- tty)
  echo "$r" | grep -q 'isatty 111 rows 33 cols 101' && ok "$M tty-winsize" || bad "$M tty-winsize: $r"
  r=$($O/ptydrive wait:ready winch:40,120 wait:'winch rows 40 cols 120' mark:c send:03 -- $V -- sigwait)
  echo "$r" | grep -q 'guest 130' && ok "$M tty-winch+ctrl-c=130" || bad "$M tty-winch+ctrl-c: $r"
  # tty mode, stderr redirected: stays a stream of its own (quirk 43)
  r=$($O/ptydrive -- /bin/sh -c "$V -- ord 6 2>$T/te"); grep -q '^2$' $T/te && echo "$r" | grep -q '1\\r\\n3\\r\\n5' && ok "$M tty-stderr-separate" || bad "$M tty-stderr-separate: $r / $(cat $T/te)"
  # ^]^]^] escape -> SIGKILL -> 137
  r=$($O/ptydrive wait:ready send:1d1d1d -- $V -- sigwait)
  echo "$r" | grep -q 'guest 137' && ok "$M tty-escape=137" || bad "$M tty-escape: $r"
  # tty mode: stdin bytes reach a cooked guest pty (cat, ^D ends it)
  # (rcat prints "ready" first: input typed before the relay's raw mode is cooked by the
  #  outer terminal, which turns a ^D into a NUL when the mode changes)
  r=$($O/ptydrive wait:ready send:68656c6c6f0a wait:hello wait:hello send:04 -- $V -- rcat)
  echo "$r" | grep -q 'guest 0' && ok "$M tty-cat-eof" || bad "$M tty-cat-eof: $r"
done
echo "passed $pass failed $fail"
