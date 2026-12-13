# libkrunfw from nixpkgs, with the kernel config replaced by
# `make tinyconfig` + a trimmed fragment. All libkrunfw kernel patches (TSI etc.) stay.
# Build: nix build --impure -f libkrunfw-trim.nix --argstr fragment /abs/path/krun-trim.config
{ fragment, tag ? "trim" }:
let
  pkgs = import (builtins.getFlake "nixpkgs") { };
  frag = builtins.path { path = fragment; name = "krun-${tag}.config"; };
in
pkgs.libkrunfw.overrideAttrs (old: {
  pname = "libkrunfw-${tag}";
  postPatch = (old.postPatch or "") + ''
    substituteInPlace Makefile \
      --replace-fail 'cp config-libkrunfw$(VARIANT)_$(GUESTARCH) $(KERNEL_SOURCES)/.config' \
        'cd $(KERNEL_SOURCES) ; $(MAKE) tinyconfig ; sh ./scripts/kconfig/merge_config.sh -m .config ${frag}'
  '';
  postInstall = (old.postInstall or "") + ''
    cp linux-*/.config $out/kernel.config
    for o in VIRTIO_MMIO VIRTIO_MMIO_CMDLINE_DEVICES VIRTIO_CONSOLE VIRTIO_FS FUSE_FS VSOCKETS VIRTIO_VSOCKETS TSI INET UNIX DEVTMPFS TMPFS; do
      grep -q "^CONFIG_$o=y" $out/kernel.config || { echo "missing CONFIG_$o" >&2; exit 1; }
    done
  '';
})
