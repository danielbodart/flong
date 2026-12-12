#!/usr/bin/env bash
# mkcfg.sh <out.json> <extra boot args> [rootfs file name] [mem MiB] [vsock uds or ""]
set -eu
d=$(cd "$(dirname "$0")" && pwd)
K=$(readlink -f "$d/result-kernel")/vmlinux
R=$(readlink -f "$d/result-rootfs")/${3:-rootfs.erofs}
fstype=erofs; case "$R" in *.ext4) fstype=ext4;; esac
vs=""; if [ -n "${5:-}" ]; then vs=", \"vsock\": { \"guest_cid\": 3, \"uds_path\": \"$5\" }"; fi
cat > "$1" <<J
{
  "boot-source": { "kernel_image_path": "$K",
    "boot_args": "reboot=k panic=-1 root=/dev/vda rootfstype=$fstype ro init=/init $2" },
  "drives": [{ "drive_id": "rootfs", "path_on_host": "$R", "is_root_device": false, "is_read_only": true }],
  "machine-config": { "vcpu_count": 1, "mem_size_mib": ${4:-128} }$vs
}
J
