TIMEFORMAT='%R s'
echo -n "find-store: "; time (find /nix/store >/dev/null)
echo -n "read-2000-small: "; time (cat /W/many/* >/dev/null)
echo -n "stat-2000: "; time (ls -l /W/many >/dev/null)
echo -n "read-256M-big: "; time (cat /W/big.bin >/dev/null)
echo -n "write-2000-small: "; time (for i in $(seq 1 2000); do echo $i > /W/out$i; done)
rm -f /W/out*
