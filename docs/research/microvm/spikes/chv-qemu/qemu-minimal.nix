# Minimal QEMU for the microvm spike: host CPU only, no UI/audio/etc.
let
  flake = builtins.getFlake "nixpkgs";
  pkgs = flake.legacyPackages.x86_64-linux;
in
pkgs.qemu.override {
  minimal = true;
  hostCpuOnly = true;
  seccompSupport = true;
  uringSupport = false;
}
