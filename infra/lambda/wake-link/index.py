"""Login page - players log in and start the stopped Minecraft server.

Served by a public Lambda function URL (auth type NONE), so this code is the
access control. Each player has a name and a generated password, created by the
operator with infra/scripts/players.sh.

  GET  /                shows the login form, or the server list when logged in.
                        GET never changes anything: chat apps fetch pasted
                        links to build previews, and that must not start the
                        server.
  POST / action=login   checks name and password, sets the session cookie
  POST / action=start   starts the chosen server if (and only if) it is stopped
  POST / action=logout  clears the session cookie

Every successful POST redirects back to GET (303), so reloading the page
doesn't re-submit.

Players live in SSM as SecureStrings named PLAYERS_PREFIX + name, holding
{"salt": hex, "hash": hex} (scrypt). The session cookie is signed with the
player's own hash, so there is no other secret to manage, and removing a player
or resetting a password ends that player's sessions.

Environment:
  SERVERS         - JSON list of {"id", "name", "instanceId", "address", "port"}
  PLAYERS_PREFIX  - SSM path that holds the players, e.g. /minecraft/players/
  IDLE_MINUTES    - idle-shutdown delay, shown to players (0 = disabled)
"""

import base64
import hashlib
import hmac
import html
import json
import os
import re
import socket
import struct
import time
from urllib.parse import parse_qs

import boto3
from botocore.exceptions import ClientError

SERVERS = json.loads(os.environ["SERVERS"])
PLAYERS_PREFIX = os.environ["PLAYERS_PREFIX"]
IDLE_MINUTES = int(os.environ.get("IDLE_MINUTES", "0"))

# Keep these in step with infra/scripts/players.sh.
NAME_PATTERN = re.compile(r"[a-z0-9_-]{2,24}")
PASSWORD_PATTERN = re.compile(r"[a-z0-9]{4}(-[a-z0-9]{4}){3}")
SCRYPT = {"n": 2 ** 14, "r": 8, "p": 1, "dklen": 32}

# __Host-: the browser only accepts it over HTTPS, for this exact host.
COOKIE = "__Host-session"
SESSION_SECONDS = 30 * 24 * 3600
PLAYER_CACHE_SECONDS = 60
MAX_BODY = 2048

ec2 = boto3.client("ec2")
ssm = boto3.client("ssm")

_player_cache = {}


# ---------------------------------------------------------------------------
# Players and sessions
# ---------------------------------------------------------------------------

def load_player(name, fresh=False):
    """(salt, hash) for a player, or None. `name` must match NAME_PATTERN.

    Cached briefly per warm container, so removing a player ends their sessions
    within PLAYER_CACHE_SECONDS.
    """
    now = time.time()
    cached = _player_cache.get(name)
    if cached and not fresh and now - cached[1] < PLAYER_CACHE_SECONDS:
        return cached[0]
    _player_cache.pop(name, None)
    try:
        response = ssm.get_parameter(Name=PLAYERS_PREFIX + name, WithDecryption=True)
    except ClientError as exc:
        if exc.response["Error"]["Code"] == "ParameterNotFound":
            return None
        raise
    data = json.loads(response["Parameter"]["Value"])
    player = (bytes.fromhex(data["salt"]), bytes.fromhex(data["hash"]))
    if len(player[0]) < 16 or len(player[1]) != SCRYPT["dklen"]:
        raise ValueError("malformed player parameter")
    _player_cache[name] = (player, now)
    return player


def check_password(name, password):
    """The player's name if the login is right, else None."""
    name = name.strip().lower()
    password = password.strip().lower()
    if not NAME_PATTERN.fullmatch(name) or not PASSWORD_PATTERN.fullmatch(password):
        return None
    player = load_player(name, fresh=True)
    # Same work for an unknown name, so timing doesn't reveal who has a login.
    salt, expected = player or (bytes(16), bytes(SCRYPT["dklen"]))
    actual = hashlib.scrypt(password.encode("ascii"), salt=salt, **SCRYPT)
    return name if hmac.compare_digest(actual, expected) and player else None


def sign(name, expires, key):
    return hmac.new(key, f"session|{name}|{expires}".encode("ascii"), hashlib.sha256).hexdigest()


def new_session(name):
    expires = int(time.time()) + SESSION_SECONDS
    return f"{name}.{expires}.{sign(name, expires, load_player(name)[1])}"


