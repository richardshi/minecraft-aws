#!/usr/bin/env bats
# login-page.bats - Tests for infra/lambda/wake-link/index.py (the login page)
# and infra/scripts/players.sh (which creates its players).
#
# Runs the real handler against a fake boto3 and the real script against a fake
# aws CLI. Both use the same folder as the parameter store, so a player created
# by the script can log in to the page. No AWS access needed.
#
# Run from the repo root:
#   bats infra/test/login-page.bats

INFRA_DIR="$(cd "$(dirname "$BATS_TEST_FILENAME")/.." && pwd)"
LAMBDA_DIR="${INFRA_DIR}/lambda/wake-link"
HOST="abc.lambda-url.us-west-2.on.aws"

setup() {
  TEST_DIR="$(mktemp -d)"
  mkdir -p "${TEST_DIR}/fakes/botocore" "${TEST_DIR}/bin" "${TEST_DIR}/players"
  export FAKE_PLAYERS="${TEST_DIR}/players"   # one file per player
  export FAKE_STARTED="${TEST_DIR}/started"
  : > "${FAKE_STARTED}"

  cat > "${TEST_DIR}/fakes/boto3.py" <<'PY'
import os
from botocore.exceptions import ClientError

def error(code, op):
    return ClientError({"Error": {"Code": code}}, op)

class _EC2:
    def describe_instances(self, InstanceIds):
        state = os.environ.get("FAKE_STATE", "stopped")
        if state == "missing":
            raise error("InvalidInstanceID.NotFound", "DescribeInstances")
        return {"Reservations": [{"Instances": [{"InstanceId": InstanceIds[0], "State": {"Name": state}}]}]}
    def start_instances(self, InstanceIds):
        if os.environ.get("FAKE_START_ERROR"):
            raise error(os.environ["FAKE_START_ERROR"], "StartInstances")
        with open(os.environ["FAKE_STARTED"], "a") as fh:
            fh.write(InstanceIds[0] + "\n")

class _SSM:
    def get_parameter(self, Name, WithDecryption):
        assert WithDecryption
        prefix, _, name = Name.rpartition("/")
        assert prefix == "/minecraft/players"
        try:
            value = open(os.path.join(os.environ["FAKE_PLAYERS"], name)).read()
        except FileNotFoundError:
            raise error("ParameterNotFound", "GetParameter")
        return {"Parameter": {"Name": Name, "Value": value}}

def client(name, **kwargs):
    return {"ec2": _EC2(), "ssm": _SSM()}[name]
PY
  : > "${TEST_DIR}/fakes/botocore/__init__.py"
  cat > "${TEST_DIR}/fakes/botocore/exceptions.py" <<'PY'
class ClientError(Exception):
    def __init__(self, response, operation_name):
        super().__init__(response["Error"]["Code"])
        self.response = response
PY

  # Invokes the handler once: invoke.py METHOD [BODY]. Env: COOKIE, ORIGIN,
  # RAW_PATH, B64. Prints the status, headers, cookies, body, then logs.
  cat > "${TEST_DIR}/invoke.py" <<'PY'
import base64, contextlib, io, os, sys
import index
event = {"rawPath": os.environ.get("RAW_PATH", "/"), "headers": {},
         "requestContext": {"domainName": "abc.lambda-url.us-west-2.on.aws",
                            "http": {"method": sys.argv[1], "sourceIp": "203.0.113.9"}}}
if os.environ.get("COOKIE"):
    event["cookies"] = ["other=1", os.environ["COOKIE"]]
if os.environ.get("ORIGIN"):
    event["headers"]["origin"] = os.environ["ORIGIN"]
if len(sys.argv) > 2:
    event["body"] = sys.argv[2]
    if os.environ.get("B64"):
        event["body"] = base64.b64encode(sys.argv[2].encode()).decode()
        event["isBase64Encoded"] = True
logs = io.StringIO()
with contextlib.redirect_stdout(logs):
    resp = index.handler(event, None)
print(resp["statusCode"])
for k, v in resp.get("headers", {}).items():
    print(f"{k}: {v}")
for c in resp.get("cookies", []):
    print(f"Set-Cookie: {c}")
print(resp.get("body", ""))
for line in logs.getvalue().splitlines():
    print("LOG: " + line)
PY

  # Fake aws CLI, storing players as files. Records its arguments.
  cat > "${TEST_DIR}/bin/aws" <<'PY'
#!/usr/bin/env python3
import json, os, sys
args, root = sys.argv[1:], os.environ["FAKE_PLAYERS"]
with open(os.path.join(os.path.dirname(root), "aws-calls.log"), "a") as fh:
    fh.write(" ".join(args) + "\n")
def option(name):
    return args[args.index(name) + 1]
if "put-parameter" in args:
    path = option("--cli-input-json").removeprefix("file://")
    assert os.stat(path).st_mode & 0o077 == 0
    data = json.load(open(path))
    assert data["Type"] == "SecureString"
    path = os.path.join(root, data["Name"].removeprefix("/minecraft/players/"))
    if os.path.exists(path) and not data["Overwrite"]:
        sys.exit("ParameterAlreadyExists")
    open(path, "w").write(data["Value"])
elif "get-parameters-by-path" in args:
    print("\t".join("/minecraft/players/" + n for n in os.listdir(root)))
elif "delete-parameter" in args:
    try:
        os.remove(os.path.join(root, option("--name").rpartition("/")[2]))
    except FileNotFoundError:
        sys.exit("ParameterNotFound")
elif "describe-stacks" in args:
    print("https://abc.lambda-url.us-west-2.on.aws/")
PY
  chmod +x "${TEST_DIR}/bin/aws"
  export PATH="${TEST_DIR}/bin:${PATH}"
  export OUTPUTS_FILE="${TEST_DIR}/no-outputs.json"

  export PLAYERS_PREFIX="/minecraft/players/"
  export IDLE_MINUTES=10
  set_port 1   # nothing listening unless a test starts a fake server
}

