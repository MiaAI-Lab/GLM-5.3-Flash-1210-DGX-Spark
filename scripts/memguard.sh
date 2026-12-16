#!/usr/bin/env bash
# The single-Spark memory guard (TP=1), started in the background by start.sh's start_memguard; it outlives start.sh.
#
# A Spark's weights, KV pool and everything else it runs share one unified pool that cannot swap CUDA memory, and a box
# driven into reclaim stops scheduling ordinary programs well before the OOM killer acts: a guard that forks docker,
# awk or sleep every tick stalls exactly when it is needed. So each tick here runs bash builtins only (mapfile, read,
# printf, kill, [[ ]], arithmetic, a timed read for the pause); programs run only at start, and once it has fired.
# Each /proc file is read in one pass (mapfile) and parsed from memory: `while read ...; done < file` seeks back after
# every line on a seekable file, and /proc/zoneinfo (a seq_file) then regenerates itself, under the zone locks, for
# every line it gives.
#
# Each tick: available memory as the engine counts it (MemAvailable plus the free pages parked on the per-CPU lists;
# scripts/memavail.sh's rule; /proc/zoneinfo every tick only under MEMGUARD_FLOOR_GIB + 1 GiB of MemAvailable, else at
# the sample cadence) and PSI's memory "full avg10". It fires on one sample under MEMGUARD_PANIC_GIB, or when available
# stays under MEMGUARD_FLOOR_GIB for MEMGUARD_HOLD_S, or when PSI full avg10 stays at or over MEMGUARD_PSI_FULL (0: no
# PSI test) for MEMGUARD_PSI_HOLD_S (avg10 moves every 2 s, so 8 s by default: at least 3 of its updates). Firing: a
# record in memguard.log (this script's stdout), SIGKILL to the container's init (a graceful stop takes 25-60 s the box
# may not have), docker kill when that is refused, then ./stop.sh to archive the logs.
#
# LOG_DIR/memguard-samples.log gets a line every MEMGUARD_SAMPLE_S, and every tick under twice the floor: available,
# MemAvailable, PSI, the hottest thermal zone and the fans. It sits outside the run directory, so stop.sh's archive and
# cleanup leave it, and the minutes before a crash stay on disk (up to the kernel's writeback delay: appends here are
# not fsync'd).
#
# Settings come from the environment (start_memguard exports config.sh's). MEMGUARD_PROC, MEMGUARD_SYS and
# MEMGUARD_INIT_PID stand in for /proc, /sys and the container's init pid in scripts/tests/memguard-guard.sh.
set -u
export TZ=UTC
PROC=${MEMGUARD_PROC:-/proc}
SYS=${MEMGUARD_SYS:-/sys}
INTERVAL=${MEMGUARD_INTERVAL_S:-1}
HOLD=${MEMGUARD_HOLD_S:-2}
PSI_HOLD=${MEMGUARD_PSI_HOLD_S:-8}
SAMPLE_S=${MEMGUARD_SAMPLE_S:-5}
PIDFILE="$STATE_DIR/memguard.pid"
SAMPLES="$LOG_DIR/memguard-samples.log"

# Timestamps by printf's own clock (bash 4.2+, every Spark); `date` only on an older bash, which a Spark never runs.
if printf -v NOW '%(%s)T' -1 2>/dev/null; then
  now() { printf -v NOW '%(%Y-%m-%dT%H:%M:%SZ)T' -1; }
else
  now() { NOW=$(date -u +%Y-%m-%dT%H:%M:%SZ); }
fi
say() { now; printf '%s [memguard] %s\n' "$NOW" "$*"; }

# One guard at a time: start.sh's "already running" path starts it too.
if read -r old _ 2>/dev/null < "$PIDFILE" && [[ "$old" =~ ^[1-9][0-9]*$ ]] && (( old != $$ )) && kill -0 "$old" 2>/dev/null; then
  say "a guard already runs (pid $old, $PIDFILE); this one exits"
  exit 0
fi
mkdir -p -- "$STATE_DIR" "$LOG_DIR" || exit 1
printf '%s\n' "$$" > "$PIDFILE"
drop_pidfile() { local p; read -r p _ 2>/dev/null < "$PIDFILE" && [[ "$p" == "$$" ]] && rm -f -- "$PIDFILE"; }
trap drop_pidfile EXIT
trap 'exit 143' TERM
trap 'exit 130' INT

# The container's init on the host. --init makes it docker-init, which runs as CONTAINER_USER like this guard, so
# kill -9 reaches it, and the kernel then kills every process in the container's pid namespace.
INIT_PID=${MEMGUARD_INIT_PID:-$(timeout 10 docker inspect -f '{{.State.Pid}}' "$CONTAINER_NAME" 2>/dev/null)}
if ! [[ "$INIT_PID" =~ ^[1-9][0-9]*$ && -e "$PROC/$INIT_PID" ]]; then
  say "no running container $CONTAINER_NAME (init pid '${INIT_PID}'); nothing to guard"
  exit 1
