#!/usr/bin/env bash
# Default model selection (QUANT=2.5bpw vs QUANT=4bpw) and HF auto-download behavior for TP=1 and TP=2.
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
    printf "%s|%s|%s|%s|%s|%s\n" "$MODEL_SOURCE" "$QUANT" "$MODEL_ID" "$MODEL_REVISION" "$MODEL_DIR" "$MODEL_FREE_GIB"')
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

check_cfg 'default (TP=1) uses 2.5bpw + download' \
  "download|2.5bpw|Mia-AiLab/GLM-5.3-Flash-EXL3-2.5bpw|f286c77acef9b5bfe7db601b137a4c496afd6bd8|$tmp_root/data/model|115"

check_cfg 'MODEL_SOURCE=local with explicit MODEL_DIR is accepted' \
  "local|2.5bpw|Mia-AiLab/GLM-5.3-Flash-EXL3-2.5bpw|f286c77acef9b5bfe7db601b137a4c496afd6bd8|$tmp_root/local-model|115" \
  MODEL_SOURCE=local MODEL_DIR="$tmp_root/local-model"

check_refused 'QUANT=3bpw is refused' 'E_CONFIG.*QUANT must be 2\.5bpw or 4bpw' QUANT=3bpw
check_refused 'QUANT=4bpw is refused at TP=1' 'E_CONFIG.*QUANT=4bpw' QUANT=4bpw

check_cfg 'QUANT=4bpw at TP=2 uses EXL3-v2-4bpw + download' \
  "download|4bpw|Mia-AiLab/GLM-5.3-Flash-EXL3-v2-4bpw|d07468e7a82c6e9949cdb6c2a81eae530fa89d74|$tmp_root/data/model-4bpw|180" \
  TP=2 WORKER=user@10.80.0.6 QUANT=4bpw

# End-to-end DRY_RUN=1 ./start.sh verification (defaults to 2.5bpw + HF download)
out_tp1=$(env -i PATH="$PATH" HOME="$tmp_root/home" DATA_DIR="$tmp_root/dry-tp1" STATE_DIR="$tmp_root/state-tp1" GLM_NO_LOCAL=1 DRY_RUN=1 ./start.sh)
if grep -qF "download Mia-AiLab/GLM-5.3-Flash-EXL3-2.5bpw --revision f286c77acef9b5bfe7db601b137a4c496afd6bd8 --local-dir $tmp_root/dry-tp1/model" <<< "$out_tp1"; then
  echo "cyber-config: DRY_RUN start.sh defaults to 2.5bpw + download: pass"
else
  echo "cyber-config: DRY_RUN start.sh defaults to 2.5bpw + download: FAIL" >&2
  fails=1
fi

# End-to-end DRY_RUN=1 ./start-tp2.sh verification (defaults to 2.5bpw + NFS + HF download)
out_tp2=$(env -i PATH="$PATH" HOME="$tmp_root/home" DATA_DIR="$tmp_root/dry-tp2" STATE_DIR="$tmp_root/state-tp2" GLM_NO_LOCAL=1 DRY_RUN=1 WORKER=user@10.80.0.6 ./start-tp2.sh)
if grep -qF "download Mia-AiLab/GLM-5.3-Flash-EXL3-2.5bpw --revision f286c77acef9b5bfe7db601b137a4c496afd6bd8 --local-dir $tmp_root/dry-tp2/model" <<< "$out_tp2"; then
  echo "cyber-config: DRY_RUN start-tp2.sh defaults to 2.5bpw + download: pass"
else
  echo "cyber-config: DRY_RUN start-tp2.sh defaults to 2.5bpw + download: FAIL" >&2
  fails=1
fi

out_tp2_4=$(env -i PATH="$PATH" HOME="$tmp_root/home" DATA_DIR="$tmp_root/dry-tp2-4" STATE_DIR="$tmp_root/state-tp2-4" GLM_NO_LOCAL=1 DRY_RUN=1 WORKER=user@10.80.0.6 QUANT=4bpw ./start-tp2.sh)
if grep -qF "download Mia-AiLab/GLM-5.3-Flash-EXL3-v2-4bpw --revision d07468e7a82c6e9949cdb6c2a81eae530fa89d74 --local-dir $tmp_root/dry-tp2-4/model-4bpw" <<< "$out_tp2_4"; then
  echo "cyber-config: DRY_RUN start-tp2.sh QUANT=4bpw plans 4bpw HF download: pass"
else
  echo "cyber-config: DRY_RUN start-tp2.sh QUANT=4bpw plans 4bpw HF download: FAIL" >&2
  fails=1
fi

# Verify start-tp2.sh does not clobber MEMORY_RESERVE_GIB / CONTEXT / WORKER_WEIGHTS from .env or scripts/local.sh
env_dir="$tmp_root/env-check"
mkdir -p "$env_dir"
cat > "$env_dir/.env" <<'EOF'
WORKER=user@10.80.0.6
MEMORY_RESERVE_GIB=9.5
CONTEXT=262144
WORKER_WEIGHTS=rsync
EOF
got_tp2_env=$(env -i PATH="$PATH" HOME="$tmp_root/home" DATA_DIR="$tmp_root/data" GLM_NO_LOCAL=0 bash -c '
  export TP=2 GLM_TP2=1
  REPO_ROOT_OVERRIDE="$1"
  source scripts/config.sh
  # Verify .env precedence when loaded directly
  printf "%s|%s|%s\n" "$MEMORY_RESERVE_GIB" "$CONTEXT" "$WORKER_WEIGHTS"
' _ "$env_dir")
got_tp2_res=$(env -i PATH="$PATH" HOME="$tmp_root/home" DATA_DIR="$tmp_root/dry-res" STATE_DIR="$tmp_root/state-res" GLM_NO_LOCAL=1 DRY_RUN=1 WORKER=user@10.80.0.6 MEMORY_RESERVE_GIB=9.5 ./start-tp2.sh)
if grep -qF 'reserve 9.5 GiB' <<< "$got_tp2_res" && grep -qF 'TENSORFOLD_MEMORY_RESERVE_GIB=9.5' <<< "$got_tp2_res"; then
  echo "cyber-config: start-tp2.sh preserves MEMORY_RESERVE_GIB=9.5: pass"
else
  echo "cyber-config: start-tp2.sh preserves MEMORY_RESERVE_GIB=9.5: FAIL" >&2
  fails=1
fi
# Also verify start-tp2.sh does not pre-export MEMORY_RESERVE_GIB or CONTEXT before config.sh loads local.sh
if ! grep -qE '^export (MEMORY_RESERVE_GIB|CONTEXT|WORKER_WEIGHTS)=' start-tp2.sh; then
  echo "cyber-config: start-tp2.sh does not clobber local.sh settings: pass"
else
  echo "cyber-config: start-tp2.sh does not clobber local.sh settings: FAIL" >&2
  fails=1
fi

exit $fails
