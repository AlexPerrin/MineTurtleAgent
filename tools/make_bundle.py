#!/usr/bin/env python3
"""Build a single self-extracting Lua file for drag-and-drop onto a turtle or computer.

CC:Tweaked's drag-and-drop uploads single files only (no folders), limited by
upload_max_size (default 512 KiB). This writes one program that, when run on
the machine, recreates /colony/... (crash-safe: same commit protocol as the
self-update), installs /startup.lua (tools/root_startup.lua), optionally writes
/colony/config.cfg (only if none exists, unless --overwrite-config) and, with
--role, the coordinator marker.

    python3 -I tools/make_bundle.py --role worker --config deploy/worker_site_a.cfg --out dist/colony_worker_a.lua
    python3 -I tools/make_bundle.py --role coordinator --config deploy/coordinator.cfg --out dist/colony_coordinator.lua
    python3 -I tools/make_bundle.py --config deploy/site_a.cfg --out dist/colony_bundle.lua   # M1 standalone
"""
import argparse
import os
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))


def checksum(data: bytes) -> int:  # same hash as colony/lib/store.lua
    h = 7
    for b in data:
        h = (h * 31 + b) % 2147483629
    return h


def long_string(text: str) -> str:
    n = 0
    while ("]" + "=" * n + "]") in text:
        n += 1
    eq = "=" * n
    # a newline right after the opening bracket is skipped by Lua, so add one
    return "[" + eq + "[\n" + text + "]" + eq + "]"


