# erofs (and ext4) image: /init (static) + a Nix closure (coreutils) + /bin/true symlink.
{ pkgs ? import <nixpkgs> {}, init ? import ./init.nix { inherit pkgs; }, payload ? pkgs.coreutils }:
let ci = pkgs.closureInfo { rootPaths = [ payload ]; };
in pkgs.runCommand "fc-rootfs" { nativeBuildInputs = [ pkgs.erofs-utils pkgs.e2fsprogs ]; } ''
  mkdir -p root/nix/store root/bin root/dev root/proc root/sys root/run root/tmp root/workspace
  for p in $(cat ${ci}/store-paths); do cp -a $p root/nix/store/; done
  cp ${init}/init root/init
  ln -s ${payload}/bin/true root/bin/true
  ln -s ${payload}/bin/ls root/bin/ls
  ln -s ${payload}/bin/cat root/bin/cat
  mkdir -p $out
  mkfs.erofs -T0 --all-root $out/rootfs.erofs root
  mkfs.erofs -T0 --all-root -zlz4hc $out/rootfs-lz4.erofs root
  size=$(( $(du -sm root | cut -f1) + 16 ))
  mkfs.ext4 -q -d root -E root_owner=0:0 -O ^has_journal $out/rootfs.ext4 ''${size}M
  du -sh root > $out/size.txt
''
