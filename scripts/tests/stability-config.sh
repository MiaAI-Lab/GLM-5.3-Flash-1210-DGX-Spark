#!/usr/bin/env bash
# Spark Swapper's fork, its single-Spark defaults: MEMORY_RESERVE_GIB 7, VIDEO_TOKENS 4096, MAX_INFLIGHT PARALLEL+2,
# the heat wait at 90/82 C, TENSORFOLD_MEMORY_PRESSURE=1 and the builtin memory guard's thresholds at TP=1, while TP=2
# keeps its earlier values; validate_config's refusals; and what start.sh hands the engine for them (serve flags,
# environment, docker run flags, the context fit key).
set -euo pipefail
cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.."
fails=0
ok() { echo "stability-config: $1: pass"; }
no() { echo "stability-config: $1: FAIL ($2)" >&2; fails=1; }

# cfg <VAR=value>... -- <names>: the names' values after config.sh, '|'-separated.
cfg() {
  local -a env=()
  while [[ "$1" != -- ]]; do env+=("$1"); shift; done
  shift
  # shellcheck disable=SC2016  # expanded by the inner bash
  env -i PATH="$PATH" HOME="$HOME" GLM_NO_LOCAL=1 "${env[@]}" bash -c '
    source scripts/config.sh
    out=""; for n in "$@"; do out+="${!n}|"; done; printf "%s\n" "${out%|}"' _ "$@"
}
expect() { # expect <name> <want> <got>
  if [[ "$3" == "$2" ]]; then ok "$1"; else no "$1" "got $3, want $2"; fi
}
names=(MEMORY_RESERVE_GIB VIDEO_TOKENS MAX_INFLIGHT TF_HEAT_HIGH TF_HEAT_LOW MEMORY_PRESSURE MEMGUARD_PANIC_GIB
  MEMGUARD_FLOOR_GIB MEMGUARD_HOLD_S MEMGUARD_INTERVAL_S MEMGUARD_PSI_FULL MEMGUARD_PSI_HOLD_S CONTAINER_MEMORY_GIB
  CONTAINER_MEMORY_HOST_GIB CPUSET)
expect 'TP=1 defaults' '7|4096|6|90|82|1|2|3.5|2|1|25|8||5|' "$(cfg TP=1 PARALLEL=4 -- "${names[@]}")"
expect 'TP=1 MAX_INFLIGHT follows PARALLEL' '4' "$(cfg TP=1 PARALLEL=2 -- MAX_INFLIGHT)"
expect 'TP=2 keeps its values' '6.5|16384|0|||0|2|2.5|4|2|25|8||5|' "$(cfg TP=2 WORKER=user@host PARALLEL=4 -- "${names[@]}")"
expect 'an empty TF_HEAT_HIGH turns the heat wait off' '|82' "$(cfg TP=1 TF_HEAT_HIGH= -- TF_HEAT_HIGH TF_HEAT_LOW)"
expect 'TENSORFOLD_MEMORY_PRESSURE=off is taken' '0' "$(cfg TP=1 TENSORFOLD_MEMORY_PRESSURE=off -- MEMORY_PRESSURE)"
expect 'explicit values win' '9|2048|0|85|80' "$(cfg TP=1 MEMORY_RESERVE_GIB=9 VIDEO_TOKENS=2048 MAX_INFLIGHT=0 TF_HEAT_HIGH=85 TF_HEAT_LOW=80 -- MEMORY_RESERVE_GIB VIDEO_TOKENS MAX_INFLIGHT TF_HEAT_HIGH TF_HEAT_LOW)"

