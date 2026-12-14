#!/usr/bin/env bats
# idle-check.bats - Tests for infra/assets/idle-check.sh
#
# Mocks systemctl and the player-count query so no running server, systemd,
# or real poweroff is involved.
#
# Run from the repo root:
#   bats infra/test/idle-check.bats

IDLE_SCRIPT="$(cd "$(dirname "$BATS_TEST_FILENAME")/../assets" && pwd)/idle-check.sh"

setup() {
  TEST_DIR="$(mktemp -d)"
  BIN_DIR="${TEST_DIR}/bin"
  mkdir -p "${BIN_DIR}" "${TEST_DIR}/minecraft"

  export MINECRAFT_DIR="${TEST_DIR}/minecraft"
  export STATE_DIR="${TEST_DIR}/state"
  export IDLE_LOG="${TEST_DIR}/idle.log"
  export PLAYER_COUNT_CMD="${BIN_DIR}/mc-player-count"
  export IDLE_SHUTDOWN_MINUTES=10
  export NOW=100000
  CALLS="${TEST_DIR}/systemctl-calls.log"
  STATE_FILE="${STATE_DIR}/last-active"

  # systemctl mock: records every call. `is-active` succeeds unless
  # MC_INACTIVE=1; `start minecraft-backup.service` fails if BACKUP_FAIL=1.
  cat > "${BIN_DIR}/systemctl" <<MOCK
#!/bin/bash
echo "\$*" >> "${CALLS}"
case "\$1" in
  is-active) [[ "\${MC_INACTIVE:-0}" == 1 ]] && exit 3; exit 0 ;;
  start)     [[ "\${BACKUP_FAIL:-0}" == 1 ]] && exit 1; exit 0 ;;
  *)         exit 0 ;;
esac
MOCK
  chmod +x "${BIN_DIR}/systemctl"

  # Player count mock: prints PLAYERS, or fails if PLAYERS=fail.
  cat > "${BIN_DIR}/mc-player-count" <<'MOCK'
#!/bin/bash
[[ "${PLAYERS:-0}" == fail ]] && { echo "connection refused" >&2; exit 1; }
echo "${PLAYERS:-0}"
MOCK
  chmod +x "${BIN_DIR}/mc-player-count"

  export PATH="${BIN_DIR}:${PATH}"
  touch "${CALLS}"
}

teardown() {
  rm -rf "${TEST_DIR}"
}

set_last_active() {
  mkdir -p "${STATE_DIR}"
  echo "$1" > "${STATE_FILE}"
}

powered_off() {
  grep -qx "poweroff" "${CALLS}"
}

# ---------------------------------------------------------------------------

@test "does nothing when IDLE_SHUTDOWN_MINUTES is 0" {
  export IDLE_SHUTDOWN_MINUTES=0
  set_last_active 0
  run bash "${IDLE_SCRIPT}"
  [ "$status" -eq 0 ]
  [ ! -s "${CALLS}" ]
}

@test "does nothing when IDLE_SHUTDOWN_MINUTES is unset" {
  unset IDLE_SHUTDOWN_MINUTES
  run bash "${IDLE_SCRIPT}"
  [ "$status" -eq 0 ]
  [ ! -s "${CALLS}" ]
}

@test "ignores a non-numeric IDLE_SHUTDOWN_MINUTES with a warning" {
  export IDLE_SHUTDOWN_MINUTES=ten
  set_last_active 0
  run bash "${IDLE_SCRIPT}"
  [ "$status" -eq 0 ]
  ! powered_off
  grep -q "not a whole number" "${IDLE_LOG}"
}

@test "maintenance flag file resets the clock and never powers off" {
  touch "${MINECRAFT_DIR}/.no-idle-shutdown"
  set_last_active 0
  run bash "${IDLE_SCRIPT}"
  [ "$status" -eq 0 ]
  [ ! -f "${STATE_FILE}" ]
  ! powered_off
}

@test "inactive minecraft.service (e.g. during restore) resets the clock and never powers off" {
  export MC_INACTIVE=1
  set_last_active 0
  run bash "${IDLE_SCRIPT}"
  [ "$status" -eq 0 ]
  [ ! -f "${STATE_FILE}" ]
  ! powered_off
}

@test "first check after boot starts the idle clock" {
  export PLAYERS=0
  run bash "${IDLE_SCRIPT}"
  [ "$status" -eq 0 ]
  [ "$(cat "${STATE_FILE}")" = "100000" ]
  ! powered_off
  grep -q "idle clock started" "${IDLE_LOG}"
}

@test "players online refresh the last-active time" {
  export PLAYERS=2
  set_last_active 1
  run bash "${IDLE_SCRIPT}"
  [ "$status" -eq 0 ]
  [ "$(cat "${STATE_FILE}")" = "100000" ]
  ! powered_off
}

@test "no players but under the threshold does nothing" {
  export PLAYERS=0
  set_last_active $(( NOW - 599 ))
  run bash "${IDLE_SCRIPT}"
  [ "$status" -eq 0 ]
  [ "$(cat "${STATE_FILE}")" = "$(( NOW - 599 ))" ]
  ! powered_off
}

@test "no players at the threshold runs a final backup, then powers off" {
  export PLAYERS=0
  set_last_active $(( NOW - 600 ))
  run bash "${IDLE_SCRIPT}"
  [ "$status" -eq 0 ]
  # Backup must come before poweroff.
  backup_line=$(grep -n "^start minecraft-backup.service$" "${CALLS}" | cut -d: -f1)
  poweroff_line=$(grep -n "^poweroff$" "${CALLS}" | cut -d: -f1)
  [ -n "${backup_line}" ]
  [ -n "${poweroff_line}" ]
  [ "${backup_line}" -lt "${poweroff_line}" ]
  grep -q "IDLE_SHUTDOWN: no players for 10 min" "${IDLE_LOG}"
  [ ! -f "${STATE_FILE}" ]
}

@test "a failed final backup still powers off" {
  export PLAYERS=0 BACKUP_FAIL=1
  set_last_active 0
  run bash "${IDLE_SCRIPT}"
  [ "$status" -eq 0 ]
  powered_off
  grep -q "final backup failed" "${IDLE_LOG}"
}

@test "a failed player-count query counts as zero players" {
  export PLAYERS=fail
  set_last_active $(( NOW - 600 ))
  run bash "${IDLE_SCRIPT}"
  [ "$status" -eq 0 ]
  powered_off
  grep -q "player count query failed" "${IDLE_LOG}"
}

@test "garbage player-count output counts as zero players" {
  export PLAYERS="not-a-number"
  set_last_active $(( NOW - 600 ))
  run bash "${IDLE_SCRIPT}"
  [ "$status" -eq 0 ]
  powered_off
}

@test "a corrupt state file restarts the idle clock instead of powering off" {
  export PLAYERS=0
  set_last_active "garbage"
  run bash "${IDLE_SCRIPT}"
  [ "$status" -eq 0 ]
  [ "$(cat "${STATE_FILE}")" = "100000" ]
  ! powered_off
}

@test "respects a custom IDLE_SHUTDOWN_MINUTES" {
  export PLAYERS=0 IDLE_SHUTDOWN_MINUTES=30
  set_last_active $(( NOW - 600 ))
  run bash "${IDLE_SCRIPT}"
  ! powered_off
  set_last_active $(( NOW - 1800 ))
  run bash "${IDLE_SCRIPT}"
  powered_off
}
