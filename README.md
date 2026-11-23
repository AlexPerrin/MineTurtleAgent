# MineTurtleAgent: autonomous turtle colony for ATM10

Goal: a colony of CC:Tweaked turtles that progresses through All The Mods 10 toward the ATM Star with
minimal human help. Read `docs/PHASE0_REPORT.md` first: the Star is a very large, multi-month target and
parts of it need a human (bosses, unique items). Progress: `PROGRESS.md`.

## Layout

```
colony/            code that runs in game (CC Lua, Cobalt / Lua 5.2 compatible)
  startup.lua      boot entry: picks the role (coordinator / M2 worker / M1 standalone)
  core.lua         boot, recovery (dead reckoning + GPS), M1 run
  worker.lua       M2 worker: network loop around the M1 mine skill
  coordinator.lua  M2 coordinator: task queue, leases, registry, ledger, file server
  lib/             store, nav, region, fuel, inv, log, config, net, update, diglog
  skills/          deterministic skills (mine_region)
sim/mockcc.lua     CC simulator: single turtle (M1 API) and multi-machine (scheduler,
                   rednet with range/loss/dup/delay, gps, crash injection, reboots)
tests/             run with: lua5.2 tests/run_tests.lua
tools/             bundle + manifest generators, root startup hook, recipe tools
deploy/            example configs (M1 site files, M2 worker/coordinator)
dist/              generated drag-and-drop bundles
data/              extracted recipe data (machine-readable)
docs/              reports and designs (M2: docs/M2_DESIGN.md)
install.lua        one-line installer
claude.lua learner.lua body.lua   the original programs (unchanged)
```

## Dev setup (once)

`./scripts/install_tools.sh` installs Lua 5.2 and CraftOS-PC (needs sudo). Then:

```
lua5.2 tests/run_tests.lua              # all tests (about 2-3 min)
lua5.2 tests/run_tests.lua m2_          # only the M2 scenario/fuzz/update tests
EXHAUSTIVE=1 lua5.2 tests/run_tests.lua recovery   # M1: crash at every single operation
EXHAUSTIVE=1 lua5.2 tests/run_tests.lua gps        # same with GPS
FUZZ=1 lua5.2 tests/run_tests.lua m2_fuzz          # many more M2 crash/loss samples
# M3d exhaustive miner crash sweep, split over 16 processes (i = 0..15), ~13 min:
EXHAUSTIVE=1 ONLY="crash at any" SHARD=i/16 lua5.2 tests/run_tests.lua test_m3d
CRASH=after@2501 ONLY="crash at any" lua5.2 tests/run_tests.lua test_m3d   # replay one scenario with logs
# M5 exhaustive crash sweeps (machine column + steel, hammer doubling), split over 14 processes:
EXHAUSTIVE=1 ONLY="crash at any" SHARD=i/14 lua5.2 tests/run_tests.lua test_m5
```

Bundles (one file each, drag-and-drop onto the machine, then run it):

```
python3 -I tools/make_bundle.py --role coordinator --config deploy/coordinator.cfg --out dist/colony_coordinator.lua
python3 -I tools/make_bundle.py --role worker --config deploy/worker_site_a.cfg --out dist/colony_worker_a.lua
python3 -I tools/make_bundle.py --role fabricator --config deploy/fabricator.cfg --out dist/colony_fabricator.lua
python3 -I tools/make_bundle.py --role miner --config deploy/miner.cfg --overwrite-config --fresh-state --out dist/colony_miner.lua  # M3d miner (any turtle on a dock or the birth cell)
python3 -I tools/make_recipe_book.py jars/vanilla-inner-1.21.1.jar jars/neoforge.jar jars/cc-tweaked.jar \
  jars/Mekanism-1.21.1-10.7.19.85.jar jars/alltheores-3.2.0_neoforge_1.21.1.jar jars/generatorgalore-1.21.1-1.7.0.jar jars/ironfurnaces-neoforge-1.21.1-4.3.2.jar  # regenerate colony/lib/recipes.lua (see the tool's header; M5 adds Mekanism, ATO, Galore; M6 Iron Furnaces)
python3 -I tools/make_bundle.py --config deploy/site_a.cfg --out dist/colony_bundle.lua    # M1 standalone turtle
```

A bundle writes `/colony/config.cfg` only if there is none (add `--overwrite-config` to replace it;
the old one is kept as `config.cfg.bak`). `--role coordinator` writes the `/colony/coordinator` marker.

## Local dev server (Docker)

A private ATM10 server for fast iteration with cheats, driven over RCON (`devserver/`). Same image as the live
server (`itzg/minecraft-server`), NeoForge 21.1.266, the live server's exact 451 mod jars (BlueMap left out),
creative + peaceful, fixed seed, loopback only (connect the Windows client to `127.0.0.1`, not `localhost`: the client resolves `localhost` to IPv6 `::1`, where nothing listens; RCON on 25575).
Never touches alex-server.

```
./devserver/setup.sh                       # seed ~/atm10-dev/data from the local CurseForge instance (once)
python3 devserver/dev.py start             # docker compose up -d, waits for RCON (first boot: several minutes)
python3 devserver/dev.py op <your name>    # once, then join 127.0.0.1 in the client
python3 devserver/dev.py prep              # dev gamerules
python3 devserver/dev.py cmd "setblock 0 64 0 minecraft:chest"
python3 devserver/dev.py stop | down | status | log 80
```

