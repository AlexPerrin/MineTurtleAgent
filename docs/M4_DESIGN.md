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
| M4c | Grid column build + service switch + request delivery (**passed on the dev server 2026-11-23**) | `tests/test_m4.lua`, `devserver/scenarios/m4c.py` |
| M4d | Colony stock as a `craft()` source (fetch at R, before the user's ME), so requests are made from mined materials (**passed on the dev server 2026-11-23**) | `tests/test_m4.lua`, `m4c.py` phase 2 |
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

### Layout (approved by the user 2026-11-23): the grid column at x639 z443, behind the fabricator

The fabricator never turns: it moves only forward, back, up and down, and uses front, up and down. That is
how its furnace route stays crash-safe. So every block it places is in its own column x=639. **The grid is one
vertical column at (639, y, 443), right behind the fabricator.** The service cell moves there too, so miners
deposit straight into the colony grid.

Side view at x=639 (z runs left to right, north is left):
```
 y\z   440        441          442 (fabricator column)    443 (grid column)
 24                            . (route)                 . (stand to place the generator)
 23                            . (route)                 CRYSTAL RESONANCE GENERATOR (placed facing up: back = down -> ME chest)
 22                E (air)     . (route)                 ME CHEST (one cell; was a drive, see below)
 21                FURNACE     . <- station R            COLONY ME BRIDGE (moves items with the fabricator at R, "@north")
 20   birth X      B (air)     . (route)                 INTERFACE (deposit: miners dropUp from S')
 19   chest        BUFFER      FABRICATOR (home H)       S' = new service cell (miners; leg to lane (639,19,444))
 18                            user's ME bridge          FUEL CHEST
```
- **Power, changed after the probes:** the vibration chamber burns about 2 coal per game minute at the grid's
  13.6 AE/t (10 of those are the ME bridge, AP config), which is far too much. It is replaced by an
  **`ae2:crystal_resonance_generator`**: **20 AE/t with no fuel**, one per network, and a crafting-table recipe
  (4 copper, 1 fluix block, 3 iron, 1 charged certus). It connects on its back only. A turtle `placeDown` gives
  facing=up, so it connects to the drive below. **[V]** The grid was online with no energy cell. **There are no feeding rounds.**
- **ME chest, not a drive [V]:** a turtle-placed drive always faces up (placed down or forward), and a drive does
  not connect on its front (`DriveBlockEntity.getGridConnectableSides` = all but FRONT). So the generator on top of it
  was never on the grid: the first dev-server run had an offline grid with the deposits stuck in the interface. The
  ME chest (`ae2:chest`, one cell) connects on every side. Its cell slot is not listed by the inventory peripheral,
  so the build measures the cell on board.
- Grid chain: interface, bridge, ME chest and generator touch in one column. **Nothing touches the user's grid**: the fuel chest
  at (639,18,443) touches the user's bridge (639,18,442), but a chest is not a grid node.
- **Build, no turns, idempotent:** from H go back to S'. `placeDown` the fuel chest and drop coal into it.
  Then up, up and `placeDown` the interface; up and `placeDown` the bridge; up, `placeDown` the drive and `dropDown`
  the cell into the ME chest; up and `placeDown` the generator. Then go home. Each place first inspects the target cell (already
  there means skip), so a crash just repeats the build step. The fabricator's position comes from **GPS** (it never
  turns, so facing is always north): after a crash it goes home along the z442 column.
- **The fuel chest is refilled** by the user's bridge (639,18,442), which is next to it (`exportItem` "@south"). This is a stopgap:
  the coal is the user's. It changes later to colony coal.
- **Fabricator and colony grid:** at station R (639,21,442) the bridge behind it moves items both ways
  (**[V]** probe G). Finished requests go into the colony grid. Using colony stock as an ingredient source comes in M4d.
- **Switch-over:** the old service (648,19,442) stays until the build job is done. Then the coordinator moves the
  service to S' (639,19,443) and tells the miners in its replies.
- Cells used that must be free on live: (639,18..24,443) and (639,23..24,442).

