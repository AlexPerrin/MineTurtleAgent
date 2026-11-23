# M4 design: the colony builds its own AE2 storage + autocraft

Status: **approved 2026-11-23 (decisions at the end of the file).** Builds on M3 (`docs/M3_DESIGN.md`).

Labels: **[V]** verified in a jar, config or KubeJS file on the dev server's copy of the pack (identical to live);
**[I]** inferred; **[T]** to test on the dev server before relying on it.

## Acceptance (Phase 0)

> AE2 system built by the colony; a request for N of an item is fulfilled.

Concretely:
1. The colony places, powers and stocks its own AE2 network (own drive and cells), with no human block placement.
2. Miners deposit into it directly. This closes open issue #1, where the deposit chest is full after about 26 boxes.
3. `request(item, n)` on the coordinator is fulfilled from the colony's network. It may craft, through the turtle
   3x3 grid, the furnace, and the inscriber or charger.
4. It is tested in the simulator and then on the dev server, as with M3.

## Route A check (Phase 0 §9 precondition)

Static check on the pack files [V]. JEI in game is still the final word: nothing removes or gates these.
- Oritech `particle/nether_star.json`: particle collision of an overcharged crystal and a netherite ingot gives a nether star.
- Mekanism antimatter comes from the SPS (polonium). The pack makes polonium cheaper (5 mB waste → 1 mB).
  `nucleosynthesizing/dragon_egg` is intact.
- HNN: the ender_dragon model is overridden by the pack (drops dragon_egg and dragon_heart). The wither model is intact (drops a nether star).
- The Star recipe lives in `kubejs/server_scripts/modpack/runic_multis/recipes/star_altar.js` and matches the tree.

## Findings that shape M4

| Fact | Consequence |
|---|---|
| No controller is needed. An ad-hoc network takes up to 8 channel devices [V, AE2 guide + `ae2-common.toml`] | Skip the controller (sky stone + fluix). AE2 blocks next to each other connect, so no cables are needed for a compact block [I/T] |
| **No GUI-free way to encode patterns.** AP `me_bridge` can only read patterns (`getPatterns`). No mod in the pack writes them [V] | ME-side autocraft (`craftItem`) needs a human to encode patterns once. Without that, the colony keeps crafting itself (turtle 3x3 + machines) and uses AE2 as storage |
| Processors need the inscriber, the 4 presses and silicon. Presses come from meteorites (`spawnPressesInMeteorites=true`) **or Mystical Agriculture** (8 certus essence + material, crafting table) [V] | Not a hard wall, but a long detour if made from scratch |
| **No certus ore.** Certus comes only from meteorites (budding certus), the MA crop (whose seed needs certus blocks: circular), bees or villagers [V] | The first certus is the real blocker for a scratch build |
| Fluix: a charged certus, redstone and nether quartz dropped into water give 2 fluix (`ae2:transform`) [V] | Turtles can do this: charger, then drop into water, then suck back [T] |
| The charger and inscriber take FE directly. Their inputs and outputs are sided inventories [V]. Inscriber side modes are set in the GUI; the defaults are unknown [T] | One cheap generator (Actually Additions coal generator, `CIC/CAC/CIC`) powers the bootstrap machines |
| The AE2 vibration chamber burns furnace fuel and gives 40 AE/t (needs an energy acceptor and 1 fluix) [V] | Network power without a separate FE mod once fluix exists |
| The AP `me_bridge` needs 4 ME interfaces + 4 fluix blocks (16 fluix) + a peripheral casing [V] | The colony network needs its own bridge, which takes most of the fluix |

**Bill of materials** (drive, 1k cell, 1 interface, vibration chamber, energy acceptor, ME bridge; no CPU,
provider or assembler unless patterns are used): about 13 processors (9 logic, 2 calculation, 2 engineering), about 55 certus,
about 25 fluix, about 60 iron, about 10 copper, about 9 gold, 3 diamond, about 45 redstone, 13 nether quartz, plus the 4 presses.

