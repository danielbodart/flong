#!/usr/bin/env bash
# Build guest/root.erofs: the closure of env.nix plus /init, /init.sh, /etc.
set -eu
cd /tmp/claude-1000/s/399488573919/scratchpad/microvm/workspace/guest
nix build -f env.nix -o env-result
ENV=$(readlink env-result)
Z=$(nix build --no-link --print-out-paths nixpkgs#zig_0_15)/bin/zig
$Z cc -target x86_64-linux-musl -static -Os -s -o init init.c
rm -rf stage && mkdir -p stage/{proc,sys,dev,tmp,run,ws,hostws,etc,usr/bin,root}
cp init init.sh stage/
ln -s $ENV/bin stage/bin; ln -s $ENV/bin/env stage/usr/bin/env; ln -s $ENV/lib stage/lib
printf 'root:x:0:0:root:/tmp/home:/bin/bash\ndan:x:1000:100:dan:/tmp/home:/bin/bash\n' > stage/etc/passwd
printf 'root:x:0:\nusers:x:100:\n' > stage/etc/group
printf '127.0.0.1 localhost\n' > stage/etc/hosts
echo $ENV > stage/etc/ws-env
MK=$(nix build --no-link --print-out-paths nixpkgs#erofs-utils.out)/bin/mkfs.erofs
rm -f root.erofs
tar -cf - --owner=0 --group=0 -C / $(nix path-info -r ./env-result | sed 's|^/||') -C $PWD/stage . | $MK --tar=f root.erofs /dev/stdin
ls -la root.erofs