# validate_config: check <name> <accepted|refused> [VAR=value]...
check() {
  local name=$1 want=$2 err rc got
  shift 2
  err=$(mktemp)
  env -i PATH="$PATH" HOME="$HOME" GLM_NO_LOCAL=1 TP=1 MODEL_SOURCE=local MODEL_DIR=/tmp/none "$@" bash -c '
    source scripts/prepare.sh
    validate_config >/dev/null' 2>"$err" && rc=0 || rc=$?
  if (( rc == 0 )); then got=accepted
  elif grep -q 'E_CONFIG' "$err"; then got=refused
  else got="error $rc: $(head -1 "$err")"; fi
  rm -f -- "$err"
  if [[ "$got" == "$want" ]]; then ok "validate: $name"; else no "validate: $name" "got $got, want $want"; fi
}
check 'the TP=1 defaults' accepted
check 'the TP=2 defaults' accepted TP=2 WORKER=user@host
check 'heat off with 0' accepted TF_HEAT_HIGH=0
check 'CONTAINER_MEMORY_GIB=100, CPUSET=0-9' accepted CONTAINER_MEMORY_GIB=100 CPUSET=0-9
check 'CONTAINER_MEMORY_GIB=auto' accepted CONTAINER_MEMORY_GIB=auto
check 'VIDEO_TOKENS under 64' refused VIDEO_TOKENS=32
check 'MAX_INFLIGHT over 128' refused MAX_INFLIGHT=200
check 'TF_HEAT_HIGH without TF_HEAT_LOW' refused TF_HEAT_LOW=
check 'TF_HEAT_LOW over TF_HEAT_HIGH' refused TF_HEAT_LOW=95
check 'MEMORY_PRESSURE=2' refused MEMORY_PRESSURE=2
check 'CONTAINER_MEMORY_GIB=lots' refused CONTAINER_MEMORY_GIB=lots
check 'CPUSET=efficiency' refused CPUSET=efficiency
check 'MEMGUARD_PSI_FULL over 100' refused MEMGUARD_PSI_FULL=150
check 'MEMGUARD_PANIC_GIB=low' refused MEMGUARD_PANIC_GIB=low
check 'MEMGUARD_PSI_HOLD_S=0' refused MEMGUARD_PSI_HOLD_S=0
check 'MEMGUARD_PSI_HOLD_S=2.5' refused MEMGUARD_PSI_HOLD_S=2.5
check 'MEMGUARD_PSI_HOLD_S=3' accepted MEMGUARD_PSI_HOLD_S=3

# start.sh's own pieces: the serve flags, the environment and the docker run flags, without running a start.
fn() { awk -v f="$1" '$0 ~ "^" f "\\(\\) \\{" { on = 1 } on { print } on && /^\}/ { exit }' start.sh; }
runargs=$(awk '/^RUN_ARGS=\(/ { on = 1 } on { print } on && /^fi$/ { exit }' start.sh)
pieces=$(printf '%s\n' "$(fn bits)" "$(fn build_serve_args)" "$(fn build_env_args)")
[[ "$pieces" == *'build_serve_args()'*'build_env_args()'* && "$runargs" == RUN_ARGS=* ]] || no 'start.sh pieces' 'not found'
# launch_args <VAR=value>...: SERVE_ARGS, ENV_ARGS and RUN_ARGS, one word a line.
launch_args() {
  # shellcheck disable=SC2016  # expanded by the inner bash
  env -i PATH="$PATH" HOME="$HOME" GLM_NO_LOCAL=1 "$@" bash -c '
    source scripts/prepare.sh
    set +u   # bash before 4.4 calls an empty "${extra[@]}" unbound; a Spark runs bash 5
    eval "$1"; eval "$2"
    TEMPLATE_FILE=""; MANAGED_ENV=" TF_HEAT_HIGH TF_HEAT_LOW TENSORFOLD_MEMORY_PRESSURE "
    build_serve_args 131072; build_env_args
    printf "%s\n" "${SERVE_ARGS[@]}" -- "${ENV_ARGS[@]}" -- "${RUN_ARGS[@]}"' _ "$pieces" "$runargs"
}
has() { grep -qxF -- "$2" <<< "$1"; }
pair() { grep -A1 -xF -- "$2" <<< "$1" | sed -n 2p; }
a=$(launch_args TP=1 PARALLEL=4)
if [[ "$(pair "$a" --vision-video-tokens)" == 4096 && "$(pair "$a" --max-inflight)" == 6 ]] && has "$a" TF_HEAT_HIGH=90 \
  && has "$a" TF_HEAT_LOW=82 && has "$a" TENSORFOLD_MEMORY_PRESSURE=1 && has "$a" TENSORFOLD_MEMORY_RESERVE_GIB=7 \
  && [[ "$(pair "$a" --oom-score-adj)" == 1000 ]] && ! has "$a" --memory && ! has "$a" --cpuset-cpus; then
  ok 'TP=1: --vision-video-tokens 4096, --max-inflight 6, heat, PSI governor, reserve 7, --oom-score-adj 1000'
