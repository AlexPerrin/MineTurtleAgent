# MineTurtleAgent: autonomous turtle colony for ATM10

Goal: a colony of CC:Tweaked turtles that progresses through All The Mods 10 toward the ATM Star with
minimal human help. Read `docs/PHASE0_REPORT.md` first: the Star is a very large, multi-month target and
parts of it need a human (bosses, unique items). Progress: `PROGRESS.md`.

## Layout

```
colony/            code that runs on the turtles (CC Lua, Cobalt / Lua 5.2 compatible)
  startup.lua      boot entry (installer sets /startup.lua to run it)
  core.lua         boot, recovery, run
  lib/             store, nav, region, fuel, inv, log, config
  skills/          deterministic skills (mine_region)
sim/mockcc.lua     turtle/fs/os simulator with crash injection
tests/             run with: lua5.2 tests/run_tests.lua
tools/             recipe index/closure, manifest generator, mod fetcher
data/              extracted recipe data (machine-readable)
docs/              reports
install.lua        one-line installer
claude.lua learner.lua body.lua   the original programs (unchanged)
```

## Dev setup (once)

`./scripts/install_tools.sh` installs Lua 5.2 and CraftOS-PC (needs sudo). Then:

```
lua5.2 tests/run_tests.lua              # all tests (about 40 s)
EXHAUSTIVE=1 lua5.2 tests/run_tests.lua recovery   # crash at every single operation (about 7 min)
```

## Bootstrap list (what a human must provide for M1)

1. One turtle with a pickaxe (diamond pickaxe upgrade) and, for later milestones, a wireless modem.
2. The work region (a box) and where it is, written in `/colony/config.cfg` (a Lua table literal, see `colony/lib/config.lua` for keys).
3. The home nook next to the region: the turtle's parking cell with **three solid walls and one open side
   (the exit, `home.f`)**, a **deposit chest directly above it** and a **fuel chest directly below it**, with some coal in it.
   The turtle learns its facing at first boot from this shape.
4. The code installed on the turtle (`wget run <base_url>/install.lua <base_url>`).
5. Chunks of the region and home kept loaded (stay within the server's rules and FTB Chunks claims).
6. The Anthropic API key in CC settings on the machine that calls Claude (`settings set claude.key ...`); never in the repo. (Not used in M1.)

Eliminate later: hand-built nook (a builder skill), the fuel chest (charcoal loop), the install step (self-update).

## Safety rules the code enforces

- Only the approved box and the home cell may be entered or dug. Protected blocks (chests, machines, spawners...) are never dug.
- Liquids are never entered. Unreachable cells are skipped; too many skips halts.
- When confused (position or facing unknown, no fuel to get home, chest full) the turtle halts and reports; it never wanders or drops items.
- Logs are size-capped; nothing prompts for input.

## Config

Defaults live in `colony/lib/config.lua`. Overrides go in `/colony/config.cfg`.
