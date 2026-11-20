#!/usr/bin/env python3
"""Build a single self-extracting Lua file for drag-and-drop onto a turtle.

CC:Tweaked's drag-and-drop uploads single files only (no folders), limited by
upload_max_size (default 512 KiB). This writes one program that, when run on
the turtle, recreates /colony/..., installs /startup.lua and (only if none
exists yet) writes /colony/config.cfg.

    python3 -I tools/make_bundle.py --config deploy/site_a.cfg --out dist/colony_bundle.lua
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


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--config", help="config file to install if /colony/config.cfg is missing")
    ap.add_argument("--out", required=True)
    ap.add_argument("--overwrite-config", action="store_true",
                    help="replace an existing /colony/config.cfg (backs it up to config.cfg.bak)")
    args = ap.parse_args()

    files = []
    base = os.path.join(ROOT, "colony")
    for dirpath, _, names in os.walk(base):
        for n in sorted(names):
            if n.endswith(".lua"):
                full = os.path.join(dirpath, n)
                rel = "/" + os.path.relpath(full, ROOT).replace(os.sep, "/")
                data = open(full, "rb").read()
                if b"\r" in data:
                    sys.exit("CR in " + rel)
                files.append((rel, data))
    files.sort()
    version = open(os.path.join(ROOT, "VERSION")).read().strip()

    out = []
    out.append("-- colony_bundle.lua " + version + ": self-extracting installer (generated; do not edit).")
    out.append("-- Run once on the turtle:  colony_bundle")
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
    out.append('local version = "%s"' % version)
    out.append(r'''
local function checksum(s)
  local h = 7
  for i = 1, #s do h = (h * 31 + s:byte(i)) % 2147483629 end
  return h
end

-- verify everything before touching the disk
for _, f in ipairs(files) do
  if #f[4] ~= f[2] or checksum(f[4]) ~= f[3] then
    error("bundle is damaged: " .. f[1] .. " (re-copy the file)", 0)
  end
end

for _, f in ipairs(files) do
  local dir = fs.getDir(f[1])
  if dir ~= "" and not fs.exists(dir) then fs.makeDir(dir) end
  local tmp = f[1] .. ".new"
  local h = fs.open(tmp, "w")
  if not h then error("cannot write " .. tmp, 0) end
  h.write(f[4])
  h.close()
  if fs.exists(f[1]) then fs.delete(f[1]) end
  fs.move(tmp, f[1])
end

if config and (forceConfig or not fs.exists("/colony/config.cfg")) then
  if fs.exists("/colony/config.cfg") then
    if fs.exists("/colony/config.cfg.bak") then fs.delete("/colony/config.cfg.bak") end
    fs.copy("/colony/config.cfg", "/colony/config.cfg.bak")
  end
  local h = fs.open("/colony/config.cfg", "w")
  h.write(config)
  h.close()
  print("wrote /colony/config.cfg" .. (forceConfig and " (old one saved as config.cfg.bak)" or ""))
elseif config then
  print("kept existing /colony/config.cfg")
end

local s = fs.open("/startup.lua", "w")
s.write('shell.run("/colony/startup.lua")\n')
s.close()

local v = fs.open("/colony/VERSION", "w")
v.write(version)
v.close()

print("colony " .. version .. " installed (" .. #files .. " files).")
print("Check the turtle is in the home nook, then run: reboot")
''')
    os.makedirs(os.path.dirname(os.path.abspath(args.out)), exist_ok=True)
    with open(args.out, "w", newline="\n") as f:
        f.write("\n".join(out))
    size = os.path.getsize(args.out)
    print("%s: %d files, %d bytes" % (args.out, len(files), size))
    if size > 500000:
        sys.exit("bundle exceeds the 512 KiB upload limit")


if __name__ == "__main__":
    main()
