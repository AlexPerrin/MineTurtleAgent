#!/usr/bin/env python3
"""Local ATM10 dev server control.

  python3 devserver/dev.py start            # docker compose up -d, wait until RCON answers
  python3 devserver/dev.py stop             # save and stop the container
  python3 devserver/dev.py down             # remove the container (world in ~/atm10-dev/data stays)
  python3 devserver/dev.py status           # up?, players, TPS
  python3 devserver/dev.py cmd "<command>"  # any server command over RCON (no leading slash)
  python3 devserver/dev.py log [N]          # last N lines of the console log
  python3 devserver/dev.py op <player>      # make your Minecraft account op on the dev server
  python3 devserver/dev.py prep             # dev gamerules (no mobs, weather, day cycle)
"""
import os
import subprocess
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from rcon import DEV, Rcon, RconError  # noqa: E402

HERE = os.path.dirname(os.path.abspath(__file__))
COMPOSE = ["docker", "compose", "-f", os.path.join(HERE, "compose.yaml")]
CONTAINER = "atm10-dev"


def rcon_up():
    try:
        with Rcon(timeout=3) as r:
            r.cmd("list")
        return True
    except (OSError, RconError):
        return False


def container_state():
    r = subprocess.run(["docker", "inspect", "-f", "{{.State.Status}}", CONTAINER],
                       capture_output=True, text=True)
    return r.stdout.strip() if r.returncode == 0 else "absent"


def start(timeout=1200):
    if rcon_up():
        print("already up")
        return
    subprocess.run(COMPOSE + ["up", "-d"], check=True)
    t0 = time.time()
    while time.time() - t0 < timeout:
        if rcon_up():
            print(f"up after {time.time() - t0:.0f}s")
            return
        if container_state() not in ("running", "created", "restarting"):
            sys.exit("container stopped; see: python3 devserver/dev.py log 80")
        time.sleep(5)
    sys.exit("timed out waiting for RCON")


def stop():
    # The image saves and stops the server over RCON on SIGTERM; stop_grace_period covers the save.
    subprocess.run(COMPOSE + ["stop"], check=True)
    print("stopped")


def cmd(command):
    with Rcon() as r:
        return r.cmd(command)


# Dev world defaults: quiet, deterministic, nothing that disturbs turtles between test steps.
GAMERULES = {
    "doDaylightCycle": "false", "doWeatherCycle": "false", "doMobSpawning": "false",
    "doFireTick": "false", "doInsomnia": "false", "doPatrolSpawning": "false",
    "doTraderSpawning": "false", "keepInventory": "true", "commandBlockOutput": "false",
    "sendCommandFeedback": "true", "announceAdvancements": "false",
}


def prep():
    out = [cmd("time set noon"), cmd("weather clear")]
    for k, v in GAMERULES.items():
        out.append(cmd(f"gamerule {k} {v}"))
    print("\n".join(o for o in out if o))


def main(argv):
    if not argv:
        print(__doc__)
        return
    op, rest = argv[0], argv[1:]
    if op == "start":
        start()
    elif op == "stop":
        stop()
    elif op == "down":
        subprocess.run(COMPOSE + ["down"], check=True)  # removes the container; the world in /data stays
    elif op == "restart":
        stop()
        start()
    elif op == "status":
        up = rcon_up()
        print("container:", container_state(), "| rcon:", "up" if up else "down")
        if up:
            print(cmd("list"))
            print(cmd("neoforge tps minecraft:overworld"))
    elif op == "cmd":
        print(cmd(" ".join(rest)))
    elif op == "log":
        subprocess.run(["docker", "logs", "--tail", rest[0] if rest else "40", CONTAINER])
    elif op == "op":
        print(cmd("op " + rest[0]))
    elif op == "prep":
        prep()
    else:
        print(__doc__)


if __name__ == "__main__":
    main(sys.argv[1:])
