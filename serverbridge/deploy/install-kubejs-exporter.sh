#!/usr/bin/env bash
# OPTIONAL, SEPARATE STEP. Installs the KubeJS snapshot exporter into the Minecraft server.
# This is the ONLY step that writes inside the server directory, and only these files:
#   <server>/kubejs/server_scripts/turtlebridge_snapshot.js
#   <server>/kubejs/config/turtlebridge_watch.json        (only if it does not exist yet)
#   <server>/kubejs/exported/turtlebridge/                (empty directory, so the first export cannot fail)
# The script itself later writes <server>/kubejs/exported/turtlebridge/*.json at runtime.
#
#   bash install-kubejs-exporter.sh SRC_DIR            # install
#   bash install-kubejs-exporter.sh SRC_DIR --uninstall
#
# Takes effect on the NEXT SERVER RESTART. Do not /reload for it.
set -euo pipefail

SRC=${1:?usage: install-kubejs-exporter.sh SRC_DIR [--uninstall]}
MODE=${2:-install}
SERVER_DIR=${TB_SERVER_DIR:-/opt/minecraft/atm10/data}
JS_SRC="$SRC/serverbridge/kubejs/server_scripts/turtlebridge_snapshot.js"
WATCH_SRC="$SRC/serverbridge/kubejs/config/turtlebridge_watch.example.json"
JS_DST="$SERVER_DIR/kubejs/server_scripts/turtlebridge_snapshot.js"
WATCH_DST="$SERVER_DIR/kubejs/config/turtlebridge_watch.json"

[ -d "$SERVER_DIR/kubejs/server_scripts" ] || { echo "no kubejs/server_scripts in $SERVER_DIR" >&2; exit 1; }

if [ "$MODE" = "--uninstall" ]; then
  rm -f "$JS_DST"
  echo "removed $JS_DST"
  echo "left in place (delete by hand if wanted): $WATCH_DST and $SERVER_DIR/kubejs/exported/turtlebridge/"
  echo "takes effect on the next server restart"
  exit 0
fi

echo "This writes into the LIVE server directory: $JS_DST"
read -r -p "Type 'yes' to continue: " ok
[ "$ok" = "yes" ] || { echo "aborted"; exit 1; }

if [ -f "$JS_DST" ] && ! cmp -s "$JS_SRC" "$JS_DST"; then
  cp "$JS_DST" "$JS_DST.bak.$(date +%Y%m%d%H%M%S)"
  echo "backed up the existing different copy"
fi
install -m 644 "$JS_SRC" "$JS_DST"
mkdir -p "$SERVER_DIR/kubejs/exported/turtlebridge"
if [ ! -f "$WATCH_DST" ]; then
  install -m 644 "$WATCH_SRC" "$WATCH_DST"
  echo "wrote example watch list $WATCH_DST (edit the positions)"
fi
echo "installed $JS_DST"
echo "It becomes active on the NEXT SERVER RESTART (do not /reload)."
echo "After the restart check: ls $SERVER_DIR/kubejs/exported/turtlebridge/  and  grep turtlebridge $SERVER_DIR/logs/latest.log"
