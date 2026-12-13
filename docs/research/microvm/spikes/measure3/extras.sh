#!/usr/bin/env bash
# Functional tests, I/O, security and bridge checks. One at a time.
M=/tmp/claude-1000/s/399488573919/scratchpad/microvm/measure3; S=/tmp/claude-1000/s/399488573919/scratchpad/microvm
PY=/nix/store/i44fa3973szclz8zzqsqb56c1xkljj86-ws-guest-env/bin/python3
V=$S/zigkvm-vfs/out/virtiofsd/bin/virtiofsd
run() { local tag=$1; shift; $M/waitload.sh >> $M/out/$tag.txt; echo "# cmd: $*" >> $M/out/$tag.txt; "$@" >> $M/out/$tag.txt 2>&1; echo "# end load: $(cut -d' ' -f1-3 /proc/loadavg) $(date +%T)" >> $M/out/$tag.txt; }
run zctl-tests bash $S/zigkvm-ctl/tests.sh
run zctl-io bash $S/zigkvm-ctl/io.sh
run zvfs-security bash $S/zigkvm-vfs/tools/security.sh
run zvfs-security2 bash $S/zigkvm-vfs/tools/security2.sh
vr() { local SEC="--modcaps=-dac_override:-dac_read_search --inode-file-handles=never" B="--shared-dir=$M/vshare --log-level=error"
  for pass in 1 2; do
    printf 'userns namespace:          '; unshare -Ur $PY -I $S/zigkvm-vfs/tools/vfsd-ready.py 30 $V $B --sandbox=namespace
    printf 'userns namespace secure:   '; unshare -Ur $PY -I $S/zigkvm-vfs/tools/vfsd-ready.py 30 $V $B --sandbox=namespace $SEC
    printf 'userns chroot:             '; unshare -Ur $PY -I $S/zigkvm-vfs/tools/vfsd-ready.py 30 $V $B --sandbox=chroot
    printf 'userns chroot secure:      '; unshare -Ur $PY -I $S/zigkvm-vfs/tools/vfsd-ready.py 30 $V $B --sandbox=chroot $SEC
    printf 'userns none secure:        '; unshare -Ur $PY -I $S/zigkvm-vfs/tools/vfsd-ready.py 30 $V $B --sandbox=none $SEC
    printf 'host namespace (round 2):  '; $PY -I $S/zigkvm-vfs/tools/vfsd-ready.py 30 $V $B --sandbox=namespace
    printf 'host none:                 '; $PY -I $S/zigkvm-vfs/tools/vfsd-ready.py 30 $V $B --sandbox=none
  done; }
run vfsd-ready vr
run hy-wbcheck0 bash $S/hybrid/bridge/wbcheck.sh 0
run hy-wbcheck1 bash $S/hybrid/bridge/wbcheck.sh 1
run hy-ovlcheck bash $S/hybrid/bridge/ovlcheck.sh
run hy-fsmcheck bash $S/hybrid/bridge/fsmcheck.sh 2
run hy-bridge-nowb env N=20 WB=0 $PY -I $S/hybrid/bridge/bridge-bench.py
run hy-bridge-wb env N=20 WB=1 $PY -I $S/hybrid/bridge/bridge-bench.py
run hy-bridge-nobridge env N=5 WB=0 BRIDGE=0 $PY -I $S/hybrid/bridge/bridge-bench.py
run hy-zwatch env N=10 $PY -I $S/hybrid/bridge/zwatch-bench.py
echo DONE > $M/out/extras.done
