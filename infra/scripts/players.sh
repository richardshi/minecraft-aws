#!/usr/bin/env bash
# players.sh - manage who can log in to the login page and start the server.
#
# Each player is one SSM SecureString, /minecraft/players/<name>, holding a
# salted scrypt hash. The password itself is generated here, printed once, and
# never stored or passed on a command line.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${SCRIPT_DIR}/ec2-common.sh"

PLAYERS_PREFIX="/minecraft/players/"

usage() {
  cat <<'EOT'
Usage: scripts/players.sh <command> [options]

Commands:
  add <name>      Add a player and print their new password.
  reset <name>    Give a player a new password. Logs them out everywhere.
  remove <name>   Remove a player. Logs them out within a minute.
  list            List players.

Names: 2-24 characters, a-z 0-9 _ -. These logins are only for the login page;
the Minecraft whitelist is separate (docs/operations.md).
EOT
  usage_common
}

fail() {
  echo "ERROR: $*" >&2
  exit 1
}

COMMAND="${1:-}"
[[ $# -gt 0 ]] && shift
NAME=""
case "${COMMAND}" in
  add|reset|remove)
    NAME="${1:-}"
    [[ $# -gt 0 ]] && shift
    # Keep in step with NAME_PATTERN in infra/lambda/wake-link/index.py.
    [[ "${NAME}" =~ ^[a-z0-9_-]{2,24}$ ]] || fail "Name must be 2-24 characters: a-z 0-9 _ -"
    ;;
  list) ;;
  *)
    usage >&2
    [[ "${COMMAND}" == "--help" ]] && exit 0
    exit 1
    ;;
esac

parse_common_args "$@" || { usage >&2; exit 1; }
require_commands

player_names() {
  aws_cli ssm get-parameters-by-path --path "${PLAYERS_PREFIX%/}" \
    --query 'Parameters[].Name' --output text \
    | tr '\t' '\n' | sed -n "s|^${PLAYERS_PREFIX}||p" | sort
}

# Generates a password and prints "password<newline>put-parameter JSON".
# 16 characters from 31 (no 0/o, 1/l/i) is about 79 bits.
generate() { # generate OVERWRITE
  python3 - "${PLAYERS_PREFIX}${NAME}" "$1" <<'PY'
import hashlib, json, os, secrets, sys
alphabet = "23456789abcdefghjkmnpqrstuvwxyz"
password = "-".join("".join(secrets.choice(alphabet) for _ in range(4)) for _ in range(4))
salt = os.urandom(16)
# Keep in step with SCRYPT in infra/lambda/wake-link/index.py.
digest = hashlib.scrypt(password.encode("ascii"), salt=salt, n=2 ** 14, r=8, p=1, dklen=32)
print(password)
print(json.dumps({
    "Name": sys.argv[1],
    "Type": "SecureString",
    "Overwrite": sys.argv[2] == "true",
    "Value": json.dumps({"salt": salt.hex(), "hash": digest.hex()}),
}))
PY
}

REQUEST_FILE=""
trap '[[ -z "${REQUEST_FILE}" ]] || rm -f "${REQUEST_FILE}"' EXIT

save_player() { # save_player OVERWRITE
  local generated password url
  generated="$(generate "$1")"
  password="${generated%%$'\n'*}"
  # A private temp file: the AWS CLI can't read this JSON from a pipe, and
  # arguments are visible to other users of this machine.
  REQUEST_FILE="$(mktemp)"
  printf '%s\n' "${generated#*$'\n'}" > "${REQUEST_FILE}"
  aws_cli ssm put-parameter --cli-input-json "file://${REQUEST_FILE}" > /dev/null \
    || fail "Could not save ${NAME}. If the player already exists, use: reset ${NAME}"
  rm -f "${REQUEST_FILE}"

  url="$(stack_output_or_empty LoginPageUrl)"
  cat <<EOT
Send this to ${NAME} privately. The password is not shown again.

  Page:     ${url:-(deploy MinecraftStack first, then see its LoginPageUrl output)}
  Name:     ${NAME}
  Password: ${password}
EOT
}

case "${COMMAND}" in
  add)
    save_player false
    ;;
  reset)
    names="$(player_names)"
    grep -qxF -- "${NAME}" <<< "${names}" || fail "No such player: ${NAME}"
    save_player true
    ;;
  remove)
    aws_cli ssm delete-parameter --name "${PLAYERS_PREFIX}${NAME}"
    echo "Removed ${NAME}."
    ;;
  list)
    player_names
    ;;
esac
