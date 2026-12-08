#!/usr/bin/env bash
# Default single-Spark model selection (CYBER=0 vs CYBER=1) and auto-download behavior for new users.
set -euo pipefail
cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.."
fails=0
tmp_root=$(mktemp -d)
trap 'rm -rf -- "$tmp_root"' EXIT

check_cfg() { # check_cfg <name> <want_expr> [VAR=value]...
  local name=$1 want=$2 got
  shift 2
  got=$(env -i PATH="$PATH" HOME="$tmp_root/home" DATA_DIR="$tmp_root/data" GLM_NO_LOCAL=1 "$@" bash -c '
    source scripts/prepare.sh
    validate_config >/dev/null
    printf "%s|%s|%s|%s|%s|%s\n" "$MODEL_SOURCE" "$CYBER" "$MODEL_ID" "$MODEL_REVISION" "$MODEL_DIR" "$MODEL_FREE_GIB"')
  if [[ "$got" == "$want" ]]; then
    echo "cyber-config: $name: pass"
  else
    echo "cyber-config: $name: FAIL (got '$got', want '$want')" >&2
    fails=1
  fi
}

check_refused() { # check_refused <name> <pattern> [VAR=value]...
  local name=$1 pat=$2 err rc
  shift 2
  err=$(mktemp)
  env -i PATH="$PATH" HOME="$tmp_root/home" DATA_DIR="$tmp_root/data" GLM_NO_LOCAL=1 "$@" bash -c '
    source scripts/prepare.sh
    validate_config >/dev/null' 2>"$err" && rc=0 || rc=$?
  if (( rc != 0 )) && grep -qE "$pat" "$err"; then
    echo "cyber-config: $name: pass"
  else
    echo "cyber-config: $name: FAIL (rc=$rc, err='$(head -1 "$err")')" >&2
    fails=1
  fi
  rm -f -- "$err"
}

check_cfg 'default (unset CYBER) uses 2.33bpw + download' \
  "download|0|Mia-AiLab/GLM-5.3-Flash-EXL3-2.33bpw|e6fd4917c3bf778c82a1b80d40fa4acf806d6b28|$tmp_root/data/model|115"

check_cfg 'CYBER=0 uses 2.33bpw + download' \
  "download|0|Mia-AiLab/GLM-5.3-Flash-EXL3-2.33bpw|e6fd4917c3bf778c82a1b80d40fa4acf806d6b28|$tmp_root/data/model|115" \
  CYBER=0

check_cfg 'CYBER=1 uses DERISKED-Cyber-EXL3-2.33bpw + download' \
  "download|1|Mia-AiLab/GLM-5.3-Flash-DERISKED-Cyber-EXL3-2.33bpw|c1491ff048173d8c6074cf8839e48df0afd0477b|$tmp_root/data/model-cyber|115" \
  CYBER=1

check_cfg 'MODEL_SOURCE=local with explicit MODEL_DIR is accepted' \
  "local|0|Mia-AiLab/GLM-5.3-Flash-EXL3-2.33bpw|e6fd4917c3bf778c82a1b80d40fa4acf806d6b28|$tmp_root/local-model|115" \
  MODEL_SOURCE=local MODEL_DIR="$tmp_root/local-model"

check_refused 'CYBER=2 is refused' 'E_CONFIG.*CYBER must be 0 or 1' CYBER=2
check_refused 'CYBER=1 + ABLIT=1 is refused' 'E_CONFIG.*CYBER=1, ABLIT=1 and FP8=1' CYBER=1 ABLIT=1
check_refused 'CYBER=1 + FP8=1 is refused' 'E_CONFIG.*CYBER=1, ABLIT=1 and FP8=1' CYBER=1 FP8=1 GLM_TP4=1 TP=4 WORKER=u@a WORKER2=u@b WORKER3=u@c WORKER_WEIGHTS=nfs
check_refused 'CYBER=1 + MODEL_SOURCE=local is refused' 'E_CONFIG.*CYBER=1 fetches' CYBER=1 MODEL_SOURCE=local

# End-to-end DRY_RUN=1 ./start.sh verification for new users (missing model dir -> download plan)
for c in 0 1; do
  if [[ "$c" == 0 ]]; then
    want_repo='Mia-AiLab/GLM-5.3-Flash-EXL3-2.33bpw'
    want_rev='e6fd4917c3bf778c82a1b80d40fa4acf806d6b28'
    want_dir="$tmp_root/dry-$c/model"
  else
    want_repo='Mia-AiLab/GLM-5.3-Flash-DERISKED-Cyber-EXL3-2.33bpw'
    want_rev='c1491ff048173d8c6074cf8839e48df0afd0477b'
    want_dir="$tmp_root/dry-$c/model-cyber"
  fi
  out=$(env -i PATH="$PATH" HOME="$tmp_root/home" DATA_DIR="$tmp_root/dry-$c" STATE_DIR="$tmp_root/state-$c" GLM_NO_LOCAL=1 DRY_RUN=1 CYBER="$c" ./start.sh)
  if grep -qF "download $want_repo --revision $want_rev --local-dir $want_dir" <<< "$out"; then
    echo "cyber-config: DRY_RUN start.sh CYBER=$c plans auto-download: pass"
  else
    echo "cyber-config: DRY_RUN start.sh CYBER=$c plans auto-download: FAIL" >&2
    fails=1
  fi
done

exit $fails
