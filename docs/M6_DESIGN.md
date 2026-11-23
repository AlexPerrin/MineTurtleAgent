# M6 design: throughput + the builder/operator role

Status: **approved 2026-11-23 (decisions at the end of the file).** Builds on M5 (`docs/M5_DESIGN.md`).
Labels: **[V]** verified on the dev server or in a jar; **[I]** inferred; **[T]** to test during the build.

## 1. Measurement: where the fabricator's time goes

The M5 scenario was rerun with per-step timing (new log line `step i/N <op> n x item: T s (work W, wait D)`,
`colony/lib/craft.lua`). Same result as M5: stage 1 at 159 s, stage 2 at 453 s, every standing order at 1021 s.
Raw log: `devserver/scenarios/m5.py` output, summed by step kind.

**Correction to the M5 finding.** Machine waits (`next_at` in `craft.lua` smelt and `mek.lua`) are scheduled with
`os.epoch("utc")`, i.e. **real time**. The dev server ran at tick rate 100 (5x), so every wait was 5x too long in game
time. The "25 game minutes for 8 steel" was mostly that artefact. Live (20 TPS) numbers, as work (game) + wait (real):

| Step kind | Steps | Items | Live-equivalent s | Share |
|---|---|---|---|---|
| smelt (one vanilla furnace, 10 s/item) | 9 | 57 | 808 | **55%** |
| mek (infuser/chamber, 10 s/op) | 7 | 34 | 472 | **32%** |
| grid crafting | 21 | 59 | 159 | 11% |
| builds, deliveries, fetches | 61 | — | ~40 | 3% |

- **8 steel from raw iron is about 6.5 min live**: smelt 8 iron (107 s), enrich 8 (86 s), steel dust 8 (87 s), smelt
  8 steel (108 s).
- **The line is machine-time bound (87%), strictly sequential:** one machine works at a time. Turtle trips are a
  small part, and power stays irrelevant (about 1 FE/t of 64).
- Dev iteration pays the 5x too: the waits do not speed up with the tick rate.

## 2. Probes (dev server, `devserver/scenarios/m6_probe.py`, 2026-11-23)

Every row is a real turtle on the dev server [V].

| Probe | Result |
|---|---|
| **Iron Furnaces upgrade kits, in place** | `turtle.place()` with `ironfurnaces:upgrade_iron`, then `_gold`, then `_diamond`, in front of a vanilla furnace turns it into iron, gold and finally a **diamond furnace**. `place` returns false, but the block changes; contents are kept. |
| Diamond furnace speed | **4.4 s per item** (80 ticks) vs vanilla **10.2 s**: 2.3x. Same faces as vanilla: top input, side fuel, bottom output. |
| Vanilla blast furnace | 5.4 s per item; ATO iron dust and **steel dust** have blasting recipes. Glass, stone and others do not. The diamond furnace is faster and takes every recipe. |
| Iron Furnaces augments | **Not GUI-free.** The furnace exposes 19 slots, but a chest's `pushItems` into any slot moves no augment. |
| Mekanism speed upgrades | **Not GUI-free.** Neither `placeDown` nor `drop` installs one (`getInstalledUpgrades` stays `{}`). |
| **Mekanism tier installer** | `turtle.placeDown()` with `mekanism:basic_tier_installer` turns an enrichment chamber into a **basic enriching factory** (3 parallel slots). The peripheral becomes `basicEnrichingFactory`: `getInput(slot)`, `getOutput(slot)`, `getRecipeProgress(slot)`. |
| Mekanism energized smelter | 200 ticks (10.2 s per item, the same as vanilla), 20 FE/t. Default modes as the other machines (FRONT/LEFT/TOP/BOTTOM INPUT, RIGHT OUTPUT, BACK ENERGY). Its value is the factory upgrade: 3, 5, then 7 parallel. |
| **Oritech pulverizer** | Single block, GUI-free. Takes items on the front, is powered by an adjacent Galore generator, and gives output by `suck` from the front. Raw iron gives 1 iron dust + 3 small dust in **5.8 s**. **The ATO ore hammer is better for metals** (2 dust, no power). The pulverizer only matters for its own route-A nodes (energite dust etc.). |
| Oritech centrifuge / powered furnace | Multiblock: one `oritech:machine_core_1` (8 planks + crafting table) directly above the controller. `turtle.place` with a core, a stick or paper **never assembles it**, even with the core in place. |
| **AP weak automata core** | A turtle with `advancedperipherals:weak_automata` calls `useOnBlock()` with an empty hand on the controller, and the **centrifuge assembles** (`machine_assembled=true`). It then ran 4 redstone into 4 small uranium dust, 5.4 s each. Recipe: peripheral casing, 2 diamonds, soul lantern, 4 redstone blocks and **a potion of long regeneration** (brewing: a nether item). One per colony; it can be swapped in with `turtle.equipLeft` only for the assembly. |
| **Block facing for a builder** | Forward `place` gives the **turtle's facing**; `placeUp` gives the **opposite**. Tested for the Oritech pulverizer, centrifuge and core, iron furnace, blast furnace, furnace, Galore generator and energized smelter. (M5: `placeDown` also gives the opposite.) One rule for every block tested. |
| **Grid pickup for a second turtle** | A turtle **south** of an AP ME bridge `importItem("@south")` 16 cobblestone into the grid and `exportItem("@south")` 5 back. With M4's north-side test, any turtle touching the colony bridge has full grid access, with no fabricator involved. |

