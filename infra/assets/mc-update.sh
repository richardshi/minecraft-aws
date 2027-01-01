#!/bin/bash
# mc-update.sh - keep the Minecraft server on the latest official release.
#
# Usage:
#   mc-update.sh apply               Boot, before minecraft.service: upgrade if
#                                    a newer release exists.
#   mc-update.sh verify              Boot, after minecraft.service: confirm the
#                                    new version came up, or roll back.
#   mc-update.sh recover             Undo an upgrade that was interrupted
#                                    (install.sh; apply also does this itself).
#   mc-update.sh --check             Print installed vs latest. Changes nothing.
#   mc-update.sh --rollback [--yes]  Go back to the pre-upgrade copy.
#
# Runs as root. Design and rationale: docs/auto-upgrade-plan.md.
#
# Rules this script keeps:
#   - apply, recover and verify always exit 0: a failed check or upgrade must
#     never stop the current version from starting.
#   - The jar is never swapped while minecraft.service is running.
#   - Nothing is changed until the world is backed up to S3 and copied locally.
#   - A rollback never deletes the world it replaces; it moves it to
#     .update/failed/, which is kept until the next upgrade.
#
# State, all on the data volume under /opt/minecraft:
#   .no-auto-upgrade       operator pause flag
#   .minecraft-version     installed version (shared with install.sh)
#   .update/in-progress    written just before the jar swap, removed when the
#                          upgrade is confirmed or rolled back
#   .update/pre-upgrade/   world + server.jar from before the last upgrade
#   .update/failed/        worlds set aside by rollbacks
#   .update/failed-version version that is not tried again
#
# Log markers: UPGRADE_START, UPGRADE_SUCCESS, UPGRADE_FAILED, UPGRADE_BLOCKED.
# The last two raise a CloudWatch alarm.

# No `set -e`: every step that matters is checked explicitly, because the
# functions below run as `if`/`||` conditions, where errexit is ignored anyway.
set -uo pipefail
shopt -s nullglob

# ---- Configuration (env overrides exist for the bats tests) -----------------
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
MINECRAFT_DIR="${MINECRAFT_DIR:-/opt/minecraft}"
MINECRAFT_USER="${MINECRAFT_USER:-minecraft}"
SERVER_LOG="${SERVER_LOG:-/var/log/minecraft/server.log}"
UPGRADE_LOG="${UPGRADE_LOG:-/var/log/minecraft/upgrade.log}"
RUN_DIR="${RUN_DIR:-/run}"
BACKUP_CMD="${BACKUP_CMD:-${SCRIPT_DIR}/backup.sh}"
READY_TIMEOUT="${READY_TIMEOUT:-300}"
MANIFEST_URL="${MANIFEST_URL:-https://launchermeta.mojang.com/mc/game/version_manifest_v2.json}"
PRE_UPGRADE_RETENTION=3

JAR="${MINECRAFT_DIR}/server.jar"
VERSION_MARKER="${MINECRAFT_DIR}/.minecraft-version"
PAUSE_FLAG="${MINECRAFT_DIR}/.no-auto-upgrade"
ENV_FILE="${MINECRAFT_DIR}/minecraft-env"
UPDATE_DIR="${MINECRAFT_DIR}/.update"
IN_PROGRESS="${UPDATE_DIR}/in-progress"
FAILED_VERSION_FILE="${UPDATE_DIR}/failed-version"
PRE_UPGRADE="${UPDATE_DIR}/pre-upgrade"
FAILED_DIR="${UPDATE_DIR}/failed"

WORK_DIR=""
trap '[[ -n "${WORK_DIR}" ]] && rm -rf "${WORK_DIR}"' EXIT

log() {
  local line
  line="$(date -u --iso-8601=seconds) $*"
  echo "${line}"
  echo "${line}" >> "${UPGRADE_LOG}" 2>/dev/null || true
}

# ---- Small helpers -----------------------------------------------------------

# env_value KEY - the environment wins; otherwise read minecraft-env.
# Parsed, not sourced: this runs as root and the directory isn't root-owned.
env_value() {
  if [[ -n "${!1:-}" ]]; then
    printf '%s\n' "${!1}"
  elif [[ -f "${ENV_FILE}" ]]; then
    sed -n "s/^$1=//p" "${ENV_FILE}" | tail -n1
  fi
}