def git_tracked(root):
    """Files git tracks or has staged (repo-relative, "/"), or None outside a git checkout.
    Untracked files never ship to turtles."""
    import subprocess
    try:
        out = subprocess.run(["git", "-C", root, "ls-files", "-z"], capture_output=True, check=True).stdout
    except (OSError, subprocess.CalledProcessError):
        return None
    return set(p.decode("utf-8") for p in out.split(b"\0") if p)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--config", help="config file to install if /colony/config.cfg is missing")
    ap.add_argument("--out", required=True)
    ap.add_argument("--overwrite-config", action="store_true",
                    help="replace an existing /colony/config.cfg (backs it up to config.cfg.bak)")
    ap.add_argument("--fresh-state", action="store_true",
                    help="delete /colony/data (saved position, task, outbox): for a turtle that was moved by hand to a new role/place")
    ap.add_argument("--role", choices=["worker", "coordinator", "fabricator", "miner"],
                    help="coordinator: write the /colony/coordinator marker; worker/fabricator: remove it (the fabricator role itself comes from its config)")
    args = ap.parse_args()

    files = []
    tracked = git_tracked(ROOT)
    base = os.path.join(ROOT, "colony")
    for dirpath, dirnames, names in os.walk(base):
        dirnames[:] = sorted(d for d in dirnames if d != "data")
        for n in sorted(names):
            if n.endswith(".lua"):
                full = os.path.join(dirpath, n)
                rel = os.path.relpath(full, ROOT).replace(os.sep, "/")
                if tracked is not None and rel not in tracked:
                    print("skipped (not tracked by git):", rel)
                    continue
                data = open(full, "rb").read()
                if b"\r" in data:
                    sys.exit("CR in " + rel)
                files.append((rel, data))
    files.sort()
    version = open(os.path.join(ROOT, "VERSION")).read().strip()
    root_startup = open(os.path.join(ROOT, "tools", "root_startup.lua")).read()

    out = []
    out.append("-- colony_bundle.lua " + version + ": self-extracting installer (generated; do not edit).")
    out.append("-- Run once on the machine:  <this file's name>")
    out.append("local files = {")
    for rel, data in files:
        out.append('  { %s, %d, %d, %s },' % (
            '"' + rel + '"', len(data), checksum(data), long_string(data.decode("utf-8"))))
    out.append("}")
    if args.config:
        cfg = open(os.path.join(ROOT, args.config)).read().strip()
        out.append("local config = " + long_string(cfg))
    else:
        out.append("local config = nil")
    out.append("local forceConfig = " + ("true" if args.overwrite_config else "false"))
    out.append('local role = %s' % ('"%s"' % args.role if args.role else "nil"))
    out.append('local freshState = %s' % ("true" if args.fresh_state else "false"))
    out.append('local version = "%s"' % version)
    out.append("local rootStartup = " + long_string(root_startup))
    out.append(r"""
local function checksum(s)
  local h = 7
  for i = 1, #s do h = (h * 31 + s:byte(i)) % 2147483629 end
  return h
end

local function readAll(p)
  local h = fs.open(p, "r")
  if not h then return nil end
  local s = h.readAll()
  h.close()
  return s
end

-- verify everything before touching the disk
for _, f in ipairs(files) do
  if #f[4] ~= f[2] or checksum(f[4]) ~= f[3] then
    error("bundle is damaged: " .. f[1] .. " (re-copy the file)", 0)
  end
end

if turtle and role == "coordinator" then error("this bundle is for the coordinator computer, not a turtle", 0) end
if not turtle and (role == "worker" or role == "fabricator" or role == "miner") then error("this bundle is for a turtle", 0) end

-- wrong computer? (in game a coordinator bundle once replaced a GPS host's startup)
local argv = { ... }
local oldStartup = readAll("/startup.lua")
if oldStartup and not oldStartup:find("colony installer", 1, true) and argv[1] ~= "force" then
  error("this computer already runs something else at startup:\n  " .. oldStartup:sub(1, 80) ..
    "\nWrong computer? Nothing was changed. If it is the right one, run it again with: force", 0)
end
-- room for the staged copies (CC computers have about 1 MB)
local need = 0
for _, f in ipairs(files) do need = need + f[2] end
if fs.getFreeSpace("/") < need + 20000 then
  error(string.format("not enough disk space: need about %d KB free, have %d KB. Delete old colony_*.lua installers first.",
    math.ceil((need + 20000) / 1000), math.floor(fs.getFreeSpace("/") / 1000)), 0)
end

-- same commit protocol as the self-update (colony/lib/update.lua): stage all
-- files as .new and read them back, write the commit file, then swap. If this
-- is interrupted after the commit, the next boot finishes the swap.
if not fs.exists("/colony") then fs.makeDir("/colony") end
for _, f in ipairs(files) do
  local dir = fs.getDir(f[1])
  if dir ~= "" and not fs.exists(dir) then fs.makeDir(dir) end
  local tmp = f[1] .. ".new"
  if fs.exists(tmp) then fs.delete(tmp) end
  local h = fs.open(tmp, "w")
  if not h then error("cannot write " .. tmp, 0) end
  h.write(f[4])
  h.close()
  local back = readAll(tmp)
  if not back or #back ~= f[2] or checksum(back) ~= f[3] then error("disk write check failed: " .. tmp, 0) end
end
local lines = {}
for _, f in ipairs(files) do lines[#lines + 1] = string.format("file %s %d %d", f[1], f[2], f[3]) end
lines[#lines + 1] = "version " .. version
lines[#lines + 1] = "end " .. #files
local h = fs.open("/colony/update.commit.tmp", "w")
h.write(table.concat(lines, "\n") .. "\n")
h.close()
if fs.exists("/colony/update.commit") then fs.delete("/colony/update.commit") end
fs.move("/colony/update.commit.tmp", "/colony/update.commit")
for _, f in ipairs(files) do
  if fs.exists(f[1]) then fs.delete(f[1]) end
  fs.move(f[1] .. ".new", f[1])
end
local v = fs.open("/colony/VERSION", "w")
v.write(version)
v.close()
fs.delete("/colony/update.commit")

if config and (forceConfig or not fs.exists("/colony/config.cfg")) then
  if fs.exists("/colony/config.cfg") then
    if fs.exists("/colony/config.cfg.bak") then fs.delete("/colony/config.cfg.bak") end
    fs.copy("/colony/config.cfg", "/colony/config.cfg.bak")
  end
  local c = fs.open("/colony/config.cfg", "w")
  c.write(config)
  c.close()
  print("wrote /colony/config.cfg" .. (fs.exists("/colony/config.cfg.bak") and " (old one saved as config.cfg.bak)" or ""))
elseif config then
  print("kept existing /colony/config.cfg (use a bundle made with --overwrite-config to replace it)")
end

if role == "coordinator" then
  local m = fs.open("/colony/coordinator", "w")
  m.write("this computer is the colony coordinator\n")
  m.close()
  print("role: coordinator")
elseif role == "worker" or role == "fabricator" or role == "miner" then
  if fs.exists("/colony/coordinator") then fs.delete("/colony/coordinator") end
  print("role: " .. role)
end

if freshState and fs.exists("/colony/data") then
  fs.delete("/colony/data")
  print("saved state cleared (fresh start where the turtle stands now)")
end
local s = fs.open("/startup.lua", "w")
s.write(rootStartup)
s.close()
-- the installer is big (CC computers have 1 MB): remove it once installed
local me = shell and shell.getRunningProgram and shell.getRunningProgram()
if me and fs.getName(me):find("^colony_") and fs.exists(me) then fs.delete(me); print("removed " .. me) end

print("colony " .. version .. " installed (" .. #files .. " files).")
if turtle then
  print("Check the turtle is in its home nook, then run: reboot")
else
  print("Then run: reboot")
end
""")
    os.makedirs(os.path.dirname(os.path.abspath(args.out)), exist_ok=True)
    with open(args.out, "w", newline="\n") as f:
        f.write("\n".join(out))
    size = os.path.getsize(args.out)
    print("%s: %d files, %d bytes" % (args.out, len(files), size))
    if size > 480000:
        sys.exit("bundle exceeds 480 KB (upload limit is 512 KiB)")


if __name__ == "__main__":
    main()
