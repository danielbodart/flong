# Build a tiny uncompressed vmlinux for Firecracker from a fragment on top of tinyconfig.
{ pkgs ? import <nixpkgs> {}, fragment ? ./tiny.fragment }:
pkgs.stdenv.mkDerivation {
  pname = "fc-tiny-vmlinux";
  version = pkgs.linux_6_12.version;
  src = pkgs.linux_6_12.src;
  nativeBuildInputs = with pkgs; [ flex bison bc perl python3 elfutils openssl pkg-config ];
  buildInputs = with pkgs; [ elfutils openssl ];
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
  '';
}