teardown() {
  [[ -n "${SERVER_PID:-}" ]] && kill "${SERVER_PID}" 2>/dev/null || true
  rm -rf "${TEST_DIR}"
}

set_port() {
  export SERVERS='[{"id":"main","name":"Minecraft","instanceId":"i-0abc","address":"127.0.0.1","port":'"$1"'}]'
}

players() { bash "${INFRA_DIR}/scripts/players.sh" "$@"; }

# add_player NAME - sets PASSWORD
add_player() {
  PASSWORD="$(players add "$1" | sed -n 's/^  Password: //p')"
  [ -n "${PASSWORD}" ]
}

# -B: never write __pycache__ into the Lambda source dir (it would be deployed).
run_handler() {
  run env PYTHONPATH="${TEST_DIR}/fakes:${LAMBDA_DIR}" python3 -B "${TEST_DIR}/invoke.py" "$@"
}

# log_in NAME PASSWORD - sets COOKIE for later requests
log_in() {
  run_handler POST "action=login&name=$1&password=$2"
  [ "${lines[0]}" = "303" ]
  export COOKIE="$(sed -n 's/^Set-Cookie: \([^;]*\);.*/\1/p' <<< "$output")"
  [ -n "${COOKIE}" ]
}

started_count() { wc -l < "${FAKE_STARTED}" | tr -d ' '; }

assert_login_form() {
  [[ "$output" == *'name="password"'* ]]
  [[ "$output" != *"Choose a server"* ]]
}

