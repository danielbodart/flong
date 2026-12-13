#!/usr/bin/env bash
# fsmcheck.sh: guest git status on nixpkgs over virtiofs (cache=auto), plain vs
# fsmonitor stub + untracked cache. Usage: fsmcheck.sh <runs>. Prints @@T lines per VM.
HB=/tmp/claude-1000/s/399488573919/scratchpad/microvm/hybrid
R2=/tmp/claude-1000/s/399488573919/scratchpad/microvm/workspace
VFSD=/nix/store/id6aapqvdg7x73qja8vjnwp5ssiwg5m7-virtiofsd-1.13.3/bin/virtiofsd
CHV=/nix/store/x8y21drd4pwn2sy3v4pg06rn1hjd5zxn-cloud-hypervisor-53.1/bin/cloud-hypervisor
for i in $(seq ${1:-3}); do for f in 0 1; do
  rd=$HB/run/fsm.$$; mkdir -p $rd
  $VFSD --socket-path=$rd/vfs.sock --shared-dir=$HB/bws --cache=auto --sandbox=namespace --log-level=error &
  while [ ! -S $rd/vfs.sock ]; do sleep 0.01; done
  $CHV --kernel $HB/out/vmlinux --cmdline "console=ttyS0 quiet root=/dev/vda rootfstype=erofs ro init=/init WS_FS=virtiofs WS_OPTS= WS_RUN=.bridge/fsm.sh FSM=$f SAMEPATH=${SAMEPATH:-1}" \
    --disk path=$R2/guest/root.erofs,readonly=on,image_type=raw --cpus boot=4 --memory size=8192M,shared=on \
    --fs tag=ws,socket=$rd/vfs.sock --serial file=$rd/serial.log --console off >/dev/null 2>&1
  wait
  grep -a '@@T' $rd/serial.log | sed "s/^/fsm=$f /"
  rm -rf $rd
done; done