# field FILE KEY - read KEY=value from a state file.
field() {
  sed -n "s/^$2=//p" "$1" 2>/dev/null | head -n1
}

# write_file PATH - atomically replace PATH with stdin (mv replaces a symlink
# rather than following it).
write_file() {
  local tmp
  tmp="$(mktemp "$1.XXXXXX")" || return 1
  if cat > "${tmp}" && chmod 644 "${tmp}" && mv -fT "${tmp}" "$1"; then
    return 0
  fi
  rm -f "${tmp}"
  return 1
}

sha1_of() {
  sha1sum "$1" 2>/dev/null | cut -d' ' -f1
}

service_state() {
  systemctl is-active minecraft.service 2>/dev/null || true
}

service_stopped() {
  case "$(service_state)" in
    inactive|failed|unknown) return 0 ;;
    *) return 1 ;;
  esac
}

installed_version() {
  tr -d '[:space:]' 2>/dev/null < "${VERSION_MARKER}" || true
}

set_installed_version() {
  printf '%s\n' "$1" | write_file "${VERSION_MARKER}" &&
    chown "${MINECRAFT_USER}:" "${VERSION_MARKER}"
}

# The world's directory name. It becomes part of paths that root moves and
# copies, so anything that isn't a plain name is refused.
level_name() {
  local name
  name="$(sed -n 's/^level-name=//p' "${MINECRAFT_DIR}/server.properties" 2>/dev/null \
    | head -n1 | tr -d '[:space:]')"
  name="${name:-world}"
  [[ "${name}" =~ ^[A-Za-z0-9_][A-Za-z0-9._-]*$ ]] || return 1
  printf '%s\n' "${name}"
}

prepare_update_dir() {
  [[ ! -L "${UPDATE_DIR}" ]] && mkdir -p "${UPDATE_DIR}" && chmod 700 "${UPDATE_DIR}"
}

take_lock() {
  exec 8>"${RUN_DIR}/mc-update.lock" && flock -n 8
}

# ready_since OFFSET - has the server reported ready after this log position?
ready_since() {
  local offset="$1" size
  size="$(wc -c 2>/dev/null < "${SERVER_LOG}" || echo 0)"
  # A smaller file means a new log (e.g. a replaced instance).
  (( size < offset )) && offset=0
  # No `grep -q`: with pipefail, tail could die of SIGPIPE on a long log.
  tail -c "+$(( offset + 1 ))" "${SERVER_LOG}" 2>/dev/null | grep -F 'Done (' > /dev/null
}

# ---- Mojang manifest ---------------------------------------------------------

fetch() { # fetch URL OUTPUT MAX_SECONDS
  curl -fsSL --proto '=https' --proto-redir '=https' \
    --connect-timeout 5 --max-time "$3" -o "$2" "$1"
}

# Sets LATEST, and for a newer release also TARGET_JAVA, JAR_URL, JAR_SHA1 and
# JAR_SIZE. Returns 0 if a newer release exists, 1 if up to date, 2 on error.
LATEST="" TARGET_JAVA="" JAR_URL="" JAR_SHA1="" JAR_SIZE=""
find_newer_release() {
  local installed="$1" out status meta_url meta_sha1
  WORK_DIR="${WORK_DIR:-$(mktemp -d)}"

  fetch "${MANIFEST_URL}" "${WORK_DIR}/manifest.json" 10 || return 2
  out="$(python3 - "${WORK_DIR}/manifest.json" "${installed}" <<'PY'
import json, re, sys
from datetime import datetime
from urllib.parse import urlparse

data = json.load(open(sys.argv[1]))
versions = {v["id"]: v for v in data["versions"]}
latest = versions[data["latest"]["release"]]
if latest["type"] != "release":
    sys.exit("latest.release is not a release")
if not re.fullmatch(r"[0-9A-Za-z][0-9A-Za-z._-]*", latest["id"]):
    sys.exit("unexpected version id")
if not re.fullmatch(r"[0-9a-f]{40}", latest["sha1"]):
    sys.exit("unexpected sha1")
url = urlparse(latest["url"])
if url.scheme != "https" or not (url.hostname or "").endswith(".mojang.com"):
    sys.exit("unexpected metadata host")
if sys.argv[2] not in versions:
    sys.exit(f"installed version {sys.argv[2]!r} is not in the manifest")
released = lambda v: datetime.fromisoformat(v["releaseTime"].replace("Z", "+00:00"))
newer = released(latest) > released(versions[sys.argv[2]])
print(latest["id"], "newer" if newer else "current", latest["url"], latest["sha1"])
PY
)" || return 2
  read -r LATEST status meta_url meta_sha1 <<< "${out}"
  [[ "${status}" == "newer" ]] || return 1

  fetch "${meta_url}" "${WORK_DIR}/version.json" 10 || return 2
  [[ "$(sha1_of "${WORK_DIR}/version.json")" == "${meta_sha1}" ]] || {
    log "WARN: version metadata for ${LATEST} failed its SHA1 check"
    return 2
  }
  out="$(python3 - "${WORK_DIR}/version.json" <<'PY'
