# Guest tool set for the live-workspace workload spike.
let pkgs = import (builtins.getFlake "nixpkgs") {}; in
pkgs.buildEnv {
  name = "ws-guest-env";
  paths = with pkgs; [
    bashInteractive coreutils findutils gnugrep gnused gawk gnutar gzip xz diffutils which
    git zig_0_15 cargo rustc gcc nodejs libseccomp.dev libseccomp.lib python3 inotify-tools util-linux procps
  ];
  extraOutputsToInstall = [ "dev" "lib" ];
}
