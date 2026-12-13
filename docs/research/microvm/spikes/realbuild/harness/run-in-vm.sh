#!/usr/bin/env bash
# run-in-vm.sh: run a real project command in a Cloud Hypervisor VM.
# See usage in common.sh or README.md. Modes:
#   plain         workspace live on virtiofs (cache=auto, no --writeback)
#   hybrid        plain + output dirs on guest tmpfs
#   hybrid-nm     hybrid + node_modules on guest tmpfs
#   hybrid-cache  hybrid + user caches on the persistent virtio-blk ext4 image
#   synced        guest overlay: lower = workspace share (cache=always), upper = guest tmpfs,
#                 + hybrid output dirs + the cache image. Build timing only: the two-way
#                 sync (<= 1 s each way) is a separate spike; here no guest write reaches the host.
#   host, host-8cpu: handed to run-on-host.sh
# In plain, hybrid and hybrid-nm the user caches are on a live virtiofs share of <cache-image>.d.
set -u
H=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
case " $* " in *" --mode host "*|*" --mode host-8cpu "*) exec "$H/run-on-host.sh" "$@" ;; esac
. "$H/common.sh"
parse_args "$@"
case $MODE in plain|hybrid|hybrid-nm|hybrid-cache|synced) ;; *) echo "unknown mode $MODE" >&2; usage ;; esac

CHV=/nix/store/x8y21drd4pwn2sy3v4pg06rn1hjd5zxn-cloud-hypervisor-53.1/bin/cloud-hypervisor
VFSD=/nix/store/id6aapqvdg7x73qja8vjnwp5ssiwg5m7-virtiofsd-1.13.3/bin/virtiofsd
KERNEL=$HARNESS/out/vmlinux
INIT=$HARNESS/out/init
MISEDIR=$HOME/.local/share/mise
CACHE_FS=ext4
for f in "$CHV" "$VFSD" "$KERNEL" "$INIT"; do [ -e "$f" ] || { echo "missing $f (run setup.sh)" >&2; exit 2; }; done
[ -d "$MISEDIR" ] || MISEDIR=

ensure_cache_dir
case $MODE in
  plain) LOCALDIRS=(); [ "$CLEAN" = 1 ] && { local_dirs hybrid; clean_dirs; LOCALDIRS=(); } ;;
  *) local_dirs "$MODE"; [ "$CLEAN" = 1 ] && clean_dirs ;;
esac
build_env
# The guest makes a mount point on the share for each local dir. Remove the
# ones that were not there before the run, so host tools see no empty dirs.
NEWDIRS=()
if [ "$MODE" != synced ]; then
  for d in "${LOCALDIRS[@]}"; do [ -e "$WS/$d" ] || NEWDIRS+=("$WS/$d"); done
fi

# Per-project cache image: made from the cache dir on first use.
LOCKFD=
if [ "$MODE" = hybrid-cache ] || [ "$MODE" = synced ]; then
  if [ ! -f "$CACHE_IMAGE" ]; then
    echo "harness: making $CACHE_IMAGE from $CDIR (see seed-cache.sh)" >&2
    "$H/seed-cache.sh" --cache-image "$CACHE_IMAGE" --image-only >&2 || exit 2
  fi
  exec {LOCKFD}<>"$CACHE_IMAGE.lock"
  flock -n $LOCKFD || { echo "cache image $CACHE_IMAGE is in use by another run" >&2; exit 2; }
fi

RD=$(mktemp -d "$REALBUILD/runs/r.XXXXXX")
cleanup() {
  local d
  for d in "${NEWDIRS[@]}"; do rmdir "$d" 2>/dev/null; done
  [ "${KEEP:-0}" = 1 ] || rm -rf "$RD"
}
trap cleanup EXIT

# ---- guest initramfs: init, links, run.conf, home seed ----
ST=$RD/stage
mkdir -p "$ST"/{bin,usr/bin,etc,harness/home,proc,sys,dev,run,tmp,nix}
cp "$INIT" "$ST/init"
cp "$HARNESS/guest/guest.sh" "$HARNESS/guest/runcmd.sh" "$ST/harness/"
ln -s "$(readlink -f "$(command -v bash)")" "$ST/bin/bash"
BOOTPATH=
for t in bash stty ip mount setpriv mkdir ln cp chown chmod awk env sync; do
  p=$(command -v $t) || continue
  d=$(dirname "$(readlink -f "$p")")
  case :$BOOTPATH: in *:$d:*) ;; *) BOOTPATH=${BOOTPATH:+$BOOTPATH:}$d ;; esac
