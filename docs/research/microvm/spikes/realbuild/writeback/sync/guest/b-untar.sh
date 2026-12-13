# guest "build" that writes many files into the synced tree: extract 3352 mosey files (47 MB)
export PATH=/nix/store/i44fa3973szclz8zzqsqb56c1xkljj86-ws-guest-env/bin
rm -rf untar; mkdir untar
s=$EPOCHREALTIME
tar -xf /ws/mosey.tar -C untar
awk -v s=$s -v e=$EPOCHREALTIME 'BEGIN{printf "@@T untar_s=%.3f\n", e-s}' >&2
