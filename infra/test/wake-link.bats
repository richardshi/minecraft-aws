#!/usr/bin/env bats
# wake-link.bats - Tests for infra/lambda/wake-link/index.py
#
# Runs the real handler against a fake boto3 (EC2 + SSM driven by env vars)
# and, for "is Minecraft answering yet", a fake Server List Ping server.
# No AWS access needed.
#
# Run from the repo root:
#   bats infra/test/wake-link.bats

LAMBDA_DIR="$(cd "$(dirname "$BATS_TEST_FILENAME")/../lambda/wake-link" && pwd)"

TOKEN="fake-token-for-tests-only-fake-token"

setup() {
  TEST_DIR="$(mktemp -d)"
  mkdir -p "${TEST_DIR}/fakes/botocore"

  # Fake boto3: instance state from FAKE_STATE, token from FAKE_TOKEN
  # ("missing" = ParameterNotFound), start calls appended to FAKE_STARTED.
  cat > "${TEST_DIR}/fakes/boto3.py" <<'PY'
import os
from botocore.exceptions import ClientError

class _EC2:
    def describe_instances(self, InstanceIds):
        state = os.environ.get("FAKE_STATE", "stopped")
        if state == "missing":
            raise ClientError({"Error": {"Code": "InvalidInstanceID.NotFound"}}, "DescribeInstances")
        return {"Reservations": [{"Instances": [{"InstanceId": InstanceIds[0], "State": {"Name": state}}]}]}
    def start_instances(self, InstanceIds):
        if os.environ.get("FAKE_START_ERROR"):
            raise ClientError({"Error": {"Code": os.environ["FAKE_START_ERROR"]}}, "StartInstances")
        with open(os.environ["FAKE_STARTED"], "a") as fh:
            fh.write(InstanceIds[0] + "\n")

class _SSM:
    def get_parameter(self, Name, WithDecryption):
        assert WithDecryption
        token = os.environ.get("FAKE_TOKEN", "missing")
        if token == "missing":
            raise ClientError({"Error": {"Code": "ParameterNotFound"}}, "GetParameter")
        return {"Parameter": {"Name": Name, "Value": token + "\n"}}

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

  # Invokes the handler once: run_handler METHOD [KEY]. Prints the status
  # code, then each header as "Name: value", then the body, then the
  # handler's log output (as CloudWatch would see it) prefixed with "LOG: ".
  cat > "${TEST_DIR}/invoke.py" <<'PY'
import contextlib, io, sys
import index
method = sys.argv[1]
event = {"requestContext": {"http": {"method": method, "sourceIp": "203.0.113.9"}}}
if len(sys.argv) > 2:
    event["queryStringParameters"] = {"key": sys.argv[2]}
logs = io.StringIO()
with contextlib.redirect_stdout(logs):
    resp = index.handler(event, None)
print(resp["statusCode"])
for k, v in resp.get("headers", {}).items():
    print(f"{k}: {v}")
print(resp.get("body", ""))
for line in logs.getvalue().splitlines():
    print("LOG: " + line)
PY

  export FAKE_STARTED="${TEST_DIR}/started"
  export FAKE_TOKEN="${TOKEN}"
  export INSTANCE_ID="i-0abc"
  export SERVER_ADDRESS="127.0.0.1"
  export SERVER_PORT="1"   # nothing listening unless a test starts a fake server
  export TOKEN_PARAMETER="/minecraft/wake-link-token"
  export IDLE_MINUTES="10"
  : > "${FAKE_STARTED}"
}

teardown() {
  [[ -n "${SERVER_PID:-}" ]] && kill "${SERVER_PID}" 2>/dev/null || true
  rm -rf "${TEST_DIR}"
}

# -B: never write __pycache__ into the Lambda source dir (it would be deployed).
run_handler() {
  run env PYTHONPATH="${TEST_DIR}/fakes:${LAMBDA_DIR}" python3 -B "${TEST_DIR}/invoke.py" "$@"
}

started_count() {
  wc -l < "${FAKE_STARTED}" | tr -d ' '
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
body = json.dumps({"players": {"online": int(sys.argv[1]), "max": 20}}).encode()
payload = varint(0) + varint(len(body)) + body
conn.sendall(varint(len(payload)) + payload); conn.close()
PY
  python3 "${TEST_DIR}/fake_mc.py" "$1" > "${TEST_DIR}/port" &
  SERVER_PID=$!
  for _ in $(seq 1 50); do [[ -s "${TEST_DIR}/port" ]] && break; sleep 0.1; done
  export SERVER_PORT="$(cat "${TEST_DIR}/port")"
}

# ---------------------------------------------------------------------------
# Access control
# ---------------------------------------------------------------------------

@test "missing key is refused" {
  run_handler GET
  [ "${lines[0]}" = "403" ]
  [ "$(started_count)" = "0" ]
}