## 3. Throughput: proposal (soonest first)

| # | Change | Cost | Effect (8 steel, live) | New turtle? |
|---|---|---|---|---|
| T1 | **Game-time waits**: machine waits use `os.clock()` (tick-based; after a reboot a round is simply due, as the rounds measure state). Deadlines stay on `utc`. | code only | none live; **dev runs about 5x faster** on waits | no |
| T2 | **Diamond furnace in place.** The fabricator applies the three kits to its furnace F with `placeDown` from E. It is a new machine stage, the same pattern as M5's stages. | 9 iron, 17 gold, 6 diamonds, 2 glass, 1 cobble (gold and diamonds from the ME stopgap) | smelts 2.3x faster (55% of the time): about **-95 s** | no |
| T3 | **Basic factories in place**: a tier installer on the infuser and on the chamber (forward `place` from the shaft). `mek.lua` learns the per-slot factory API. | per installer: 4 redstone, 2 basic circuits, 2 iron, 1 planks (the recipe's `mekanism:alloys/basic` tag is redstone), **all colony-made except the circuits' osmium** | Mekanism ops up to 3x (32% of the time): about **-70 s** | no |
| T4 | **Second worker (the room operator, sections 4 to 6)**: a parallel line in the machine room with its own smelting factory. It takes the iron line (hammer, smelt, return to the grid) off the fabricator, which keeps births, builds and Mekanism. | room v1 (section 6) | roughly doubles the colony's metal output, with no shared machine | yes |
| T5 | (later) **Overlap inside a job**: start the next machine on a partial batch while the furnace works. It needs per-step produced counters instead of "have minus base". | code, larger | up to the slowest machine's time | no |

- **T1 to T3 cut 8 steel from about 6.5 min to about 3.7 min with no new turtle and no layout change.** They are a
  new machine stage 3 in the M5 column (same idempotent build pattern, crash sweeps as in M5).
- **Factory loading [T]:** an inserted stack may land in one factory slot. If the factory doesn't spread it (Mekanism
  auto-sort, `setAutoSort` if the peripheral has it), the operator loads `ceil(n/3)` per round. To probe first in M6a.
- T4 is the real multiplier and is also the builder. T5 waits until T2 to T4 are measured.

## 4. The builder/operator role ("room worker")

