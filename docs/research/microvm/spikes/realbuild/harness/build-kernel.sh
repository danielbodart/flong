#!/usr/bin/env bash
# build-kernel.sh: copy the round 2/3 kernel tree, add kconf/realbuild.config to the
# round 3 hybrid config, build out/vmlinux (PVH). About 1-3 min.
set -eu
unset CDPATH
H=$(cd "$(dirname "$0")" && pwd)
K=${H%/harness}/kernel/linux-6.18.66
[ -d "$K" ] || cp -a /tmp/claude-1000/s/399488573919/scratchpad/microvm/workspace/kernel/linux-6.18.66 "$K"
cd "$K"
cp "$H/out/vmlinux.config" .config
nix develop nixpkgs#linux --command bash -c "
  scripts/kconfig/merge_config.sh -m .config '$H/kconf/realbuild.config' >/dev/null &&
  make olddefconfig >/dev/null && make -j16 vmlinux"
cp vmlinux "$H/out/vmlinux"
cp .config "$H/out/vmlinux.config"
for o in $(grep -o '^CONFIG_[A-Z0-9_]*' "$H/kconf/realbuild.config"); do
  grep -q "^$o=y" .config || echo "warning: $o is not set in the result" >&2
done