fi
PAGE=${MEMGUARD_PAGE_BYTES:-$(getconf PAGESIZE 2>/dev/null)}
[[ "$PAGE" =~ ^[1-9][0-9]*$ ]] || PAGE=4096

# <var> <GiB, e.g. 3.5>: KiB, truncated. Thresholds are compared in KiB, as /proc/meminfo counts.
gib_kib() {
  local i=${2%%.*} f='' d=1 k
  [[ "$2" == *.* ]] && f=${2#*.}
  f=${f:0:6}
  for (( k = 0; k < ${#f}; k++ )); do d=$(( d * 10 )); done
  printf -v "$1" %s $(( 10#${i:-0} * 1048576 + 10#${f:-0} * 1048576 / d ))
}
# <var> <percent, e.g. 12.34>: hundredths, truncated; -1 for text that is not a number.
hundredths() {
  local i f=''
  if ! [[ "$2" =~ ^[0-9]+(\.[0-9]*)?$ ]]; then printf -v "$1" %s -1; return; fi
  i=${2%%.*}
  [[ "$2" == *.* ]] && f=${2#*.}
  f=${f}00
  printf -v "$1" %s $(( 10#$i * 100 + 10#${f:0:2} ))
}
gib_kib PANIC_KIB "${MEMGUARD_PANIC_GIB:-2}"
gib_kib FLOOR_KIB "${MEMGUARD_FLOOR_GIB:-3.5}"
hundredths PSI_LIMIT "${MEMGUARD_PSI_FULL:-25}"
FAST_KIB=$(( FLOOR_KIB * 2 ))
ZONES_KIB=$(( FLOOR_KIB + 1048576 ))   # MemAvailable under this: /proc/zoneinfo every tick

# The samples log: the previous one is kept as .1 once it passes MEMGUARD_SAMPLES_KB.
SAMPLES_MAX=$(( ${MEMGUARD_SAMPLES_KB:-8192} * 1024 ))
rotate_samples() {
  exec 6>&-
  mv -f -- "$SAMPLES" "$SAMPLES.1" 2>/dev/null
  exec 6>>"$SAMPLES"
  SAMPLES_BYTES=0
}
exec 6>>"$SAMPLES"
SAMPLES_BYTES=$(wc -c < "$SAMPLES" 2>/dev/null) || SAMPLES_BYTES=0
SAMPLES_BYTES=${SAMPLES_BYTES//[!0-9]/}
(( ${SAMPLES_BYTES:-0} < SAMPLES_MAX )) || rotate_samples

# The pause: a timed read on a FIFO this process holds open both ways, so nothing ever arrives and no sleep is forked.
PAUSE_FD=''
if pause_dir=$(mktemp -d 2>/dev/null) && mkfifo "$pause_dir/p" 2>/dev/null && exec 7<>"$pause_dir/p"; then PAUSE_FD=7; fi
[[ -z "${pause_dir:-}" ]] || rm -rf -- "$pause_dir"
pause() {
  if [[ -n "$PAUSE_FD" ]]; then read -r -t "$INTERVAL" -u "$PAUSE_FD" _; else sleep "$INTERVAL"; fi
  return 0
}
[[ -n "$PAUSE_FD" ]] || say "no FIFO for the pause; falling back to sleep (a fork each tick)"

# <file>: its lines in LINES_READ, in one sequential read (bash 4+, every Spark: mapfile seeks back once, at the end).
# The line loop is for bash 3 (the macOS tests), whose files are planted regular files.
if (( BASH_VERSINFO[0] >= 4 )); then
  read_lines() { LINES_READ=(); mapfile -t LINES_READ < "$1"; }
else
  read_lines() { local l; LINES_READ=(); while IFS= read -r l || [[ -n "$l" ]]; do LINES_READ+=("$l"); done < "$1"; }
fi
# MemTotal and MemAvailable (KiB; MA is -1 when the kernel gives none). Lines are split by [[ =~ ]], not a here-string
# (`read <<<` writes a temporary file on bash before 5.1).
read_meminfo() {
  local line
  MT=0; MA=-1
  read_lines "$PROC/meminfo"
  for line in ${LINES_READ[@]+"${LINES_READ[@]}"}; do
    [[ "$line" =~ ^(MemTotal|MemAvailable):[[:space:]]*([0-9]+) ]] || continue
    if [[ "${BASH_REMATCH[1]}" == MemTotal ]]; then MT=${BASH_REMATCH[2]}; else MA=${BASH_REMATCH[2]}; fi
    [[ "$MT" == 0 || "$MA" == -1 ]] || break
  done
}
# The free pages parked on the per-CPU lists, in KiB, by the engine's rule (scripts/memavail.sh): under each zone's
# pagesets line (four-space or "  vm stats" lines), the sum of count: less the sum of high_min: (or 512 MiB when the
# kernel prints none), never below 0; any count or high_min that is not a number counts nothing.
read_parked() {
  local line t w1 w2 rest listed=0 count=0 high=0 bad=0 bytes
  PARKED=0
  [[ -r "$PROC/zoneinfo" ]] || return 0
  read_lines "$PROC/zoneinfo"
  for line in ${LINES_READ[@]+"${LINES_READ[@]}"}; do
    [[ "$line" != *$'\r'* ]] || line=${line//$'\r'/ }
    t=${line#"${line%%[![:space:]]*}"}; t=${t%"${t##*[![:space:]]}"}
    if [[ "$t" == pagesets ]]; then listed=1; continue; fi
    if (( listed )) && [[ "$line" != '    '* && "$line" != '  vm stats'* ]]; then listed=0; continue; fi
    (( listed )) || continue
    w1=${t%%[[:space:]]*}
    [[ "$w1" == count: || "$w1" == high_min: ]] || continue
    rest=${t#"$w1"}; rest=${rest#"${rest%%[![:space:]]*}"}; w2=${rest%%[[:space:]]*}
    if [[ -z "$w2" || "$w2" == *[!0-9]* ]]; then bad=1; continue; fi
    if [[ "$w1" == count: ]]; then count=$(( count + 10#$w2 )); else high=$(( high + 10#$w2 )); fi
  done
  (( !bad && count > 0 )) || return 0
  if (( high > 0 )); then bytes=$(( (count - high) * PAGE )); else bytes=$(( count * PAGE - 536870912 )); fi
  (( bytes <= 0 )) || PARKED=$(( bytes / 1024 ))
}
# PSI some and full avg10 as printed ('-' without /proc/pressure/memory) and full in hundredths (-1: none).
read_psi() {
  local line
  PSI_SOME=-; PSI_FULL=-; PSI_FULL_H=-1
  [[ -r "$PROC/pressure/memory" ]] || return 0
  read_lines "$PROC/pressure/memory"
  for line in ${LINES_READ[@]+"${LINES_READ[@]}"}; do
    [[ "$line" =~ ^(some|full)[[:space:]]+avg10=([^[:space:]]*) ]] || continue
    if [[ "${BASH_REMATCH[1]}" == some ]]; then PSI_SOME=${BASH_REMATCH[2]}; else PSI_FULL=${BASH_REMATCH[2]}; fi
  done
  hundredths PSI_FULL_H "$PSI_FULL"
}
# The hottest thermal zone (degrees C, one decimal) and the ACPI fans' rpm. A thermal or fan read can go through the
# embedded controller, so these are taken at the sample cadence only, after the tick's memory decision.
read_heat() {
  local f t max=''
  for f in "$SYS"/class/thermal/thermal_zone*/temp; do
    read -r t 2>/dev/null < "$f" || continue
    [[ "$t" =~ ^-?[0-9]+$ ]] || continue
    if [[ -z "$max" ]] || (( t > max )); then max=$t; fi
  done
  TEMP_C=-
  if [[ -n "$max" ]]; then
    if (( max < 0 )); then TEMP_C="-"; max=$(( -max )); else TEMP_C=''; fi
    TEMP_C+="$(( max / 1000 )).$(( max % 1000 / 100 ))"
  fi
  FANS=''
  for f in "$SYS"/bus/acpi/devices/PNP0C0B:0*/fan_speed_rpm; do
    read -r t 2>/dev/null < "$f" || continue
    FANS+=${FANS:+,}$t
  done
  FANS=${FANS:--}
}

sample() { # sample [note]
  local line
  now
  printf -v line '%s avail_kib=%s memavail_kib=%s parked_kib=%s psi_some10=%s psi_full10=%s temp_c=%s fans_rpm=%s%s\n' \
    "$NOW" "$AVAIL" "$MA" "$PARKED" "$PSI_SOME" "$PSI_FULL" "$TEMP_C" "$FANS" "${1:+ $1}"
  printf '%s' "$line" >&6
  SAMPLES_BYTES=$(( SAMPLES_BYTES + ${#line} ))
  (( SAMPLES_BYTES < SAMPLES_MAX )) || rotate_samples
}

fire() { # fire <reason>
  local line mem='' psi='' i
  # The files as they were when the guard decided, read before the kill frees the memory.
  read_lines "$PROC/meminfo"
  for line in ${LINES_READ[@]+"${LINES_READ[@]}"}; do mem+="$line"$'\n'; done
  if [[ -r "$PROC/pressure/memory" ]]; then
    read_lines "$PROC/pressure/memory"
    for line in ${LINES_READ[@]+"${LINES_READ[@]}"}; do psi+="$line"$'\n'; done
  fi
  say "FIRE: $1: ${AVAIL} KiB available (MemAvailable ${MA} KiB + ${PARKED} KiB parked; panic ${PANIC_KIB}, floor ${FLOOR_KIB} KiB), PSI some avg10 ${PSI_SOME} full avg10 ${PSI_FULL}; SIGKILL the container ($CONTAINER_NAME, init pid $INIT_PID)"
  if kill -9 "$INIT_PID" 2>/dev/null; then
    say "sent SIGKILL to pid $INIT_PID"
  else
    say "kill -9 $INIT_PID was refused; docker kill -s KILL $CONTAINER_NAME"
    timeout 10 docker kill -s KILL "$CONTAINER_NAME" >/dev/null 2>&1 || say "docker kill failed too"
  fi
  printf -- '--- %s/meminfo at the decision\n%s' "$PROC" "$mem"
  [[ -z "$psi" ]] || printf -- '--- %s/pressure/memory at the decision\n%s' "$PROC" "$psi"
  read_heat
  sample "FIRE $1"
  for (( i = 0; i < 10; i++ )); do
    { [[ -e "$PROC/$INIT_PID" ]] && kill -0 "$INIT_PID" 2>/dev/null; } || break
    pause
  done
  # The rest is ./stop.sh's: save the logs (this file among them), archive, remove the container. The pidfile goes
  # first, so stop.sh does not stop this guard while it waits for it.
  drop_pidfile
  say "running ./stop.sh to archive the logs"
  MEMGUARD=0 timeout "${MEMGUARD_STOP_TIMEOUT_S:-180}" "$REPO_ROOT/stop.sh" 2>&1 6>&- 7>&- || say "stop.sh did not finish cleanly (status $?)"
  exit 0
}

say "watching $CONTAINER_NAME (init pid $INIT_PID) every ${INTERVAL} s: fire under ${MEMGUARD_PANIC_GIB:-2} GiB at once, under ${MEMGUARD_FLOOR_GIB:-3.5} GiB for ${HOLD} s, or at PSI full avg10 >= ${MEMGUARD_PSI_FULL:-25} for ${PSI_HOLD} s; samples in $SAMPLES"
floor_since=''; psi_since=''; next_sample=0; TEMP_C=-; FANS=-; PARKED=0
while [[ -e "$PROC/$INIT_PID" ]]; do
  # SECONDS follows the wall clock: a step back (an NTP correction) must not hold the samples or a hold for its size.
  (( next_sample - SECONDS <= SAMPLE_S )) || next_sample=$SECONDS
  [[ -z "$floor_since" ]] || (( floor_since <= SECONDS )) || floor_since=$(( SECONDS - INTERVAL ))
  [[ -z "$psi_since" ]] || (( psi_since <= SECONDS )) || psi_since=$(( SECONDS - INTERVAL ))
  read_meminfo
  read_psi
  if (( MA < 0 )); then
    AVAIL=-1
  else
    # The parked pages only add, so they are counted when MemAvailable alone is within 1 GiB of the floor or a sample is
    # due (above that, available is over the floor whatever they hold).
    if (( MA < ZONES_KIB || SECONDS >= next_sample )); then read_parked; fi
    AVAIL=$(( MA + PARKED ))
    (( MT <= 0 || AVAIL <= MT )) || AVAIL=$MT
    # A sample stands for the interval before it, so a hold of one interval fires on the first sample under.
    if (( AVAIL < FLOOR_KIB )); then floor_since=${floor_since:-$(( SECONDS - INTERVAL ))}; else floor_since=''; fi
    if (( PSI_LIMIT > 0 && PSI_FULL_H >= PSI_LIMIT )); then psi_since=${psi_since:-$(( SECONDS - INTERVAL ))}; else psi_since=''; fi
    if (( AVAIL < PANIC_KIB )); then fire "available under MEMGUARD_PANIC_GIB=${MEMGUARD_PANIC_GIB:-2}"
    elif [[ -n "$floor_since" ]] && (( SECONDS - floor_since >= HOLD )); then
      fire "available under MEMGUARD_FLOOR_GIB=${MEMGUARD_FLOOR_GIB:-3.5} for $(( SECONDS - floor_since )) s"
    elif [[ -n "$psi_since" ]] && (( SECONDS - psi_since >= PSI_HOLD )); then
      fire "PSI memory full avg10 at or over MEMGUARD_PSI_FULL=${MEMGUARD_PSI_FULL:-25} for $(( SECONDS - psi_since )) s"
    fi
  fi
  if (( SECONDS >= next_sample )); then
    read_heat
    sample
    next_sample=$(( SECONDS + SAMPLE_S ))
  elif (( AVAIL >= 0 && AVAIL < FAST_KIB )); then
    sample
  fi
  pause
done
say "container init pid $INIT_PID is gone; the guard exits"
