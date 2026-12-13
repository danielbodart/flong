#!/usr/bin/env bash
# Wait until load1 < 2; then wait up to 10 more min for load5 < 3. Prints the load.
while :; do read l1 l5 l15 _ < /proc/loadavg; awk -v a=$l1 'BEGIN{exit !(a<2)}' && break; sleep 10; done
t=0; while [ $t -lt 600 ]; do read l1 l5 l15 _ < /proc/loadavg; awk -v a=$l1 -v b=$l5 'BEGIN{exit !(a<2 && b<3)}' && break; sleep 10; t=$((t+10)); done
read l1 l5 l15 _ < /proc/loadavg
while ! awk -v a=$l1 'BEGIN{exit !(a<2)}'; do sleep 10; read l1 l5 l15 _ < /proc/loadavg; done
echo "# load: $l1 $l5 $l15 at $(date +%T)"
