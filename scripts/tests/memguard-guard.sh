#!/usr/bin/env bash
# scripts/memguard.sh (the TP=1 memory guard) on a planted /proc and /sys, with a sleeping process standing in for the
# container's init: it fires on one sample under the panic floor, after MEMGUARD_HOLD_S under the floor, and on PSI
# after MEMGUARD_PSI_HOLD_S; it does not fire above the floor (counting the parked per-CPU pages) and exits once the
# init is gone; it reads /proc/zoneinfo every tick only within 1 GiB of the floor; it writes and rotates the samples
# log; and its pidfile keeps a second guard from starting. No Spark, Docker or Linux needed. Under bash 3 (macOS) the
# guard reads its files line by line; on bash 4+ (every Spark) with mapfile, so run it there too when one is at hand.
set -euo pipefail
cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.."
repo=$PWD
root=$(mktemp -d)
declare -a kids=()
# shellcheck disable=SC2329  # the EXIT trap's
cleanup() { local p; for p in "${kids[@]}"; do kill "$p" 2>/dev/null || true; done; rm -rf -- "$root"; }
trap cleanup EXIT
fails=0
pass() { echo "memguard-guard: $1: pass"; }
bad() { echo "memguard-guard: $1: FAIL ($2)" >&2; fails=1; }

# The fire path's `timeout` is coreutils'; a stand-in where there is none (macOS).
if ! command -v timeout >/dev/null; then
  mkdir -p "$root/bin"
  printf '#!/bin/sh\nshift\nexec "$@"\n' > "$root/bin/timeout"
  chmod +x "$root/bin/timeout"
  PATH="$root/bin:$PATH"
fi

GIB=1048576   # KiB
# case_dir <name> <MemAvailable KiB> <parked pages> <PSI full avg10>: a planted /proc, /sys, STATE_DIR, LOG_DIR and a
# stop.sh that records how it was called. Parked pages sit over a 1000-page resting level.
case_dir() {
  local c="$root/$1" count=$(( $3 / 2 + 500 ))
  mkdir -p "$c/proc/pressure" "$c/sys/class/thermal/thermal_zone0" "$c/sys/class/thermal/thermal_zone1" \
    "$c/sys/bus/acpi/devices/PNP0C0B:00" "$c/sys/bus/acpi/devices/PNP0C0B:01" "$c/state" "$c/logs/run" "$c/repo"
  printf 'MemTotal:       125000000 kB\nMemFree:          1000000 kB\nMemAvailable:   %s kB\nBuffers:            1000 kB\n' "$2" > "$c/proc/meminfo"
  cat > "$c/proc/zoneinfo" <<ZONE
Node 0, zone   Normal
  pages free     1000
        min      100
  pagesets
    cpu: 0
              count: $count
              high:  2000
              batch: 63
              high_min: 500
  vm stats threshold: 64
    cpu: 1
              count: $(( $3 - count + 1000 ))
              high:  2000
              batch: 63
              high_min: 500
  vm stats threshold: 64
  node_unreclaimable:  0
ZONE
  printf 'some avg10=1.50 avg60=0.40 avg300=0.10 total=123\nfull avg10=%s avg60=0.20 avg300=0.05 total=45\n' "$4" > "$c/proc/pressure/memory"
  echo 45000 > "$c/sys/class/thermal/thermal_zone0/temp"
  echo 71500 > "$c/sys/class/thermal/thermal_zone1/temp"
  echo 2400 > "$c/sys/bus/acpi/devices/PNP0C0B:00/fan_speed_rpm"
  echo 0 > "$c/sys/bus/acpi/devices/PNP0C0B:01/fan_speed_rpm"
  # shellcheck disable=SC2016  # $MEMGUARD is stop.sh's own
  printf '#!/bin/sh\necho "stop.sh MEMGUARD=$MEMGUARD" >> "%s/stopped"\n' "$c" > "$c/repo/stop.sh"
  chmod +x "$c/repo/stop.sh"
}
# A process standing in for the container's init, with its planted /proc entry.
dummy() { sleep 300 & DUMMY=$!; disown "$DUMMY"; kids+=("$DUMMY"); mkdir -p "$root/$1/proc/$DUMMY"; }
# start_guard <case> [VAR=value]...: the guard in the background, its stdout as memguard.log.
start_guard() {
  local c="$root/$1"; shift
  env -i PATH="$PATH" HOME="$HOME" CONTAINER_NAME=test STATE_DIR="$c/state" LOG_DIR="$c/logs" REPO_ROOT="$c/repo" \
    MEMGUARD_PROC="$c/proc" MEMGUARD_SYS="$c/sys" MEMGUARD_INIT_PID="$DUMMY" MEMGUARD_PAGE_BYTES=4096 \
    MEMGUARD_INTERVAL_S=1 MEMGUARD_HOLD_S=2 MEMGUARD_PANIC_GIB=2 MEMGUARD_FLOOR_GIB=3.5 MEMGUARD_PSI_FULL=25 \
    MEMGUARD_PSI_HOLD_S=8 MEMGUARD_SAMPLE_S=5 MEMGUARD_SAMPLES_KB=8192 "$@" bash "$repo/scripts/memguard.sh" > "$c/logs/run/memguard.log" 2>&1 &
  GUARD=$!; kids+=("$GUARD")
}
# wait_guard <seconds>: 0 once the guard has exited (its status in GUARD_STATUS), 1 when it still runs.
wait_guard() {
  local i
  for (( i = 0; i < $1 * 5; i++ )); do
    if ! kill -0 "$GUARD" 2>/dev/null; then GUARD_STATUS=0; wait "$GUARD" || GUARD_STATUS=$?; return 0; fi
    sleep 0.2
  done
  return 1
}
alive() { kill -0 "$1" 2>/dev/null; }
fired_lines() { grep -c ' FIRE ' "$root/$1/logs/memguard-samples.log" 2>/dev/null || true; }
plain_samples() { grep -vc ' FIRE ' "$root/$1/logs/memguard-samples.log" 2>/dev/null || true; }

