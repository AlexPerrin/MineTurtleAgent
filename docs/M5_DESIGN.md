# M5 design: power + the first machine chain

Status: **approved 2026-11-23 (decisions at the end of the file).**
Builds on M4 (`docs/M4_DESIGN.md`). Labels: **[V]** verified in a jar/config or on the dev server; **[I]** inferred;
**[T]** to test.

## Acceptance (Phase 0)

> measured FE/t and a machine line producing steadily.

Concretely:
1. The fabricator builds a generator and the first machines itself, from colony stock first.
2. FE/t is measured in game. The dev-server probe numbers are below; the scenario measures them again.
3. A standing order keeps the machine line producing into the colony grid with no human step.
4. It is tested in the simulator (including crash sweeps), then on the dev server, then rolled out live.

## 1. Which chain first (route A)

Route A's closure (`data/atm_star_closure.json`, 916 nodes) has 204 nodes with **only** machine recipes. Ranked by how
many of the Star's 13 inputs need them [V, closure]:

| Machine family | Why it matters |
|---|---|
| Modern Industrialization (about 100 nodes) | packer, blast furnace, mixer, assembler... The Star Altar is an MI multiblock (2048 EU/t) |
| Mekanism | enriching (8 branches), purifying (7), alloys/circuits everywhere, later SPS antimatter |
| Oritech | particle-collision nether stars (the 98k-star bulk), foundry, atomic forge |
| HNN, AE2 extras, Ars, Powah | later |

**Every one of them needs steel or Mekanism circuits/alloys early.** Oritech's own grid steel is removed by KubeJS
(`kubejs/server_scripts/mods/Oritech/recipes.js` 94-95) [V], and its motor, plating and generators need `c:ingots/steel`.
The circuits and infused/reinforced/atomic alloys come only from the Mekanism **metallurgic infuser** [V].

**Proposal: the Mekanism basic chain.** A metallurgic infuser makes steel, circuits and alloys. Its outputs then build
the **enrichment chamber**, the second Mekanism machine and route A's enriching node. No bootstrap loop: the infuser is
3x3-craftable from mined materials [V]. Runner-up: Oritech's pulverizer, centrifuge and foundry, which need steel first.

### Found on the way: ore doubling and steel without any machine [V, dev server]

All The Ores' **ore hammer** recipes are live (no KubeJS removal):
- raw ore (or ore block) + hammer gives **2 dust**, which smelts to 2 ingots. That is better than the enrichment chamber (3 raw to 4 dust).
- iron dust + 4 coal + hammer gives 1 steel dust.
- A turtle tested this: `turtle.craft` keeps the hammer, damaged, in its slot. A copper ore hammer (2 copper blocks + 3 sticks)
  lasts **64 crafts**.

**This is the cheapest metal-throughput win available: it doubles every ore the miners bring, with no power and no
build.** It needs a "tool" ingredient in the recipe planner (not consumed, has durability). Proposed as part of M5 (decision 2).

### Bill of materials

| Item | Recipe [V] | Raw cost |
|---|---|---|
| Galore **diamond generator** (64 FE/t) | `III/IGI/IRI`: I = 8 of the tier's material, G = previous tier, R = redstone block. Tiers: copper (G = furnace), then iron, gold, diamond | 8 copper, 8 iron, 8 gold, 8 diamond, 4 redstone blocks (36 redstone), 8 cobblestone |
| **Metallurgic infuser** | `I#I/ROR/I#I`: 4 iron, 2 furnace, 2 redstone, 1 osmium | 4 iron, 16 cobblestone, 2 redstone, 1 osmium |
| Steel casing | 4 steel, 4 glass, 1 osmium | 4 iron + 8 coal (infuser), 4 sand, 1 osmium |
| 2 basic control circuits | infuser: osmium + 20 redstone infusion each | 2 osmium, 4 redstone |
| **Enrichment chamber** | `ACA/IXI/ACA`: 4 redstone, 2 circuits, 2 iron, 1 casing | 2 iron, 4 redstone + the above |
| **Total** | | **18 iron, 8 copper, 8 gold, 8 diamond, 46 redstone, 4 osmium, 24 cobblestone, 4 sand, about 8 coal** + furnace fuel |