# Fake Minecraft server answering one status ping with $1 players online.
start_fake_minecraft() {
  cat > "${TEST_DIR}/fake_mc.py" <<'PY'
import json, socket, sys
def varint(v):
    out = bytearray()
    while True:
        b = v & 0x7F; v >>= 7
        out.append(b | 0x80 if v else b)
        if not v: return bytes(out)
srv = socket.socket(); srv.bind(("127.0.0.1", 0)); srv.listen(1)
print(srv.getsockname()[1], flush=True)
conn, _ = srv.accept()
conn.recv(4096)
body = json.dumps({"version": {"name": "26.4.1<b>"}, "players": {"online": int(sys.argv[1]), "max": 20}}).encode()
payload = varint(0) + varint(len(body)) + body
conn.sendall(varint(len(payload)) + payload); conn.close()
PY
  python3 "${TEST_DIR}/fake_mc.py" "$1" > "${TEST_DIR}/port" &
  SERVER_PID=$!
  for _ in $(seq 1 50); do [[ -s "${TEST_DIR}/port" ]] && break; sleep 0.1; done
  set_port "$(cat "${TEST_DIR}/port")"
}

# ---- Logging in ----------------------------------------------------------------

@test "a player created by players.sh can log in and sees the server" {
  add_player alex
  log_in alex "${PASSWORD}"
  [[ "$output" == *"Location: /"* ]]
  [[ "$output" == *"LOG: LOGIN_OK player=alex source=203.0.113.9"* ]]
  run_handler GET
  [ "${lines[0]}" = "200" ]
  [[ "$output" == *"Minecraft: Asleep"* ]]
  [[ "$output" == *"Logged in as alex."* ]]
}

@test "the session cookie is locked down and lasts 30 days" {
  add_player alex
  log_in alex "${PASSWORD}"
  [[ "$output" == *"Set-Cookie: __Host-session=alex."*"; Max-Age=2592000; Path=/; Secure; HttpOnly; SameSite=Lax"* ]]
}

@test "name and password ignore capitals and stray spaces; base64 bodies work" {
  add_player alex
  export B64=1
  run_handler POST "action=login&name=+Alex+&password=+${PASSWORD^^}+"
  [ "${lines[0]}" = "303" ]
}

@test "a wrong password is refused and nothing typed is logged" {
  add_player alex
  run_handler POST "action=login&name=alex&password=aaaa-bbbb-cccc-dddd"
  [ "${lines[0]}" = "401" ]
  assert_login_form
  [[ "$output" != *"Set-Cookie"* ]]
  [[ "$output" == *"LOG: LOGIN_DENIED source=203.0.113.9"* ]]
  [[ "$output" != *"aaaa-bbbb"* ]]
  [[ "$output" != *"alex"* ]]
}

@test "an unknown player gets the same answer as a wrong password" {
  add_player alex
  run_handler POST "action=login&name=alex&password=aaaa-bbbb-cccc-dddd"
  local wrong="$output"
  run_handler POST "action=login&name=nobody&password=aaaa-bbbb-cccc-dddd"
  [ "$output" = "$wrong" ]
}

@test "one player's password does not work for another" {
  add_player alex
  add_player sam
  run_handler POST "action=login&name=alex&password=${PASSWORD}"
  [ "${lines[0]}" = "401" ]
}

@test "nobody can log in with empty, missing or path-like input" {
  for body in "action=login" "action=login&name=&password=" \
              "action=login&name=../wake-link-token&password=aaaa-bbbb-cccc-dddd"; do
    run_handler POST "${body}"
    [ "${lines[0]}" = "401" ]
  done
}

# ---- Sessions --------------------------------------------------------------------

@test "without a valid session GET shows only the login form" {
  run_handler GET
  [ "${lines[0]}" = "200" ]
  assert_login_form
  [[ "$output" != *"127.0.0.1"* ]]
}

@test "a tampered cookie is refused" {
  add_player alex
  add_player sam
  log_in sam "${PASSWORD}"
  export COOKIE="${COOKIE/sam/alex}"
  run_handler GET
  assert_login_form
}

