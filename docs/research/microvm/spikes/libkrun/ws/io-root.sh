TIMEFORMAT='%R s'
echo -n "read-2000-small: "; time (cat /root/many/* >/dev/null)
echo -n "stat-2000: "; time (ls -l /root/many >/dev/null)
echo -n "read-256M-big: "; time (cat /root/big.bin >/dev/null)
echo -n "write-2000-small: "; time (for i in $(seq 1 2000); do echo $i > /root/out$i; done)
rm -f /root/out*
