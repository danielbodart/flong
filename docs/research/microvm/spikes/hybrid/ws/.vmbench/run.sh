W=${W:-/ws}
export PATH=/nix/store/i44fa3973szclz8zzqsqb56c1xkljj86-ws-guest-env/bin HOME=${HOME:-/tmp/home} LANG=C
mkdir -p "$HOME"
export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=safe.directory GIT_CONFIG_VALUE_0='*'
export NIX_CFLAGS_COMPILE="-isystem /nix/store/i44fa3973szclz8zzqsqb56c1xkljj86-ws-guest-env/include" NIX_LDFLAGS="-L/nix/store/i44fa3973szclz8zzqsqb56c1xkljj86-ws-guest-env/lib"
LOG=${TMPDIR:-/tmp}/wl.$$.log
T() {
  local n=$1; shift
  local s=$EPOCHREALTIME
  "$@" >>"$LOG" 2>&1
  local rc=$?
  local e=$EPOCHREALTIME
  if [ $rc = 0 ]; then awk -v s=$s -v e=$e -v n=$n 'BEGIN{printf "@@T %s %.3f\n", n, e-s}'
  else echo "@@FAIL $n rc=$rc"; tail -n 15 "$LOG"; fi
}
case npm in
  zig)
    cd "$W/flong" || exit 1
    export ZIG_GLOBAL_CACHE_DIR="$W/zgc"
    T zig_build zig build -Dset=launcher -Dself=/x -Dtini=/x -Dbwrap=/x -Dpasta=/x -Dnewuidmap=/x -Dnewgidmap=/x -Dcache=/x -Dseccomp=/x ;;
  git)
    cd "$W/nixpkgs" || exit 1
    [ -n "${WS_REFRESH:-}" ] && git update-index -q --refresh >/dev/null 2>&1
    T git_status git status
    T git_status_warm git status
    T git_log_stat git log --stat -200 ;;
  cargo)
    cd "$W/crate" || exit 1
    export CARGO_HOME="$W/cargo-home"
    T cargo_build cargo build ;;
  npm)
    cd "$W/npmproj" || exit 1
    T npm_ci npm ci --offline --cache "$W/npm-cache" --ignore-scripts --no-audit --no-fund --loglevel=error
    T npm_rm rm -rf node_modules ;;
esac
exit 0
