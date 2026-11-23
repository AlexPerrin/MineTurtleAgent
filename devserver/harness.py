"""Dev-server test harness: build scenes over RCON, deploy CC code as files, observe results.

Facts this relies on (CC:Tweaked 1.120.2, checked in the jar and on the dev server 2026-11-23):
- A turtle/computer placed with /setblock and NBT {ComputerId, On:1b, ...} boots by itself on the next tick.
- Computer files are <world>/computercraft/computer/<id>/, read from disk on every fs call
  (startup files are read at boot, so write them before turning the machine on).
- /computercraft turn-on|shutdown accept "#<id>"; queue only works on command computers.
- Hand-picked ComputerIds do not advance the id counter (computercraft/ids.json, loaded once per
  server run): use reserve_ids() before anything allocates ids itself (e.g. turtle births).
- Every turtle command (move, turn, dig, place, suck, ...) takes 8 game ticks.

    from harness import World
    w = World()
    w.fill((0, 60, 0), (10, 70, 10), "minecraft:stone")
    w.turtle((5, 61, 5), 1000, facing="north", fuel=1000)
"""
import json
import os
import shutil
import time

from rcon import DEV, Rcon, RconError

DATA = os.path.join(DEV, "data")
WORLD = os.path.join(DATA, "world")
COMPUTERS = os.path.join(WORLD, "computercraft", "computer")

MAX_FILL = 32768  # vanilla /fill limit per command

PICKAXE = "minecraft:diamond_pickaxe"
MODEM = "computercraft:wireless_modem_normal"
CHUNKY = "advancedperipherals:chunky_turtle"


def _snbt(v):
    """Python value -> SNBT. Use Byte(1) for 1b; dicts/lists nest."""
    if isinstance(v, Byte):
        return f"{int(v)}b"
    if isinstance(v, bool):
        return "1b" if v else "0b"
    if isinstance(v, int):
        return str(v)
    if isinstance(v, float):
        return f"{v}d"
    if isinstance(v, str):
        return json.dumps(v)
    if isinstance(v, dict):
        return "{" + ",".join(f"{k}:{_snbt(x)}" for k, x in v.items()) + "}"
    if isinstance(v, (list, tuple)):
        return "[" + ",".join(_snbt(x) for x in v) + "]"
    raise TypeError(type(v))


class Byte(int):
    pass


def _items(items):
    """{slot: (id, count)} or [(id, count), ...] -> NBT item list."""
    if isinstance(items, dict):
        pairs = sorted(items.items())
    else:
        pairs = list(enumerate(items))
    return [{"Slot": Byte(s), "id": i, "count": c} for s, (i, c) in pairs]


