#!/usr/bin/env bats
# mc-update.bats - Tests for infra/assets/mc-update.sh
#
# Mocks Mojang (curl), systemctl, java and backup.sh. The fake server "starts"
# by reading server.jar: a jar containing BROKEN never reports ready. No
# network, AWS access or running server is needed.
#
# Run from the repo root:
#   bats infra/test/mc-update.bats

UPDATE_SCRIPT="$(cd "$(dirname "$BATS_TEST_FILENAME")/../assets" && pwd)/mc-update.sh"

setup() {
  TEST_DIR="$(mktemp -d)"
  export TEST_DIR
  BIN_DIR="${TEST_DIR}/bin"
  export MOJANG="${TEST_DIR}/mojang"
  export MINECRAFT_DIR="${TEST_DIR}/minecraft"
  export MINECRAFT_USER="$(id -un)"
  export SERVER_LOG="${TEST_DIR}/server.log"
  export UPGRADE_LOG="${TEST_DIR}/upgrade.log"
  export RUN_DIR="${TEST_DIR}/run"
  export BACKUP_CMD="${BIN_DIR}/backup"
  export READY_TIMEOUT=2
  export AUTO_UPGRADE_ENABLED=true
  export BACKUP_BUCKET=mock-bucket
  export AWS_DEFAULT_REGION=us-west-2
  UPDATE_DIR="${MINECRAFT_DIR}/.update"
  mkdir -p "${BIN_DIR}" "${MOJANG}" "${RUN_DIR}" "${MINECRAFT_DIR}/world"

  echo "jar 26.4" > "${MINECRAFT_DIR}/server.jar"
  echo "26.4" > "${MINECRAFT_DIR}/.minecraft-version"
  echo "level-name=world" > "${MINECRAFT_DIR}/server.properties"
  echo "original" > "${MINECRAFT_DIR}/world/level.dat"
  echo "[old] Done (1.0s)!" > "${SERVER_LOG}"
  echo inactive > "${TEST_DIR}/service-state"

  cat > "${BIN_DIR}/systemctl" <<'MOCK'
#!/bin/bash
echo "$*" >> "${TEST_DIR}/systemctl-calls.log"
state="${TEST_DIR}/service-state"
case "$1" in
  is-active) cat "${state}"; [[ "$(cat "${state}")" == active ]] ;;
  stop) echo inactive > "${state}" ;;
  start)
    jar="$(cat "${MINECRAFT_DIR}/server.jar")"
    echo "converted by ${jar}" > "${MINECRAFT_DIR}/world/converted"
    case "${jar}" in
      *CRASH*) echo failed > "${state}" ;;
      *HANG*)  echo active > "${state}" ;;
      *)       echo active > "${state}"; echo "[new] Done (1.0s)!" >> "${SERVER_LOG}" ;;
    esac ;;
esac
MOCK

  # Serves files from MOJANG by URL basename; a missing file is an HTTP error.
  cat > "${BIN_DIR}/curl" <<'MOCK'