@test "an expired cookie is refused, even when correctly signed" {
  add_player alex
  export COOKIE="__Host-session=$(PYTHONPATH="${TEST_DIR}/fakes:${LAMBDA_DIR}" python3 -B -c '
import index
print("alex.1000." + index.sign("alex", 1000, index.load_player("alex")[1]))')"
  run_handler GET
  assert_login_form
}

@test "resetting a password ends old sessions and replaces the old password" {
  add_player alex
  local old="${PASSWORD}"
  log_in alex "${old}"
  players reset alex > /dev/null
  run_handler GET
  assert_login_form
  run_handler POST "action=login&name=alex&password=${old}"
  [ "${lines[0]}" = "401" ]
}

@test "removing a player ends their session and leaves others alone" {
  add_player sam
  log_in sam "${PASSWORD}"
  local sam="${COOKIE}"
  unset COOKIE
  add_player alex
  log_in alex "${PASSWORD}"
  players remove alex
  run_handler POST "action=start&server=main"
  [ "$(started_count)" = "0" ]
  run_handler GET
  assert_login_form
  COOKIE="${sam}" run_handler GET
  [[ "$output" == *"Logged in as sam."* ]]
}

@test "logging out clears the cookie" {
  add_player alex
  log_in alex "${PASSWORD}"
  run_handler POST "action=logout"
  [ "${lines[0]}" = "303" ]
  [[ "$output" == *"Set-Cookie: __Host-session=; Max-Age=0;"* ]]
}

# ---- Starting the server -------------------------------------------------------------

@test "Start starts a stopped server and logs who did it" {
  add_player alex
  log_in alex "${PASSWORD}"
  ORIGIN="https://${HOST}" run_handler POST "action=start&server=main"
  [ "${lines[0]}" = "303" ]
  [ "$(cat "${FAKE_STARTED}")" = "i-0abc" ]
  [[ "$output" == *"LOG: SERVER_START server=main player=alex instance=i-0abc"* ]]
}

@test "Start without a session starts nothing" {
  run_handler POST "action=start&server=main"
  [ "${lines[0]}" = "303" ]
  [ "$(started_count)" = "0" ]
}

@test "forms submitted by another site are refused" {
  add_player alex
  log_in alex "${PASSWORD}"
  for origin in "https://evil.example" "null"; do
    ORIGIN="${origin}" run_handler POST "action=start&server=main"
    [ "${lines[0]}" = "403" ]
  done
  [ "$(started_count)" = "0" ]
}

@test "an unknown server or action is refused" {
  add_player alex
  log_in alex "${PASSWORD}"
  for body in "action=start&server=other" "action=start" "action=stop&server=main" ""; do
    run_handler POST "${body}"
    [ "${lines[0]}" = "400" ]
  done
  [ "$(started_count)" = "0" ]
}

@test "a server that isn't stopped is not started" {
  add_player alex
  log_in alex "${PASSWORD}"
  for state in running pending stopping missing; do
    FAKE_STATE="${state}" run_handler POST "action=start&server=main"
    [ "${lines[0]}" = "303" ]
  done
  [ "$(started_count)" = "0" ]
}

@test "two players pressing Start at once is handled" {
  add_player alex
  log_in alex "${PASSWORD}"
  FAKE_START_ERROR=IncorrectInstanceState run_handler POST "action=start&server=main"
  [ "${lines[0]}" = "303" ]
  [[ "$output" == *"SERVER_START_SKIPPED"* ]]
}

# ---- Status page -----------------------------------------------------------------------

@test "GET shows a Start button for a stopped server but never starts it" {
  add_player alex
  log_in alex "${PASSWORD}"
  run_handler GET
  [[ "$output" == *'value="start"'* ]]
  [[ "$output" == *"after 10 minutes"* ]]
  [[ "$output" != *'http-equiv="refresh"'* ]]
  [ "$(started_count)" = "0" ]
}

