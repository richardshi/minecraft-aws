#!/bin/bash
# install.sh - Minecraft server bootstrap installer.
#
# Runs as root on first boot via EC2 user-data, and can be re-run manually
# via SSM Session Manager to apply updates (see docs/operations.md).
#
# Optional: AUTO_UPGRADE_ENABLED=true upgrades to the latest release at every boot
# (mc-update.sh). MINECRAFT_VERSION is the minimum version, not an exact one.
#
# Required environment variables (injected by CDK user-data):
#   MINECRAFT_EULA_ACCEPTED  - must be "true" (operator must accept EULA first)
#   MINECRAFT_VERSION        - e.g. "26.1.2"
#   MINECRAFT_PORT           - e.g. "25565"
#   JAVA_XMS                 - e.g. "2G"
#   JAVA_XMX                 - e.g. "2G"
#   BACKUP_BUCKET            - S3 bucket name for backups
#   BACKUP_RETENTION         - number of backups to keep, e.g. "5"
#   EBS_VOLUME_ID            - EBS volume ID, e.g. "vol-0abc1234"
#   AWS_DEFAULT_REGION       - AWS region

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
MINECRAFT_DIR="${MINECRAFT_DIR:-/opt/minecraft}"
MINECRAFT_USER="${MINECRAFT_USER:-minecraft}"
LOG_DIR="${LOG_DIR:-/var/log/minecraft}"
MARKER_FILE="${MINECRAFT_DIR}/.bootstrap-complete"
FSTAB_FILE="${FSTAB_FILE:-/etc/fstab}"
EBS_ATTACH_WAIT_SECONDS="${EBS_ATTACH_WAIT_SECONDS:-1800}"
EBS_ATTACH_POLL_SECONDS="${EBS_ATTACH_POLL_SECONDS:-5}"

log() {
  echo "[install.sh] $(date -u --iso-8601=seconds) $*"
}

get_imds_token() {
  curl -fsS -X PUT \
    -H 'X-aws-ec2-metadata-token-ttl-seconds: 21600' \
    'http://169.254.169.254/latest/api/token'
}

metadata_get() {
  local path="$1"
  local token
  token="$(get_imds_token 2>/dev/null || true)"
  if [[ -n "${token}" ]]; then
    curl -fsS -H "X-aws-ec2-metadata-token: ${token}" \
      "http://169.254.169.254/latest/${path}" \
      2>/dev/null || true
  else
    curl -fsS "http://169.254.169.254/latest/${path}" 2>/dev/null || true
  fi
}

describe_volume_attachment() {
  aws ec2 describe-volumes \
    --volume-ids "${EBS_VOLUME_ID}" \
    --region "${AWS_DEFAULT_REGION}" \
    --query 'Volumes[0].Attachments[0].[InstanceId,State,Device]' \
    --output text \
    2>/dev/null || true
}

# ---- Guard: EULA acceptance --------------------------------------------------
# The Minecraft EULA must be read and accepted before deploying:
#   https://aka.ms/MinecraftEULA
# Set CDK_MINECRAFT_EULA_ACCEPTED=true at deploy time only after you have read
# and accepted the EULA. The repository default remains false.
if [[ "${MINECRAFT_EULA_ACCEPTED:-false}" != "true" ]]; then
  echo "ERROR: Minecraft EULA has not been accepted." >&2
  echo "       Read https://aka.ms/MinecraftEULA, then deploy with" >&2
  echo "       CDK_MINECRAFT_EULA_ACCEPTED=true." >&2
  exit 1
fi

log "Starting Minecraft server installation"
log "Minecraft version: ${MINECRAFT_VERSION}"
log "EBS volume: ${EBS_VOLUME_ID}"
INSTANCE_ID="$(metadata_get meta-data/instance-id)"
if [[ -n "${INSTANCE_ID}" ]]; then
  log "Current instance ID: ${INSTANCE_ID}"
fi

# ---- Java 25 (Amazon Corretto) -----------------------------------------------
log "Installing Amazon Corretto 25..."
if ! java -version 2>&1 | grep -q 'openjdk version "25'; then
  yum install -y java-25-amazon-corretto-headless
else
  log "Amazon Corretto 25 already installed, skipping"
fi

