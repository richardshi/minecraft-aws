"""Wake link - start the stopped Minecraft server from a secret HTTPS link.

Served by a Lambda function URL (auth type NONE). Every request must carry
?key=<token>, where the token is the SSM SecureString parameter named by
TOKEN_PARAMETER. Anything else gets a generic 403.

  GET  ?key=...  shows the server's status, plus a "Start server" button when
                 it is stopped. GET never changes anything: chat apps fetch
                 pasted links to build previews, and that must not start the
                 server.
  POST ?key=...  starts the instance if (and only if) it is stopped, then
                 redirects back to the GET page (303), so reloading the page
                 doesn't re-submit.

Environment:
  INSTANCE_ID      - the Minecraft EC2 instance
  SERVER_ADDRESS   - host players connect to (Elastic IP or DNS name)
  SERVER_PORT      - Minecraft port
  TOKEN_PARAMETER  - SSM parameter holding the shared secret
  IDLE_MINUTES     - idle-shutdown delay, shown to players (0 = disabled)
"""

import hmac
import html
import json
import os
import socket
import struct
import time
from urllib.parse import quote

import boto3
from botocore.exceptions import ClientError

INSTANCE_ID = os.environ["INSTANCE_ID"]
SERVER_ADDRESS = os.environ["SERVER_ADDRESS"]
SERVER_PORT = int(os.environ.get("SERVER_PORT", "25565"))
TOKEN_PARAMETER = os.environ["TOKEN_PARAMETER"]
IDLE_MINUTES = int(os.environ.get("IDLE_MINUTES", "0"))
TOKEN_CACHE_SECONDS = 300

ec2 = boto3.client("ec2")
ssm = boto3.client("ssm")

_token_cache = {"value": None, "fetched": 0.0}


# ---------------------------------------------------------------------------
# Token
# ---------------------------------------------------------------------------

def expected_token():
    """The shared secret, or None if the parameter doesn't exist yet.

    Cached for a few minutes per warm container, so a rotated token takes
    effect within TOKEN_CACHE_SECONDS.
    """
    now = time.time()
    if _token_cache["value"] is None or now - _token_cache["fetched"] > TOKEN_CACHE_SECONDS:
        try:
            response = ssm.get_parameter(Name=TOKEN_PARAMETER, WithDecryption=True)
        except ClientError as exc:
            if exc.response["Error"]["Code"] == "ParameterNotFound":
                return None
            raise
        _token_cache["value"] = response["Parameter"]["Value"].strip()
        _token_cache["fetched"] = now
    return _token_cache["value"]


def key_is_valid(supplied):
    token = expected_token()
    # Refuse short tokens outright: a guessable secret is worse than none.
    if not token or len(token) < 16 or not supplied:
        return False
    return hmac.compare_digest(supplied.encode("utf-8"), token.encode("utf-8"))


# ---------------------------------------------------------------------------
# Minecraft Server List Ping - is the server actually accepting players yet?
# ---------------------------------------------------------------------------

def _varint(value):
    value &= 0xFFFFFFFF
    out = bytearray()
    while True:
        byte = value & 0x7F
        value >>= 7
        out.append(byte | 0x80 if value else byte)
        if not value:
            return bytes(out)


def _read_exact(sock, count):
    buf = bytearray()
    while len(buf) < count:
        chunk = sock.recv(count - len(buf))
        if not chunk:
            raise ConnectionError("connection closed")
        buf.extend(chunk)
    return bytes(buf)


def _read_varint(sock):
    result = 0
    for shift in range(0, 35, 7):
        byte = _read_exact(sock, 1)[0]
        result |= (byte & 0x7F) << shift
        if not byte & 0x80:
            return result
    raise ValueError("VarInt too long")


def _packet(packet_id, payload=b""):
    body = _varint(packet_id) + payload
    return _varint(len(body)) + body


def players_online(host, port, timeout=2.0):
    """Number of players online, or None if the server isn't answering."""
    try:
        host_bytes = host.encode("utf-8")
        handshake = (_varint(-1) + _varint(len(host_bytes)) + host_bytes
                     + struct.pack(">H", port) + _varint(1))
        with socket.create_connection((host, port), timeout=timeout) as sock:
            sock.settimeout(timeout)
            sock.sendall(_packet(0x00, handshake) + _packet(0x00))
            _read_varint(sock)
            if _read_varint(sock) != 0x00:
                return None
            status = json.loads(_read_exact(sock, _read_varint(sock)).decode("utf-8"))
        return int(status["players"]["online"])
    except Exception:  # noqa: BLE001 - any failure means "not answering yet"
        return None


# ---------------------------------------------------------------------------
# EC2
# ---------------------------------------------------------------------------