import json, re, sys
from urllib.parse import urlparse

data = json.load(open(sys.argv[1]))
server = data["downloads"]["server"]
url = urlparse(server["url"])
if url.scheme != "https" or not (url.hostname or "").endswith(".mojang.com"):
    sys.exit("unexpected download host")
if not re.fullmatch(r"[0-9a-f]{40}", server["sha1"]):
    sys.exit("unexpected sha1")
print(int(data["javaVersion"]["majorVersion"]), server["url"], server["sha1"], int(server["size"]))
PY
)" || return 2
  read -r TARGET_JAVA JAR_URL JAR_SHA1 JAR_SIZE <<< "${out}"
  return 0
}

installed_java() {
  java -version 2>&1 | sed -n 's/.*version "\([0-9]*\).*/\1/p' | head -n1
}

# ---- Restore the pre-upgrade copy --------------------------------------------
# Safe to run again if interrupted: the pre-upgrade copy is only read, and the
# live world is moved aside, never deleted.
restore_pre_upgrade() {
  local name aside dir old_version
  old_version="$(field "${PRE_UPGRADE}/meta" from)"
  name="$(field "${PRE_UPGRADE}/meta" level)"
  [[ -n "${old_version}" && -f "${PRE_UPGRADE}/server.jar" ]] || return 1
  [[ "${name}" =~ ^[A-Za-z0-9_][A-Za-z0-9._-]*$ ]] || return 1

  mkdir -p "${FAILED_DIR}" && aside="$(mktemp -d "${FAILED_DIR}/$(date -u +%Y%m%d-%H%M%S).XXXX")" || return 1
  rm -rf "${UPDATE_DIR}/restoring" || return 1
  mkdir "${UPDATE_DIR}/restoring" || return 1
  cp -a "${PRE_UPGRADE}/server.jar" "${UPDATE_DIR}/restoring/" || return 1
  for dir in "${name}" "${name}_nether" "${name}_the_end"; do
    [[ ! -d "${PRE_UPGRADE}/${dir}" ]] || cp -a "${PRE_UPGRADE}/${dir}" "${UPDATE_DIR}/restoring/" || return 1
  done

  # Copies are complete; from here on there are only renames.
  for dir in "${name}" "${name}_nether" "${name}_the_end"; do
    if [[ -e "${MINECRAFT_DIR}/${dir}" ]]; then
      mv -T "${MINECRAFT_DIR}/${dir}" "${aside}/${dir}" || return 1
    fi
    if [[ -d "${UPDATE_DIR}/restoring/${dir}" ]]; then
      mv -T "${UPDATE_DIR}/restoring/${dir}" "${MINECRAFT_DIR}/${dir}" || return 1
    fi
  done
  mv -fT "${UPDATE_DIR}/restoring/server.jar" "${JAR}" || return 1
  rm -rf "${UPDATE_DIR}/restoring"
  set_installed_version "${old_version}" || return 1
  sync
  log "INFO: restored ${old_version}; the replaced world is kept in ${aside}"
}

mark_failed() {
  printf '%s\n' "$1" | write_file "${FAILED_VERSION_FILE}"
}

finish_upgrade() { # finish_upgrade FROM TO
  set_installed_version "$2" && rm -f "${IN_PROGRESS}" || return 1
  log "UPGRADE_SUCCESS: $1 -> $2"
}