class World:
    def __init__(self, verbose=False):
        self.r = Rcon()
        self.verbose = verbose

    # ---- raw commands -------------------------------------------------------------------
    def cmd(self, command):
        try:
            out = self.r.cmd(command)
        except (OSError, RconError):  # reconnect once (server restart, idle drop)
            self.r = Rcon()
            out = self.r.cmd(command)
        if self.verbose:
            print(f"> {command}\n  {out}")
        return out

    def check(self, command, *ok):
        """Run a command; raise unless its output contains one of the ok fragments."""
        out = self.cmd(command)
        if ok and not any(o in out for o in ok):
            raise RuntimeError(f"{command!r} -> {out!r}")
        return out

    # ---- blocks ---------------------------------------------------------------------------
    def setblock(self, pos, block, nbt=None, mode="replace"):
        x, y, z = pos
        tail = _snbt(nbt) if nbt else ""
        out = self.cmd(f"setblock {x} {y} {z} {block}{tail} {mode}")
        if "Changed the block" not in out and "Could not set the block" not in out:
            raise RuntimeError(f"setblock {pos} {block}: {out}")
        return out

    def fill(self, a, b, block, mode=""):
        """/fill over any box size (split into <= 32768-block slabs). mode: '', 'replace <filter>', 'hollow', ..."""
        (x0, x1), (y0, y1), (z0, z1) = (sorted(p) for p in zip(a, b))
        layer = (x1 - x0 + 1) * (z1 - z0 + 1)
        if layer > MAX_FILL:
            raise ValueError("box footprint over 32768 blocks; split it yourself")
        step = max(1, MAX_FILL // layer)
        y = y0
        while y <= y1:
            ye = min(y1, y + step - 1)
            out = self.cmd(f"fill {x0} {y} {z0} {x1} {ye} {z1} {block} {mode}".rstrip())
            if "Successfully filled" not in out and "No blocks were filled" not in out:
                raise RuntimeError(f"fill {x0} {y} {z0} {x1} {ye} {z1}: {out}")
            y = ye + 1

    def is_block(self, pos, block):
        """True if the block at pos matches (id, #tag or id[state])."""
        x, y, z = pos
        return "Test passed" in self.cmd(f"execute if block {x} {y} {z} {block}")

    def is_air(self, pos):
        return self.is_block(pos, "#minecraft:air")

    def block_data(self, pos, path=""):
        x, y, z = pos
        return self.cmd(f"data get block {x} {y} {z} {path}".rstrip())

    def count(self, a, b, block):
        """Number of blocks in the box matching `block` (one query per block; fine up to ~20k)."""
        (x0, x1), (y0, y1), (z0, z1) = (sorted(p) for p in zip(a, b))
        n = 0
        for x in range(x0, x1 + 1):
            for y in range(y0, y1 + 1):
                for z in range(z0, z1 + 1):
                    n += self.is_block((x, y, z), block)
        return n

    def forceload(self, a, b, add=True):
        """Force-load all chunks covering the x/z of corners a and b."""
        self.cmd(f"forceload {'add' if add else 'remove'} {a[0]} {a[-1]} {b[0]} {b[-1]}")

    # ---- machines -------------------------------------------------------------------------
    def turtle(self, pos, cid, facing="north", fuel=1000, left=MODEM, right=PICKAXE, items=None,
               label=None, on=True, advanced=False):
        nbt = {"ComputerId": cid, "On": Byte(1 if on else 0), "Fuel": fuel}
        if label:
            nbt["Label"] = label
        if left:
            nbt["LeftUpgrade"] = {"id": left}
        if right:
            nbt["RightUpgrade"] = {"id": right}
        if items:
            nbt["Items"] = _items(items)
        kind = "turtle_advanced" if advanced else "turtle_normal"
        return self.setblock(pos, f"computercraft:{kind}[facing={facing}]", nbt)

    def computer(self, pos, cid, facing="north", label=None, on=True, advanced=False):
        nbt = {"ComputerId": cid, "On": Byte(1 if on else 0)}
        if label:
            nbt["Label"] = label
        kind = "computer_advanced" if advanced else "computer_normal"
        return self.setblock(pos, f"computercraft:{kind}[facing={facing}]", nbt)

    def modem_on_top(self, computer_pos):
        """Wireless modem block sitting on top of a computer (attached to it, i.e. facing down)."""
        x, y, z = computer_pos
        return self.setblock((x, y + 1, z), f"{MODEM}[facing=down]")

    def chest(self, pos, items=None, facing="north", block="minecraft:chest"):
        nbt = {"Items": _items(items)} if items else None
        return self.setblock(pos, f"{block}[facing={facing}]", nbt)

    def turn_on(self, *ids):
        return self.cmd("computercraft turn-on " + " ".join(f"#{i}" for i in ids))

    def shutdown(self, *ids):
        return self.cmd("computercraft shutdown " + " ".join(f"#{i}" for i in ids))

    def reboot(self, *ids, gap=1.0):
        self.shutdown(*ids)
        time.sleep(gap)
        return self.turn_on(*ids)

    def dump(self, cid):
        """Parsed `/computercraft dump #id` (On, Position, peripherals), or None if unknown."""
        out = self.cmd(f"computercraft dump #{cid}")
        rows = {}
        for line in out.splitlines():
            if "|" in line:
                k, v = line.split("|", 1)
                rows[k.strip()] = v.strip()
        return rows or None

    # ---- computer files -------------------------------------------------------------------
    @staticmethod
    def cdir(cid):
        return os.path.join(COMPUTERS, str(cid))

    def write_file(self, cid, path, content):
        full = os.path.join(self.cdir(cid), path.lstrip("/"))
        os.makedirs(os.path.dirname(full), exist_ok=True)
        mode = "wb" if isinstance(content, bytes) else "w"
        with open(full, mode) as f:
            f.write(content)

    def copy_tree(self, cid, src, dest=""):
        """Copy a local directory into the computer's disk at dest."""
        target = os.path.join(self.cdir(cid), dest.lstrip("/"))
        shutil.copytree(src, target, dirs_exist_ok=True)

    def read_file(self, cid, path, default=None):
        try:
            with open(os.path.join(self.cdir(cid), path.lstrip("/")), errors="replace") as f:
                return f.read()
        except OSError:
            return default

    def wipe_computer(self, cid):
        shutil.rmtree(self.cdir(cid), ignore_errors=True)

    def reserve_ids(self, upto):
        """Make CC allocate new ids above `upto`. Only effective before the server's first
        allocation in this run (the counter is loaded lazily, then cached)."""
        p = os.path.join(WORLD, "computercraft", "ids.json")
        os.makedirs(os.path.dirname(p), exist_ok=True)
        cur = {}
        if os.path.exists(p):
            cur = json.load(open(p))
        if cur.get("computer", -1) < upto:
            cur["computer"] = upto
            json.dump(cur, open(p, "w"))

    # ---- time -----------------------------------------------------------------------------
    def tick_rate(self, rate=20):
        return self.cmd(f"tick rate {rate}")

    def sprint(self, ticks):
        """Run `ticks` game ticks as fast as the server can (turtle actions are 8 ticks each)."""
        return self.cmd(f"tick sprint {ticks}")

    def sprint_wait(self, ticks, timeout=600):
        """Sprint and block until it is over. Idle the server sprints ~3600 ticks/s; with turtles it is
        slower because their Lua still runs in wall time (each command waits for a response)."""
        self.sprint(ticks)
        wait_until(lambda: "sprinting" not in self.cmd("tick query"), timeout=timeout, every=0.5,
                   what=f"sprint of {ticks} ticks")

    def stop_sprint(self):
        return self.cmd("tick sprint stop")

    def save(self):
        return self.cmd("save-all flush")


def wait_until(pred, timeout=60.0, every=0.5, what="condition"):
    t0 = time.time()
    while True:
        v = pred()
        if v:
            return v
        if time.time() - t0 > timeout:
            raise TimeoutError(f"timed out after {timeout:.0f}s waiting for {what}")
        time.sleep(every)
