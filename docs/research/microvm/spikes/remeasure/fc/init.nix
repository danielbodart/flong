{ pkgs ? import <nixpkgs> {} }:
pkgs.pkgsStatic.stdenv.mkDerivation {
  name = "fc-tiny-init";
  src = ./init;
  buildPhase = "$CC -O2 -static -s -o init init.c";
  installPhase = "mkdir -p $out; cp init $out/";
}
