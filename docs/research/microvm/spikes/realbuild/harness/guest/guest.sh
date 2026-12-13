# guest.sh: runs as root under /init in the guest. Sets up the layout for
# MODE, then runs the user's command as UID:GID through runcmd.sh.
# Variables come from /harness/run.conf (written by run-in-vm.sh).
# Output channels: /dev/hvc0 = command stdout, /dev/ttyS0 = command stderr
# plus "@@HARNESS-" marker lines (the host filters them out).
set -u
. /harness/run.conf
export PATH=$BOOTPATH
[ "$VERBOSE" = 1 ] && set -x
err() { echo "@@HARNESS-ERR $*" >/dev/ttyS0; }
fail() { err "$*"; echo "@@HARNESS-RESULT rc=125 wall_s=nan" >/dev/ttyS0; exit 125; }
T0=$EPOCHREALTIME

stty -F /dev/hvc0 raw -echo 2>/dev/null
stty -F /dev/ttyS0 raw -echo 2>/dev/null
chmod 666 /dev/hvc0 /dev/ttyS0
ip link set lo up 2>/dev/null || err "lo up failed (no ip tool?)"
# devtmpfs has no /dev/fd or /dev/std* links (udev makes them on a host).
# bash process substitution <(...) needs /dev/fd.
ln -sfn /proc/self/fd /dev/fd
ln -sf /proc/self/fd/0 /dev/stdin
ln -sf /proc/self/fd/1 /dev/stdout
ln -sf /proc/self/fd/2 /dev/stderr

# Home: guest tmpfs, seeded from /harness/home (copies of mise and git config).
mkdir -p "$HOMEDIR"
mount -t tmpfs -o mode=755,uid=$UID_,gid=$GID_ tmpfs "$HOMEDIR" || fail "home tmpfs"
cp -a /harness/home/. "$HOMEDIR/" && chown -R $UID_:$GID_ "$HOMEDIR"

# mise installs: read-only share at the host path.
if [ -n "$MISEDIR" ]; then
  mkdir -p "$MISEDIR"
  mount -t virtiofs -o ro mise "$MISEDIR" || fail "mise share"
fi

# Symlinks that make the host PATH, /bin/sh and /usr/bin/env resolve.
for ((i = 0; i < ${#LINKS[@]}; i += 2)); do
  mkdir -p "${LINKS[i]%/*}" 2>/dev/null
  ln -sfn "${LINKS[i+1]}" "${LINKS[i]}" 2>/dev/null || err "link ${LINKS[i]}"
done

# Workspace at the host path.
mkdir -p "$WS"
case $MODE in
  plain|hybrid|hybrid-nm|hybrid-cache)
    mount -t virtiofs ws "$WS" || fail "ws share" ;;
  synced)
    mkdir -p /run/synced/lower /run/synced/rw
    mount -t virtiofs ws /run/synced/lower || fail "ws share"
    mount -t tmpfs -o mode=755 tmpfs /run/synced/rw
    mkdir -p /run/synced/rw/upper /run/synced/rw/work
    chown --reference=/run/synced/lower /run/synced/rw/upper
    chmod --reference=/run/synced/lower /run/synced/rw/upper
    mount -t overlay overlay -o lowerdir=/run/synced/lower,upperdir=/run/synced/rw/upper,workdir=/run/synced/rw/work "$WS" \
      || fail "overlay" ;;
  *) fail "unknown mode $MODE" ;;
esac

# User-level caches at the host path of the cache dir.
mkdir -p "$CDIR"
case $MODE in
  plain|hybrid|hybrid-nm) mount -t virtiofs cache "$CDIR" || fail "cache share" ;;
  hybrid-cache|synced) mount -t "$CACHE_FS" -o noatime /dev/vda "$CDIR" || fail "cache image" ;;
esac

# Build-output dirs on guest tmpfs (they start empty in every run).
for d in "${LOCALDIRS[@]}"; do
  mkdir -p "$WS/$d" && mount -t tmpfs -o mode=755,uid=$UID_,gid=$GID_ tmpfs "$WS/$d" || err "local dir $d"
done

awk -v s=$T0 -v e=$EPOCHREALTIME 'BEGIN{printf "@@HARNESS-SETUP setup_s=%.4f\n", e-s}' >/dev/ttyS0

setpriv --reuid=$UID_ --regid=$GID_ --clear-groups -- env -i "${ENVS[@]}" /bin/bash /harness/runcmd.sh
rc=$?
# runcmd.sh prints the result line. If it could not, say so.
[ $rc = 126 ] && err "runcmd.sh failed to start"
sync
exit 0
