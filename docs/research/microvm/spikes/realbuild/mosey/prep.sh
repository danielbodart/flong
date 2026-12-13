#!/usr/bin/env bash
# prep.sh: make the snapshots that state.sh copies before each run.
#   snap/cold.img.d  (made by hand once: module cache + Mahimahi traces; see README.md)
#   snap/cold.img    ext4 image of cold.img.d
#   snap/warm.img.d  the cache dir after two host runs of check from cold
#   snap/warm.img    ext4 image of warm.img.d
# The warm runs use the cache dir at its bench path (caches/mosey.img.d), so
# the paths in the go-build and test caches are the ones every mode uses.
set -eu
. "$(dirname "$0")/state.sh"
[ -d "$SNAP/cold.img.d" ] || { echo "no $SNAP/cold.img.d" >&2; exit 1; }
"$H/seed-cache.sh" --cache-image "$SNAP/cold.img" --image-only
reset_state cold
for i in 1 2; do
  run_mode host >"$B/prep-warm$i.log" 2>&1 || { echo "prep: warm run $i failed, see $B/prep-warm$i.log" >&2; exit 1; }
  tail -n 1 "$B/prep-warm$i.log"
done
rmtree "$SNAP/warm.img.d"
cp -a "$IMG.d" "$SNAP/warm.img.d"
"$H/seed-cache.sh" --cache-image "$SNAP/warm.img" --image-only
