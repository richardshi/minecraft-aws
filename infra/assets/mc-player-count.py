#!/usr/bin/env python3
"""mc-player-count - print the number of players online on the local server.

Speaks the Minecraft Java Edition Server List Ping (SLP) protocol - the same
request the client sends when it refreshes the multiplayer server list - and
prints players.online from the JSON status response.

Used by idle-check.sh. Counting established TCP connections (ss/netstat)
would be simpler, but internet scanners probe :25565 constantly and would
look like player activity; the SLP response only counts logged-in players.

Usage:
  mc-player-count [--host HOST] [--port PORT] [--properties PATH] [--timeout S]

The port defaults to server-port from server.properties (so an operator edit
is respected), falling back to 25565.

Exit status: 0 with the count on stdout, non-zero on any failure.
"""

import argparse
import json
import socket
import struct
import sys

DEFAULT_PROPERTIES = "/opt/minecraft/server.properties"
DEFAULT_PORT = 25565


def read_port(properties_path):
    try:
        with open(properties_path, encoding="utf-8") as fh:
            for line in fh:
                key, sep, value = line.strip().partition("=")
                if sep and key.strip() == "server-port" and value.strip().isdigit():
                    return int(value.strip())
    except OSError:
        pass
    return DEFAULT_PORT


def encode_varint(value):
    value &= 0xFFFFFFFF
    out = bytearray()
    while True:
        byte = value & 0x7F
        value >>= 7
        if value:
            out.append(byte | 0x80)
        else:
            out.append(byte)
            return bytes(out)


def read_exact(sock, count):
    buf = bytearray()
    while len(buf) < count:
        chunk = sock.recv(count - len(buf))
        if not chunk:
            raise ConnectionError("connection closed mid-packet")
        buf.extend(chunk)
    return bytes(buf)


def read_varint(sock):
    result = 0
    for shift in range(0, 35, 7):
        byte = read_exact(sock, 1)[0]
        result |= (byte & 0x7F) << shift
        if not byte & 0x80:
            return result
    raise ValueError("VarInt too long")


def packet(packet_id, payload=b""):
    body = encode_varint(packet_id) + payload
    return encode_varint(len(body)) + body


def query_online(host, port, timeout):
    host_bytes = host.encode("utf-8")
    handshake = (
        encode_varint(-1)  # protocol version: -1 = "just asking for status"
        + encode_varint(len(host_bytes))
        + host_bytes
        + struct.pack(">H", port)
        + encode_varint(1)  # next state: status
    )
    with socket.create_connection((host, port), timeout=timeout) as sock:
        sock.settimeout(timeout)
        sock.sendall(packet(0x00, handshake) + packet(0x00))
        read_varint(sock)  # packet length
        if read_varint(sock) != 0x00:
            raise ValueError("unexpected packet id in status response")
        json_len = read_varint(sock)
        status = json.loads(read_exact(sock, json_len).decode("utf-8"))
    return int(status["players"]["online"])


def main():
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--host", default="127.0.0.1")
    parser.add_argument("--port", type=int)
    parser.add_argument("--properties", default=DEFAULT_PROPERTIES)
    parser.add_argument("--timeout", type=float, default=5.0)
    args = parser.parse_args()

    port = args.port if args.port is not None else read_port(args.properties)
    try:
        print(query_online(args.host, port, args.timeout))
    except Exception as exc:  # noqa: BLE001 - any failure means "unknown"
        print(f"mc-player-count: {args.host}:{port}: {exc}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
