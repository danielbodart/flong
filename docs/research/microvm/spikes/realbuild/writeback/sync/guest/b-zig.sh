# guest build: flong zig build (outputs where the run puts them)
export PATH=/nix/store/i44fa3973szclz8zzqsqb56c1xkljj86-ws-guest-env/bin HOME=/tmp/home NIX_CFLAGS_COMPILE="-isystem /nix/store/i44fa3973szclz8zzqsqb56c1xkljj86-ws-guest-env/include" NIX_LDFLAGS="-L/nix/store/i44fa3973szclz8zzqsqb56c1xkljj86-ws-guest-env/lib"
[ -d /tmp/zgc ] || cp -a /ws/zgc /tmp/zgc
export ZIG_GLOBAL_CACHE_DIR=/tmp/zgc
rm -rf .zig-cache/* zig-out/* 2>/dev/null
s=$EPOCHREALTIME
zig build -Dset=launcher -Dself=/x -Dtini=/x -Dbwrap=/x -Dpasta=/x -Dnewuidmap=/x -Dnewgidmap=/x -Dcache=/x -Dseccomp=/x >&2
rc=$?
awk -v s=$s -v e=$EPOCHREALTIME -v rc=$rc 'BEGIN{printf "@@T zig_build_s=%.3f rc=%d\n", e-s, rc}' >&2
exit $rc
