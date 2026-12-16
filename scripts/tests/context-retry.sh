#!/usr/bin/env bash
# start.sh's retry after a refused start (next_context and fit_context) on planted rank logs, under start.sh's own
# set -euo pipefail. At TP=1 with the 7 GiB reserve a 768K CONTEXT=auto start meets the engine's TooMany refusal
# (native/cuda_kv_pool.zig: "--parallel N needs X GiB for its other streams' fixed parts, ... leaves R GiB"); the retry
# must size the next window from it, and size the NoStream refusal's so the next start does not land in TooMany. A
# refusal with nothing to retry must stop with E_START, never exit silently (the fixed-parts grep under pipefail).
set -euo pipefail
cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.."

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
fails=0
ok() { echo "context-retry: $1: pass"; }
no() { echo "context-retry: $1: FAIL ($2)" >&2; fails=1; }

awk '/^(fit_boot_id|remembered_context|remember_context|fit_context|next_context)\(\) \{/,/^\}/' start.sh > "$tmp/fns.sh"
for f in fit_context next_context remember_context remembered_context; do
  grep -q "^$f() {" "$tmp/fns.sh" || { echo "context-retry: start.sh has no $f" >&2; exit 1; }
done
# The loop after a refused start is the one under test.
awk '/^  while :; do$/,/^  done$/' start.sh | grep -qx '    next_context' || no 'start.sh retry loop' 'it does not call next_context'

# The README's TP=1 measurement at the 4.5 GiB reserve, less the 2.5 GiB more the 7 GiB reserve takes: about 5.47 GiB
# of room, and 3 x 638 MiB for the other streams' fixed parts at --parallel 4.
TOOMANY="error: --parallel 4 needs 1.87 GiB for its other streams' fixed parts, state runs and a page each, and the CUDA memory budget leaves 5.47 GiB: serve fewer, or free device memory"
NOSTREAM='error: the CUDA memory budget fits no stream beside the model: one at a 786432-token window takes 5.10 GiB of KV pages, and the budget leaves 5.00 GiB'

# retry <name> <log line> [VAR=value]...: next_context on a rank log holding the line; OUT holds stdout and stderr,
# RC the status.
retry() {
  local d="$tmp/$1"
  mkdir -p "$d"
  printf 'loading...\n%s\n' "$2" > "$d/rank0.log"
  shift 2
  # shellcheck disable=SC2016  # expanded by the inner bash
  OUT=$(env -i PATH="$PATH" HOME="$HOME" RUN_LOG_DIR="$d" FIT_FILE="$d/context-fit.tsv" STATE_DIR="$d" CTX=786432 \
    CONTEXT=auto CONTEXT_RETRY=1 CONTEXT_FIT_MARGIN=0.93 PARALLEL=4 PROMPT_CACHE_GIB=1 ATTEMPT=1 MEMORY_RESERVE_GIB=7 \
    CONTEXT_MAX=786432 FIT_BOOT_ID=boot-aaa "$@" bash -c '
      set -euo pipefail
      fail() { printf "[%s] %s\n" "$1" "$2" >&2; exit 1; }
      show_failure() { echo "(show_failure)" >&2; }
      source "$1"
      next_context
      echo "new=$new"
      [[ -z "$new" ]] || { remember_context key "$new"; echo "remembered=$(remembered_context key)"; }' _ "$tmp/fns.sh" 2>&1) && RC=0 || RC=$?
}
# fits <window> <room GiB> <other streams GiB>: the window's pages (3.40 MiB each, 512 rows) and the fixed parts fit.
fits() { python3 -c 'import sys; w, r, x = int(sys.argv[1]), float(sys.argv[2]), float(sys.argv[3]); sys.exit(0 if -(-w // 512) * 3.40 / 1024 + x <= r else 1)' "$@"; }

# 1. TooMany under CONTEXT=auto: floor(((5.47 - 1.87 - 1 - 0.25) GiB / 6963 B) x 0.93 / 1024) x 1024, kept for this boot.
retry toomany "$TOOMANY"
if (( RC != 0 )); then no 'TooMany: a smaller window' "status $RC: $OUT"
elif [[ "$OUT" != *'new=336896'* ]]; then no 'TooMany: a smaller window' "$OUT"
elif [[ "$OUT" != *'remembered=336896'* ]]; then no 'TooMany: kept for this boot' "$OUT"
elif ! fits 336896 5.47 1.87; then no 'TooMany: a smaller window' 'the window and the fixed parts still do not fit'
else ok 'TooMany under CONTEXT=auto retries at 336896 (fixed parts and the cache out first), kept for this boot'; fi

# 2. NoStream: the other three streams' fixed parts (CONTEXT_FIT_FIXED_GIB 0.4) and the cache come out before scaling,
#    so the next start's window leaves the fixed parts room (no TooMany on attempt 2).
retry nostream "$NOSTREAM"
if (( RC != 0 )); then no 'NoStream' "status $RC: $OUT"
elif [[ "$OUT" != *'new=401408'* ]]; then no 'NoStream' "$OUT"
elif ! fits 401408 5.00 1.87; then no 'NoStream' 'attempt 2 would meet TooMany'
else ok 'NoStream retries at 401408, which leaves the other streams their fixed parts'; fi

# 3. An engine "fits: ... --context T" hint still wins over the figures.
retry hint "$TOOMANY"$'\n''fits: --parallel 4, TENSORFOLD_MEMORY_RESERVE_GIB=5 (now 7), --context 300000'
if (( RC == 0 )) && [[ "$OUT" == *'new=296960'* ]]; then ok 'a fits: hint wins'; else no 'fits: hint' "status $RC: $OUT"; fi

# 4. TooMany with an explicit CONTEXT: E_START naming the refusal, not a silent exit.
retry explicit "$TOOMANY" CONTEXT=786432
if (( RC == 1 )) && [[ "$OUT" == *'[E_START] The shared KV page pool'*'needs 1.87 GiB for its other streams'* && "$OUT" == *'(show_failure)'* ]]; then
  ok 'TooMany with an explicit CONTEXT stops with E_START'
else no 'explicit CONTEXT' "status $RC: $OUT"; fi

# 5. TooMany where no window of 8192 or more fits: E_START, not a silent exit.
retry tiny "error: --parallel 4 needs 1.87 GiB for its other streams' fixed parts, state runs and a page each, and the CUDA memory budget leaves 3.00 GiB: serve fewer, or free device memory"
if (( RC == 1 )) && [[ "$OUT" == *'[E_START]'*'leaves 3.00 GiB'* ]]; then ok 'TooMany with no window that fits stops with E_START'
else no 'no window fits' "status $RC: $OUT"; fi

# 6. PARALLEL=auto never meets TooMany (the engine serves fewer): NoStream takes out the cache only.
retry auto "$NOSTREAM" PARALLEL=auto
if (( RC == 0 )) && [[ "$OUT" == *'new=573440'* ]]; then ok 'PARALLEL=auto: NoStream takes out the cache only'; else no 'PARALLEL=auto' "status $RC: $OUT"; fi

exit "$fails"