# 1. One sample under the panic floor: SIGKILL at once, the record, stop.sh with MEMGUARD=0, the pidfile gone.
case_dir panic $(( GIB * 3 / 2 )) 0 0.00; dummy panic; start_guard panic
c="$root/panic"
if ! wait_guard 8; then bad 'panic fires' 'the guard still runs after 8 s'
elif alive "$DUMMY"; then bad 'panic fires' 'the stand-in init is still alive'
else
  sleep 0.3
  log=$(cat "$c/logs/run/memguard.log")
  if [[ "$log" != *'FIRE: available under MEMGUARD_PANIC_GIB=2'* ]]; then bad 'panic fires' "no FIRE record: $log"
  elif [[ "$log" != *"--- $c/proc/meminfo at the decision"*'MemAvailable:   1572864 kB'* ]]; then bad 'panic fires' "no meminfo copy: $log"
  elif [[ "$log" != *"pressure/memory at the decision"*'full avg10=0.00'* ]]; then bad 'panic fires' "no PSI copy: $log"
  elif [[ "$(cat "$c/stopped" 2>/dev/null)" != 'stop.sh MEMGUARD=0' ]]; then bad 'panic fires' 'stop.sh was not run with MEMGUARD=0'
  elif [[ -e "$c/state/memguard.pid" ]]; then bad 'panic fires' 'the pidfile was left behind'
  elif [[ "$(plain_samples panic)" != 0 || "$(fired_lines panic)" != 1 ]]; then bad 'panic fires' "want only the FIRE sample, got: $(cat "$c/logs/memguard-samples.log")"
  else pass 'one sample under MEMGUARD_PANIC_GIB SIGKILLs the init and runs stop.sh'; fi
fi