@test "wrong key is refused, and the key is never logged" {
  run_handler POST "not-the-token-not-the-token"
  [ "${lines[0]}" = "403" ]
  [ "$(started_count)" = "0" ]
  [[ "$output" == *"LOG: WAKE_LINK_DENIED method=POST source=203.0.113.9"* ]]
  [[ "$output" != *"not-the-token"* ]]
}

@test "every request is refused until the token parameter exists" {
  export FAKE_TOKEN=missing
  run_handler POST "${TOKEN}"
  [ "${lines[0]}" = "403" ]
  [ "$(started_count)" = "0" ]
}

@test "a token shorter than 16 characters is never accepted" {
  export FAKE_TOKEN=short
  run_handler POST short
  [ "${lines[0]}" = "403" ]
  [ "$(started_count)" = "0" ]
}

@test "unsupported methods get 405" {
  run_handler DELETE "${TOKEN}"
  [ "${lines[0]}" = "405" ]
}

@test "responses forbid caching, indexing and leaking the key via Referer" {
  run_handler GET "${TOKEN}"
  [[ "$output" == *"Cache-Control: no-store"* ]]
  [[ "$output" == *"Referrer-Policy: no-referrer"* ]]
  [[ "$output" == *"X-Robots-Tag: noindex"* ]]
}

# ---------------------------------------------------------------------------
# GET never starts anything (link previews in chat apps use GET)
# ---------------------------------------------------------------------------

@test "GET on a stopped server shows a Start button but does not start it" {
  export FAKE_STATE=stopped
  run_handler GET "${TOKEN}"
  [ "${lines[0]}" = "200" ]
  [[ "$output" == *"Server is asleep"* ]]
  [[ "$output" == *'<form method="post" action="?key='"${TOKEN}"'">'* ]]
  [[ "$output" == *"after 10 minutes"* ]]
  [ "$(started_count)" = "0" ]
}

@test "GET while booting says it is starting" {
  export FAKE_STATE=pending
  run_handler GET "${TOKEN}"
  [ "${lines[0]}" = "200" ]
  [[ "$output" == *"Starting up"* ]]
  [[ "$output" != *"<form"* ]]
}

@test "GET while running but Minecraft not answering says almost ready" {
  export FAKE_STATE=running
  run_handler GET "${TOKEN}"
  [[ "$output" == *"Almost ready"* ]]
}

@test "GET while running and Minecraft answering shows the player count" {
  export FAKE_STATE=running
  start_fake_minecraft 3
  run_handler GET "${TOKEN}"
  [[ "$output" == *"Server is online"* ]]
  [[ "$output" == *"3 players online"* ]]
  [[ "$output" == *"<code>127.0.0.1:${SERVER_PORT}</code>"* ]]
}

@test "GET while stopping says to wait" {
  export FAKE_STATE=stopping
  run_handler GET "${TOKEN}"
  [[ "$output" == *"Shutting down"* ]]
}

@test "GET when the instance doesn't exist returns 503" {
  export FAKE_STATE=missing
  run_handler GET "${TOKEN}"
  [ "${lines[0]}" = "503" ]
}

# ---------------------------------------------------------------------------
# POST starts only a stopped instance, then redirects to GET
# ---------------------------------------------------------------------------

@test "POST on a stopped server starts it and redirects back to the status page" {
  export FAKE_STATE=stopped
  run_handler POST "${TOKEN}"
  [ "${lines[0]}" = "303" ]
  [[ "$output" == *"Location: ?key=${TOKEN}"* ]]
  [[ "$output" == *"LOG: WAKE_LINK_START instance=i-0abc source=203.0.113.9"* ]]
  [ "$(cat "${FAKE_STARTED}")" = "i-0abc" ]
}

@test "POST on a running, pending or stopping server does not start it" {
  for state in running pending stopping; do
    export FAKE_STATE="${state}"
    run_handler POST "${TOKEN}"
    [ "${lines[0]}" = "303" ]
  done
  [ "$(started_count)" = "0" ]
}

@test "POST racing another start is handled gracefully" {
  export FAKE_STATE=stopped FAKE_START_ERROR=IncorrectInstanceState
  run_handler POST "${TOKEN}"
  [ "${lines[0]}" = "303" ]
  [[ "$output" == *"LOG: WAKE_LINK_SKIPPED instance=i-0abc changed state concurrently"* ]]
  [ "$(started_count)" = "0" ]
}

@test "the key is URL-encoded when echoed into links" {
  export FAKE_TOKEN='abc&def ghi+jkl/mn0123'
  run_handler POST 'abc&def ghi+jkl/mn0123'
  [ "${lines[0]}" = "303" ]
  [[ "$output" == *"Location: ?key=abc%26def%20ghi%2Bjkl%2Fmn0123"* ]]
}

@test "no __pycache__ is left in the Lambda source directory" {
  run_handler GET "${TOKEN}"
  [ ! -d "${LAMBDA_DIR}/__pycache__" ]
}
