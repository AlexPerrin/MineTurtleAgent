# Handoff: MineTurtleAgent (state at 2026-11-23, version 0.5.0-m5, `main` @ 3a7ca90)

**Goal:** a CC:Tweaked turtle colony that completes the ATM10 Star from scratch, as fast as possible. Intermediate
behaviour has no requirements beyond not slowing or blocking progress. Human help is allowed where unavoidable
(bosses, unique items); list each one as a human task. **Final goal (user, 2026-11-23): the Star end to end from a
single turtle startup.** Every stopgap must therefore be replaceable (see "Stopgaps").

Read first:
- `README.md`: layout, dev server, bundles.
- `PROGRESS.md`: milestone log and results.
- `docs/M5_DESIGN.md`: the newest milestone (machine column, power, standing orders), its probes and decisions.
- `docs/M4_DESIGN.md`: the colony AE2 grid, M4 decisions and dev-server facts.
- `docs/M3_DESIGN.md`: fabricator, births, zone, docks, leases.
- `docs/PHASE0_REPORT.md`: the Star's tree, human steps, milestones M1–M6+.

## Where things stand

| Milestone | State |
|---|---|
| M1, M2, M3a–c | passed in game (live) |
| M3d zone/docks/leases, M3e births up to the cap | passed on the dev server; **not yet run live** |
| **M4 colony-built AE2 + requests** | **M4a probes, M4c and M4d passed on the dev server; not yet run live.** M4b (machine skills) not started (deferred) |
| **M5 power + first machine chain** | **passed on the dev server (0.5.0-m5): stage 1 at 160 s, stage 2 at 454 s, all standing orders delivered; a rerun repeated the stages (155 s / 449 s). Not yet run live** |
| **M6a in-place speed-ups** | **passed on the dev server (0.6.0-m6a); not yet live; exhaustive crash sweep 6,826 scenarios, 0 wrong** |
| M6b/c room worker + machine room (hub east wall) | **next** (`docs/M6_DESIGN.md` §4–6, approved) |

The full sim suite passes: `lua5.2 tests/run_tests.lua`. M5 tests: `lua5.2 tests/run_tests.lua test_m5` (exhaustive sweeps: README).

## Architecture in one breath

A fixed **coordinator** (id 15) holds all state (tasks, leases, workers, docks, jobs, births, grid, ME ledger) and
runs the autonomy loops: births up to the cap, and the grid build. It serves code over rednet. The flow is GitHub
`main`, then `install` on the coordinator, then every machine self-updates.

- **Miners** mine 6×9×6 boxes in the shared zone, park on docks, take a travel lease for shared space and service at
  one service cell. After M4 the service cell is (639,19,443): the colony grid's interface is above it, a fuel chest below.
- **The fabricator** (id 16; crafting table + modem) sits on the user's ME bridge at H (639,19,442) and always faces north
  (it **never turns**). It runs the coordinator's jobs:
  - `craft` (default kind)
  - `birth`
  - `build_grid`
  - `request` (craft, then deliver into the colony grid)

  `craft()` (`colony/lib/craft.lua`) plans each ingredient in this order:
  1. what is on hand
  2. **colony grid stock**
  3. the user's ME
  4. the turtle recipe book (3x3 grid + furnace route)
- **`colony/lib/column.lua`:** the fabricator's moves in its x-plane, by GPS ("shaft first": dz 0 is the shaft above H,
  dz -1 the furnace route, dz +1 the grid column). It also holds the grid build, the deliveries, fuel top-ups, and the
  colony grid as a craft source. Station R (639,21,442) touches the colony bridge behind it.
- **The colony's AE2 grid column** (built by the fabricator, M4c), bottom up at (639, y, 443):

  | y | block |
  |---|---|
  | 18 | fuel chest |
  | 19 | S' (service cell) |
  | 20 | ME interface (deposit) |
  | 21 | colony ME bridge |
  | 22 | **ME chest** (one 64k cell) |
  | 23 | **crystal resonance generator** (20 AE/t, no fuel) |

  There is no controller and there are no cables; it is an ad-hoc grid.
- **The machine column (M5)**, in front of the fabricator's shaft at (639, y, 441), worked through the fabricator's
  front from the shaft (`colony/lib/mek.lua`):

  | y | block |
  |---|---|
  | 23 | Mekanism metallurgic infuser (faces north) |
  | 24 | Galore diamond generator (touches both machines) |
  | 25 | Mekanism enrichment chamber |

  The recipe book has several routes per item, tool cells (ore hammer) and `mek` routes. The coordinator orders the
  column in two stages after the grid, then **standing orders** (`stock`) keep the colony grid topped up.