# ---- recover: an upgrade or rollback was interrupted ---------------------------
# Returns 0 if there was nothing to do, 1 if something was recovered.
recover() {
  [[ -f "${IN_PROGRESS}" ]] || return 0
  service_stopped || return 0

  local mode from to
  mode="$(field "${IN_PROGRESS}" mode)"
  from="$(field "${IN_PROGRESS}" from)"
  to="$(field "${IN_PROGRESS}" to)"

  if [[ "${mode}" != "rollback" ]]; then
    if [[ "$(sha1_of "${JAR}")" != "$(field "${IN_PROGRESS}" to_sha1)" ]]; then
      log "INFO: upgrade ${from} -> ${to} was interrupted before the jar swap - nothing to undo"
      rm -f "${IN_PROGRESS}"
      return 1
    fi
    # The server came up but verify never got to say so. People may have
    # played since then, so keep the world.
    if ready_since "$(field "${IN_PROGRESS}" log_offset)"; then
      log "INFO: upgrade ${from} -> ${to} had come up before it was interrupted"
      finish_upgrade "${from}" "${to}"
      return 1
    fi
  fi

  log "WARN: ${mode:-upgrade} (${from} -> ${to}) was interrupted - restoring ${from}"
  if restore_pre_upgrade; then
    [[ "${mode}" == "rollback" ]] && mark_failed "${to}"
    rm -f "${IN_PROGRESS}"
  else
    log "UPGRADE_FAILED: could not restore ${from} after an interrupted ${mode:-upgrade}; see ${PRE_UPGRADE}"
  fi
  return 1
}

# ---- apply -------------------------------------------------------------------
apply() {
  if ! service_stopped; then
    log "INFO: minecraft.service is running - not upgrading"
    return 0
  fi
  # After a recovery, just start. The upgrade is tried again at the next boot.
  recover || return 0

  if [[ "$(env_value AUTO_UPGRADE_ENABLED)" != "true" ]]; then
    log "INFO: auto-upgrade is disabled"
    return 0
  fi
  if [[ -e "${PAUSE_FLAG}" ]]; then
    log "INFO: auto-upgrade is paused (${PAUSE_FLAG})"
    return 0
  fi

  local installed
  installed="$(installed_version)"
  if [[ -z "${installed}" || ! -f "${JAR}" ]]; then
    log "WARN: installed version unknown - not upgrading"
    return 0
  fi

  find_newer_release "${installed}"
  case $? in
    0) ;;
    1) log "INFO: ${installed} is up to date (latest release: ${LATEST})"; return 0 ;;
    *) log "WARN: could not check for a new release - starting ${installed}"; return 0 ;;
  esac

  if [[ "$(cat "${FAILED_VERSION_FILE}" 2>/dev/null)" == "${LATEST}" ]]; then
    log "INFO: skipping ${LATEST}: it was rolled back before (${FAILED_VERSION_FILE})"
    return 0
  fi

  # ---- Preflight ----
  local java name world_bytes=0 size free need dir
  java="$(installed_java)"
  if ! [[ "${java}" =~ ^[0-9]+$ ]] || (( TARGET_JAVA > java )); then
    log "UPGRADE_BLOCKED: ${LATEST} needs Java ${TARGET_JAVA}, installed: ${java:-none}"
    return 0
  fi
  if ! name="$(level_name)" || [[ ! -d "${MINECRAFT_DIR}/${name}" ]]; then
    log "UPGRADE_BLOCKED: no usable world directory (check level-name in server.properties)"
    return 0
  fi
  for dir in "${name}" "${name}_nether" "${name}_the_end"; do
    [[ -d "${MINECRAFT_DIR}/${dir}" ]] || continue
    size="$(du -sb "${MINECRAFT_DIR}/${dir}" | cut -f1)"
    world_bytes=$(( world_bytes + size ))
  done
  # Two world copies (pre-upgrade, plus one more if it is rolled back), the
  # jars, and some headroom.
  need=$(( 2 * world_bytes + 3 * JAR_SIZE + 512 * 1024 * 1024 ))
  free="$(df -B1 --output=avail "${MINECRAFT_DIR}" | tail -n1 | tr -d ' ')"
  if ! [[ "${free}" =~ ^[0-9]+$ ]] || (( free < need )); then
    log "UPGRADE_BLOCKED: not enough disk space for ${LATEST} (need ${need} bytes, free ${free:-unknown})"
    return 0
  fi

  log "UPGRADE_START: ${installed} -> ${LATEST}"

  # ---- Download ----
  local new_jar="${UPDATE_DIR}/server.jar.new"
  rm -f "${new_jar}"
  if ! fetch "${JAR_URL}" "${new_jar}" 180; then
    log "WARN: download of ${LATEST} failed - starting ${installed}"
    return 0
  fi
  if [[ "$(sha1_of "${new_jar}")" != "${JAR_SHA1}" ]]; then
    rm -f "${new_jar}"
    log "WARN: ${LATEST} failed its SHA1 check - starting ${installed}"
    return 0
  fi

  # ---- Back up to S3, then copy locally ----
  if ! BACKUP_BUCKET="$(env_value BACKUP_BUCKET)" \
       AWS_DEFAULT_REGION="$(env_value AWS_DEFAULT_REGION)" \
       BACKUP_OFFLINE=true \
       BACKUP_PREFIX="pre-upgrade/minecraft-backup" \
       BACKUP_RETENTION="${PRE_UPGRADE_RETENTION}" \
       LOCK_FILE="${RUN_DIR}/mc-update-backup.lock" \
       bash "${BACKUP_CMD}"; then
    rm -f "${new_jar}"
    log "UPGRADE_BLOCKED: pre-upgrade backup failed - starting ${installed}"
    return 0
  fi

  local staging="${UPDATE_DIR}/pre-upgrade.new"
  if ! copy_current "${staging}" "${name}" "${installed}"; then
    rm -rf "${staging}" "${new_jar}"
    log "UPGRADE_BLOCKED: could not copy the world - starting ${installed}"
    return 0
  fi

  # ---- Swap ----
  # The marker goes in before the swap, so an interruption at any point is
  # noticed at the next boot.
  if ! { rm -rf "${FAILED_DIR}" &&
         write_in_progress upgrade "${installed}" "${LATEST}" "${JAR_SHA1}" &&
         sync &&
         chown "${MINECRAFT_USER}:" "${new_jar}" &&
         mv -fT "${new_jar}" "${JAR}"; }; then
    rm -f "${IN_PROGRESS}" "${new_jar}"
    log "UPGRADE_BLOCKED: could not install the new jar - starting ${installed}"
    return 0
  fi
  sync
  log "INFO: ${LATEST} installed; waiting for it to start"
}