def instance_state():
    try:
        response = ec2.describe_instances(InstanceIds=[INSTANCE_ID])
    except ClientError as exc:
        if exc.response["Error"]["Code"] == "InvalidInstanceID.NotFound":
            return None
        raise
    reservations = response.get("Reservations", [])
    if not reservations or not reservations[0].get("Instances"):
        return None
    return reservations[0]["Instances"][0]["State"]["Name"]


def start_if_stopped(source_ip):
    state = instance_state()
    if state != "stopped":
        print(f"WAKE_LINK_SKIPPED instance={INSTANCE_ID} state={state} source={source_ip}")
        return
    try:
        ec2.start_instances(InstanceIds=[INSTANCE_ID])
    except ClientError as exc:
        if exc.response["Error"]["Code"] == "IncorrectInstanceState":
            print(f"WAKE_LINK_SKIPPED instance={INSTANCE_ID} changed state concurrently source={source_ip}")
            return
        raise
    print(f"WAKE_LINK_START instance={INSTANCE_ID} source={source_ip}")


# ---------------------------------------------------------------------------
# HTTP
# ---------------------------------------------------------------------------

HEADERS = {
    "Content-Type": "text/html; charset=utf-8",
    "Cache-Control": "no-store",
    # The key is in the URL: never send it to another site as a Referer.
    "Referrer-Policy": "no-referrer",
    "X-Robots-Tag": "noindex, nofollow",
    "X-Content-Type-Options": "nosniff",
    "Content-Security-Policy": "default-src 'none'; style-src 'unsafe-inline'; form-action 'self'",
}


def self_link(key):
    """Relative link back to this page, carrying the (already validated) key."""
    return "?key=" + quote(key, safe="")


def page(title, message, key=None, button=None, status=200):
    address = html.escape(f"{SERVER_ADDRESS}:{SERVER_PORT}")
    action = ""
    if key is not None and button == "start":
        action = (f'<form method="post" action="{html.escape(self_link(key))}">'
                  '<button type="submit">Start server</button></form>')
    elif key is not None and button == "refresh":
        action = f'<p><a href="{html.escape(self_link(key))}">Check again</a></p>'
    body = f"""<!DOCTYPE html>
<html lang="en"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<meta name="robots" content="noindex, nofollow">
<title>{html.escape(title)}</title>
<style>
body {{ font-family: system-ui, sans-serif; max-width: 32rem; margin: 3rem auto; padding: 0 1rem; line-height: 1.5; }}
button {{ font-size: 1.1rem; padding: .6rem 1.4rem; cursor: pointer; }}
code {{ background: #eee; padding: .1rem .3rem; border-radius: .2rem; }}
</style></head>
<body><h1>{html.escape(title)}</h1><p>{message}</p>{action}
<p>Server address: <code>{address}</code></p></body></html>"""
    return {"statusCode": status, "headers": HEADERS, "body": body}


def status_page(key):
    state = instance_state()
    if state == "stopped":
        idle_note = (f"It stops itself after {IDLE_MINUTES} minutes with nobody online. "
                     if IDLE_MINUTES > 0 else "")
        return page("Server is asleep",
                    idle_note + "Press the button, then join in about 2 minutes.",
                    key, "start")
    if state == "pending":
        return page("Starting up",
                    "The server is booting. It's usually ready in 1-2 minutes.",
                    key, "refresh")
    if state == "running":
        online = players_online(SERVER_ADDRESS, SERVER_PORT)
        if online is None:
            return page("Almost ready",
                        "The machine is up and Minecraft is still loading. "
                        "This usually takes under a minute.",
                        key, "refresh")
        players = "1 player" if online == 1 else f"{online} players"
        return page("Server is online", f"Ready to join: {players} online.", key, "refresh")
    if state in ("stopping", "shutting-down"):
        return page("Shutting down",
                    "The server is going to sleep. Wait a minute, then start it again.",
                    key, "refresh")
    return page("Unavailable",
                "The server can't be started right now. Ask the server admin.",
                status=503)


def forbidden():
    return {"statusCode": 403, "headers": HEADERS,
            "body": "<!DOCTYPE html><title>Forbidden</title><p>Forbidden.</p>"}


def handler(event, context):
    http = event.get("requestContext", {}).get("http", {})
    method = http.get("method", "GET").upper()
    source_ip = http.get("sourceIp", "unknown")
    key = (event.get("queryStringParameters") or {}).get("key", "")

    if method not in ("GET", "HEAD", "POST"):
        return {"statusCode": 405, "headers": {**HEADERS, "Allow": "GET, POST"}, "body": ""}

    if not key_is_valid(key):
        # Never log the supplied key.
        print(f"WAKE_LINK_DENIED method={method} source={source_ip}")
        return forbidden()

    if method == "POST":
        start_if_stopped(source_ip)
        # Post/Redirect/Get: a reload shows status instead of re-submitting.
        return {"statusCode": 303,
                "headers": {**HEADERS, "Location": self_link(key)},
                "body": ""}

    return status_page(key)