One new role, `role = "room"`, a newborn like a miner (pickaxe + modem, same floppy). It **builds** a room from a
blueprint, then **operates** it. M6 has one room and one room worker.

**Items: pickup cell K = (640,21,443)**, east of the colony bridge (639,21,443) [V: a turtle touching the bridge gets full
grid access]. At K the worker wraps the bridge itself and calls `exportItem("@east", ...)` and `importItem("@east", ...)`.
It doesn't need the fabricator. Missing parts become a `request` job for the fabricator (craft, then deliver into the
grid), which the worker waits for.

**Blueprint:** coordinator config `rooms = { { id, area, blueprint = { {pos, item, facing, assemble?, mek?}, ... } } }`.
- `facing` is solved by the probed rule: place forward from the cell opposite the facing, or `placeUp`/`placeDown`
  with the opposite facing.
- `assemble = "oritech"`: after the controller and its core(s), swap in the weak automata core (`equipLeft`), call
  `useOnBlock()`, then swap the pickaxe back.
- `mek = {...}`: side modes set by the peripheral after placing (as M5), or a tier installer `place`d onto the machine.
- **Idempotent and crash-safe, as M4/M5:** `inspect` before every place. The right block (and facing) counts as done; a
  foreign block fails the room for good. Progress is measured, not remembered. A swapped tool is found by
  `getEquippedLeft` after a reboot.

**Moving:** the hub's travel lease (M3d), with a new destination kind `room` (the coordinator routes from the lane to
the room's access cell). Inside its room the worker moves freely: the room area is its gate (`canEnter`). It digs
nothing except fallen gravel (`canDig` off). The facing probe after a crash uses the room's known cells (blueprint
blocks solid, the walkway air).

**Coordinator:**
- `births` gains `roles = { room = 1 }`: the next birth after the grid and machines is a room worker.
- `H.born` gives it the room config. `liveTurtles` and `birthBlocker` count it. Status gets a `room:` line.
- It has its own dock (the last one), or K when idle.

**Operating (after the build):** the coordinator's `stock` orders are split between the fabricator and the room by
item route. The room takes the iron line (raw iron, then the hammer, then the smelting factory, then the grid), so it
needs a crafting table. It equips one in place of the pickaxe in the room, the same swap as the automata core.
Each round:
1. pick up at K
2. walk the walkway, feeding the machines and collecting their output
3. return to K and `importItem` the outputs

Everything is measured from the machines' inventories, as the furnace route does.

## 5. Machine room: location and layout (proposal)

**Where: the hub's east wall, in the hub room itself (not a zone box).** Reasons:
- On live, **no zone box is finished yet** (M3d isn't live).
- The hub is force-loaded and lease-guarded already.
- The room touches the colony bridge (K), so no new item transport is needed.

The hub's shared cells are all on the y19 floor, plus the lift (645,19..26,444) and the nursery (x638). x640..647,
y20..24, z442..443 is unused air.

Side view, looking north (z442 = machine wall, z443 = walkway in front of it):
```
 y\x   639 (grid col)      640 (access)   641        642        643        644        645 (lift z444)  646   647
 24    .                   .              (core)     .          (core)     .          .                .     .
 23    ME chest (z443)     .              M: smelt   .          M: centr.  .          (spare)          .     .
 22    ME chest            .              G          .          G          .          (spare)          .     .
 21    COLONY BRIDGE       K (pickup)     M: smelt   .          M: pulv.   .          (spare)          .     .
 20    interface           |              .          .          .          .          .                .     .
 19    S' service          | (from lane)  .          .          .          .          .                .     .
```
- **Machine wall at z442** (x641..647, y21..24): columns of machine / Galore generator / machine, as in the M5 column.
  A generator pushes FE into the machines above and below it. The worker stands in the walkway z443 facing north.
  - At y21 and y23 it touches a machine's front: drop the input, suck the output (Oritech any face; Mekanism by
    side mode).
  - At y22 it touches the generator: drop coal.