#!/bin/bash
echo "$*" >> "${TEST_DIR}/curl-calls.log"
out=""
while [[ $# -gt 1 ]]; do [[ "$1" == "-o" ]] && out="$2"; shift; done
cp "${MOJANG}/$(basename "$1")" "${out}" 2>/dev/null || exit 22
MOCK

  cat > "${BIN_DIR}/java" <<'MOCK'
#!/bin/bash
echo 'openjdk version "25.0.1" 2026-01-01 LTS' >&2
MOCK

  cat > "${BIN_DIR}/backup" <<'MOCK'
#!/bin/bash
echo "offline=${BACKUP_OFFLINE} prefix=${BACKUP_PREFIX} keep=${BACKUP_RETENTION} bucket=${BACKUP_BUCKET} jar=$(cat "${MINECRAFT_DIR}/server.jar")" \
  >> "${TEST_DIR}/backup-calls.log"
exit "${BACKUP_EXIT:-0}"
MOCK

  # df mock: plenty of space unless FREE_BYTES says otherwise.
  cat > "${BIN_DIR}/df" <<'MOCK'
#!/bin/bash
printf 'Avail\n%s\n' "${FREE_BYTES:-99999999999}"
MOCK
  chmod +x "${BIN_DIR}"/*
  export PATH="${BIN_DIR}:${PATH}"

  publish 26.4.1 "jar 26.4.1"
}

teardown() {
  rm -rf "${TEST_DIR}"
}

# publish VERSION JAR_CONTENT [JAVA] - make VERSION Mojang's latest release.
publish() {
  echo "$2" > "${MOJANG}/server.jar"
  python3 - "$1" "${3:-25}" <<'PY'
import hashlib, json, os, sys
root, version, java = os.environ["MOJANG"], sys.argv[1], int(sys.argv[2])
jar = open(f"{root}/server.jar", "rb").read()
meta = json.dumps({
    "javaVersion": {"majorVersion": java},
    "downloads": {"server": {"url": "https://piston-data.mojang.com/x/server.jar",
                             "sha1": hashlib.sha1(jar).hexdigest(), "size": len(jar)}},
}).encode()
open(f"{root}/version.json", "wb").write(meta)
def entry(i, kind, when):
    return {"id": i, "type": kind, "releaseTime": when,
            "url": "https://piston-meta.mojang.com/x/version.json",
            "sha1": hashlib.sha1(meta).hexdigest()}
versions = [entry("26.5-snapshot-1", "snapshot", "2027-03-01T00:00:00+00:00"),
            entry("26.4", "release", "2026-12-08T09:55:40+00:00"),
            entry("26.3", "release", "2026-09-15T00:00:00+00:00")]
if version not in ("26.4", "26.3"):
    versions.insert(1, entry(version, "release", "2027-01-15T00:00:00+00:00"))
json.dump({"latest": {"release": version, "snapshot": "26.5-snapshot-1"}, "versions": versions},
          open(f"{root}/version_manifest_v2.json", "w"))
PY
}

mc_update() { bash "${UPDATE_SCRIPT}" "$@"; }

# What systemd does at boot: apply, start, verify.
boot() {
  echo inactive > "${TEST_DIR}/service-state"
  mc_update apply || return 1
  systemctl start minecraft.service
  mc_update verify
}

assert_untouched() {
  [ "$(cat "${MINECRAFT_DIR}/server.jar")" = "jar 26.4" ]
  [ "$(cat "${MINECRAFT_DIR}/.minecraft-version")" = "26.4" ]
  [ "$(cat "${MINECRAFT_DIR}/world/level.dat")" = "original" ]
  [ ! -e "${UPDATE_DIR}/in-progress" ]
}

assert_rolled_back() {
  assert_untouched
  [ ! -e "${MINECRAFT_DIR}/world/converted" ] ||
    [ "$(cat "${MINECRAFT_DIR}/world/converted")" = "converted by jar 26.4" ]
}

# ---- Upgrading ----------------------------------------------------------------

@test "upgrades to a newer release at boot" {
  run boot
  [ "$status" -eq 0 ]
  [ "$(cat "${MINECRAFT_DIR}/server.jar")" = "jar 26.4.1" ]
  [ "$(cat "${MINECRAFT_DIR}/.minecraft-version")" = "26.4.1" ]
  [ "$(cat "${MINECRAFT_DIR}/world/level.dat")" = "original" ]
  [ ! -e "${UPDATE_DIR}/in-progress" ]
  grep -q "UPGRADE_SUCCESS: 26.4 -> 26.4.1" "${UPGRADE_LOG}"
}

@test "backs up offline under its own prefix before swapping the jar" {
  run boot
  grep -qx "offline=true prefix=pre-upgrade/minecraft-backup keep=3 bucket=mock-bucket jar=jar 26.4" \
    "${TEST_DIR}/backup-calls.log"
}

@test "keeps a local copy of the old world and jar" {
  run boot
  [ "$(cat "${UPDATE_DIR}/pre-upgrade/server.jar")" = "jar 26.4" ]
  [ "$(cat "${UPDATE_DIR}/pre-upgrade/world/level.dat")" = "original" ]
  [ ! -e "${UPDATE_DIR}/pre-upgrade/world/converted" ]
}

@test "downloads only over HTTPS" {
  run boot
  [ "$(wc -l < "${TEST_DIR}/curl-calls.log")" -eq 3 ]
  ! grep -v -- "--proto =https --proto-redir =https" "${TEST_DIR}/curl-calls.log"
}

# ---- Not upgrading --------------------------------------------------------------

@test "does nothing when up to date, and ignores a newer snapshot" {
  publish 26.4 "jar other"
  run boot
  [ "$status" -eq 0 ]
  assert_untouched
  grep -q "up to date" "${UPGRADE_LOG}"
  [ ! -e "${TEST_DIR}/backup-calls.log" ]
}

@test "never downgrades when the latest release is older" {
  publish 26.3 "jar 26.3"
  run boot
  assert_untouched
}

@test "does nothing when disabled, without contacting Mojang" {
  export AUTO_UPGRADE_ENABLED=false
  run boot
  [ "$status" -eq 0 ]
  assert_untouched
  [ ! -e "${TEST_DIR}/curl-calls.log" ]
}

@test "is disabled when the setting is missing" {
  unset AUTO_UPGRADE_ENABLED
  run boot
  assert_untouched
}

@test "reads the setting from minecraft-env when not in the environment" {
  unset AUTO_UPGRADE_ENABLED
  echo "AUTO_UPGRADE_ENABLED=true" > "${MINECRAFT_DIR}/minecraft-env"
  run boot
  [ "$(cat "${MINECRAFT_DIR}/.minecraft-version")" = "26.4.1" ]
}

@test "does nothing while the pause flag exists" {
  touch "${MINECRAFT_DIR}/.no-auto-upgrade"
  run boot
  assert_untouched
}

@test "never swaps the jar under a running server" {
  echo active > "${TEST_DIR}/service-state"
  run mc_update apply
  [ "$status" -eq 0 ]
  assert_untouched
}

@test "does nothing when the installed version is unknown" {
  rm "${MINECRAFT_DIR}/.minecraft-version"
  run mc_update apply
  [ "$status" -eq 0 ]
  [ "$(cat "${MINECRAFT_DIR}/server.jar")" = "jar 26.4" ]
}

@test "does nothing when another run holds the lock" {
  exec 7>"${RUN_DIR}/mc-update.lock"
  flock -n 7
  run mc_update apply
  exec 7>&-
  [ "$status" -eq 0 ]
  assert_untouched
}

# ---- Problems before the swap: the current version must still start --------------

@test "starts the current version when Mojang is unreachable" {
  rm "${MOJANG}/version_manifest_v2.json"
  run boot
  [ "$status" -eq 0 ]
  assert_untouched
  [ "$(cat "${TEST_DIR}/service-state")" = active ]
}

@test "starts the current version when the manifest is garbage" {
  echo "<html>" > "${MOJANG}/version_manifest_v2.json"
  run boot
  [ "$status" -eq 0 ]
  assert_untouched
}

@test "rejects a manifest that points to another host" {
  sed -i 's/piston-meta.mojang.com/evil.example/g' "${MOJANG}/version_manifest_v2.json"
  run boot
  assert_untouched
  ! grep -q "evil.example" "${TEST_DIR}/curl-calls.log"
}

@test "rejects version metadata with a wrong SHA1" {
  echo " " >> "${MOJANG}/version.json"
  run boot
  assert_untouched
}

@test "rejects a jar with a wrong SHA1" {
  echo "tampered" > "${MOJANG}/server.jar"
  run boot
  assert_untouched
  [ ! -e "${UPDATE_DIR}/server.jar.new" ]
  [ ! -e "${TEST_DIR}/backup-calls.log" ]
}

@test "blocks and reports a release that needs a newer Java" {
  publish 26.4.1 "jar 26.4.1" 29
  run boot
  assert_untouched
  grep -q "UPGRADE_BLOCKED: 26.4.1 needs Java 29, installed: 25" "${UPGRADE_LOG}"
}

@test "blocks when disk space is low" {
  export FREE_BYTES=1000000
  run boot
  assert_untouched
  grep -q "UPGRADE_BLOCKED: not enough disk space" "${UPGRADE_LOG}"
}

@test "blocks when the S3 backup fails" {
  export BACKUP_EXIT=1
  run boot
  [ "$status" -eq 0 ]
  assert_untouched
  grep -q "UPGRADE_BLOCKED: pre-upgrade backup failed" "${UPGRADE_LOG}"
}

@test "refuses a level-name that is a path" {
  echo "level-name=../../etc" > "${MINECRAFT_DIR}/server.properties"
  run boot
  assert_untouched
  grep -q "UPGRADE_BLOCKED: no usable world" "${UPGRADE_LOG}"
}

# ---- Rolling back -----------------------------------------------------------------

@test "rolls back when the new version crashes" {
  publish 26.4.1 "jar CRASH"
  run boot
  [ "$status" -eq 0 ]
  assert_rolled_back
  grep -q "UPGRADE_FAILED: 26.4.1 did not start; rolled back to 26.4" "${UPGRADE_LOG}"
  [ "$(cat "${TEST_DIR}/service-state")" = active ]
}

@test "rolls back when the new version never becomes ready" {
  publish 26.4.1 "jar HANG"
  run boot
  assert_rolled_back
  [ "$(cat "${TEST_DIR}/service-state")" = active ]
}

@test "a rollback keeps the world it replaced" {
  publish 26.4.1 "jar CRASH"
  run boot
  [ "$(cat "${UPDATE_DIR}"/failed/*/world/converted)" = "converted by jar CRASH" ]
}

