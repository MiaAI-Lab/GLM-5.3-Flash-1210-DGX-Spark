#!/usr/bin/env bash
# Stop both ranks started by ./start-tp2.sh and archive their logs via ./stop.sh.
# Set STOP_NFS=1 to also remove the userspace NFS-Ganesha sidecar container on this Spark.
#
# Usage:
#   ./stop-tp2.sh
#   STOP_NFS=1 ./stop-tp2.sh
set -euo pipefail

case "${1:-}" in
  help|-h|--help)
    awk 'NR > 1 && /^#/ { sub(/^# ?/, ""); print; next } NR > 1 { exit }' "$0"
    exit 0
    ;;
esac

REPO_ROOT=$(cd -- "$(dirname -- "$(readlink -f -- "$0")")" && pwd -P)
export TP=2

"$REPO_ROOT/stop.sh" "$@"

if [[ "${STOP_NFS:-0}" == 1 && "${DRY_RUN:-0}" != 1 ]]; then
  nfs_c="${NFS_DOCKER_CONTAINER:-glm53-tp2-nfs}"
  if docker container inspect "$nfs_c" >/dev/null 2>&1; then
    docker rm -f "$nfs_c" >/dev/null 2>&1 || true
    printf 'Removed NFS sidecar container %s.\n' "$nfs_c"
  fi
fi
