# Guest setup for the live-workspace spike. Runs under /init (C).
# Env from the kernel cmdline (or libkrun's env):
#   WS_FS   virtiofs | 9p | virtiofs-copy | none
#           virtiofs-copy: mount the share on /hostws, mount a tmpfs on /ws,
#           copy the WS_COPY entries (comma list) into it (not timed).
#   WS_TAG  mount source (default ws)
#   WS_OPTS mount options (commas, no spaces)
#   WS_RUN  script to run, relative to the share (default .vmbench/run.sh)
export PATH=/bin
export HOME=/tmp/home
mkdir -p $HOME
tag=${WS_TAG:-ws}
share=/ws
case "${WS_FS:-virtiofs}" in
  virtiofs) mount -t virtiofs ${WS_OPTS:+-o "$WS_OPTS"} "$tag" /ws || { echo "@@RC 90"; exit 90; } ;;
  9p) mount -t 9p ${WS_OPTS:+-o "$WS_OPTS"} "$tag" /ws || { echo "@@RC 90"; exit 90; } ;;
  virtiofs-copy)
    share=/hostws
    mkdir -p /hostws
    mount -t virtiofs ${WS_OPTS:+-o "$WS_OPTS"} "$tag" /hostws || { echo "@@RC 90"; exit 90; }
    mount -t tmpfs -o mode=755 tmpfs /ws
    for e in ${WS_COPY//,/ }; do cp -a "/hostws/$e" /ws/ || echo "copy $e failed"; done ;;
  none) ;;
esac
bash "$share/${WS_RUN:-.vmbench/run.sh}"
rc=$?
echo "@@RC $rc"
exit $rc