# 2. Well above the floor: no fire, samples with the hottest zone and the fans, and an exit once the init is gone.
#    A samples log over MEMGUARD_SAMPLES_KB is moved to .1 at the start.
case_dir calm $(( GIB * 10 )) 0 0.00; dummy calm
c="$root/calm"
head -c 3000 /dev/zero | tr '\0' x > "$c/logs/memguard-samples.log"
start_guard calm MEMGUARD_SAMPLES_KB=2
sleep 3
if ! alive "$GUARD"; then bad 'no fire above the floor' "the guard exited: $(cat "$c/logs/run/memguard.log")"
elif ! alive "$DUMMY"; then bad 'no fire above the floor' 'the stand-in init was killed'
else
  rmdir "$c/proc/$DUMMY"
  if ! wait_guard 4; then bad 'exit when the init is gone' 'the guard still runs'
  elif grep -q FIRE "$c/logs/run/memguard.log" || [[ -e "$c/stopped" ]]; then bad 'no fire above the floor' 'it fired'
  else
    pass 'no fire above the floor; the guard exits once the init is gone'
    line=$(head -1 "$c/logs/memguard-samples.log")
    if [[ "$line" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:]{8}Z\ avail_kib=10485760\ memavail_kib=10485760\ parked_kib=0\ psi_some10=1.50\ psi_full10=0.00\ temp_c=71.5\ fans_rpm=2400,0$ ]]; then
      pass 'samples log line (time, available, MemAvailable, PSI, hottest zone, fans)'
    else bad 'samples log line' "got: $line"; fi
    if [[ "$(wc -c < "$c/logs/memguard-samples.log.1" | tr -d ' ')" == 3000 && "$(wc -l < "$c/logs/memguard-samples.log" | tr -d ' ')" -ge 1 ]] \
      && ! grep -q x "$c/logs/memguard-samples.log"; then
      pass 'a samples log over MEMGUARD_SAMPLES_KB moves to .1 at the start'
    else bad 'samples log rotation' "$(ls -l "$c/logs")"; fi
  fi
fi

# 3. Under the floor, over the panic floor: fires only after MEMGUARD_HOLD_S (3 s here, so not on the first sample),
#    with a sample every tick meanwhile (under twice the floor).
case_dir hold $(( GIB * 3 )) 0 0.00; dummy hold; start_guard hold MEMGUARD_HOLD_S=3
c="$root/hold"
if ! wait_guard 10; then bad 'hold fires' 'the guard still runs after 10 s'
elif alive "$DUMMY"; then bad 'hold fires' 'the stand-in init is still alive'
elif ! grep -q 'FIRE: available under MEMGUARD_FLOOR_GIB=3.5 for [3-9] s' "$c/logs/run/memguard.log"; then bad 'hold fires' "$(cat "$c/logs/run/memguard.log")"
elif (( $(plain_samples hold) < 1 )); then bad 'hold fires' 'it fired on the first sample'
else pass "under MEMGUARD_FLOOR_GIB it fires after MEMGUARD_HOLD_S ($(plain_samples hold) sample(s) first)"; fi

# 4. MemAvailable under the panic floor, but 2 GiB parked on the per-CPU lists: 3.9 GiB as the engine counts it.
case_dir parked $(( GIB * 19 / 10 )) 524288 0.00; dummy parked; start_guard parked
c="$root/parked"
sleep 3
if ! alive "$GUARD" || ! alive "$DUMMY"; then bad 'parked pages count' "it fired: $(cat "$c/logs/run/memguard.log")"
else
  rmdir "$c/proc/$DUMMY"; wait_guard 4 || true
  if grep -q 'avail_kib=4089446 memavail_kib=1992294 parked_kib=2097152 ' "$c/logs/memguard-samples.log"; then
    pass 'parked per-CPU pages count as available (memavail.sh rule)'
  else bad 'parked pages count' "$(head -2 "$c/logs/memguard-samples.log")"; fi
fi

# 5. PSI full avg10 at or over MEMGUARD_PSI_FULL with plenty available: fires after MEMGUARD_PSI_HOLD_S (4 s here), not
#    after MEMGUARD_HOLD_S (2 s); 0 turns the test off.
case_dir psi $(( GIB * 10 )) 0 30.00; dummy psi; start_guard psi MEMGUARD_PSI_HOLD_S=4
c="$root/psi"
sleep 3
if ! alive "$GUARD" || ! alive "$DUMMY"; then bad 'PSI hold' "it fired before MEMGUARD_PSI_HOLD_S: $(cat "$c/logs/run/memguard.log")"
elif ! wait_guard 8; then bad 'PSI fires' 'the guard still runs after 11 s'
elif alive "$DUMMY"; then bad 'PSI fires' 'the stand-in init is still alive'
elif ! grep -q 'FIRE: PSI memory full avg10 at or over MEMGUARD_PSI_FULL=25 for [4-9] s' "$c/logs/run/memguard.log"; then bad 'PSI fires' "$(cat "$c/logs/run/memguard.log")"
else pass 'PSI full avg10 over MEMGUARD_PSI_FULL fires after MEMGUARD_PSI_HOLD_S, not MEMGUARD_HOLD_S'; fi
case_dir psioff $(( GIB * 10 )) 0 30.00; dummy psioff; start_guard psioff MEMGUARD_PSI_FULL=0
sleep 3
if alive "$GUARD" && alive "$DUMMY"; then pass 'MEMGUARD_PSI_FULL=0 turns the PSI test off'
else bad 'PSI off' "it fired: $(cat "$root/psioff/logs/run/memguard.log")"; fi
kill "$GUARD" 2>/dev/null || true; wait_guard 4 || true
[[ ! -e "$root/psioff/state/memguard.pid" ]] || bad 'pidfile on SIGTERM' 'a guard stopped by SIGTERM left its pidfile'

