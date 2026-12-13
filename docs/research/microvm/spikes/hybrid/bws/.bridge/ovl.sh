mkdir -p /run/l /run/rw; mount --move /ws /run/l; mount -t tmpfs tmpfs /run/rw; mkdir -p /run/rw/u /run/rw/w
mount -t overlay overlay -o lowerdir=/run/l,upperdir=/run/rw/u,workdir=/run/rw/w /ws || echo OVERLAY-FAIL
echo "o1 before: $(cat /ws/t/o1)"
printf 'guest' > /ws/t/o2; printf 'guest-new' > /ws/t/g1
echo GO > /run/l/t/go
sleep 1.5
echo "o1 after host edit (not copied up): $(cat /ws/t/o1)"
echo "o2 after host edit (copied up by guest write): $(cat /ws/t/o2)"
echo "o3 created by host: $(cat /ws/t/o3 2>&1)"