copy_current() { # copy_current STAGING LEVEL_NAME INSTALLED_VERSION
  local staging="$1" name="$2" dir
  rm -rf "${staging}" && mkdir "${staging}" || return 1
  cp -a "${JAR}" "${staging}/server.jar" || return 1
  for dir in "${name}" "${name}_nether" "${name}_the_end"; do
    [[ ! -d "${MINECRAFT_DIR}/${dir}" ]] || cp -a "${MINECRAFT_DIR}/${dir}" "${staging}/" || return 1
  done
  printf 'from=%s\nto=%s\nlevel=%s\n' "$3" "${LATEST}" "${name}" > "${staging}/meta" || return 1
  sync
  rm -rf "${PRE_UPGRADE}" && mv -T "${staging}" "${PRE_UPGRADE}"
}

write_in_progress() { # write_in_progress MODE FROM TO TO_SHA1
  printf 'mode=%s\nfrom=%s\nto=%s\nto_sha1=%s\nlog_offset=%s\n' \
    "$1" "$2" "$3" "$4" "$(wc -c 2>/dev/null < "${SERVER_LOG}" || echo 0)" \
    | write_file "${IN_PROGRESS}"
}

# ---- verify ------------------------------------------------------------------
verify() {
  [[ -f "${IN_PROGRESS}" ]] || return 0
  # A rollback in progress belongs to rollback/recover.
  [[ "$(field "${IN_PROGRESS}" mode)" == "upgrade" ]] || return 0

  local from to offset deadline
  from="$(field "${IN_PROGRESS}" from)"
  to="$(field "${IN_PROGRESS}" to)"
  offset="$(field "${IN_PROGRESS}" log_offset)"

  if [[ "$(sha1_of "${JAR}")" != "$(field "${IN_PROGRESS}" to_sha1)" ]]; then
    log "WARN: server.jar is not ${to} - the upgrade did not happen"
    rm -f "${IN_PROGRESS}"
    return 0
  fi

  deadline=$(( SECONDS + READY_TIMEOUT ))
  while (( SECONDS < deadline )); do
    if ready_since "${offset}"; then
      finish_upgrade "${from}" "${to}"
      return 0
    fi
    # After a crash systemd retries the service, and its state is
    # "activating": keep waiting. Stopped for good: no point in waiting.
    service_stopped && break
    sleep 1
  done

  log "WARN: ${to} did not become ready - rolling back to ${from}"
  systemctl stop minecraft.service
  # It may have become ready at the last moment, and then it must be kept.
  if ready_since "${offset}"; then
    finish_upgrade "${from}" "${to}"
  elif service_stopped && restore_pre_upgrade; then
    mark_failed "${to}"
    rm -f "${IN_PROGRESS}"
    log "UPGRADE_FAILED: ${to} did not start; rolled back to ${from}"
  else
    log "UPGRADE_FAILED: ${to} did not start and the rollback to ${from} failed; see ${PRE_UPGRADE}"
    return 0
  fi
  systemctl start minecraft.service || log "UPGRADE_FAILED: minecraft.service did not start"
}