- GPS hosts: ids 10–13. Live coordinates are in `deploy/*.cfg` and the memory notes. **The repo is private; never paste
  coordinates anywhere public.**

## M4 facts learned (ground truth, verified on the dev server; details in `docs/M4_DESIGN.md`)

**Patterns**
- **No mod in the pack lets a computer encode AE2 patterns** (AP `me_bridge` can only read them). Turtles craft; AE2 is storage.

**Grid building**
- An AE2 ad-hoc grid works without a controller or cables: up to 8 channel devices, and adjacent blocks connect.
- **A turtle-placed drive always faces up** (placed down or forward), and **a drive doesn't connect on its front**. So use
  an **ME chest** (`ae2:chest`), which connects on all sides. Its cell slot is not listed by the inventory peripheral.
- **The crystal resonance generator connects on its back only.** Placed by a turtle with `placeDown` it faces up, so its
  back faces down. Keep **no other resonance generator nearby**: a leftover one in the world stopped new ones from
  running. The rule is unclear.

**Power and load**
- The vibration chamber burns about 2 coal per game minute at 13.6 AE/t, so it is useless here.
- The AP ME bridge alone draws 10 AE/t (AP config).

**Moving items with turtles**
- An unconfigured ME interface on an online grid sends what a turtle drops into it straight to storage.
- `me_bridge.importItem("@dir")` pulls items straight out of an adjacent turtle. `exportItem` pushes into one.

**Machines without a GUI**
- **Inscriber faces:** top face → top slot, side → middle, bottom → bottom. The output comes out by `suckUp` from below,
  and the press is not consumed.
- **Charger:** holds 1 item; `dropDown` the item in, `suckDown` it out.
- **Fluix:** charged certus, redstone and nether quartz dropped into a water source give 2 fluix within about 8 s.
- **Power for both:** the Actually Additions coal generator (coal by `drop`) pushes FE into an adjacent inscriber or
  charger with no cables.

**Route A of the Star** is statically enabled: the Oritech particle nether star, Mekanism SPS antimatter and the HNN
dragon/wither models are present. JEI in game is still the final word.

## M5 facts learned (verified on the dev server; details in `docs/M5_DESIGN.md`)

- **Galore generators** (3x3 tier chain copper, iron, gold, diamond, obsidian) give 8/16/32/64/128 FE/t, take coal by
  `drop` from the top or sides, and push FE into every neighbour. They only light a coal when its energy fits the buffer.
  The AA coal generator gives 20 FE/t.
- **Mekanism machines are driven by CC**:
  - peripheral `metallurgicInfuser` / `enrichmentChamber`
  - `setMode("ITEM", side, mode)`; `getInput`/`getOutput`/`getInfuseType`; `setEjecting`
  - A forward-placed machine faces the way the turtle faces, so the turtle touches its BACK.
  - Default modes: FRONT/LEFT/TOP INPUT, RIGHT OUTPUT, BACK ENERGY (item slot), BOTTOM EXTRA (infuser) or INPUT;
    redstone ignored. The fabricator switches BACK to EXTRA (coal, redstone) or INPUT_OUTPUT (load, collect).
- **AlmostUnified:** Mekanism outputs come out as the alltheores items (`alltheores:steel_dust`, `alltheores:iron_dust`).
  Unified tags hold only the minecraft or alltheores item in game.
- **ATO ore hammer:**
  - raw ore + hammer gives 2 dust on the turtle grid; iron dust + 4 coal + hammer gives steel dust (unused, the infuser is cheaper)
  - a copper hammer lasts 64 crafts; `turtle.craft(k)` keeps it, damaged
- **Throughput is bound by the fabricator** (one furnace, sequential round trips), not by power: about 25 game minutes
  for 8 steel from raw iron. Power averaged about 1 FE/t of the 64 available.

## Dev server

Everything lives under `devserver/` (see README). ATM10 runs in Docker with the live server's exact jars; it is creative,
loopback only, and RCON is allowed there.
- `dev.py start|stop|status|cmd|log|op|prep`
- `harness.py`: scene building
- Scenarios:
  - `m3d.py`, `m3e.py`
  - `m4_probe.py`: AE2 and machine probes; it adds `run`, `run-ef`, `run-g`
  - `m4c.py`: grid build, service switch, request, then the M4d furnace request from colony stock

  Run one with `python3 devserver/scenarios/m4c.py run --rate 100`. A full run takes about 2 minutes of watching; it
  rebuilds the hub world from scratch.
- Leftover probe scenes sit at x695..715 y99..107 z495..545. They are harmless, but there may be a resonance generator
  there (see above).
- Join from Windows at `127.0.0.1`. The user's Minecraft name is `owlfreak`.

