# Guest: git status cold on nixpkgs, plain or with fsmonitor + untracked cache.
export PATH=/bin HOME=/tmp/home GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null LANG=C
mkdir -p $HOME
H=/tmp/claude-1000/s/399488573919/scratchpad/microvm/hybrid/bws
if [ "${SAMEPATH:-1}" = 1 ]; then mkdir -p $H && mount --bind /ws $H; else H=/ws; fi
cd $H/nixpkgs || exit 1
cfg="-c safe.directory=*"
[ "$FSM" = 1 ] && cfg="$cfg -c core.fsmonitor=/ws/.bridge/fsm-none.sh -c core.untrackedCache=true"
for n in cold warm; do
  s=$EPOCHREALTIME; git $cfg status > /tmp/st.out 2>&1; rc=$?; e=$EPOCHREALTIME
  awk -v s=$s -v e=$e -v n=$n -v rc=$rc 'BEGIN{printf "@@T git_status_%s %.3f rc=%d\n", n, e-s, rc}'
done
tail -3 /tmp/st.out