# ---- --check -------------------------------------------------------------------
check() {
  local installed
  installed="$(installed_version)"
  echo "Installed: ${installed:-unknown}"
  find_newer_release "${installed}"
  case $? in
    0) echo "Latest:    ${LATEST} (needs Java ${TARGET_JAVA}, installed: $(installed_java))"
       echo "An upgrade is available." ;;
    1) echo "Latest:    ${LATEST}"; echo "Up to date." ;;
    *) echo "Could not check Mojang's version manifest." >&2; return 1 ;;
  esac
  [[ "$(env_value AUTO_UPGRADE_ENABLED)" == "true" ]] || echo "Note: auto-upgrade is disabled."
  [[ ! -e "${PAUSE_FLAG}" ]] || echo "Note: auto-upgrade is paused (${PAUSE_FLAG})."
  [[ ! -f "${FAILED_VERSION_FILE}" ]] || echo "Note: $(cat "${FAILED_VERSION_FILE}") was rolled back and is skipped."
}

# ---- --rollback ----------------------------------------------------------------
rollback() {
  local from to reply=""
  if [[ -f "${IN_PROGRESS}" ]]; then
    echo "ERROR: an upgrade is still in progress; try again in a few minutes." >&2
    return 1
  fi
  from="$(field "${PRE_UPGRADE}/meta" from)"
  to="$(field "${PRE_UPGRADE}/meta" to)"
  if [[ -z "${from}" || "$(installed_version)" != "${to}" ]]; then
    echo "ERROR: there is no pre-upgrade copy for the installed version." >&2
    return 1
  fi
  if [[ "${1:-}" != "--yes" ]]; then
    echo "This stops the server and goes back from ${to} to ${from}."
    echo "Everything played since the upgrade disappears from the live world."
    read -r -p "Continue? [y/N] " reply || true
    [[ "${reply}" =~ ^[Yy]$ ]] || { echo "Cancelled."; return 1; }
  fi

  write_in_progress rollback "${from}" "${to}" - || return 1
  systemctl stop minecraft.service
  if ! service_stopped; then
    rm -f "${IN_PROGRESS}"
    echo "ERROR: minecraft.service did not stop; nothing was changed." >&2
    return 1
  fi
  if ! restore_pre_upgrade; then
    log "UPGRADE_FAILED: rollback to ${from} failed; see ${PRE_UPGRADE}"
    return 1
  fi
  mark_failed "${to}"
  rm -f "${IN_PROGRESS}"
  log "INFO: operator rolled back ${to} -> ${from}"
  systemctl start minecraft.service
}

# ---- Main --------------------------------------------------------------------
case "${1:-}" in
  --check)
    check
    exit
    ;;
  apply|verify|recover|--rollback)
    if ! prepare_update_dir || ! take_lock; then
      log "WARN: $1 skipped: ${UPDATE_DIR} is not usable or another run is active"
      [[ "$1" == "--rollback" ]] && exit 1
      exit 0
    fi
    ;;
  *)
    sed -n 's/^#\( \{0,1\}\)//; 4,14p' "${BASH_SOURCE[0]}" >&2
    exit 2
    ;;
esac

case "$1" in
  apply) apply ;;
  verify) verify ;;
  recover) recover ;;
  --rollback) rollback "${2:-}"; exit ;;
esac
exit 0
