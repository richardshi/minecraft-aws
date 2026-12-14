#!/bin/bash
# idle-check.sh - stop the instance after a period with no players online.
#
# Triggered every minute by minecraft-idle.timer (systemd). Runs as root
# because it may call `systemctl poweroff`.
#
# Sequence:
#   1. Exit if disabled (IDLE_SHUTDOWN_MINUTES unset or 0).
#   2. Exit (and reset the idle clock) if the maintenance flag file exists or
#      minecraft.service is not active - restore.sh and other maintenance stop
#      the service, and must never be interrupted by a poweroff.
#   3. Ask the server how many players are online (mc-player-count, SLP).
#      A failed query counts as 0 players: a hung server should not keep the
#      instance alive.
#   4. If players are online, or this is the first check since boot/service
#      start, record "now" as the last-active time and exit.
#   5. If no players for IDLE_SHUTDOWN_MINUTES: run one final backup (best
#      effort), then `systemctl poweroff`. The instance's
#      instanceInitiatedShutdownBehavior=stop turns that into an EC2 stop, and
#      minecraft.service's ExecStop saves the world on the way down.
#
# The state file lives in STATE_DIR (default /run/minecraft-idle, tmpfs), so
# every boot starts with a fresh grace period.
#
# Required environment (from /opt/minecraft/minecraft-env):
#   IDLE_SHUTDOWN_MINUTES - minutes with no players before stopping (0 = off)

set -euo pipefail

# ---- Configuration (env overrides exist for the bats tests) -----------------
MINECRAFT_DIR="${MINECRAFT_DIR:-/opt/minecraft}"
STATE_DIR="${STATE_DIR:-/run/minecraft-idle}"
IDLE_LOG="${IDLE_LOG:-/var/log/minecraft/idle.log}"
PLAYER_COUNT_CMD="${PLAYER_COUNT_CMD:-/usr/local/bin/mc-player-count}"
MAINTENANCE_FLAG="${MINECRAFT_DIR}/.no-idle-shutdown"
STATE_FILE="${STATE_DIR}/last-active"
IDLE_MINUTES="${IDLE_SHUTDOWN_MINUTES:-0}"
NOW="${NOW:-$(date +%s)}"

log() {
  echo "$(date -u --iso-8601=seconds) $*" >> "${IDLE_LOG}" 2>/dev/null || true
}

reset_state() {
  rm -f "${STATE_FILE}"
}

# ---- 1. Disabled? -------------------------------------------------------------
if ! [[ "${IDLE_MINUTES}" =~ ^[0-9]+$ ]]; then
  log "WARN: IDLE_SHUTDOWN_MINUTES='${IDLE_MINUTES}' is not a whole number - idle shutdown disabled"
  exit 0
fi
if (( IDLE_MINUTES == 0 )); then
  exit 0
fi

mkdir -p "${STATE_DIR}"

# ---- 2. Maintenance / server not running ------------------------------------
if [[ -e "${MAINTENANCE_FLAG}" ]]; then
  reset_state
  exit 0
fi

if ! systemctl is-active --quiet minecraft.service; then
  reset_state
  exit 0
fi

# ---- 3. Player count -------------------------------------------------------------
if ! PLAYERS="$("${PLAYER_COUNT_CMD}" 2>>"${IDLE_LOG}")" || ! [[ "${PLAYERS}" =~ ^[0-9]+$ ]]; then
  log "WARN: player count query failed - treating as 0 players"
  PLAYERS=0
fi

# ---- 4. Active, or first check -----------------------------------------------
if (( PLAYERS > 0 )) || [[ ! -f "${STATE_FILE}" ]]; then
  if [[ ! -f "${STATE_FILE}" ]]; then
    log "INFO: idle clock started (players=${PLAYERS}, shutdown after ${IDLE_MINUTES} min idle)"
  fi
  echo "${NOW}" > "${STATE_FILE}"
  exit 0
fi

LAST_ACTIVE="$(cat "${STATE_FILE}" 2>/dev/null || true)"
if ! [[ "${LAST_ACTIVE}" =~ ^[0-9]+$ ]]; then
  log "WARN: unreadable state file - restarting idle clock"
  echo "${NOW}" > "${STATE_FILE}"
  exit 0
fi

IDLE_SECONDS=$(( NOW - LAST_ACTIVE ))
if (( IDLE_SECONDS < IDLE_MINUTES * 60 )); then
  exit 0
fi

# ---- 5. Idle long enough: final backup, then stop ----------------------------
log "IDLE_SHUTDOWN: no players for $(( IDLE_SECONDS / 60 )) min - running final backup, then powering off"
if systemctl start minecraft-backup.service; then
  log "INFO: final backup finished"
else
  log "WARN: final backup failed - powering off anyway (world is still saved to EBS by ExecStop)"
fi
reset_state
systemctl poweroff
