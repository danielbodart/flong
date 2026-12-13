# realbuild harness

Runs a real project command in a Cloud Hypervisor (CHV 53.1) VM or on the host.
Prints the command's wall time and exit status. Passes stdout and stderr through.

## Use

    run-in-vm.sh  --mode <mode> --workspace <dir> [--cache-image <file>] [--vcpus 8] [--mem 8G] [opts] -- <command...>
    run-on-host.sh --mode host|host-8cpu --workspace <dir> [same opts] -- <command...>

- The last stderr line is `@@RESULT mode=<m> rc=<n> wall_s=<s> setup_s=<s> total_s=<s>`.
- `wall_s` is the command only, timed in the guest. `setup_s` is the guest layout setup. `total_s` is the host time for the whole VM run.
- The exit status is the command's exit status. 125 means a harness failure.
- `run-in-vm.sh --help` lists all options.

## Modes

| Mode | Workspace | Output dirs | User caches |
|---|---|---|---|
| host | host | host | `<cache-image>.d` |
| host-8cpu | host, `taskset` to `--vcpus` CPUs (P-cores first) | host | `<cache-image>.d` |
| plain | virtiofs, `cache=auto`, no writeback | share | virtiofs share of `<cache-image>.d` |
| hybrid | as plain | guest tmpfs | as plain |
| hybrid-nm | as plain | guest tmpfs, plus `node_modules` | as plain |
| hybrid-cache | as plain | guest tmpfs | `<cache-image>` (virtio-blk ext4, persists) |
| synced | overlay: lower = virtiofs `cache=always`, upper = guest tmpfs | guest tmpfs | `<cache-image>` |

- Output dirs: `.zig-cache zig-out dist build coverage target`. A dir with git-tracked files stays on the share. Use `--local-dirs a,b` to change the list.
- synced here measures the build only. The real mode must sync both ways with at most 1 s delay: host edits reach the guest, and guest edits reach the host, within 1 s. This harness does not do that yet. Guest writes do not reach the host, and host edits during a run can be missed (`cache=always`). The two-way sync is a separate spike. Do not treat the gap as accepted.

## Set up once

1. Run `build-kernel.sh` (about 2 min) and `setup.sh` (guest init).
2. Copy a project: `mkws.sh ~/Projects/<name>` gives `../ws/<name>`.
3. Seed its caches: `seed-cache.sh --cache-image ../caches/<name>.img --workspace ../ws/<name> -- <warm command>`.

## Bench

    bench-modes.sh -n 5 [-m "<modes>"] --workspace <dir> -- <command...>

It adds `--clean` to each run and prints the median `wall_s` per mode.

## Guest notes

- `guest.sh` makes `/dev/fd` and `/dev/std{in,out,err}` links. devtmpfs does not have them. Bash `<(...)` needs `/dev/fd`.
- `init` (PID 1) reaps every orphan. Without this, a killed orphan stays a zombie, and `kill(pid, 0)` still succeeds on it.
