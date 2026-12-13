# runcmd.sh: runs as the user (UID_:GID_) in the guest. Times the command only.
# The command gets pipes for stdout and stderr (not the hvc0/ttyS0 ttys), as a
# host command run from a script does. So tools do not draw progress bars.
. /harness/run.conf
res() { echo "@@HARNESS-RESULT rc=$1 wall_s=$2" >/dev/ttyS0; }
cd "$CWD" || { echo "@@HARNESS-ERR cd $CWD failed" >/dev/ttyS0; res 125 nan; exit 0; }
exec 3>/dev/hvc0 4>/dev/ttyS0
mkfifo /tmp/.harness-err.$$ || { res 125 nan; exit 0; }
cat /tmp/.harness-err.$$ >&4 &
ep=$!
s=$EPOCHREALTIME
"${CMD[@]}" </dev/null 2>/tmp/.harness-err.$$ | cat >&3
rc=${PIPESTATUS[0]}
e=$EPOCHREALTIME
wait $ep
rm -f /tmp/.harness-err.$$
awk -v s=$s -v e=$e -v rc=$rc 'BEGIN{printf "@@HARNESS-RESULT rc=%d wall_s=%.4f\n", rc, e-s}' >&4
exit 0
