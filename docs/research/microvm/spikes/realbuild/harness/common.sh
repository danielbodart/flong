# common.sh: argument parsing and the run environment, shared by
# run-in-vm.sh and run-on-host.sh. Source it; do not run it.
unset CDPATH

HARNESS=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
REALBUILD=${HARNESS%/harness}

# Build-output dirs that hybrid modes put on guest tmpfs (relative to the
# workspace). A dir that holds git-tracked files is skipped.
DEFAULT_LOCAL_DIRS=".zig-cache zig-out dist build coverage target"

usage() {
  cat >&2 <<'EOF'
Usage: run-in-vm.sh  --mode <mode> --workspace <dir> [options] -- <command...>
       run-on-host.sh --mode <host|host-8cpu> --workspace <dir> [options] -- <command...>

Modes: host host-8cpu (run-on-host.sh; run-in-vm.sh hands them over)
       plain hybrid hybrid-nm hybrid-cache synced (run-in-vm.sh)

Options:
  --cache-image <file>  per-project cache image (default: <realbuild>/caches/<ws name>.img).
                        Its host dir is <file>.d. Make both with seed-cache.sh.
  --vcpus <n>           guest vCPUs, or host CPUs for host-8cpu (default 8)
  --mem <size>          guest RAM, e.g. 8G or 4096M (default 8G)
  --cwd <dir>           command dir (default: $PWD if it is in the workspace, else the workspace)
  --local-dirs <a,b>    override the guest-local output dirs (hybrid modes, --clean)
  --clean               delete the output dirs in the workspace before the run (not timed)
  --env K=V             add an env var for the command (repeatable)
  --pin                 VM: pin vCPU i to the same host CPU that host-8cpu uses
  --core-sched on|off   CHV core scheduling (default off)
  --result-file <file>  append the @@RESULT line to this file
  --verbose             guest kernel log and set -x in the guest script
Output: the command's stdout and stderr, then one line on stderr:
  @@RESULT mode=<m> rc=<n> wall_s=<s> setup_s=<s> total_s=<s>
  wall_s = command wall time (in the guest for VM modes). Exit status = the command's.
EOF
  exit 2
}

