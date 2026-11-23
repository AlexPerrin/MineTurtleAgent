"""Minimal Minecraft RCON client (stdlib only).

Vanilla RCON answers each command with one packet of up to ~4096 bytes; longer output is cut.
"""
import os
import socket
import struct

DEV = os.environ.get("DEV", os.path.expanduser("~/atm10-dev"))

_AUTH, _CMD = 3, 2


class RconError(Exception):
    pass


class Rcon:
    def __init__(self, host="127.0.0.1", port=25575, password=None, timeout=30.0):
        if password is None:
            with open(os.path.join(DEV, "rcon.secret")) as f:
                password = f.read().strip()
        self.sock = socket.create_connection((host, port), timeout=timeout)
        self._id = 0
        rid = self._send(_AUTH, password)
        got, _ = self._recv()
        if got != rid:  # -1 means wrong password
            raise RconError("RCON authentication failed")

    def _send(self, kind, body):
        self._id += 1
        data = struct.pack("<ii", self._id, kind) + body.encode("utf-8") + b"\x00\x00"
        self.sock.sendall(struct.pack("<i", len(data)) + data)
        return self._id

    def _read(self, n):
        buf = b""
        while len(buf) < n:
            chunk = self.sock.recv(n - len(buf))
            if not chunk:
                raise RconError("RCON connection closed")
            buf += chunk
        return buf

    def _recv(self):
        (length,) = struct.unpack("<i", self._read(4))
        payload = self._read(length)
        rid, _kind = struct.unpack("<ii", payload[:8])
        return rid, payload[8:-2].decode("utf-8", "replace")

    def cmd(self, command):
        rid = self._send(_CMD, command)
        while True:
            got, body = self._recv()
            if got == rid:
                return body

    def close(self):
        try:
            self.sock.close()
        except OSError:
            pass

    def __enter__(self):
        return self

    def __exit__(self, *exc):
        self.close()
