"""Minimal binary NBT reader and a tolerant SNBT (text NBT) reader.

Only what the bridge needs: read-only, no writing. Input is untrusted (it
comes from the server's world save), so sizes and nesting are bounded.
"""

from __future__ import annotations

import struct
from typing import Any

MAX_DEPTH = 64
MAX_LIST = 1 << 20


class NBTError(ValueError):
    pass


class _Reader:
    def __init__(self, buf: bytes):
        self.buf = buf
        self.pos = 0

    def take(self, n: int) -> bytes:
        if n < 0 or self.pos + n > len(self.buf):
            raise NBTError("truncated NBT")
        out = self.buf[self.pos:self.pos + n]
        self.pos += n
        return out

    def unpack(self, fmt: str):
        return struct.unpack(">" + fmt, self.take(struct.calcsize(">" + fmt)))[0]

    def string(self) -> str:
        n = self.unpack("H")
        return self.take(n).decode("utf-8", errors="replace")

    def payload(self, tag: int, depth: int) -> Any:
        if depth > MAX_DEPTH:
            raise NBTError("NBT nested too deep")
        if tag == 1:
            return self.unpack("b")
        if tag == 2:
            return self.unpack("h")
        if tag == 3:
            return self.unpack("i")
        if tag == 4:
            return self.unpack("q")
        if tag == 5:
            return self.unpack("f")
        if tag == 6:
            return self.unpack("d")
        if tag == 7:
            return self.take(self._count())
        if tag == 8:
            return self.string()
        if tag == 9:
            inner = self.unpack("b")
            n = self._count()
            return [self.payload(inner, depth + 1) for _ in range(n)] if inner else []
        if tag == 10:
            out = {}
            while True:
                t = self.unpack("b")
                if t == 0:
                    return out
                name = self.string()
                out[name] = self.payload(t, depth + 1)
        if tag == 11:
            n = self._count()
            return list(struct.unpack(f">{n}i", self.take(4 * n)))
        if tag == 12:
            n = self._count()
            return list(struct.unpack(f">{n}q", self.take(8 * n)))
        raise NBTError(f"unknown NBT tag {tag}")

    def _count(self) -> int:
        n = self.unpack("i")
        if n < 0 or n > MAX_LIST:
            raise NBTError(f"bad NBT list length {n}")
        return n


def read_nbt(buf: bytes) -> dict:
    """Parse an uncompressed binary NBT document with a root compound."""
    r = _Reader(buf)
    if r.unpack("b") != 10:
        raise NBTError("root is not a compound")
    r.string()  # root name, usually empty
    return r.payload(10, 0)


# --------------------------------------------------------------------- SNBT
_BARE = set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_-.+:")


class _SNBT:
    """FTB-style SNBT: commas optional, newlines separate entries, bare keys allowed."""

    def __init__(self, text: str):
        self.s = text
        self.i = 0

    def ws(self):
        while self.i < len(self.s) and (self.s[self.i] in " \t\r\n,"):
            self.i += 1

    def peek(self) -> str:
        self.ws()
        return self.s[self.i] if self.i < len(self.s) else ""

    def value(self, depth: int = 0) -> Any:
        if depth > MAX_DEPTH:
            raise NBTError("SNBT nested too deep")
        c = self.peek()
        if c == "{":
            self.i += 1
            out = {}
            while self.peek() != "}":
                if not self.peek():
                    raise NBTError("unterminated compound")
                key = self.token(key=True).lstrip("\0")
                self.ws()
                if self.i >= len(self.s) or self.s[self.i] != ":":
                    raise NBTError(f"expected ':' after key {key!r}")
                self.i += 1
                out[key] = self.value(depth + 1)
            self.i += 1
            return out
        if c == "[":
            self.i += 1
            if self.s[self.i:self.i + 2] in ("I;", "L;", "B;"):
                self.i += 2
            out = []
            while self.peek() != "]":
                if not self.peek():
                    raise NBTError("unterminated list")
                out.append(self.value(depth + 1))
            self.i += 1
            return out
        tok = self.token()
        return _scalar(tok)

    def token(self, key: bool = False) -> str:
        """Next string/bare token. Bare keys stop at ':'; bare values may contain it."""
        self.ws()
        if self.i < len(self.s) and self.s[self.i] in "\"'":
            q = self.s[self.i]
            self.i += 1
            buf = []
            while self.i < len(self.s) and self.s[self.i] != q:
                if self.s[self.i] == "\\" and self.i + 1 < len(self.s):
                    self.i += 1
                buf.append(self.s[self.i])
                self.i += 1
            self.i += 1
            return "\0" + "".join(buf)  # marker: quoted string, never a number
        start = self.i
        while self.i < len(self.s) and self.s[self.i] in _BARE and not (key and self.s[self.i] == ":"):
            self.i += 1
        if start == self.i:
            raise NBTError(f"unexpected character {self.s[self.i:self.i + 1]!r} at {self.i}")
        return self.s[start:self.i]


def _scalar(tok: str) -> Any:
    if tok.startswith("\0"):
        return tok[1:]
    if tok == "true":
        return True
    if tok == "false":
        return False
    body = tok[:-1] if tok[-1:] in "bBsSlLfFdD" and len(tok) > 1 else tok
    for conv in (int, float):
        try:
            return conv(body)
        except ValueError:
            pass
    return tok


def read_snbt(text: str) -> Any:
    return _SNBT(text).value()