def session_player(event):
    """The logged-in player's name, or None."""
    for cookie in event.get("cookies") or []:
        key, _, value = cookie.partition("=")
        if key.strip() != COOKIE:
            continue
        match = re.fullmatch(r"([a-z0-9_-]{2,24})\.([0-9]{1,12})\.([0-9a-f]{64})", value)
        if not match or int(match[2]) < time.time():
            return None
        player = load_player(match[1])
        if player and hmac.compare_digest(match[3], sign(match[1], match[2], player[1])):
            return match[1]
        return None
    return None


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


def ping(host, port, timeout=2.0):
    """(players online, version name), or None if the server isn't answering."""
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
        return int(status["players"]["online"]), str(status["version"]["name"])
    except Exception:  # noqa: BLE001 - any failure means "not answering yet"
        return None


# ---------------------------------------------------------------------------
# EC2
# ---------------------------------------------------------------------------

def instance_state(instance_id):
    try:
        response = ec2.describe_instances(InstanceIds=[instance_id])
    except ClientError as exc:
        if exc.response["Error"]["Code"] == "InvalidInstanceID.NotFound":
            return None
        raise
    reservations = response.get("Reservations", [])
    if not reservations or not reservations[0].get("Instances"):
        return None
    return reservations[0]["Instances"][0]["State"]["Name"]


def start_if_stopped(server, player):
    instance_id = server["instanceId"]
    state = instance_state(instance_id)
    if state != "stopped":
        print(f"SERVER_START_SKIPPED server={server['id']} player={player} state={state}")
        return
    try:
        ec2.start_instances(InstanceIds=[instance_id])
    except ClientError as exc:
        if exc.response["Error"]["Code"] == "IncorrectInstanceState":
            print(f"SERVER_START_SKIPPED server={server['id']} player={player} state=changed-concurrently")
            return
        raise
    print(f"SERVER_START server={server['id']} player={player} instance={instance_id}")


# ---------------------------------------------------------------------------
# Pages
# ---------------------------------------------------------------------------

HEADERS = {
    "Content-Type": "text/html; charset=utf-8",
    "Cache-Control": "no-store",
    # Not no-referrer: that makes browsers send "Origin: null" with our own
    # forms, which same_origin() has to refuse.
    "Referrer-Policy": "same-origin",
    "Strict-Transport-Security": "max-age=31536000",
    "X-Robots-Tag": "noindex, nofollow",
    "X-Content-Type-Options": "nosniff",
    "Content-Security-Policy": ("default-src 'none'; style-src 'unsafe-inline'; form-action 'self'; "
                                "base-uri 'none'; frame-ancestors 'none'"),
}

STYLE = """
:root { color-scheme: light dark; }
body { font-family: system-ui, sans-serif; max-width: 28rem; margin: 3rem auto; padding: 0 1rem; line-height: 1.5; }
label { display: block; margin: 1rem 0; }
input { display: block; box-sizing: border-box; width: 100%; font: inherit; padding: .6rem; margin-top: .25rem; }
button { font: inherit; padding: .6rem 1.4rem; cursor: pointer; }
section { border: 1px solid #8886; border-radius: .5rem; padding: 0 1.25rem 1.25rem; margin: 1.5rem 0; }
.error { color: #c22; font-weight: 600; }
.plain { background: none; border: 0; padding: 0; text-decoration: underline; }
"""


def page(title, body, status=200, refresh=False):
    # Only while something is changing; a GET never starts anything.
    reload_tag = '<meta http-equiv="refresh" content="10">' if refresh else ""
    return {"statusCode": status, "headers": HEADERS, "body": f"""<!DOCTYPE html>
<html lang="en"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<meta name="robots" content="noindex, nofollow">{reload_tag}
<title>{html.escape(title)}</title><style>{STYLE}</style></head>
<body><h1>{html.escape(title)}</h1>{body}</body></html>"""}


def login_page(error=None):
    message = f'<p class="error" role="alert">{html.escape(error)}</p>' if error else ""
    return page("Minecraft server login", f"""{message}
<form method="post" action="/">
<input type="hidden" name="action" value="login">
<label>Name <input name="name" autocomplete="username" autocapitalize="none" spellcheck="false" maxlength="24" required autofocus></label>
<label>Password <input name="password" type="password" autocomplete="current-password" maxlength="40" required></label>
<button type="submit">Log in</button></form>
<p>Use the password the server admin sent you, not your Minecraft or Microsoft password.</p>""",
                status=401 if error else 200)