else no 'TP=1 launch' "$(tr '\n' ' ' <<< "$a")"; fi
a=$(launch_args TP=1 PARALLEL=4 WITH_VIDEO=0 MAX_INFLIGHT=0 TF_HEAT_HIGH= MEMORY_PRESSURE=0 CONTAINER_MEMORY_GIB=100 CPUSET=10-19)
if [[ "$(pair "$a" --vision-video-tokens)" == 64 && "$(pair "$a" --memory)" == 100g && "$(pair "$a" --memory-swap)" == 100g \
  && "$(pair "$a" --cpuset-cpus)" == 10-19 ]] && ! has "$a" --max-inflight && ! grep -q '^TF_HEAT_' <<< "$a" \
  && ! has "$a" TENSORFOLD_MEMORY_PRESSURE=1; then
  ok 'TP=1 switched off: video 64, no admission cap, heat or governor; --memory 100g, --cpuset-cpus'
else no 'TP=1 switched off' "$(tr '\n' ' ' <<< "$a")"; fi
a=$(launch_args TP=2 WORKER=user@host PARALLEL=4 LINK_SELF=10.0.0.1)
if [[ "$(pair "$a" --vision-video-tokens)" == 16384 ]] && has "$a" TENSORFOLD_MEMORY_RESERVE_GIB=6.5 && ! has "$a" --max-inflight \
  && ! grep -q '^TF_HEAT_' <<< "$a" && ! has "$a" TENSORFOLD_MEMORY_PRESSURE=1; then
  ok 'TP=2: the engine default video budget, no cap, heat or governor, reserve 6.5'
else no 'TP=2 launch' "$(tr '\n' ' ' <<< "$a")"; fi
if [[ -r /proc/meminfo ]]; then
  a=$(launch_args TP=1 CONTAINER_MEMORY_GIB=auto CONTAINER_MEMORY_HOST_GIB=5)
  want=$(awk '$1 == "MemTotal:" { printf "%dg\n", $2 / 1048576 - 5 }' /proc/meminfo)
  if [[ "$(pair "$a" --memory)" == "$want" ]]; then ok "CONTAINER_MEMORY_GIB=auto is MemTotal less 5 GiB ($want)"
  else no 'CONTAINER_MEMORY_GIB=auto' "got $(pair "$a" --memory), want $want"; fi
fi

# The context fit key carries every new setting, so a change probes the window again.
key=$(fn fit_key); missing=''
for v in VIDEO_TOKENS MAX_INFLIGHT TF_HEAT_HIGH TF_HEAT_LOW MEMORY_PRESSURE CONTAINER_MEMORY_GIB CONTAINER_MEMORY_HOST_GIB CPUSET; do
  [[ "$key" == *"\"\$$v\""* ]] || missing+=" $v"
done
if [[ -z "$missing" ]]; then ok 'fit_key carries the new settings'; else no 'fit key' "missing:$missing"; fi

# The whole plan, as DRY_RUN=1 ./start.sh prints it (prepare.sh's set_image needs bash 4: a Spark's, not macOS's 3.2).
if (( BASH_VERSINFO[0] >= 4 )); then
  tmp=$(mktemp -d)
  plan=$(env -i PATH="$PATH" HOME="$tmp/home" DATA_DIR="$tmp/data" STATE_DIR="$tmp/state" LOG_DIR="$tmp/logs" GLM_NO_LOCAL=1 \
    DRY_RUN=1 TP=1 PARALLEL=4 ./start.sh 2>&1) || true
  rm -rf -- "$tmp"
  missing=''
  for want in 'reserve 7 GiB' '--oom-score-adj 1000' '--max-inflight 6' '--vision-video-tokens 4096' 'TF_HEAT_HIGH=90' \
    'TF_HEAT_LOW=82' 'TENSORFOLD_MEMORY_PRESSURE=1' 'TENSORFOLD_MEMORY_RESERVE_GIB=7' 'Memory guard (scripts/memguard.sh'; do
    grep -qF -- "$want" <<< "$plan" || missing+=" [$want]"
  done
  if [[ -z "$missing" ]]; then ok 'DRY_RUN=1 ./start.sh plans the TP=1 flags and the builtin guard'
  else no 'DRY_RUN=1 ./start.sh' "missing:$missing; plan tail: $(tail -5 <<< "$plan")"; fi
else
  echo "stability-config: DRY_RUN=1 ./start.sh: skipped (bash $BASH_VERSION; prepare.sh needs bash 4)"
fi
exit "$fails"