@test "does not retry a version that was rolled back, but tries the next one" {
  publish 26.4.1 "jar CRASH"
  run boot
  run boot
  assert_rolled_back
  [ "$(wc -l < "${TEST_DIR}/backup-calls.log")" -eq 1 ]
  publish 26.4.2 "jar 26.4.2"
  run boot
  [ "$(cat "${MINECRAFT_DIR}/.minecraft-version")" = "26.4.2" ]
}

# ---- Interrupted upgrades ------------------------------------------------------------

@test "recovers at the next boot when power was lost before the new version was ready" {
  mc_update apply
  [ "$(cat "${MINECRAFT_DIR}/server.jar")" = "jar 26.4.1" ]
  echo "half converted" > "${MINECRAFT_DIR}/world/level.dat"
  run boot
  [ "$status" -eq 0 ]
  assert_rolled_back
  # Tried again at the boot after that.
  run boot
  [ "$(cat "${MINECRAFT_DIR}/.minecraft-version")" = "26.4.1" ]
}

@test "keeps the world when the new version was ready but verify never ran" {
  mc_update apply
  systemctl start minecraft.service
  echo "hours of play" > "${MINECRAFT_DIR}/world/level.dat"
  echo inactive > "${TEST_DIR}/service-state"
  run mc_update apply
  [ "$(cat "${MINECRAFT_DIR}/world/level.dat")" = "hours of play" ]
  [ "$(cat "${MINECRAFT_DIR}/.minecraft-version")" = "26.4.1" ]
  [ ! -e "${UPDATE_DIR}/in-progress" ]
}

