#!/usr/bin/env bash
# ratios.sh <bench-hybrid output>: median per layout and ratio to host, as a markdown table.
awk '$2 && $3 ~ /^median_s=/ { m=$1; l=$2; v=substr($3,10); V[m,l]=v; if (!(m in seen)) { seen[m]=1; M[++nm]=m }; if (!(l in sl)) { sl[l]=1; L[++nl]=l } }
END { printf "| metric |"; for (j=1;j<=nl;j++) printf " %s |", L[j]; print ""; printf "|---|"; for (j=1;j<=nl;j++) printf "---|"; print "";
  for (i=1;i<=nm;i++) { m=M[i]; h=V[m,"host"]; printf "| %s |", m;
    for (j=1;j<=nl;j++) { v=V[m,L[j]]; if (L[j]=="host") printf " %.3f s |", v; else if (v!="" && h>0) printf " %.2f |", v/h; else printf " - |" } print "" } }' "$1"