def describe(server):
    """(status, explanation, can be started, is changing) for one server."""
    state = instance_state(server["instanceId"])
    if state == "stopped":
        idle = f" It stops itself after {IDLE_MINUTES} minutes with nobody online." if IDLE_MINUTES > 0 else ""
        return "Asleep", "Press Start, then join in about 2 minutes." + idle, True, False
    if state == "pending":
        return "Starting", "The machine is booting. This usually takes 1-2 minutes.", False, True
    if state == "running":
        answer = ping(server["address"], server["port"])
        if answer is None:
            return "Almost ready", "Minecraft is still loading.", False, True
        online, version = answer
        players = "1 player" if online == 1 else f"{online} players"
        return "Online", f"Ready to join with Minecraft {version}. {players} online.", False, False
    if state in ("stopping", "shutting-down"):
        return "Shutting down", "Wait a minute, then start it again.", False, True
    return "Unavailable", "This server can't be started right now. Ask the server admin.", False, False


def servers_page(player):
    sections, any_changing = [], False
    for server in SERVERS:
        status, explanation, startable, changing = describe(server)
        any_changing = any_changing or changing
        button = (f'<form method="post" action="/"><input type="hidden" name="action" value="start">'
                  f'<input type="hidden" name="server" value="{html.escape(server["id"])}">'
                  f'<button type="submit">Start</button></form>') if startable else ""
        address = html.escape(f'{server["address"]}:{server["port"]}')
        sections.append(f"""<section><h2>{html.escape(server["name"])}: {html.escape(status)}</h2>
<p>{html.escape(explanation)}</p><p>Address: <code>{address}</code></p>{button}</section>""")
    note = "<p>This page updates itself every 10 seconds.</p>" if any_changing else '<p><a href="/">Check again</a></p>'
    return page("Choose a server", "".join(sections) + note + f"""
<form method="post" action="/"><input type="hidden" name="action" value="logout">
Logged in as {html.escape(player)}. <button class="plain" type="submit">Log out</button></form>""",
                refresh=any_changing)


# ---------------------------------------------------------------------------
# HTTP
# ---------------------------------------------------------------------------

def redirect_home(cookie=None):
    response = {"statusCode": 303, "headers": {**HEADERS, "Location": "/"}, "body": ""}
    if cookie is not None:
        value, max_age = cookie
        response["cookies"] = [f"{COOKIE}={value}; Max-Age={max_age}; Path=/; Secure; HttpOnly; SameSite=Lax"]
    return response


def error_response(status, **headers):
    return {"statusCode": status, "headers": {**HEADERS, **headers}, "body": ""}


def same_origin(event):
    """Refuse forms submitted by other sites (on top of SameSite=Lax)."""
    origin = (event.get("headers") or {}).get("origin")
    return origin is None or origin == "https://" + event["requestContext"].get("domainName", "")


def form_fields(event):
    body = event.get("body") or ""
    if len(body) > MAX_BODY:
        return {}
    try:
        if event.get("isBase64Encoded"):
            body = base64.b64decode(body).decode("utf-8")
        return {key: values[0] for key, values in parse_qs(body, max_num_fields=5).items()}
    except ValueError:
        return {}


def handler(event, context):
    http = event.get("requestContext", {}).get("http", {})
    method = http.get("method", "GET").upper()
    source_ip = http.get("sourceIp", "unknown")

    if event.get("rawPath", "/") != "/":
        return error_response(404)  # e.g. /favicon.ico
    if method not in ("GET", "HEAD", "POST"):
        return error_response(405, Allow="GET, POST")

    if method != "POST":
        player = session_player(event)
        return servers_page(player) if player else login_page()

    if not same_origin(event):
        return error_response(403)
    fields = form_fields(event)
    action = fields.get("action")

    if action == "login":
        player = check_password(fields.get("name", ""), fields.get("password", ""))
        if not player:
            # Never log what was typed: people put passwords in the wrong box.
            print(f"LOGIN_DENIED source={source_ip}")
            return login_page("That name and password don't match.")
        print(f"LOGIN_OK player={player} source={source_ip}")
        return redirect_home((new_session(player), SESSION_SECONDS))

    if action == "logout":
        return redirect_home(("", 0))

    if action == "start":
        player = session_player(event)
        if not player:
            return redirect_home()  # session expired: back to the login form
        server = next((s for s in SERVERS if s["id"] == fields.get("server")), None)
        if server is None:
            return error_response(400)
        start_if_stopped(server, player)
        return redirect_home()

    return error_response(400)