# ---- CloudWatch agent --------------------------------------------------------
log "Installing Amazon CloudWatch agent..."
if ! command -v amazon-cloudwatch-agent-ctl &>/dev/null; then
  yum install -y amazon-cloudwatch-agent
else
  log "CloudWatch agent already installed, skipping"
fi

# ---- Minecraft system user ---------------------------------------------------
if ! id "${MINECRAFT_USER}" &>/dev/null; then
  log "Creating system user: ${MINECRAFT_USER}"
  useradd --system --no-create-home --shell /sbin/nologin "${MINECRAFT_USER}"
else
  log "User ${MINECRAFT_USER} already exists, skipping"
fi

# ---- EBS volume: identify, format (if needed), mount ------------------------
log "Identifying EBS device for volume ${EBS_VOLUME_ID}..."
DEVICE=""
ATTEMPT_COUNT=$(( (EBS_ATTACH_WAIT_SECONDS + EBS_ATTACH_POLL_SECONDS - 1) / EBS_ATTACH_POLL_SECONDS ))
for attempt in $(seq 1 "${ATTEMPT_COUNT}"); do
  if DEVICE=$(bash "${SCRIPT_DIR}/find-ebs-device.sh" "${EBS_VOLUME_ID}" 2>/dev/null); then
    break
  fi
  ATTACHMENT_INFO="$(describe_volume_attachment)"
  read -r ATTACHED_INSTANCE_ID ATTACHMENT_STATE ATTACHMENT_DEVICE <<< "${ATTACHMENT_INFO}"
  if [[ "${ATTACHED_INSTANCE_ID}" == "None" ]] || [[ -z "${ATTACHED_INSTANCE_ID}" ]]; then
    log "EBS device not visible yet (attempt ${attempt}/${ATTEMPT_COUNT}). Control plane: volume is not attached. Retrying in ${EBS_ATTACH_POLL_SECONDS}s..."
  elif [[ -n "${INSTANCE_ID}" && "${ATTACHED_INSTANCE_ID}" == "${INSTANCE_ID}" ]]; then
    log "EBS device not visible yet (attempt ${attempt}/${ATTEMPT_COUNT}). Control plane: attached here as ${ATTACHMENT_DEVICE} (${ATTACHMENT_STATE}). Waiting for local NVMe device discovery..."
    udevadm settle --timeout=5 >/dev/null 2>&1 || true
  else
    log "EBS device not visible yet (attempt ${attempt}/${ATTEMPT_COUNT}). Control plane: attached to instance ${ATTACHED_INSTANCE_ID} as ${ATTACHMENT_DEVICE} (${ATTACHMENT_STATE}). Retrying in ${EBS_ATTACH_POLL_SECONDS}s..."
  fi
  sleep "${EBS_ATTACH_POLL_SECONDS}"
done

if [[ -z "${DEVICE}" ]]; then
  FINAL_ATTACHMENT_INFO="$(describe_volume_attachment)"
  if [[ -n "${FINAL_ATTACHMENT_INFO}" ]]; then
    log "Final EBS attachment state before timeout: ${FINAL_ATTACHMENT_INFO}"
  fi
  log "Local lsblk snapshot at timeout:"
  lsblk -dn -o PATH,SERIAL,SIZE,TYPE,MOUNTPOINT 2>/dev/null || true
  echo "ERROR: Timed out waiting for EBS volume ${EBS_VOLUME_ID} to appear." >&2
  exit 1
fi

log "Found device: ${DEVICE}"

# Format only if no filesystem is present (idempotent)
if ! blkid -s TYPE "${DEVICE}" &>/dev/null; then
  log "No filesystem found on ${DEVICE}, formatting with ext4..."
  mkfs.ext4 -L minecraft "${DEVICE}"
  log "Filesystem created"
else
  FS_TYPE=$(blkid -s TYPE -o value "${DEVICE}")
  log "Filesystem already present on ${DEVICE}: ${FS_TYPE}"
fi

# Get stable UUID for fstab entry
FS_UUID=$(blkid -s UUID -o value "${DEVICE}")
log "Filesystem UUID: ${FS_UUID}"

# Create mount point
mkdir -p "${MINECRAFT_DIR}"