Osmium, diamonds and sand are unlikely from the y27..44 zone. They come from the user's ME, the same stopgap as M4, and are
logged on the ledger. Order: generator + infuser first; the infuser then makes the steel and circuits for the chamber.

## 2. Power (measured on the dev server, `devserver/scenarios/m5_probe.py`)

Each generator was fed 3 coal by a turtle. A computer read its buffer (`energy_storage`); nothing drew from it.

| Generator | FE/t [V] | FE per coal [V] | Fed by | Recipe |
|---|---|---|---|---|
| Actually Additions coal generator (M4) | **20.0** | 32,000 | `drop` (side) | AA iron casing |
| Galore copper | 8.0 | 15,360 | `dropDown` (top) | 3x3 |
| Galore iron | 16.1 | ~16,000 | `drop` (side) | 3x3 |
| Galore gold | 32.2 | ~41,000 | top | 3x3 |
| **Galore diamond** | **64.3** | **61,440** | top | 3x3 |
| Galore obsidian | 128.3 | 122,880 | top | 3x3 + 8 obsidian |
| Powah starter solar | 40 (config) | passive, day only | — | 3x3; its peripheral (`solar_panel`) has no energy methods, not measured |

- **Galore generators push FE into every adjacent block**: no GUI, no cables, no redstone. They accept coal from the
  top and from the sides [V].
- **They only light the next coal when the buffer has room for all of it.** No fuel is wasted. An idle generator stops
  and keeps its coal [V].
- One coal lasts `burnTime × consumptionRate` ticks, i.e. 960 ticks for the diamond and obsidian tiers [V, measured].
- **Need:** the infuser and the chamber draw 20 FE/t each while working (Mekanism 50 J/t, 2.5 J per FE) [V]. That is
  40 FE/t when both run. **One diamond generator (64 FE/t) covers both with margin**, at most about 1 coal per minute
  under full load. A steel ingot costs 8,000 FE (two operations): about 0.13 coal of power plus 2 coal of carbon.
- **Scaling later:** the obsidian tier (one more craft: 8 obsidian) doubles it to 128 FE/t per block. A coal generator is enough
  until Oritech and MI. Passive options beyond that (Powah solar arrays, Create alternators, Extreme Reactors) are an M6+
  question.

## 3. Machines without a GUI (dev-server probes) [V]

Every fact here comes from a real turtle on the dev server.
- **Mekanism machines expose a CC peripheral** (`metallurgicInfuser`, `enrichmentChamber`) with `getMode`/`setMode`,
  `setEjecting`, `getInput`, `getOutput`, `getRecipeProgress`, `getEnergy`, `getInfuseType` and more. **Side config is
  done by CC**, so no GUI is needed.
- **Default ITEM sides:** FRONT, LEFT and TOP are INPUT; RIGHT is OUTPUT; BACK is ENERGY (the energy-item slot); BOTTOM is
  INPUT (chamber) or EXTRA, the infusion slot (infuser). Redstone is DISABLED (it always runs). Auto-eject is off. FE is accepted on all sides.
- **Facing:** `placeDown` by a north-facing turtle gives a SOUTH-facing machine. `place` (forward) by an east-facing turtle
  gives EAST. The machine faces the way the turtle faces, so a forward-placed machine shows its **BACK** to the turtle.