## Proposed design

```
 hub (existing)                         new: AE block under or next to the service cell
 deposit cell (648,19,442) ── drops into ──► ME interface ┐
                                          ME drive (cells) ├─ adjacent blocks, ad-hoc grid, no controller
                         vibration chamber + energy acceptor┤
 fabricator ◄── exportItem/importItem ──── ME bridge #2 ────┘
 machines:  inscriber, charger (FE from a coal generator), furnace, water cell (fluix)
```

1. **Deposit into the ME interface.** An unconfigured interface pushes inserted items into network storage [I/T].
   The deposit chest above the service cell is replaced by the interface, so no import bus (a part) and no cable are needed.
2. **Builder skill (new): `place_blueprint`.** The fabricator, or any turtle with a free slot, places a short list of
   `{pos, item, facing}` inside an approved build box (the same region gate as for digging). The AE block is about 6 blocks.
3. **Machine skills (new).** `inscribe(top, mid, bottom)`, `charge(item)` and `transform_in_water(items)`. They work through
   the sided inventories, in the same pattern as `colony/lib/furnace.lua`. The recipe book gains the `ae2:inscriber`,
   `ae2:charger` and `ae2:transform` types, generated from the AE2 jar.
4. **`craft()` backends, in order:** colony ME stock, then ME `craftItem` (only if a pattern exists), then the turtle 3x3,
   then machine steps, then the user's ME (if still allowed). The planner is the existing one, plus machine nodes.
5. **Coordinator `request(item, n)`** becomes a job. The result goes into the colony ME, and status shows the progress.

### Milestones inside M4

| Step | Content | Test |
|---|---|---|
| M4a | Dev-server probes (**passed 2026-11-23**, see below) | `devserver/scenarios/m4_probe.py` |
| M4b | Recipe book: inscriber, charger and transform types. Machine skills in the sim | sim tests |
| M4c | `place_blueprint` + AE block build from stock | dev server: an empty hub ends with a working grid |
| M4d | Deposit switches to the colony grid; `request(item, n)` end to end | dev server: request 4 ME drives from raw stock |
| M4e | Live rollout (user steps) | in game |

### M4a probe results (dev server, 2026-11-23, `devserver/scenarios/m4_probe.py`)

All of these were checked with real turtles at tick rate 20. Each fact below is now **[V]**.

| Probe | Result |
|---|---|
| Ad-hoc grid: vibration chamber, drive (1k), interface, me_bridge in a row, **no controller and no cables** | **Offline without a buffer.** Capacity is 100 AE and the bridge `isOnline` reads false. **With an `ae2:energy_cell` touching the grid it is online within 8 s**, and the chamber charges it at about 250 AE/s over a 13.6 AE/t load (about 1 coal per 10 s) |
| Turtle `dropDown` into an unconfigured **interface** | On an online grid the items go **straight to the drive** (the bridge lists them); the interface stays empty. Offline they sit in the interface's 9 slots |
| Turtle **builds the grid itself**: `placeDown` energy source, drive, interface, me_bridge; `dropDown` the 1k cell into the drive | Works. Online 3 s after placing; the deposit reached the drive |
| Actually Additions coal generator, coal by `drop` | Pushes FE into an inscriber **beside it** and a charger **on top of it**, with no cables |
| Inscriber faces (default settings, no GUI) | **Top face is the top slot (press or print), side face is the middle slot, bottom face is the bottom slot.** It refuses an invalid item (redstone into the bottom). The output (slot 4) is pulled by `suckUp` from below. The press is not used up. 1 printed silicon took about 10 s; a **logic processor came from top printed logic, side redstone and bottom printed silicon** |
| Charger | Holds 1 item. A turtle `dropDown`s a certus crystal and `suckDown`s the charged one (charged in under 40 s) |
| Fluix in water | Charged certus, redstone and nether quartz dropped into a water source in front of a turtle; `suck` 8 s later gave **2 fluix** |