done
LINKS=()
add_link() { # <path>: a guest symlink to its store target
  local p=$1 r
  case $p in /nix/store/*|"$WS"|"$WS"/*|"$CDIR"|"$CDIR"/*) return ;; esac
  # /run/current-system is linked as a whole (below): PATH entries in it need no link.
  case $p in /run/current-system/*) [ "$CURSYS" = 1 ] && return ;; esac
  [ -n "$MISEDIR" ] && case $p in "$MISEDIR"|"$MISEDIR"/*) return ;; esac
  r=$(readlink -f "$p" 2>/dev/null) || return
  case $r in /nix/store/*) [ -e "$r" ] && LINKS+=("$p" "$r") ;; *) [ "$VERBOSE" = 1 ] && echo "harness: PATH entry $p is not in the guest" >&2 ;; esac
}
CURSYS=0
add_link /run/current-system && CURSYS=1   # NixOS: sw/bin, sw/share/nix-ld/lib (NIX_LD)
add_link /lib64/ld-linux-x86-64.so.2      # nix-ld: runs non-Nix binaries (mise's bun, node, ...)
# Read-only system config from the store (NixOS /etc links): dbus-1 for
# dbus-run-session, ssl certs, zoneinfo, services, terminfo.
for e in static dbus-1 ssl/certs/ca-certificates.crt pki fonts gai.conf host.conf protocols services rpc shells terminfo \
  localtime zoneinfo os-release inputrc; do
  [ -e "/etc/$e" ] && add_link "/etc/$e"
done
IFS=: read -ra PE <<< "$PATH"
for p in "${PE[@]}"; do [ -n "$p" ] && add_link "$p"; done
add_link /bin/sh
add_link /usr/bin/env
seed_home() { # <relative path in home>
  [ -e "$HOME/$1" ] || return 0
  mkdir -p "$ST/harness/home/$(dirname "$1")"
  cp -L "$HOME/$1" "$ST/harness/home/$1"
}
seed_home .config/mise/config.toml
seed_home .gitconfig
seed_home .config/git/config
seed_home .config/git/ignore
U=$(id -un); UID_=$(id -u); GID_=$(id -g)
printf '%s\n' "root:x:0:0:root:/root:/bin/bash" "$U:x:$UID_:$GID_::$HOME:/bin/bash" "nobody:x:65534:65534::/:/bin/false" > "$ST/etc/passwd"
printf '%s\n' "root:x:0:" "$(id -gn):x:$GID_:" "nogroup:x:65534:" > "$ST/etc/group"
printf '127.0.0.1 localhost\n::1 localhost\n' > "$ST/etc/hosts"
printf 'hosts: files dns\npasswd: files\ngroup: files\n' > "$ST/etc/nsswitch.conf"
HOMEDIR=$HOME
{
  declare -p MODE WS CWD CDIR HOMEDIR MISEDIR UID_ GID_ BOOTPATH VERBOSE CACHE_FS
  declare -p LINKS LOCALDIRS ENVS CMD
} > "$ST/harness/run.conf"
(cd "$ST" && find . -mindepth 1 | cpio -o -H newc -R 0:0 --quiet) > "$RD/initramfs.cpio" || exit 2

# ---- output relays (host side) ----
mkfifo "$RD/out.fifo" "$RD/serial.fifo"
cat "$RD/out.fifo" &
OUTPID=$!
awk -v m="$RD/markers" '
  { sub(/\r$/, "") }
  /^reboot: Power down$/ { next }
  match($0, /@@HARNESS-[A-Z]+( .*)?$/) {
    if (RSTART > 1) { printf "%s\n", substr($0, 1, RSTART - 1) > "/dev/stderr"; fflush("/dev/stderr") }
    print substr($0, RSTART) >> m; fflush(m); next
  }
  { print > "/dev/stderr"; fflush("/dev/stderr") }' < "$RD/serial.fifo" &
ERRPID=$!

# ---- VM ----
LOGLEVEL=1; [ "$VERBOSE" = 1 ] && LOGLEVEL=7
CPUS="boot=$VCPUS,core_scheduling=$CORE_SCHED"
if [ "$PIN" = 1 ]; then
  IFS=, read -ra PC <<< "$(cpu_list "$VCPUS")"
  aff=; for ((i = 0; i < VCPUS; i++)); do aff+="${aff:+,}$i@[${PC[i]}]"; done
  CPUS+=",affinity=[$aff]"
fi
GUEST_UID=$UID_ GUEST_GID=$GID_
export GUEST_UID GUEST_GID RD MODE WS CDIR MISEDIR CACHE_IMAGE MEM_MIB CHV VFSD KERNEL CPUS LOGLEVEL VERBOSE
t0=$EPOCHREALTIME
unshare -Urm "$H/tools/vm-inner.sh" >"$RD/vmm.log" 2>&1
vrc=$?
t1=$EPOCHREALTIME
wait $OUTPID $ERRPID 2>/dev/null
total=$(awk -v s=$t0 -v e=$t1 'BEGIN{printf "%.4f", e-s}')

res=$(grep -a '^@@HARNESS-RESULT' "$RD/markers" 2>/dev/null | tail -n 1)
setup=$(grep -a '^@@HARNESS-SETUP' "$RD/markers" 2>/dev/null | tail -n 1 | sed -n 's/.*setup_s=\([0-9.]*\).*/\1/p')
grep -a '^@@HARNESS-ERR' "$RD/markers" 2>/dev/null | sed 's/^@@HARNESS-ERR/harness: guest error:/' >&2
if [ -z "$res" ]; then
  echo "harness: no result from the guest (vm-inner rc=$vrc). VMM log:" >&2
  tail -n 30 "$RD/vmm.log" >&2
  result_line "$MODE" 125 nan "${setup:-nan}" "$total"
  exit 125
fi
rc=$(sed -n 's/.*rc=\([0-9]*\).*/\1/p' <<< "$res")
wall=$(sed -n 's/.*wall_s=\([0-9.na]*\).*/\1/p' <<< "$res")
[ "$VERBOSE" = 1 ] && sed 's/^/harness: vmm: /' "$RD/vmm.log" >&2
result_line "$MODE" "$rc" "$wall" "${setup:-nan}" "$total"
exit "$rc"
