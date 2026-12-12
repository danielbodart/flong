#!/usr/bin/env bash
# restore-curl.sh <snapdir> : start firecracker with an API socket, load+resume the snapshot via curl, wait for exit.
d=$1; FC=/nix/store/4vphlcwl1g888y3i4l5ksfrmbx60gm0v-firecracker-1.15.1/bin/firecracker
CURL=${CURL:-curl}
rm -f $d/api.sock $d/v.sock
$FC --api-sock $d/api.sock --level ${FCLEVEL:-Warning} >$d/restore.log 2>&1 &
pid=$!
while [ ! -S $d/api.sock ]; do :; done
$CURL -s --unix-socket $d/api.sock -X PUT http://x/snapshot/load -H 'Content-Type: application/json' \
  -d "{\"snapshot_path\":\"$d/vm.snap\",\"mem_backend\":{\"backend_type\":\"File\",\"backend_path\":\"$d/vm.mem\"},\"resume_vm\":true}" >>$d/restore.log
wait $pid