**Consequence for the grid BOM:** add 1 energy cell (4 certus, 4 fluix dust, 1 quartz glass; fluix dust is the inscriber
with no press). The grid block is energy cell, vibration chamber, drive, interface and me_bridge. It is
placed by a turtle and needs no controller and no cables.

### Proposed layout (awaiting approval): the grid column at x639 z443, behind the fabricator

The fabricator never turns: it moves only forward, back, up and down, and uses front, up and down. That is
how its furnace route stays crash-safe. So every block it places, and every machine it uses, is in its own
column x=639. **The grid is one vertical column at (639, y, 443), right behind the fabricator.** The service cell
moves there too, so miners deposit straight into the colony grid.

Side view at x=639 (z runs left to right, north is left):
```
 y\z   440        441          442 (fabricator column)    443 (new grid column)
 25                            . (route)                 . feed cell: fabricator dropDowns coal
 24                            . (route)                 VIBRATION CHAMBER
 23                            . (route)                 ENERGY CELL
 22                E (air)     . (route)                 DRIVE (1k cells)
 21                FURNACE     . <- station R            COLONY ME BRIDGE (exports "@north" into the fabricator at R)
 20   birth X      B (air)     . (route)                 INTERFACE (deposit: miners dropUp from S')
 19   chest        BUFFER      FABRICATOR (home H)       S' = new service cell (miners; leg to lane (639,19,444))
 18                            user's ME bridge          FUEL CHEST
```
- Grid chain: interface, bridge, drive, energy cell and chamber touch in a column. It needs no controller and no cables (M4a).
  **Nothing touches the user's grid**: the fuel chest at (639,18,443) touches the user's bridge (639,18,442), but a
  chest is not a grid node. The bridge at (639,21,443) is diagonal to everything of the user's.
- **Build, no turns:** H, up, back, down to S'. Then `placeDown` the fuel chest and drop coal into it. Then up, up,
  `placeDown` the interface; up, `placeDown` the bridge; up, `placeDown` the drive and `dropDown` the cells; up,
  `placeDown` the energy cell; up, `placeDown` the chamber and `dropDown` coal. Then forward, and down 6 to H. The only
  shared cell touched is S', and the fabricator holds the coordinator's travel lease while it is there.
- **Chamber feeding:** a round from H: up 6, back, `dropDown` coal (taken from the colony grid at R), forward,
  down 6. The burn rate at steady load still has to be measured in M4c. If it is too high, the fallback is an AA coal
  generator and an energy acceptor.
- **Fabricator and colony grid:** at station R (639,21,442), the bridge behind it moves items both ways
  (`exportItem` and `importItem` "@north" into or out of the turtle, **[V]** M4a probe G). So the crafter gets a second
  ME source: colony stock first, then the user's ME (stopgap). Finished requests are delivered into the colony grid.
- **Switch-over:** the old service (648,19,442) stays until the grid reports online. Then the coordinator moves
  `zone.service` to S' (639,19,443) on its own.
- Cells used that must be free on live: (639,18..25,443) and (639,23..25,442). On the dev map they are air in the hub room.

## Human steps (to list and later eliminate)

- The **first certus and presses** (unless the user's ME supplies them, or a turtle finds a meteorite). See question 1.
- **Pattern encoding** (only if ME-side autocraft is wanted). See question 2.
- Live rollout: run `install`, approve the build box.

## Decisions (user, 2026-11-23)

1. **Bootstrap materials: withdraw from the user's ME as a stopgap** (certus, fluix, processors, presses).
   The **final goal is end to end from a single turtle startup**, so a meteorite hunt (presses + budding certus)
   comes back later. Keep the ME withdrawals behind the `craft()` backends so they can be swapped out.
2. **Patterns: none. Turtles craft** (3x3 + machine skills). AE2 is storage.
3. **The colony's own grid**, separate from the user's grid, with its own ME bridge.
4. Build box: to be proposed after the M4a probes.
