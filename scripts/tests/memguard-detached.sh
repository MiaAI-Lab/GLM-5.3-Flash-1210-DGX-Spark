#!/usr/bin/env bash
# The memory guard start.sh leaves behind must hold none of start.sh's stdin, stdout or stderr: a caller such as
# `ssh spark './start.sh'` waits for the last writer of its pipe, and a guard that kept the pipe open kept the ssh
# session open with it (issue 7). The test runs start_memguard with pipes on all three, for both guards (TP=1's
# scripts/memguard.sh and TP=2's loop), and reads the guard's descriptors from /proc (lsof where there is no /proc).
set -euo pipefail
cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.."
tmp=$(mktemp -d); trap 'rm -rf -- "$tmp"' EXIT
# The function alone, from start.sh (sourcing start.sh would run the start).
fn=$(awk '/^start_memguard\(\) \{/ { on = 1 } on { print } on && /^\}/ { exit }' start.sh)
[[ -n "$fn" ]] || { echo 'start_memguard not found in start.sh' >&2; exit 1; }
mkdir -p "$tmp/scripts" "$tmp/proc" "$tmp/state" "$tmp/logs"
cp scripts/memguard.sh "$tmp/scripts/"
printf 'MemTotal:       125000000 kB\nMemAvailable:    60000000 kB\n' > "$tmp/proc/meminfo"
{ cat <<'SCRIPT'
set -u
docker() { echo true; }
mem_avail_gb() { echo 50; }
worker_avail_gib() { echo 50; }
at_least() { return 0; }
worker_host() { echo worker; }
memguard_pid() { return 1; }
log() { :; }
SCRIPT
  printf '%s\n' "$fn"
  cat <<'SCRIPT'
start_memguard
sleep 0.5   # the guard's own redirections are made in its process, after the fork
if [[ -d "/proc/$MEMGUARD_PID/fd" ]]; then
  for fd in 0 1 2; do readlink "/proc/$MEMGUARD_PID/fd/$fd" || echo "fd $fd: unreadable"; done
else
  lsof -a -p "$MEMGUARD_PID" -d 0,1,2 -Ftn 2>/dev/null | awk '
    /^t/ { t = substr($0, 2) }
    /^n/ { n = substr($0, 2); if (t == "PIPE" || t == "FIFO") print "pipe:" n; else if (t == "unix") print "socket:" n; else print n }'
fi
kill "$MEMGUARD_PID" 2>/dev/null; wait "$MEMGUARD_PID" 2>/dev/null || true
SCRIPT
} > "$tmp/run.sh"
status=0
for tp in 1 2; do
  # stdin, stdout and stderr are pipes here. The TP=1 guard watches this test's shell, through a planted /proc.
  mkdir -p "$tmp/proc/$$"
  fds=$(echo | TP=$tp MEMGUARD=1 DRY_RUN=0 MEMGUARD_INTERVAL_S=1 MEMGUARD_FLOOR_GIB=2.5 MEMGUARD_HOLD_S=4 \
    MEMGUARD_PANIC_GIB=2 MEMGUARD_PSI_FULL=25 MEMGUARD_PSI_HOLD_S=8 MEMGUARD_SAMPLE_S=5 MEMGUARD_SAMPLES_KB=8192 \
    MEMGUARD_PROC="$tmp/proc" MEMGUARD_SYS="$tmp" MEMGUARD_INIT_PID=$$ \
    RUN_LOG_DIR="$tmp" REPO_ROOT="$tmp" STATE_DIR="$tmp/state" LOG_DIR="$tmp/logs" CONTAINER_NAME=test bash "$tmp/run.sh" 2>&1)
  while IFS= read -r line; do
    case "$line" in
      pipe:*|*unreadable*|socket:*) echo "TP=$tp: memguard holds the caller's descriptor: $line" >&2; status=1 ;;
    esac
  done <<< "$fds"
  grep -q 'memguard.log$' <<< "$fds" || { echo "TP=$tp: memguard's stdout is not its log: $fds" >&2; status=1; }
done
grep -q '\[memguard\] watching test' "$tmp/memguard.log" || { echo "the TP=1 guard did not start: $(cat "$tmp/memguard.log")" >&2; status=1; }
(( status == 0 )) && echo 'memguard-detached: pass'
exit "$status"