@test "changes nothing when power was lost before the jar swap" {
  mc_update apply
  echo "jar 26.4" > "${MINECRAFT_DIR}/server.jar"
  run mc_update apply
  assert_untouched
  [ ! -e "${UPDATE_DIR}/failed" ]
}

@test "finishes a rollback that was interrupted halfway" {
  mc_update apply
  # The live world was already moved aside when the power went out.
  mkdir -p "${UPDATE_DIR}/failed/earlier"
  mv "${MINECRAFT_DIR}/world" "${UPDATE_DIR}/failed/earlier/world"
  run mc_update recover
  [ "$status" -eq 0 ]
  assert_rolled_back
  [ -d "${UPDATE_DIR}/failed/earlier/world" ]
}

@test "recovery works even when auto-upgrade has been switched off" {
  mc_update apply
  export AUTO_UPGRADE_ENABLED=false
  run boot
  assert_rolled_back
}

@test "verify does nothing when there was no upgrade" {
  run mc_update verify
  [ "$status" -eq 0 ]
  [ ! -e "${UPGRADE_LOG}" ]
}

# ---- Operator commands ------------------------------------------------------------------

@test "--check reports an available upgrade and changes nothing" {
  run mc_update --check
  [ "$status" -eq 0 ]
  [[ "$output" == *"Installed: 26.4"* ]]
  [[ "$output" == *"Latest:    26.4.1"* ]]
  [[ "$output" == *"An upgrade is available."* ]]
  assert_untouched
  [ ! -e "${UPDATE_DIR}" ]
}

@test "--rollback restores the old version, keeps the played world, and skips the version" {
  boot
  echo "played since" > "${MINECRAFT_DIR}/world/level.dat"
  run mc_update --rollback --yes
  [ "$status" -eq 0 ]
  assert_rolled_back
  [ "$(cat "${UPDATE_DIR}"/failed/*/world/level.dat)" = "played since" ]
  [ "$(cat "${TEST_DIR}/service-state")" = active ]
  run boot
  assert_rolled_back
}

@test "--rollback needs confirmation" {
  boot
  run mc_update --rollback < /dev/null
  [ "$status" -ne 0 ]
  [ "$(cat "${MINECRAFT_DIR}/.minecraft-version")" = "26.4.1" ]
}

@test "--rollback refuses when there is nothing to go back to" {
  run mc_update --rollback --yes
  [ "$status" -ne 0 ]
  assert_untouched
}

@test "--rollback refuses a second time, so later play is not replaced" {
  boot
  mc_update --rollback --yes
  echo "played on 26.4" > "${MINECRAFT_DIR}/world/level.dat"
  run mc_update --rollback --yes
  [ "$status" -ne 0 ]
  [ "$(cat "${MINECRAFT_DIR}/world/level.dat")" = "played on 26.4" ]
}

@test "an interrupted --rollback is completed at the next boot" {
  boot
  mc_update --rollback --yes
  # Recreate the state just before the restore ran.
  printf 'mode=rollback\nfrom=26.4\nto=26.4.1\nto_sha1=-\nlog_offset=0\n' > "${UPDATE_DIR}/in-progress"
  echo "26.4.1" > "${MINECRAFT_DIR}/.minecraft-version"
  echo "jar 26.4.1" > "${MINECRAFT_DIR}/server.jar"
  rm "${UPDATE_DIR}/failed-version"
  run boot
  assert_rolled_back
  [ "$(cat "${UPDATE_DIR}/failed-version")" = "26.4.1" ]
}
