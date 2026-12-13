echo "nproc=$(nproc) online=$(cat /sys/devices/system/cpu/online)"
grep -c ^processor /proc/cpuinfo
grep -m1 -E "^flags" /proc/cpuinfo | tr ' ' '\n' | grep -E -c .
cat /sys/devices/system/clocksource/clocksource0/current_clocksource
dmesg 2>/dev/null | grep -i -E "smp|cpu|apic|brought" | head -20
s=$EPOCHREALTIME; for i in $(seq 1 4); do (x=0; while [ $x -lt 300000 ]; do x=$((x+1)); done) & done; wait; e=$EPOCHREALTIME; echo "4 parallel loops: $(awk -v s=$s -v e=$e 'BEGIN{print e-s}') s"
s=$EPOCHREALTIME; (x=0; while [ $x -lt 300000 ]; do x=$((x+1)); done); e=$EPOCHREALTIME; echo "1 loop: $(awk -v s=$s -v e=$e 'BEGIN{print e-s}') s"