@test "GET reports changing states, refreshes itself, and offers no Start button" {
  add_player alex
  log_in alex "${PASSWORD}"
  while IFS='|' read -r state text; do
    FAKE_STATE="${state}" run_handler GET
    [[ "$output" == *"Minecraft: ${text}"* ]]
    [[ "$output" == *'http-equiv="refresh"'* ]]
    [[ "$output" != *'value="start"'* ]]
  done <<< $'pending|Starting\nrunning|Almost ready\nstopping|Shutting down'
}

@test "GET shows players and the version to use when online, escaped" {
  add_player alex
  log_in alex "${PASSWORD}"
  start_fake_minecraft 3
  FAKE_STATE=running run_handler GET
  [[ "$output" == *"Minecraft: Online"* ]]
  [[ "$output" == *"Ready to join with Minecraft 26.4.1&lt;b&gt;. 3 players online."* ]]
}

@test "GET explains a server that no longer exists" {
  add_player alex
  log_in alex "${PASSWORD}"
  FAKE_STATE=missing run_handler GET
  [[ "$output" == *"Minecraft: Unavailable"* ]]
}

# ---- HTTP ---------------------------------------------------------------------------------

@test "other methods and paths are refused" {
  run_handler DELETE
  [ "${lines[0]}" = "405" ]
  RAW_PATH=/favicon.ico run_handler GET
  [ "${lines[0]}" = "404" ]
}

@test "responses forbid caching, indexing and framing" {
  run_handler GET
  [[ "$output" == *"Cache-Control: no-store"* ]]
  [[ "$output" == *"X-Robots-Tag: noindex"* ]]
  [[ "$output" == *"frame-ancestors 'none'"* ]]
}

@test "an oversized body is ignored" {
  run_handler POST "action=login&name=alex&password=$(printf 'a%.0s' {1..3000})"
  [ "${lines[0]}" = "400" ]
}

@test "no __pycache__ is left in the Lambda source directory" {
  run_handler GET
  [ ! -d "${LAMBDA_DIR}/__pycache__" ]
}

# ---- players.sh -----------------------------------------------------------------------------

@test "players.sh prints the page and a generated password, and stores only a hash" {
  run players add alex
  [ "$status" -eq 0 ]
  [[ "$output" == *"Page:     https://${HOST}/"* ]]
  local password
  password="$(sed -n 's/^  Password: //p' <<< "$output")"
  [[ "${password}" =~ ^[a-z2-9]{4}(-[a-z2-9]{4}){3}$ ]]
  run grep -rF "${password}" "${FAKE_PLAYERS}" "${TEST_DIR}/aws-calls.log"
  [ "$status" -ne 0 ]
}

@test "players.sh never puts the hash on a command line" {
  players add alex > /dev/null
  local hash
  hash="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["hash"])' "${FAKE_PLAYERS}/alex")"
  run grep -F "${hash}" "${TEST_DIR}/aws-calls.log"
  [ "$status" -ne 0 ]
}

@test "players.sh add refuses an existing player and keeps their password" {
  add_player alex
  mkdir "${TEST_DIR}/tmp"
  TMPDIR="${TEST_DIR}/tmp" run players add alex
  [ "$status" -ne 0 ]
  [ -z "$(ls "${TEST_DIR}/tmp")" ]   # the request file is cleaned up
  [[ "$output" == *"use: reset alex"* ]]
  [[ "$output" != *"Password:"* ]]
  log_in alex "${PASSWORD}"
}

@test "players.sh reset and remove refuse an unknown player" {
  run players reset nobody
  [ "$status" -ne 0 ]
  run players remove nobody
  [ "$status" -ne 0 ]
}

@test "players.sh list shows names only" {
  players add sam > /dev/null
  players add alex > /dev/null
  run players list
  [ "$output" = $'alex\nsam' ]
}

@test "players.sh rejects bad names" {
  for name in "" a Alex "a b" ../x; do
    run players add "${name}"
    [ "$status" -ne 0 ]
  done
  [ -z "$(ls "${FAKE_PLAYERS}")" ]
}