- **Access:** lane (640,19,444), then up the access column x640 z443 (y19..21), then K (640,21,443), then east along
  the walkway y21..23 z443 x641..647. The room area (the room's gate): x640..647, y19..24, z442..443.
- **Keep clear on live:** (640..647, 19..24, 442..443). Nothing of M3d/M4/M5 is there. Old service (648,*,442) and the
  lift (645,*,444) are outside.
- **Growth:** z440..441 stays free (a second wall, or multiblock cores that point back). Zone boxes are the next rooms
  once M3d is live and boxes are finished. The same role and blueprint code works there: a room is just an area plus
  an access cell.

## 6. Which machines first (route A)

Research (Sonnet agents, from the jars, KubeJS and `data/atm_star_closure.json`; details in this file's history):
- Route A's closure is dominated by **Oritech**: the nether-star particle chain, about 98k stars, with about 98k grinder
  and centrifuge ops. Blasting (netherite dust) comes next.
- MI needs a bronze/steam economy and then oil. **Defer MI.**
- **Strategic flag:** 98k particle-collision stars at 15,000 ticks each is not feasible for any turtle line. Nether
  stars will need another source (HNN wither model or a wither farm) before that branch. That is a later route
  decision, not M6.

**Room v1 (proposal), in build order:**

| Slot | Machine | Why now | BOM (raw) | Power |
|---|---|---|---|---|
| 641 y21 + y23 | **Mekanism basic smelting factory x2** (energized smelter + basic installer) | T4: the room's own smelting, 3 parallel each | per factory: 4 + 4 infused alloy, 4 + 2 basic circuits, 4 steel, 6 glass, 1 osmium (casing), 2 iron, 1 planks: **colony-made except osmium** (7 per factory: casing + 6 circuits) | 3 x 20 FE/t each; one diamond generator between them |
| 643 y21 | **Oritech pulverizer** | first Oritech machine, GUI-free [V]; route-A grinder nodes (energite etc.) | 5 iron, 1 nickel, 2 motors (8 nickel, 11 steel), 1 copper block | 64 FE/t |
| 643 y23 (+core y24) | **Oritech centrifuge** (hand recipe) | assembles with the automata core [V]; fluxite branch | 3 glass bottles, 2 copper, 2 motors, 1 iron block + core (planks, crafting table) | 128 FE/t (64 from a diamond generator: half duty, fine at this volume) |
| 645 | spare: **Oritech foundry** in v2 (3 cores; electrum needs silver) | — | — | 256 FE/t |

- **Stopgaps (ME, ledgered):**
  - nickel (about 17 for the motors; ATO nickel ore isn't mined in the zone yet)
  - diamonds (2 generators: 16, plus 2 for the automata core)
  - gold
  - osmium
  - **1 potion of long regeneration** (or one finished weak automata core)
- Pulverizer and centrifuge produce nothing useful until nickel, platinum clumps or energite inputs flow. They are in
  v1 because they are cheap and probed. The smelting factories pay off at once.

## 7. Code plan (after approval)

| Step | Content | Test |
|---|---|---|
| M6a | T1 game-time waits; T2 furnace kits + T3 tier installers as machine stage 3 (`mek.lua` factory API, kit `placeDown` from E [T]); factory loading probe | sim: mock factory + kits, exhaustive crash sweep of stage 3; dev: `m5.py` steel timing before/after |
| M6b | Room worker: role, births `roles`, `born` config, pickup at K, `room` travel destination, gate, blueprint builder (facing rule, Mekanism config, automata assembly, tool swaps) | sim: mock Oritech multiblock + automata + facing on every placed block; crash sweep over the build |
| M6c | Room v1 blueprint + operator loop (iron line off the fabricator, stock split by route) | sim; dev: `scenarios/m6.py` from M5's end state: the room built, the iron line running in parallel, steel rate measured |
| M6d | Live rollout (user steps) | in game |

## Decisions (user, 2026-11-23)

1. **Throughput order:** in place first (M6a: T1 game-time waits, T2 diamond furnace kits, T3 basic factories as
   machine stage 3), then the room worker (M6b/c).
2. **Room location:** the hub's east wall, x640..647 y19..24 z442..443 (machine wall z442, walkway z443, pickup K
   (640,21,443) east of the colony bridge). The user keeps these cells clear on live.
3. **Room v1:** 2 Mekanism basic smelting factories + Oritech pulverizer + centrifuge. Foundry in v2, MI deferred.
4. **Stopgaps from the user's ME (ledgered):** nickel, diamonds, gold, osmium, and one potion of long regeneration
   for the weak automata core.

## As built: M6a (0.6.0-m6a, 2026-11-23)

- **T1 game-time waits** (`craft.waitFor`/`craft.waiting`, `os.clock`; due at once after a reboot). Deadlines stay utc.
- **Machine stage 3** (`mek.upgradeStep`):
  - tier installers on the infuser and the chamber (forward `place` from the shaft)
  - the three Iron Furnaces kits on F (`placeDown` from E)
  - each upgrade is inspect-first and idempotent (`mek.reached`)
- The coordinator orders stage 3 after stage 2. `machines.upgrades = false` skips it. **Standing orders start after
  stage 2.**
- **Factory rounds:**
  - process count from the peripheral type; `setAutoSort(true)`
  - `getInput(i)` from 0
  - `getChemical`/`dumpChemical`/`getChemicalCapacity`
  - wait = ceil(items / processes) ops
- **Furnace route:** accepts every Iron Furnaces tier (cook time per block).
  - **Fuel now goes in through the SIDE, from C.** Found on the dev server: an Iron Furnaces furnace's bottom face is
    output only (side config `2,1,4,4,4,4`), so after the upgrade the old `dropUp` fuel from B was refused and
    smelting stopped. The sim's furnace now models that.
- **Recipe book:** the kits, the basic tier installer and the gold block (`make_recipe_book.py` also reads the Iron
  Furnaces jar). The installer's "basic alloy" is redstone.
- **Sim** (`sim/mockcc.lua`): kits and installers applied by `place`, factories (3 processes, auto-sort, shared
  chemical tank), Iron Furnaces cook times and bottom face. **Tests:** `tests/test_m6.lua` (4); `test_m5` covers
  stage 3 ordering. **Exhaustive crash sweep (column, stage 3, steel through the factories): 3,413 fab ops,
  6,826 crash scenarios, 0 wrong** (`EXHAUSTIVE=1 SHARD=i/14`).
- **Dev server (`python3 -u devserver/scenarios/m6a.py run --rate 100 --measure`): acceptance met.**

  | | M6a | M5 |
  |---|---|---|
  | stage 1 | 70 s | 159 s |
  | stage 2 | 164 s | 453 s |
  | stage 3 | 313–323 s | — |
  | every standing order | 353 s | 1021 s |

  - The diamond furnace smelted 16 iron in 79 s.
  - **8 steel from iron ingots after the upgrades: 142 game s (enrich 47, steel dust 48, smelt 47), against 281 s at
    M5.** From raw iron, about 3.3 min instead of 6.5.

### Rollout on live (M6a, user steps; after M3d/M3e/M4/M5 are live)
1. Coordinator: `install` (0.6.0-m6a), then reboot. `machines = {}` is unchanged; stage 3 runs by default.
2. Your ME (stopgap, ledgered), on top of M5's materials: about 32 gold ingots, 6 diamonds, 8 planks, 4 osmium, 16 redstone
   and 4 sand.
3. Nothing new to keep clear: everything is upgraded in place. C (639,21,442) is the route cell it already uses.
4. Expect `machines: stage 3/3 built`. The fabricator log shows "machine upgrade: the furnace is now
   ironfurnaces:diamond_furnace".

### Next: M6b/M6c (room worker + room v1), per sections 4–6 and the decisions above.