# 6. A live guard in the pidfile: a second one exits at once and leaves the first one's record alone.
case_dir twice $(( GIB * 10 )) 0 0.00; dummy twice
first=$DUMMY
printf '%s\n' "$first" > "$root/twice/state/memguard.pid"
start_guard twice
if ! wait_guard 4; then bad 'pidfile' 'a second guard kept running'
elif [[ "$(cat "$root/twice/state/memguard.pid")" != "$first" ]]; then bad 'pidfile' 'the second guard rewrote the pidfile'
elif ! grep -q 'a guard already runs' "$root/twice/logs/run/memguard.log"; then bad 'pidfile' "$(cat "$root/twice/logs/run/memguard.log")"
else pass 'the pidfile keeps a second guard from starting'; fi

# 7. stop.sh's stop_memguard (prepare.sh) ends the recorded guard and removes its pidfile; the container is untouched.
case_dir stop $(( GIB * 10 )) 0 0.00; dummy stop; start_guard stop
sleep 1.5
env -i PATH="$PATH" HOME="$HOME" GLM_NO_LOCAL=1 STATE_DIR="$root/stop/state" bash -c 'source scripts/prepare.sh; stop_memguard'
if wait_guard 4 && [[ ! -e "$root/stop/state/memguard.pid" ]] && alive "$DUMMY"; then pass "stop.sh's stop_memguard ends the guard"
else bad 'stop_memguard' "guard alive: $(alive "$GUARD" && echo yes || echo no), pidfile: $(cat "$root/stop/state/memguard.pid" 2>&1)"; fi

# 8. No such init: nothing to guard, a nonzero exit.
case_dir gone $(( GIB * 10 )) 0 0.00; DUMMY=999999; start_guard gone
if wait_guard 4 && (( GUARD_STATUS != 0 )) && grep -q 'nothing to guard' "$root/gone/logs/run/memguard.log"; then
  pass 'no running container: the guard exits'
else bad 'no container' "$(cat "$root/gone/logs/run/memguard.log")"; fi

# 9. /proc/zoneinfo every tick only when MemAvailable is under the floor + 1 GiB (4.5 GiB here), else at the sample
#    cadence (30 s here): 2 GiB parked at the start, none a second later. At 5 GiB the per-tick samples (under twice
#    the floor) keep the first figure; at 4 GiB they follow the file.
for z in 5 4; do
  case_dir "zone$z" $(( GIB * z )) 524288 0.00; dummy "zone$z"; start_guard "zone$z" MEMGUARD_SAMPLE_S=30
  sleep 1.5
  case_dir "zone$z" $(( GIB * z )) 0 0.00
  sleep 2.5
  rmdir "$root/zone$z/proc/$DUMMY"; wait_guard 4 || true
done
s5=$(cat "$root/zone5/logs/memguard-samples.log" 2>/dev/null); s4=$(cat "$root/zone4/logs/memguard-samples.log" 2>/dev/null)
if [[ "$s5" != *'parked_kib=2097152'* || "$s5" == *'parked_kib=0 '* ]]; then bad 'zoneinfo cadence over floor + 1 GiB' "$s5"
elif [[ "$s4" != *'parked_kib=2097152'* || "$s4" != *'parked_kib=0 '* ]]; then bad 'zoneinfo every tick under floor + 1 GiB' "$s4"
else pass '/proc/zoneinfo is read every tick only within 1 GiB of the floor'; fi

[[ -z "${MEMGUARD_TEST_SHOW:-}" ]] || cat "$root/panic/logs/run/memguard.log" "$root/hold/logs/memguard-samples.log"
exit "$fails"
