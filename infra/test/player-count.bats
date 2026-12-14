#!/usr/bin/env bats
# player-count.bats - Tests for infra/assets/mc-player-count.py
#
# Starts a tiny fake Minecraft server that answers the Server List Ping
# handshake/status request, and checks that mc-player-count parses
# players.online from it.
#
# Run from the repo root:
#   bats infra/test/player-count.bats

COUNT_SCRIPT="$(cd "$(dirname "$BATS_TEST_FILENAME")/../assets" && pwd)/mc-player-count.py"

setup() {
  TEST_DIR="$(mktemp -d)"

  # Fake SLP server: reads the handshake + status request packets, checks
  # their packet ids and next-state, replies with a status JSON, then exits.
  # Prints its port on stdout once listening.
  cat > "${TEST_DIR}/fake_server.py" <<'PY'
import json, socket, sys

online = int(sys.argv[1])

def read_varint(conn):
    result = 0
    for shift in range(0, 35, 7):
        b = conn.recv(1)[0]
        result |= (b & 0x7F) << shift
        if not b & 0x80:
            return result

def varint(v):
    out = bytearray()
    while True:
        b = v & 0x7F
        v >>= 7
        out.append(b | 0x80 if v else b)
        if not v:
            return bytes(out)

def read_packet(conn):
    length = read_varint(conn)
    data = b""
    while len(data) < length:
        data += conn.recv(length - len(data))
    return data

srv = socket.socket()
srv.bind(("127.0.0.1", 0))
srv.listen(1)
print(srv.getsockname()[1], flush=True)
conn, _ = srv.accept()
handshake = read_packet(conn)
assert handshake[0] == 0x00, "handshake packet id"
assert handshake[-1] == 0x01, "next state must be status"
assert read_packet(conn) == b"\x00", "status request"
body = json.dumps({"version": {"name": "test", "protocol": 1},
                   "players": {"max": 20, "online": online},
                   "description": {"text": "fake"}}).encode()
payload = varint(0x00) + varint(len(body)) + body
conn.sendall(varint(len(payload)) + payload)
conn.close()
PY
}

teardown() {
  [[ -n "${SERVER_PID:-}" ]] && kill "${SERVER_PID}" 2>/dev/null || true
  rm -rf "${TEST_DIR}"
}

start_fake_server() {
  python3 "${TEST_DIR}/fake_server.py" "$1" > "${TEST_DIR}/port" &
  SERVER_PID=$!
  for _ in $(seq 1 50); do
    [[ -s "${TEST_DIR}/port" ]] && break
    sleep 0.1
  done
  PORT="$(cat "${TEST_DIR}/port")"
}

@test "prints players.online from the status response" {
  start_fake_server 3
  run python3 "${COUNT_SCRIPT}" --port "${PORT}"
  [ "$status" -eq 0 ]
  [ "$output" = "3" ]
}

@test "prints 0 when nobody is online" {
  start_fake_server 0
  run python3 "${COUNT_SCRIPT}" --port "${PORT}"
  [ "$status" -eq 0 ]
  [ "$output" = "0" ]
}

@test "reads the port from server.properties" {
  start_fake_server 5
  printf 'motd=hi\nserver-port=%s\n' "${PORT}" > "${TEST_DIR}/server.properties"
  run python3 "${COUNT_SCRIPT}" --properties "${TEST_DIR}/server.properties"
  [ "$status" -eq 0 ]
  [ "$output" = "5" ]
}

@test "exits non-zero when nothing is listening" {
  # Grab a free port, then release it so the connection is refused.
  PORT="$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1]); s.close()')"
  run python3 "${COUNT_SCRIPT}" --port "${PORT}" --timeout 2
  [ "$status" -ne 0 ]
}
