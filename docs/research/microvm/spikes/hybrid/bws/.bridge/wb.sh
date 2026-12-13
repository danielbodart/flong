cat /ws/t/s; echo " <- first read"; echo GO > /ws/t/go
for i in 1 2 3 4 5 6 7 8; do sleep 0.5; printf '%s: ' $i; cat /ws/t/s; echo " size=$(stat -c %s /ws/t/s)"; done
echo "after drop_caches:"; echo 2 > /proc/sys/vm/drop_caches; cat /ws/t/s; echo
