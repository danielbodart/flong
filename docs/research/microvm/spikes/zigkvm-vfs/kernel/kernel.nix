# zigkvm guest kernel: tinyconfig + zigkvm.fragment, PVH vmlinux, from nixpkgs linux_6_18.
# Build: nix build --impure -f kernel.nix -o ../out/kernel
{ pkgs ? import <nixpkgs> {}, fragment ? ./zigkvm.fragment }:
pkgs.stdenv.mkDerivation {
  pname = "zigkvm-vmlinux";
  version = pkgs.linux_6_18.version;
  src = pkgs.linux_6_18.src;
  nativeBuildInputs = with pkgs; [ flex bison bc perl python3 elfutils openssl pkg-config ];
  dontConfigure = true;
  dontStrip = true;
  enableParallelBuilding = true;
  buildPhase = ''
    patchShebangs scripts
    make tinyconfig
    ./scripts/kconfig/merge_config.sh -m .config ${fragment}
    make olddefconfig
    make -j$NIX_BUILD_CORES vmlinux
  '';
  installPhase = ''
    mkdir -p $out
    cp vmlinux .config System.map $out/
    strip -o $out/vmlinux.stripped vmlinux
  '';
}