# Add fstab entry if not already present (mount by UUID for stability)
if ! grep -q "${FS_UUID}" "${FSTAB_FILE}"; then
  log "Adding fstab entry for UUID=${FS_UUID}..."
  echo "UUID=${FS_UUID}  ${MINECRAFT_DIR}  ext4  defaults,nofail  0  2" >> "${FSTAB_FILE}"
fi

# Mount if not already mounted
if ! mountpoint -q "${MINECRAFT_DIR}"; then
  log "Mounting ${MINECRAFT_DIR}..."
  mount "${MINECRAFT_DIR}"
fi

if [[ "${EXIT_AFTER_STORAGE_SETUP:-false}" == "true" ]]; then
  log "EXIT_AFTER_STORAGE_SETUP requested - stopping after storage setup"
  exit 0
fi

# ---- Directory structure and ownership ---------------------------------------
log "Creating directory structure under ${MINECRAFT_DIR}..."
mkdir -p "${MINECRAFT_DIR}"
mkdir -p "${LOG_DIR}"

# Pre-create the log files owned by MINECRAFT_USER before any systemd unit
# with User=${MINECRAFT_USER} ever opens them. Otherwise, since the service
# manager (root) creates StandardOutput/StandardError append targets that
# don't already exist, a first-ever service start would create these files
# as root:root - and backup.sh's own internal log() writes (running as
# MINECRAFT_USER) would then fail with "Permission denied" on every future
# run, since only the initial mkdir/chown below runs once, before these
# files exist otherwise.
touch "${LOG_DIR}/server.log" "${LOG_DIR}/backup.log" "${LOG_DIR}/idle.log" \
      "${LOG_DIR}/upgrade.log"

chown -R "${MINECRAFT_USER}:${MINECRAFT_USER}" "${MINECRAFT_DIR}" "${LOG_DIR}"

# ---- Minecraft server JAR ----------------------------------------------------
JAR_PATH="${MINECRAFT_DIR}/server.jar"
VERSION_MARKER="${MINECRAFT_DIR}/.minecraft-version"

# If the last instance went away in the middle of an upgrade, settle that first:
# it decides which version is installed.
bash "${SCRIPT_DIR}/mc-update.sh" recover

INSTALLED_VERSION=""
if [[ -f "${VERSION_MARKER}" ]]; then
  INSTALLED_VERSION="$(tr -d '[:space:]' < "${VERSION_MARKER}" 2>/dev/null || true)"
fi

# MINECRAFT_VERSION is a minimum: mc-update.sh may have moved the server past
# it, and an older server can't safely open a newer world. So never downgrade.
# Without a version marker, install MINECRAFT_VERSION (docs/operations.md uses
# that for deliberate downgrades).
NEWEST_VERSION="$(printf '%s\n%s\n' "${INSTALLED_VERSION}" "${MINECRAFT_VERSION}" | sort -V | tail -n1)"

if [[ -f "${JAR_PATH}" && -n "${INSTALLED_VERSION}" \
      && "${INSTALLED_VERSION}" != "${MINECRAFT_VERSION}" \
      && "${NEWEST_VERSION}" == "${INSTALLED_VERSION}" ]]; then
  log "Installed version ${INSTALLED_VERSION} is newer than the minimum ${MINECRAFT_VERSION}, keeping it"