### M4c as built (0.4.0-m4c, 2026-11-23)

- `colony/lib/column.lua`: the fabricator's moves in its x-plane, using GPS and no turns ("shaft first"). It has
  `buildStep` (idempotent: an inspected target is kept, a foreign block fails for good), `deliverStep` (the bridge
  behind R pulls the items out of the turtle; it fails after 5 trips that move nothing) and `ensureFuel`
  (16 coal from the user's ME when below 200, on the ledger).
- `craft.lua`: the job kinds `build_grid` (parts + build) and `request` (craft + deliver). The fabricator tops up the fuel chest
  from the user's bridge (`exportItem "@south"`) every `refill_s` while it is idle (stopgap, on the ledger).
- Coordinator: `grid = { service }` orders `grid-build-<n>` once (backoff, max failures). When it is done, it applies the
  service switch (`zone.service_old` stays a hub leg) and sends `service`/`service_old` in every reply. Miners take them
  and save them. `request` jobs wait until the grid is built. Status line: `grid: built`.
- Fabricator home check: home also needs a solid block in front. The colony's bridge sits under the ME chest's stand cell,
  and the sim showed the fabricator taking that cell for home.
- Tests: `tests/test_m4.lua` (7 tests; 250 sampled crash points in the build and request, 0 wrong). The full suite passes.
- **Dev server (`devserver/scenarios/m4c.py --rate 100`): acceptance met.**
  - The column was built 14 s after the job started.
  - The coordinator switched the service.
  - A request for 32 stone was delivered into the colony grid.
  - Miners deposited into the colony grid (324 cobblestone after the first box).
  - Births went on.
- Found on the dev server and fixed before the pass:
  - The drive's dead front.
  - The fabricator burned all its fuel retrying deliveries into the offline grid. Deliveries are now capped, and it refuels itself.
  - Only one resonance generator ran while a leftover probe generator existed. It is unclear why. Removing it fixed the
    others, so **on live there must be no other crystal resonance generator nearby. [unverified rule]**

### M4d as built (0.4.1-m4d, 2026-11-23)

- `column.colonySource`: the colony grid as a `craft()` source. Its bridge is behind R, so each live call is a
  home, R, home trip. Planning takes one snapshot trip (`getItems`) and uses the snapshot.
- Planning order for every ingredient: on hand, then **colony stock**, then the user's ME, then the book (turtle 3x3,
  furnace). It is never used for a job's own item (a request puts its item into the colony grid). It is used only after
  the fabricator has built the grid (`grid_built`).
- Colony fetches are measured at home like every step, and they are **not** written to the user's ME ledger.
- Fixed on the way: the crafter's grid config field `self.grid` shadowed the `grid()` crafting method. Any request
  that needed turtle crafting would have crashed. The field is now `grid_cfg`.
- Tests: two more in `tests/test_m4.lua` (a chest made from colony logs, with nothing wooden from the user's ME; 178 sampled
  crash points, 0 wrong). Full suite: 115 passed.
- **Dev server: after the miners' first deposits, a request for a furnace (the user's ME has no cobblestone) was planned,
  crafted from 8 colony cobblestone (324 to 316) and delivered back into the colony grid, 12 s after the job started.**

### Rollout on live (user steps)

1. Coordinator: run `install` (0.4.1-m4d). Add `grid = { service = { x = 639, y = 19, z = 443 } }` to the
   coordinator config (it is in `deploy/coordinator.cfg`) and reboot.
2. Fabricator: add the `grid = {...}` line from `deploy/fabricator.cfg` to `/colony/config.cfg`. The update keeps
   the old config. Then reboot.
3. Put the parts in your ME: 1 chest, 1 ME interface, 1 ME bridge, 1 ME chest, 1 64k item cell, 1 crystal
   resonance generator, and coal. Keep (639,18..23,443) and (639,23..24,442) clear.
4. Expect `grid: built` in status.txt, the miners logging "service cell is now 639,19,443", and items arriving
   in the colony grid.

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
