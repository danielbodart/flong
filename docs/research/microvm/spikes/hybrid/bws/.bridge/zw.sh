export PATH=/nix/store/i44fa3973szclz8zzqsqb56c1xkljj86-ws-guest-env/bin HOME=/tmp/home ZIG_GLOBAL_CACHE_DIR=/tmp/zgc
cd /ws/hello || exit 1
for d in .zig-cache zig-out; do mkdir -p $d && mount -t tmpfs tmpfs $d; done
/ws/.bridge/gbridge /ws 7000 2>/tmp/gb.err &
zig build > /tmp/zb.log 2>&1 || { cat /tmp/zb.log; exit 1; }
zig build --watch > /tmp/zw.log 2>&1 &
sleep 1
/ws/.bridge/gwatch /ws/hello/zig-out/bin 7001
kill %1 %2; sleep 0.2; tail -5 /tmp/zw.log; cat /tmp/gb.err
