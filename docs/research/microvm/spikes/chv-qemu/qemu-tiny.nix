# Smaller QEMU: minimal + host CPU only + no curl/TLS/crypto/aio/zstd/selinux.
let
  flake = builtins.getFlake "nixpkgs";
  pkgs = flake.legacyPackages.x86_64-linux;
in
(pkgs.qemu.override {
  minimal = true;
  hostCpuOnly = true;
  seccompSupport = true;
  uringSupport = false;
}).overrideAttrs (old: {
  pname = "qemu-tiny";
  configureFlags = (old.configureFlags or [ ]) ++ [
    "--disable-curl" "--disable-gnutls" "--disable-nettle" "--disable-gcrypt"
    "--disable-libssh" "--disable-zstd" "--disable-linux-aio" "--disable-selinux"
    "--disable-libudev" "--disable-slirp" "--disable-bzip2" "--disable-lzo"
    "--disable-snappy" "--disable-png" "--disable-vnc" "--disable-gio"
  ];
})
