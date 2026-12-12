{ pkgs ? import <nixpkgs> {} }:
pkgs.stdenv.mkDerivation { name = "kvmprobe"; src = ./.; buildPhase = "$CC -O2 -o kvmprobe kvmprobe.c"; installPhase = "mkdir -p $out/bin; cp kvmprobe $out/bin/"; }
