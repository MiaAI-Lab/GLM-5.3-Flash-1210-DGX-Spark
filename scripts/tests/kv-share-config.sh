#!/usr/bin/env bash
# KV_SHARE (TF_KV_SHARE) defaults to 2 on TP=1 with paged KV (fitting inside PROMPT_CACHE_GIB=1), 0 otherwise,
# and requires KV_PAGES=on when enabled.
set -euo pipefail
cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.."
fails=0

check_val() { # check_val <name> <want: accepted|refused> [VAR=value]...
  local name=$1 want=$2 err rc got
  shift 2
  err=$(mktemp)
  env -i PATH="$PATH" HOME="$HOME" TP=1 KV=fp8 KV_PAGES=on DRAFTER=dflash2 PARALLEL=4 "$@" bash -c '
    source scripts/prepare.sh
    validate_config >/dev/null' 2>"$err" && rc=0 || rc=$?
  if (( rc == 0 )); then got=accepted
  elif grep -q 'E_CONFIG.*KV_SHARE' "$err"; then got=refused
  else got="error $rc: $(head -1 "$err")"; fi
  rm -f -- "$err"
  if [[ "$got" == "$want" ]]; then echo "kv-share: $name: pass"
  else echo "kv-share: $name: FAIL (got $got, want $want)" >&2; fails=1; fi
}

check_default() { # check_default <name> <want KV_SHARE> [VAR=value]...
  local name=$1 want=$2 got
  shift 2
  got=$(env -i PATH="$PATH" HOME="$HOME" "$@" bash -c '
    source scripts/config.sh
    echo "$KV_SHARE"')
  if [[ "$got" == "$want" ]]; then echo "kv-share: $name: pass"
  else echo "kv-share: $name: FAIL (got $got, want $want)" >&2; fails=1; fi
}

check_default 'TP=1 paged defaults to 2' 2 TP=1 KV_PAGES=on
check_default 'TP=1 KV_PAGES=off defaults to 0' 0 TP=1 KV_PAGES=off
check_default 'TP=2 defaults to 0' 0 TP=2 WORKER=user@host KV_PAGES=on
check_default 'exported TF_KV_SHARE is respected' 4 TP=1 KV_PAGES=on TF_KV_SHARE=4

check_val 'default TP=1 accepted' accepted
check_val 'KV_SHARE=0 accepted' accepted KV_SHARE=0
check_val 'KV_SHARE=4 accepted' accepted KV_SHARE=4
check_val 'KV_SHARE>0 with KV_PAGES=off refused' refused KV_SHARE=2 KV_PAGES=off
check_val 'non-integer KV_SHARE refused' refused KV_SHARE=abc
check_val 'negative KV_SHARE refused' refused KV_SHARE=-1

# Verify start.sh passes TF_KV_SHARE when KV_SHARE>0 and omits it when 0.
check_env() { # check_env <kv_share> <want>
  local val=$1 want=$2 got
  got=$(env -i PATH="$PATH" KV_SHARE="$val" bash -c '
    eval "$(awk "/^bits\\(\\) \\{/" start.sh)"
    eval "$(awk "/^build_env_args\\(\\) \\{/,/^\\}/" start.sh)"
    MANAGED_ENV=" TF_KV_SHARE TF_GLM_L2PF " EXTRA_EOS=none THINK_OFF_SPLIT=0 DENSE=q8 HEAD=bf16 L2PF=1 KV_SHARD=0 CACHE_FIRST=1 HOST_CACHE_GIB=0 PREFILL_BUDGET=""
    build_env_args
    for a in "${ENV_ARGS[@]}"; do [[ "$a" != TF_KV_SHARE=* ]] || echo "${a#TF_KV_SHARE=}"; done')
  if [[ "$got" == "$want" ]]; then echo "kv-share: env KV_SHARE=$val: pass"
  else echo "kv-share: env KV_SHARE=$val: FAIL (got '${got}', want '$want')" >&2; fails=1; fi
}
check_env 0 ''
check_env 2 2
check_env 4 4

exit $fails