parse_args() {
  MODE= WS= CACHE_IMAGE= VCPUS=8 MEM=8G CWD= LOCAL_DIRS_SET=0 LOCAL_DIRS_ARG= CLEAN=0
  PIN=0 CORE_SCHED=off RESULT_FILE= VERBOSE=0
  EXTRA_ENV=()
  while [ $# -gt 0 ]; do
    case $1 in
      --mode) MODE=$2; shift 2 ;;
      --workspace) WS=$2; shift 2 ;;
      --cache-image) CACHE_IMAGE=$2; shift 2 ;;
      --vcpus) VCPUS=$2; shift 2 ;;
      --mem) MEM=$2; shift 2 ;;
      --cwd) CWD=$2; shift 2 ;;
      --local-dirs) LOCAL_DIRS_SET=1; LOCAL_DIRS_ARG=$2; shift 2 ;;
      --clean) CLEAN=1; shift ;;
      --env) EXTRA_ENV+=("$2"); shift 2 ;;
      --pin) PIN=1; shift ;;
      --core-sched) CORE_SCHED=$2; shift 2 ;;
      --result-file) RESULT_FILE=$2; shift 2 ;;
      --verbose) VERBOSE=1; shift ;;
      --) shift; break ;;
      -h|--help) usage ;;
      *) echo "unknown option: $1" >&2; usage ;;
    esac
  done
  CMD=("$@")
  [ -n "$MODE" ] && [ -n "$WS" ] && [ ${#CMD[@]} -gt 0 ] || usage
  [ -d "$WS" ] || { echo "no workspace dir: $WS" >&2; exit 2; }
  WS=$(cd "$WS" && pwd -P)
  [ -n "$CACHE_IMAGE" ] || CACHE_IMAGE=$REALBUILD/caches/$(basename "$WS").img
  mkdir -p "$(dirname "$CACHE_IMAGE")"
  CACHE_IMAGE=$(cd "$(dirname "$CACHE_IMAGE")" && pwd -P)/$(basename "$CACHE_IMAGE")
  CDIR=$CACHE_IMAGE.d
  if [ -z "$CWD" ]; then
    local here; here=$(pwd -P)
    case $here/ in "$WS"/*) CWD=$here ;; *) CWD=$WS ;; esac
  fi
  CWD=$(cd "$CWD" && pwd -P)
  case $CWD/ in "$WS"/*) ;; *) echo "cwd $CWD is not in the workspace $WS" >&2; exit 2 ;; esac
  [[ $VCPUS =~ ^[0-9]+$ ]] && [ "$VCPUS" -ge 1 ] || { echo "bad --vcpus $VCPUS" >&2; exit 2; }
  MEM_MIB=$(mem_mib "$MEM") || { echo "bad --mem $MEM" >&2; exit 2; }
}

mem_mib() { # 8G 8GiB 8192M 8192MiB -> MiB
  local v=${1%iB}; v=${v%B}
  case $v in
    *[Gg]) [[ ${v%?} =~ ^[0-9]+$ ]] && echo $(( ${v%?} * 1024 )) ;;
    *[Mm]) [[ ${v%?} =~ ^[0-9]+$ ]] && echo "${v%?}" ;;
    *) return 1 ;;
  esac
}

# Output dirs for the mode: LOCALDIRS array, relative to the workspace.
local_dirs() { # <mode>
  local list d
  if [ "$LOCAL_DIRS_SET" = 1 ]; then list=${LOCAL_DIRS_ARG//,/ }
  else
    list=$DEFAULT_LOCAL_DIRS
    [ "$1" = hybrid-nm ] && list+=" node_modules"
  fi
  LOCALDIRS=()
  for d in $list; do
    d=${d#./}; d=${d%/}
    case $d in ''|/*|*..*) echo "skip bad local dir: $d" >&2; continue ;; esac
    if [ -d "$WS/.git" ] && [ -n "$(git -C "$WS" ls-files -- "$d" 2>/dev/null | head -n 1)" ]; then
      [ "$VERBOSE" = 1 ] && echo "harness: $d holds tracked files; it stays on the share" >&2
      continue
    fi
    LOCALDIRS+=("$d")
  done
}

clean_dirs() { # delete the output dirs in the workspace (host side)
  local d
  for d in "${LOCALDIRS[@]}"; do rm -rf "${WS:?}/$d"; done
}

# host CPUs for host-8cpu and --pin: one thread per P-core first, then E-cores, then the P-core siblings.
cpu_list() { # <n> -> "0,2,4,..."
  local order=(0 2 4 6 8 10 12 14 16 17 18 19 20 21 22 23 1 3 5 7 9 11 13 15) n=$1 out=() i
  for ((i = 0; i < n && i < ${#order[@]}; i++)); do out+=("${order[i]}"); done
  local IFS=,; echo "${out[*]}"
}

# The command environment. The same paths are used on the host and in the
# guest: the cache dir is mounted at its host path in every VM mode.
build_env() { # <guest|host>
  local v k
  ENVS=(
    "HOME=$HOME" "USER=$(id -un)" "LOGNAME=$(id -un)" "SHELL=/bin/bash"
    "PATH=$PATH" "TERM=${TERM:-dumb}"
    "XDG_CACHE_HOME=$CDIR/xdg"
    "GOPATH=$CDIR/gopath"
    "BUN_INSTALL_CACHE_DIR=$CDIR/bun"
    "npm_config_cache=$CDIR/npm"
    "npm_config_store_dir=$CDIR/pnpm-store"
    "MISE_STATE_DIR=$CDIR/mise-state"
    "MISE_TRUSTED_CONFIG_PATHS=$WS"
    "MISE_OFFLINE=1"
    "MISE_NOT_FOUND_AUTO_INSTALL=false" "MISE_EXEC_AUTO_INSTALL=false" "MISE_TASK_RUN_AUTO_INSTALL=false"
  )
  while IFS= read -r k; do
    case $k in
      LANG|LC_*|TZ|LOCALE_ARCHIVE|NIX_LD|NIX_LD_LIBRARY_PATH|SSL_CERT_FILE|NIX_SSL_CERT_FILE|GO*|CGO_*|ZIG_*|NODE_*|BUN_*|CARGO_*|RUSTUP_*|RUSTFLAGS) ;;
      *) continue ;;
    esac
    case $k in GOPATH|BUN_INSTALL_CACHE_DIR) continue ;; esac
    v=${!k}
    ENVS+=("$k=$v")
  done < <(compgen -e)
  ENVS+=("${EXTRA_ENV[@]}")
}

result_line() { # mode rc wall setup total
  local line="@@RESULT mode=$1 rc=$2 wall_s=$3 setup_s=$4 total_s=$5"
  echo "$line" >&2
  [ -n "$RESULT_FILE" ] && echo "$line ws=$WS cmd=${CMD[*]}" >> "$RESULT_FILE"
  return 0
}

ensure_cache_dir() {
  if [ ! -d "$CDIR" ]; then
    echo "harness: no cache dir $CDIR; making an empty one (run seed-cache.sh to seed it)" >&2
    mkdir -p "$CDIR"
  fi
  mkdir -p "$CDIR/xdg" "$CDIR/gopath" "$CDIR/bun" "$CDIR/npm" "$CDIR/pnpm-store" "$CDIR/mise-state"
}