- **One face does everything:**
  - The default face refuses coal.
  - `setMode("ITEM", "TOP", "EXTRA")`, then drop 4 coal: carbon reads 40.
  - `setMode("ITEM", "TOP", "INPUT_OUTPUT")`, then drop 2 iron. `suckDown` from the same face takes the enriched iron.
    Drop it back in, and `suckDown` again gives **2 `alltheores:steel_dust`** (unified id). The two rounds took 42 s
    (200 ticks per operation).
  - `alltheores:steel_dust` smelts to `alltheores:steel_ingot` [V, recipe].
- **Auto-eject:** `setEjecting("ITEM", true)` pushed the chamber's 8 iron dust into a chest on its RIGHT face [V].
- The Galore generator pushed into the infuser and chamber beside or under it; both stayed at their 20,000 J cap.

## 4. Layout: the machine column at x639 z441, above the furnace (approved 2026-11-23)

The fabricator never turns, and its plane still has room. The machines go in the z441 column **above** the furnace's
load cell E. The fabricator works each one with its **front** from the shaft (z442), which is extended up to y25.

Side view at x=639 (north is left):
```
 y\z   440            441 (machine column)               442 (fabricator shaft)        443 (grid column)
 26                   (spare)                            .                             .
 25                   ENRICHMENT CHAMBER (faces N)       . stand: front = its BACK      .
 24                   GALORE DIAMOND GENERATOR           . stand: drop coal             . (stand, generator placement)
 23                   METALLURGIC INFUSER (faces N)      . stand: front = its BACK      CRYSTAL RESONANCE GEN
 22                   E (air, furnace load)              . route                        ME CHEST
 21                   FURNACE                            . R (colony bridge behind)     COLONY ME BRIDGE
 20   birth X         B (air)                            . route                        INTERFACE
 19   chest           BUFFER                             FABRICATOR (home H)            S' service cell
```
- **The generator touches both machines** (above and below), so no cables. It touches nothing on either AE2 grid.
- **Building, no turns, idempotent:** from the shaft at y23, y24 and y25, `inspect` the front, then `place`. A placed
  Mekanism machine faces north, and the fabricator touches its BACK. It then calls `setMode("ITEM", "BACK", ...)` per
  operation, as the probe did with TOP. The infuser goes in first, the chamber when its parts exist (casing and circuits from the infuser).
- **Running a machine (`colony/lib/mek.lua`, new):**
  - stand in front; set BACK to EXTRA and drop the infusion items; set BACK to INPUT_OUTPUT and drop the input
  - wait on `getRecipeProgress`/`getOutput`, then `suck`
  - **Crash safety:** the machine's own state (`getInput`, `getOutput`, `getInfuseType`) is read after a reboot, the same
    "measure, don't remember" rule as the furnace route.
- **Generator feeding:** at y24, `drop` coal from colony stock when its inventory is low (the peripheral lists it). Coal
  comes from the colony grid (miners bring it). This is the first stopgap-free fuel.
- **Cells that must be free on live:** (639,23..26,441), (639,25..26,442). They are inside the hub room's air (the hub
  ceiling is at y26). The furnace route (B, E) is unchanged.
- **Capacity:** one generator feeds two machines, plus the spare at y26 (it would need its own generator or a cable).
  **That is the plane's limit.** Oritech, MI and more Mekanism need a real machine room, hence a builder.

### Builder approach (proposed for M6, not M5)

The x-plane fits M5. After that, the enabler is a **builder role**: a newborn with a blueprint task (`{pos, item,
facing}` list), using the miner's nav, facing recovery and the travel lease, plus a fabricator-like "worker" that may turn.
The room would be a mined-out box in the zone (finished boxes are already air and lease-guarded). M5 doesn't need it,
and building it now would delay the first machine line.

## 5. The steady line (standing orders)

The coordinator gets `stock = { [item] = target, ... }`. When the fabricator is idle and the colony grid has fewer
than `target`, the coordinator orders a `request` job for the difference (one at a time, backoff on failure). Proposed defaults:
- `alltheores:steel_ingot` = 64
- `mekanism:basic_control_circuit` = 16
- `mekanism:alloy_infused` = 16
- metal ingots from raw ores via the hammer (iron, copper, gold, osmium) = 128 each

