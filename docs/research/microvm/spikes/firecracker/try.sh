#!/usr/bin/env bash
# try.sh <cfg.json> [n] : run n launches, print each wall ms, and boot-timer guest ms
FC=/nix/store/4vphlcwl1g888y3i4l5ksfrmbx60gm0v-firecracker-1.15.1/bin/firecracker
n=${2:-5}; out=""
for i in $(seq $n); do
  s=$(date +%s%N); log=$($FC --no-api --config-file "$1" --boot-timer 2>&1 </dev/null); rc=$?; e=$(date +%s%N)
  g=$(echo "$log" | grep -o 'Guest-boot-time = *[0-9]* us' | grep -o '[0-9]*')
  out="$out $(( (e-s)/1000000 ))ms(g=$((g/1000)),rc=$rc)"
done
echo "$1:$out"
