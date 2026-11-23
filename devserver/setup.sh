#!/usr/bin/env bash
# Seeds the dev server's /data dir ($DEV/data, default ~/atm10-dev/data) for devserver/compose.yaml.
# Mods: the live server's list (devserver/server_mods.list, 451 jars, BlueMap left out) copied from the local
# CurseForge instance. config/kubejs/defaultconfigs/datapacks come from the same instance. The itzg image installs
# NeoForge itself. Nothing here touches alex-server. Re-runnable: only adds what is missing.
set -euo pipefail
DEV=${DEV:-$HOME/atm10-dev}
INST=${INST:-"/mnt/c/Users/Alex/curseforge/minecraft/Instances/All the Mods 10 - ATM10"}
HERE=$(cd "$(dirname "$0")" && pwd)
D="$DEV/data"
mkdir -p "$D/mods"
missing=0
while IFS= read -r j; do
  [ -z "$j" ] && continue
  if [ ! -f "$D/mods/$j" ]; then
    if [ -f "$INST/mods/$j" ]; then cp "$INST/mods/$j" "$D/mods/"; else echo "MISSING in instance: $j"; missing=1; fi
  fi
done < "$HERE/server_mods.list"
for d in config kubejs defaultconfigs datapacks libraries-integratedscripting; do
  [ -e "$D/$d" ] || cp -r "$INST/$d" "$D/"
done
[ -f "$DEV/rcon.secret" ] || { head -c 24 /dev/urandom | base64 | tr -d '/+=' > "$DEV/rcon.secret"; chmod 600 "$DEV/rcon.secret"; }
echo "dev data ready in $D (missing jars: $missing)"
