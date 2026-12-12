{ pkgs ? import <nixpkgs> {} }:
pkgs.pkgsStatic.stdenv.mkDerivation {
  name = "fcrestore"; src = ./launcher;
  buildPhase = "$CC -O2 -static -s -o fcrestore fcrestore.c";
  installPhase = "mkdir -p $out/bin; cp fcrestore $out/bin/";
}
