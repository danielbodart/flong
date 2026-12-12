. /tmp/claude-1000/s/399488573919/scratchpad/microvm/unikraft/env.sh
for p in gnumake flex bison python3 git unzip wget gawk gnused ncurses.dev pkg-config which diffutils findutils gnutar gzip xz bc perl cpio binutils gnum4 curl; do
  for d in $(nix build --no-link --print-out-paths "nixpkgs#$p" 2>/dev/null); do [ -d "$d/bin" ] && PATH=$d/bin:$PATH; done
done
PATH=/nix/store/vrmsz10y35v48r1jxwsd64a6a8nl0jh3-gcc-wrapper-13.4.0/bin:$PATH
export PATH NIX_HARDENING_ENABLE=""