elif [[ ! -f "${JAR_PATH}" || "${INSTALLED_VERSION}" != "${MINECRAFT_VERSION}" ]]; then
  log "Downloading Minecraft server JAR version ${MINECRAFT_VERSION}..."
  if [[ -f "${JAR_PATH}" ]]; then
    if [[ -n "${INSTALLED_VERSION}" ]]; then
      log "Existing server.jar version marker is '${INSTALLED_VERSION}' - replacing with '${MINECRAFT_VERSION}'"
    else
      log "Existing server.jar has no version marker - replacing with '${MINECRAFT_VERSION}'"
    fi
  fi

  MANIFEST_URL="https://launchermeta.mojang.com/mc/game/version_manifest_v2.json"
  MANIFEST=$(curl -fsSL "${MANIFEST_URL}")

  VERSION_URL=$(echo "${MANIFEST}" \
    | python3 -c "
import json, sys
data = json.load(sys.stdin)
for v in data['versions']:
    if v['id'] == '${MINECRAFT_VERSION}':
        print(v['url'])
        break
else:
    sys.exit(1)
" 2>/dev/null) || {
    echo "ERROR: Minecraft version '${MINECRAFT_VERSION}' not found in version manifest." >&2
    echo "       Check https://launchermeta.mojang.com/mc/game/version_manifest_v2.json" >&2
    exit 1
  }

  VERSION_META=$(curl -fsSL "${VERSION_URL}")
  SERVER_URL=$(echo "${VERSION_META}" \
    | python3 -c "import json, sys; print(json.load(sys.stdin)['downloads']['server']['url'])")
  SERVER_SHA1=$(echo "${VERSION_META}" \
    | python3 -c "import json, sys; print(json.load(sys.stdin)['downloads']['server']['sha1'])")

  curl -fsSL -o "${JAR_PATH}.tmp" "${SERVER_URL}"

  # Verify SHA1 checksum
  ACTUAL_SHA1=$(sha1sum "${JAR_PATH}.tmp" | cut -d' ' -f1)
  if [[ "${ACTUAL_SHA1}" != "${SERVER_SHA1}" ]]; then
    echo "ERROR: server.jar SHA1 mismatch (expected ${SERVER_SHA1}, got ${ACTUAL_SHA1})" >&2
    rm -f "${JAR_PATH}.tmp"
    exit 1
  fi

  mv "${JAR_PATH}.tmp" "${JAR_PATH}"
  chown "${MINECRAFT_USER}:${MINECRAFT_USER}" "${JAR_PATH}"
  printf '%s\n' "${MINECRAFT_VERSION}" > "${VERSION_MARKER}"
  chown "${MINECRAFT_USER}:${MINECRAFT_USER}" "${VERSION_MARKER}"
  log "server.jar downloaded and verified (SHA1: ${SERVER_SHA1})"
else
  log "server.jar version ${MINECRAFT_VERSION} already present at ${JAR_PATH}, skipping download"
fi

if [[ "${EXIT_AFTER_JAR_SETUP:-false}" == "true" ]]; then
  log "EXIT_AFTER_JAR_SETUP requested - stopping after the server JAR"
  exit 0
fi

# ---- server.properties (write only if absent - preserves operator edits) ----
PROPS_FILE="${MINECRAFT_DIR}/server.properties"
if [[ ! -f "${PROPS_FILE}" ]]; then
  log "Writing server.properties..."
  cat > "${PROPS_FILE}" <<EOF
# Minecraft server properties - managed by install.sh
# Edit via SSM Session Manager. See docs/operations.md.
server-port=${MINECRAFT_PORT}
online-mode=true
white-list=true
enforce-whitelist=true
level-name=world
motd=Minecraft Server
max-players=20
difficulty=normal
gamemode=survival
spawn-protection=16
view-distance=10
EOF
  chown "${MINECRAFT_USER}:${MINECRAFT_USER}" "${PROPS_FILE}"
else
  log "server.properties already present, skipping (preserving operator edits)"
fi

# ---- eula.txt ----------------------------------------------------------------
# Only reached because the EULA guard above passed.
EULA_FILE="${MINECRAFT_DIR}/eula.txt"
log "Writing eula.txt (eula=true)..."
cat > "${EULA_FILE}" <<EOF
# Minecraft EULA - accepted by operator via minecraftEulaAccepted config flag.
# See https://aka.ms/MinecraftEULA
eula=true
EOF
chown "${MINECRAFT_USER}:${MINECRAFT_USER}" "${EULA_FILE}"

# ---- whitelist.json (write only if absent - preserves operator whitelist) ----
WHITELIST_FILE="${MINECRAFT_DIR}/whitelist.json"
if [[ ! -f "${WHITELIST_FILE}" ]]; then
  log "Writing empty whitelist.json..."
  echo '[]' > "${WHITELIST_FILE}"
  chown "${MINECRAFT_USER}:${MINECRAFT_USER}" "${WHITELIST_FILE}"
else
  log "whitelist.json already present, skipping (preserving existing whitelist)"
fi