Status shows each order's progress and the generator's FE.

## 6. Code plan (after approval)

| Step | Content | Test |
|---|---|---|
| M5a | Probes (**done**, above) | `devserver/scenarios/m5_probe.py` |
| M5b (**done**) | Recipe book: `mek_infusing` / `mek_enriching` nodes (from the Mekanism jar: steel, enriched iron, circuits, alloys, ore to dust), the ATO hammer recipes with **tool** ingredients (durability, crafting the next hammer when one breaks), and `alltheores` dust smelting | sim: planner tests |
| M5c (**done**) | `mek.lua` machine skill (front face, mode switching, measured state), `build_machines` job in `column.lua` (infuser + generator, then the chamber once its parts are crafted), generator feeding | sim: mock Mekanism peripheral + Galore generator; crash sweep over build + process |
| M5d (**done, passed on the dev server**) | Coordinator `stock` standing orders; status FE line | sim; dev-server `scenarios/m5.py` (build, then steel and hammer ingots from mined stock, FE/t logged) |
| M5e | Live rollout (user steps) | in game |

## As built (0.5.0-m5, 2026-11-23)

- **Recipe book** (`tools/make_recipe_book.py`, now also reads the Mekanism, All The Ores and Galore jars):
  - **Several routes per item**, tried in order, each on a planning snapshot that is rolled back if the route fails.
    For example, iron ingot is hammer dust first, then raw iron.
  - **Recipe-loop detection.** The copper hammer needs copper blocks, which need copper ingots. Copper dust would need
    the hammer, which is a loop, so the planner falls back to smelting raw copper.
  - **Tool cells.** `tools = {[cell] = uses}`: one item per cell, never multiplied by the craft count. The tool
    survives the step for later steps. The plan provides one tool, plus one per full `uses` crafts.
  - **`mek` routes** (infuser and chamber), with infusion items read from the chemical-conversion recipes.
  - **Unification.** AlmostUnified's unified tags (`c:ingots/`, `c:dusts/`, ...) are reduced to the item that exists
    in game (minecraft first, then alltheores). Mekanism outputs map to the unified ids, e.g. `alltheores:steel_dust`.
  - **Errors.** When every route fails, the error lists each route's reason.
- **`colony/lib/mek.lua`:**
  - the blueprint by stage
  - `buildStep`: placed forward from the shaft; idempotent; a foreign block fails for good
  - `step`/`round`: feed the generator if it holds fewer than 2 fuel items; collect output; read input, output and
    infusion; drop the infusion missing for what is in the machine plus what is loaded now; load inputs no further than
    the infusion covers
  - measured counts only (base, next round, idle count)
  - a generator fuel allowance planned per step (1 coal per 12 operations, +1)
- **`craft.lua`:**
  - `build_machines` (stage 1 or 2)
  - `request` with `topup`: plans `target - colony stock`. **A top-up never takes its own item from the user's ME**:
    only its ingredients may come from there (the stopgap)
  - `mek` steps
- **Coordinator:**
  - `machines = {}` orders stage 1, then stage 2, after the grid (backoff, max failures).
  - `stock = { items, every_s, backoff_s }` starts once all machine stages are built. One top-up at a time, round
    robin, only while no other job is queued.
  - Status lines `machines:` and `stock:`. Finished stock jobs are pruned (the last 10 are kept).
- **Fabricator:** knows the `build_machines` kind and remembers `s.machines` per built stage.
- **Simulator** (`sim/mockcc.lua`): Mekanism machines (side modes relative to facing, EXTRA infusion, CC peripheral
  with crash points, 10 s per operation powered by an adjacent generator), the Galore generator, tool cells in
  `turtle.craft`, unstackable items.
