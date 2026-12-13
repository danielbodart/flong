export PATH=/bin HOME=/tmp
export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=safe.directory GIT_CONFIG_VALUE_0='*'
s() { local a=$EPOCHREALTIME; timeout 60 "$@" > /tmp/o 2>&1; echo "rc=$? $(awk -v a=$a -v b=$EPOCHREALTIME 'BEGIN{printf "%.2f", b-a}')s: $*"; tail -2 /tmp/o; }
cd /ws/nixpkgs
s git rev-parse HEAD
s git log -1 --stat
s git ls-files -s --abbrev
s git -c core.preloadIndex=false diff-files --quiet
s git -c core.preloadIndex=false status
s git diff-files --quiet