Computer files live in `~/atm10-dev/data/world/computercraft/computer/<id>/` (read from disk on every access).
`devserver/harness.py` builds scenes over RCON (fill, turtles/computers with ids, upgrades and fuel, chests with
items), installs code by copying files, and reads logs. Scenarios in `devserver/scenarios/`:

```
python3 devserver/scenarios/m3d.py run --boxes 3 --rate 100   # M3d at live coords: GPS, coordinator, 3 miners
python3 devserver/scenarios/m4c.py run --rate 100              # M4: grid column, service switch, requests
python3 devserver/scenarios/m5_probe.py run                    # M5a probes: generator FE/t, Mekanism faces by CC
python3 -u devserver/scenarios/m5.py run --rate 100            # M5: machine column, standing orders
```

`--rate 100` (game tick rate) makes turtles ~5x faster; the server stays under 1 ms/tick. Leases use wall time,
so a higher rate only makes them longer in game time.

## Bootstrap list (what a human must provide)

M1 (one standalone turtle):

1. One turtle with a pickaxe (diamond pickaxe upgrade) and, for M2, a wireless modem.
2. The work region (a box) and where it is, written in `/colony/config.cfg` (a Lua table literal, see `colony/lib/config.lua` for keys).
3. The home nook next to the region: the turtle's parking cell with **three solid walls and one open side
   (the exit, `home.f`)**, a **deposit chest directly above it** and a **fuel chest directly below it**, with some coal in it.
   The turtle learns its facing at first boot from this shape.
4. The code installed on the turtle (bundle, or `install.lua`, see "Updating code").
5. Chunks of the region and home kept loaded (stay within the server's rules and FTB Chunks claims).
6. The Anthropic API key in CC settings on the machine that calls Claude (`settings set claude.key ...`); never in the repo. (Not used in M1/M2.)

Added for M2:

7. **Four GPS hosts**: four computers, each with a wireless modem, running stock `gps host <x> <y> <z>`
   (put that line in their `startup.lua`; the coordinates are the computer's own block). Place them
   **not in one plane** (e.g. three at one height in a big triangle and the fourth 10+ blocks higher),
   within 64 blocks of every turtle position (wireless range grows with altitude, up to 384 blocks).
   Keep their chunks loaded. A turtle with `gps.enabled` uses them to check its position at every boot
   and to re-learn its facing; without a fix it falls back to the M1 recovery.
8. **The coordinator computer**: one fixed computer with a wireless modem (optional: a monitor for the
   status). Install `dist/colony_coordinator.lua`, edit `/colony/config.cfg` (sites and boxes, see
   `deploy/coordinator.cfg`), reboot. Note its computer id (`id`): put it into each worker's config as
   `net = { coordinator = <id> }` (needed for self-update; without it workers find the coordinator by
   `rednet.lookup` and never update their code). It writes `/colony/status.txt` every 10 s.
9. **The second turtle** (pickaxe left, wireless modem right) with its own site: its own home nook
   (chests above/below, coal in the fuel chest) and its own boxes, not overlapping site A. Fill in
   `deploy/worker_site_b.cfg` (it refuses to start until every "EDIT" is replaced) and add site B to the
   coordinator config with the same numbers.

Per role:

- **Worker turtle**: `/colony/config.cfg` with `site`, `home`, `region` (the approved area: every box the
  coordinator assigns must lie inside it, or the turtle refuses and halts) and `gps = { enabled = true }`.
- **Coordinator computer**: `role = "coordinator"` (or the marker file) and `sites`. Boxes of a site are
  mined in the listed order; later boxes may be reached through finished earlier ones.
- **M1 turtle**: a config without `site` keeps the M1 behaviour (deploy/site_a.cfg, site_a2.cfg).

Updating code: bump `VERSION`, run `python3 -I tools/make_manifest.py`, commit and push. On the coordinator
run `install` (it fetches `main` of the private GitHub repo, pinned to the current commit, verifies every file
against manifest.json and reboots; config and saved state are kept). Workers with a pinned coordinator id then
fetch the new files from the coordinator at their next boot (or within 10 minutes when idle), verify and reboot.
Only the coordinator needs the GitHub token. One-time setup on the coordinator: drag `install.lua` onto it, then
`set colony.github_token <token>` (fine-grained, this repo only, Contents: read-only). A bundle still works offline.

Eliminate later: hand-built nook (a builder skill), the fuel chest (charcoal loop), the install step.

## Safety rules the code enforces

- Only the approved box and the home cell may be entered or dug. Protected blocks (chests, machines, spawners...) are never dug.
  M2 workers: only the currently assigned box may be dug; finished boxes of the same site may be passed through.
- A coordinator cannot widen that: an assigned box outside the worker's own configured `region`, or a different home, is refused (halt).
- Liquids are never entered. Unreachable cells are skipped; too many skips halts.
- When confused (position or facing unknown, GPS position outside the allowed area, no fuel to get home, chest full) the turtle halts and reports; it never wanders or drops items.
- Every dig is written to `/colony/digs.log` before it happens (capped, one rotation).
- Self-update installs only files whose size and checksum match the coordinator's manifest, all-or-nothing.
- Logs are size-capped; nothing prompts for input.

## Config

Defaults live in `colony/lib/config.lua`. Overrides go in `/colony/config.cfg`.