- **Tests** (`tests/test_m5.lua`, 12):
  - machine column + steel (lossy network)
  - foreign block
  - no machine route before the machine exists
  - hammer doubling
  - hammer crafted from raw copper (loop fallback)
  - top-up
  - generator chain
  - config
  - machine stages
  - stock loop
  - **Exhaustive crash sweeps: machine column + steel, 2,294 ops and 4,588 scenarios; hammer doubling, 689 ops and
    1,378 scenarios. 0 wrong.**
- **Dev server (`devserver/scenarios/m5.py --rate 100`): acceptance met.** The user's ME held only plain materials
  (no iron ingots).
  - Grid built at 10 s.
  - **Stage 1 (infuser + diamond generator, the generator's whole tier chain crafted) at 160 s.** Iron for the chain
    came through the colony-crafted copper hammer from raw iron.
  - **Stage 2 (enrichment chamber from the infuser's own steel casing and circuits) at 454 s.**
  - Standing orders delivered **8 steel, 4 infused alloy, 4 basic circuits and 16 iron**. The next round of top-ups
    correctly made nothing, as the grid was at its targets.
  - Generator, measured by a reader computer: **3 coal burned for about 100k FE drawn** over about 34 machine
    operations. It idles at 84,000/100,000 FE with its coal kept.
- **Finding: the line is bound by the fabricator, not by power.**
  - The average draw over the run was about 1 FE/t.
  - 8 steel from raw iron took about 25 game minutes, mostly in the single furnace (10 s per item, 3 smelts per steel
    including iron and steel dust) and in the fabricator's sequential round trips.
  - The next speed-ups are parallel smelting (Mekanism energized smelter, more furnaces) and a second worker
    turtle (the M6 builder role).

## Rollout on live (user steps)

1. Coordinator: `install` (0.5.0-m5). Add to its config, as in `deploy/coordinator.cfg`:
   `machines = {}` and
   `stock = { every_s = 300, backoff_s = 600, items = { ["alltheores:steel_ingot"] = 64, ["mekanism:basic_control_circuit"] = 16, ["mekanism:alloy_infused"] = 16, ["minecraft:iron_ingot"] = 128 } }`.
   Reboot.
2. Fabricator: add `machines = {}` inside `fabricator = { ... }` (see `deploy/fabricator.cfg`). Reboot (it self-updates
   first).
3. Your ME (stopgap, logged on the ledger): about 32 copper ingots, 8 gold ingots, 8 diamonds, 64 redstone, 32
   cobblestone, 8 osmium ingots, 8 sand, 3 sticks and coal. Raw iron is used if there are no iron ingots. **If your
   ME has iron ingots, the parts use them** (only standing orders make their own item).
4. Keep (639,23..26,441) and (639,25..26,442) clear. They are air in the hub room today.
5. Expect, in status.txt: `machines: stage 1/2 built`, then `2/2`, then the `stock:` lines with "last got".
   The fabricator log shows "machine build: ... in place" and "generator: N FE".
6. M3d, M3e and M4 must be live first (this needs `grid: built`).

## Human steps

- The user's ME supplies (stopgap, ledger): diamonds, osmium, sand, gold and copper if the colony has none.
  Replacements: diamonds and gold need deeper mining (the zone is y27..44); osmium ore is overworld.
  Sand needs a surface trip.
- Live: keep the M5 cells clear (listed above).
- No new human block placement.

## Decisions (user, 2026-11-23)

1. **Chain:** the metallurgic infuser first, then the enrichment chamber, built from the infuser's own steel and circuits.
2. **Hammer ore doubling in M5:** the planner gets tool ingredients (durability).
3. **Generator:** Galore diamond (64 FE/t). Diamonds come from the user's ME as a stopgap.
4. **Layout approved:** the machine column (639,23..25,441), with the shaft extended to y25. Keep (639,23..26,441) and (639,25..26,442) clear.
5. **Builder role:** deferred to M6.