# ---- minecraft-env (environment file for systemd unit) ----------------------
ENV_FILE="${MINECRAFT_DIR}/minecraft-env"
log "Writing minecraft-env..."
cat > "${ENV_FILE}" <<EOF
JAVA_XMS=${JAVA_XMS}
JAVA_XMX=${JAVA_XMX}
BACKUP_BUCKET=${BACKUP_BUCKET}
BACKUP_RETENTION=${BACKUP_RETENTION}
AWS_DEFAULT_REGION=${AWS_DEFAULT_REGION}
IDLE_SHUTDOWN_MINUTES=${IDLE_SHUTDOWN_MINUTES:-0}
AUTO_UPGRADE_ENABLED=${AUTO_UPGRADE_ENABLED:-false}
EOF
chown root:root "${ENV_FILE}"
chmod 640 "${ENV_FILE}"

# ---- Install scripts to /usr/local/bin --------------------------------------
log "Installing scripts to /usr/local/bin/..."
for script in start-minecraft.sh backup.sh restore.sh find-ebs-device.sh idle-check.sh \
              mc-update.sh; do
  install -o root -g root -m 0755 "${SCRIPT_DIR}/${script}" "/usr/local/bin/${script}"
done
install -o root -g root -m 0755 "${SCRIPT_DIR}/mc-player-count.py" /usr/local/bin/mc-player-count

# ---- Install systemd units --------------------------------------------------
log "Installing systemd unit files..."
for unit in minecraft.service minecraft-backup.service minecraft-backup.timer \
            minecraft-idle.service minecraft-idle.timer \
            minecraft-update.service minecraft-update-verify.service; do
  install -o root -g root -m 0644 "${SCRIPT_DIR}/${unit}" "/etc/systemd/system/${unit}"
done

systemctl daemon-reload

# ---- Configure and start CloudWatch agent ------------------------------------
log "Configuring CloudWatch agent..."
CW_CONFIG_DIR="/opt/aws/amazon-cloudwatch-agent/etc"
mkdir -p "${CW_CONFIG_DIR}"

# Substitute log group names and region into the template
sed \
  -e "s|__REGION__|${AWS_DEFAULT_REGION}|g" \
  "${SCRIPT_DIR}/cloudwatch-agent-config.json" \
  > "${CW_CONFIG_DIR}/amazon-cloudwatch-agent.json"

amazon-cloudwatch-agent-ctl \
  -a fetch-config \
  -m ec2 \
  -c "file:${CW_CONFIG_DIR}/amazon-cloudwatch-agent.json" \
  -s

# ---- Enable and start Minecraft service + backup timer ----------------------
log "Enabling minecraft.service, minecraft-backup.timer and minecraft-idle.timer..."
systemctl enable minecraft.service
systemctl enable --now minecraft-backup.timer
# Idle shutdown: idle-check.sh is a no-op when IDLE_SHUTDOWN_MINUTES=0, so the
# timer is always enabled and the env file alone decides whether it acts.
systemctl enable --now minecraft-idle.timer
# Boot-time only. mc-update.sh does nothing when AUTO_UPGRADE_ENABLED isn't true.
systemctl enable minecraft-update.service minecraft-update-verify.service

# Start Minecraft (only if not already running)
if ! systemctl is-active --quiet minecraft.service; then
  # systemd runs these around minecraft.service at boot; this first start
  # isn't a boot, so call them here. Neither ever fails.
  /usr/local/bin/mc-update.sh apply
  systemctl start minecraft.service
  log "minecraft.service started"
  /usr/local/bin/mc-update.sh verify
else
  log "minecraft.service already running"
fi

# ---- Bootstrap success marker -----------------------------------------------
log "Writing bootstrap success marker..."
date -u --iso-8601=seconds > "${MARKER_FILE}"
chown "${MINECRAFT_USER}:${MINECRAFT_USER}" "${MARKER_FILE}"

log "Installation complete."
log ""
log "Verify bootstrap success with these commands (via SSM Session Manager):"
log "  cat ${MARKER_FILE}"
log "  java -version"
log "  findmnt ${MINECRAFT_DIR}"
log "  systemctl status minecraft.service"
log "  systemctl status amazon-cloudwatch-agent.service"
log "  systemctl status minecraft-backup.timer"
log "  systemctl status minecraft-idle.timer"