## Stopgaps (to remove for the single-turtle goal)

1. AE2 parts for the grid column come from the user's ME: interface, bridge, ME chest, 64k cell, resonance generator.
   Replacing them needs M4b machine skills plus a source for the first certus (meteorite hunt: presses + budding certus;
   Mystical Agriculture can craft presses once certus essence flows).
2. Coal for the fuel chest (refilled by the fabricator through the user's bridge, `exportItem "@south"`) and the
   fabricator's own fuel (`column.ensureFuel`) come from the user's ME. Colony coal could replace both.
3. Birth parts come from the user's ME when it has them. The raw route works in the sim; it is not yet run on the dev server.
4. Ender pearls for modems: mob drops, from the ME.
5. M5 materials from the user's ME: diamonds, gold, osmium, sand and copper (the generator chain, infuser, casing,
   circuits). Raw iron is doubled by the colony's own hammer. Standing orders never take their own item from the ME.

## Open issues and gotchas

- Deaths aren't detected: a dead turtle counts toward the cap forever (`last_seen` exists but isn't used).
- The 64k cell will fill eventually: cobblestone dominates. Plan voiding or compression, or more cells (one ME chest = one
  cell; more storage needs more ME chests in reachable cells, since a drive can't be used as placed).
- The fabricator is a single point of work: births, builds and requests are sequential.
- **Live server rules: read-only for Claude** (ssh reads only). No restarts or `/reload` (other players). The user deploys.
  Delegate jar, world and code reads to Sonnet subagents (standing instruction).
- `docs/concrete_factory.html` and `oneoff/` are untracked files that aren't Claude's; leave them alone.

## Live rollout of M3d, M3e, M4 and M5 (user steps; all pending)

The steps are in `docs/M3_DESIGN.md` / PROGRESS (M3d, M3e) and `docs/M4_DESIGN.md` "Rollout on live":
1. Run `install` on the coordinator (0.4.1-m4d). Add `grid = { service = { x = 639, y = 19, z = 443 } }`.
2. Add `grid = {...}` from `deploy/fabricator.cfg` to the fabricator's config.
3. Stock the ME with the parts and coal.
4. Keep (639,18..23,443) and (639,23..24,442) clear.
5. M5: `docs/M5_DESIGN.md` "Rollout on live" (`install` 0.5.0-m5, `machines = {}` + `stock` on the coordinator,
   `machines = {}` on the fabricator, materials in the ME, keep (639,23..26,441) and (639,25..26,442) clear).

## M5 gotchas for whoever continues

- `devserver/scenarios/m5.py`:
  - Run it with `python3 -u` (unbuffered), or nothing shows until it ends.
  - The success check counts deliveries ever made. Later top-ups of an item at its target get 0.
  - `machine_state()` prints the first `id:` in the block data, so the infuser can show as "mekanism:redstone" (its
    infusion). This is cosmetic.
- Killing a background run with `pkill -f "<pattern>"` also kills the shell whose command line contains the pattern.
  Use `pkill -f "[p]ython3 ..."`.
- Each crash-sweep scenario rebuilds the colony code from disk. Don't edit colony code while a sweep runs.
- The manifest lists only git-tracked files: `git add` a new `colony/lib/*.lua` before `tools/make_manifest.py`.
  `devserver/scenarios/m3d.py` installs only tracked files too.
- `tests/test_m5.lua` crash sweeps take `SHARD=i/k` and `SAMPLES=n`. The exhaustive run (`EXHAUSTIVE=1`, 14 shards)
  takes about 40 min.
- Galore generator recipes come only from the jar (no KubeJS change). The recipe book also needs the Mekanism, ATO
  and Galore jars (README command). Copy them from `~/atm10-dev/data/mods` into the scratchpad, not into the repo.

## Next: M6 (suggested)

1. **Throughput:** the fabricator is the bottleneck.
   - Parallel smelting: a Mekanism energized smelter (one more stage in the column at the spare (639,26,441) needs its own
     generator or a cable), or several furnaces.
   - A second worker.
2. **The builder role** (deferred from M5): a newborn with a blueprint task, using the miner's nav, facing recovery and
   travel lease. It builds a machine room in a finished zone box. Oritech (pulverizer, centrifuge, foundry; needs steel,
   which now exists) and MI need room the fabricator's plane doesn't have.
3. **Stopgaps:** diamonds, gold, osmium and sand from the user's ME. Deeper mining (diamonds, gold) and osmium ore
   would replace most of them.
4. **Open from earlier:** deaths not detected; the 64k cell will fill (cobblestone: about 10k after one dev run); the
   single fabricator.
