#!/usr/bin/env bash
# security2.sh (modcaps follow-up of security.sh): which rootless virtiofsd mode stops guest root from reading the host user's mode-000 file?
# For each mode: start virtiofsd (untimed), boot zigkvm-vfs (memfd RAM) with --fs-socket, and let the
# guest init probe the share. The guest status is the errno (0 = the operation worked).
# Probes: read   = guest uid 0 opens + reads secret (mode 000, owner dan)
#         chmod  = guest uid 0 chmods secret to 0644, then reads it
#         create = guest uid 0 creates a new file
#         read1000 / create1000 = the same as guest uid 1000 (zk_uid=1000)
# Output: one line per mode: "<mode> read=<errno> chmod=<..> create=<..> read1000=<..> create1000=<..> newfile_owner=<uid:gid>"
set -u
D=/tmp/claude-1000/s/399488573919/scratchpad/microvm/zigkvm-vfs
O=$D/out
V=$O/virtiofsd/bin/virtiofsd
SH=$O/secshare
R=$O/sec
mkdir -p "$R"
K="$O/kernel/vmlinux.stripped $O/initramfs.cpio"
SQ="--translate-uid=squash-guest:0:1000:65536 --translate-gid=squash-guest:0:100:65536"
SQ_NS="--translate-uid=squash-guest:0:0:65536 --translate-gid=squash-guest:0:0:65536"  # inside unshare -Ur: dan is uid 0

name() { case $1 in 0) echo ok ;; 13) echo EACCES ;; 1) echo EPERM ;; 22) echo EINVAL ;; 2) echo ENOENT ;; 1[0-9][0-9]) echo "chmod:$(name $(($1 - 100)))" ;; *) echo "rc$1" ;; esac; }

probe() { # mode-prefix(wrapper words) | vfsd args ; then guest cmdline
  local wrap=$1 vargs=$2 cmd=$3
  local sock=$R/vfs.$$.sock
  rm -f "$sock" "$sock.pid"
  $wrap $V --socket-path="$sock" --shared-dir="$SH" --log-level=error $vargs 2>>"$R/vfsd.err" &
  local vp=$!
  local n=0
  while [ ! -S "$sock" ] && [ $n -lt 500 ]; do sleep 0.01; n=$((n + 1)); done
  local out
  out=$("$O/tlaunch" -- "$O/zigkvm" --irq nopit --memtype memfd --fs-socket "$sock" --cmdline "zk_ws=ws $cmd" $K)
  wait $vp 2>/dev/null
  set -- $out
  echo "$3"
}

mode() { # name, wrapper, vfsd args, [squash args for the uid-1000 probes]
  local m=$1 wrap=$2 vargs=$3
  rm -rf "$SH"; mkdir -p "$SH"; printf s > "$SH/secret"; chmod 000 "$SH/secret"
  local r c cr r1 c1
  r=$(probe "$wrap" "$vargs" "zk_probe=/ws/secret")
  c=$(probe "$wrap" "$vargs" "zk_probe=/ws/secret zk_probe_op=chmodread")
  chmod 000 "$SH/secret"
  cr=$(probe "$wrap" "$vargs" "zk_probe=/ws/new0 zk_probe_op=create")
  r1=$(probe "$wrap" "$vargs" "zk_probe=/ws/secret zk_uid=1000")
  c1=$(probe "$wrap" "$vargs" "zk_probe=/ws/new1000 zk_probe_op=create zk_uid=1000")
  echo "$m read=$(name $r) chmod=$(name $c) create=$(name $cr) read1000=$(name $r1) create1000=$(name $c1) new0_owner=$(stat -c %u:%g "$SH/new0" 2>/dev/null || echo -) new1000_owner=$(stat -c %u:%g "$SH/new1000" 2>/dev/null || echo -)"
  chmod -R u+rwX "$SH"
}

DROP="--modcaps=-dac_override:-dac_read_search"
: > "$R/vfsd.err"
DROPFH="$DROP --inode-file-handles=never"
mode userns-chroot-dropdac       "unshare -Ur" "--sandbox=chroot $DROPFH"
mode userns-chroot-dropdac-squash "unshare -Ur" "--sandbox=chroot $DROPFH $SQ_NS"
mode userns-ns-dropdac           "unshare -Ur" "--sandbox=namespace $DROPFH"
mode userns-ns-dropdac-squash    "unshare -Ur" "--sandbox=namespace $DROPFH $SQ_NS"
mode userns-none-dropdac         "unshare -Ur" "--sandbox=none $DROPFH"
mode ns-dropdac-fh-never         ""            "--sandbox=namespace $DROPFH"
MAP_NS="--translate-uid=map:1000:0:1 --translate-gid=map:100:0:1"   # guest 1000:100 <-> dan (uid 0 in the userns)
mode userns-ns-dropdac-map       "unshare -Ur" "--sandbox=namespace $DROPFH $MAP_NS"
mode userns-chroot-dropdac-map   "unshare -Ur" "--sandbox=chroot $DROPFH $MAP_NS"
SQH="--translate-uid=squash-guest:0:0:65536 --translate-uid=host:0:1000:1 --translate-gid=squash-guest:0:0:65536 --translate-gid=host:0:100:1"
mode userns-ns-dropdac-squash-host "unshare -Ur" "--sandbox=namespace $DROPFH $SQH"
echo "# virtiofsd stderr (unique lines):"; sort -u "$R/vfsd.err" | sed 's/^\[[^]]*\] */  /' | sort -u | head -20
