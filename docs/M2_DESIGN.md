# M2 design: coordinator, workers, GPS, ledger

Decisions made with the user (2026-11-20): **one fixed coordinator computer** (not a turtle), **4 GPS hosts**
(user builds them), **a second turtle**. The user is the server admin; chunk loading is their call.

## Goals and acceptance

1. GPS: a turtle can recover its exact position and facing after any crash or reboot, with no nook needed.
2. A coordinator holds the task queue, worker registry and item ledger, and survives its own reboots.
3. At least two workers mine disjoint boxes at the same time with no collisions and no region violations.
4. An item ledger on the coordinator matches the chests' real contents (chest audit by the worker).
5. Workers self-update their code from the coordinator.
6. A dig log records every block a turtle digs (proof of what it touched).

All of it is tested outside the game in a multi-machine simulator, including crashes of any machine at any
operation and lossy/duplicated/delayed messages. M1's tests must keep passing.

## Roles

- **Coordinator** (`colony/coordinator.lua`): fixed computer + wireless modem (+ optional monitor). State in a
  two-slot `store` (the M1 store). Never moves. Registers `rednet.host("colony", "coordinator")`.
- **Worker** (`colony/worker.lua`, started by `colony/startup.lua` when the machine is a turtle): M1 core
  (boot recovery, nav, mine skill) plus a network loop. Needs pickaxe (left) + wireless modem (right).
- **GPS hosts**: stock CC `gps host x y z` computers. Nothing of ours runs there.

## Sites (simplification that avoids locks in M2)

A **site** = `{ id, home = {x,y,z,f,exits?}, boxes = { {x1..z2}, ... } }`: one home nook (deposit chest above,
fuel chest below) and one or more mining boxes adjacent to it. Each worker is configured with exactly one site
(its home). Different workers' sites are physically disjoint, so there are no shared cells: collisions are
impossible by construction and are also prevented by the region gate (each turtle may only enter its current
box and its own home). Shared zones/locks are deferred to M3. The coordinator hands a worker the next
unfinished box of ITS site; boxes are tasks.

## Network protocol (rednet protocol "colony1")

Every message: `{ v=1, t=<type>, from=<computer id>, rid=<unique request id>, ... }`. Replies echo `rid`.
Workers retry requests with the same `rid` until a reply arrives (timeout, backoff, cap); the coordinator
makes every handler idempotent by caching the last reply per `(from, rid)` (persisted, bounded). Messages may
be lost, duplicated, delayed or reordered.

Worker -> coordinator: `hello` {site, pos, fuel, version}; `task_request`; `progress` {task, done}; `task_done` {task};
`task_failed` {task, reason}; `ledger` {chest = {x,y,z}, items = {name->count}, audited = bool}; `halt` {reason};
`version?`; `file_get` {path, offset}.
Coordinator -> worker: `assign` {task = {id, box, home, ...}}; `none` {retry_after}; `ack`; `version` {version, manifest};
`file` {path, offset, data, eof}.

Leases: an assigned task has an owner and a lease expiry (coordinator clock: `os.epoch("utc")`). `progress` renews it.
If a lease expires the task becomes assignable again, resuming at the last reported `done` (progress is also kept
on the worker; on reboot the worker re-asks, gets its own task back by owner id). Tasks complete exactly once;
duplicate `task_done` is harmless.

## GPS (nav)

Config `gps = { enabled = true, offset = {0,0,0} }` (config coordinates are world coordinates, offset 0).
- Position: `gps.locate(2)` -> compare with the believed position. If they agree, fine. If they differ and the GPS
  position is an allowed cell (region/home) and no move intent explains it, adopt GPS and log a warning;
  otherwise halt (permanent).
- Facing: when unknown, find a free allowed neighbour, `turtle.forward()`, `gps.locate`, derive the direction
  from the delta, `turtle.back()`. If none is free, turn and retry. This replaces the nook map-matching when GPS
  is available; the M1 map-matching stays as the fallback when GPS is down.
- If GPS is unavailable at boot the M1 recovery path runs unchanged.

## Ledger

After every deposit the worker audits the deposit chest by `peripheral.wrap(dir)` / `.list()` (generic inventory
API, adjacent side `top` for deposit_dir "up") and sends the full item totals (`audited=true`). If wrapping is
unavailable it sends the deposited delta instead (`audited=false`). The coordinator stores per-chest totals,
global totals and the last audit time.

## Self-update

On boot (and every N minutes) the worker sends `version?`; if the coordinator's version differs it fetches the
manifest files that differ via `file_get` in chunks (<= 8 KiB), verifies size + checksum (same hash as
`store.checksum`), writes `.new` files, swaps them in, and reboots. The coordinator serves the files in its own
`/colony`. A failed/partial update never replaces running code (verify all before swap).

## Dig log

Every successful dig appends `x,y,z,blockname` to `/colony/digs.log` (size capped with one rotation like the log
module). Also reported as a count in `progress`.

## Coordinator failure

Workers keep working on their current box and queue reports (bounded). On prolonged silence they finish the
box, service at home, then idle and retry. A rebooted coordinator reloads its store and honours existing leases.

## Observability

Coordinator writes `/colony/status.txt` (and draws on a monitor if present): workers (last seen, fuel, position,
task, progress), queue, ledger totals, recent failures. Compact; updated at most every 10 s.

## Not in M2

Claude API calls, shared zones/locks, crafting, self-replication, storage backbone.
