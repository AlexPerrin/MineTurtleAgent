#!/usr/bin/env bash
# Remove the turtlebridge install directory (default ~/turtlebridge). Does not touch the server.
# To remove the optional KubeJS exporter use: install-kubejs-exporter.sh SRC_DIR --uninstall
# On the PC also run:  claude mcp remove --scope user turtlebridge
set -euo pipefail
PREFIX=${1:-$HOME/turtlebridge}
case "$PREFIX" in /opt/minecraft/*|/|"$HOME") echo "refusing to delete $PREFIX" >&2; exit 1 ;; esac
[ -x "$PREFIX/bin/turtlebridge-stdio" ] || { echo "$PREFIX does not look like a turtlebridge install" >&2; exit 1; }
read -r -p "Delete $PREFIX? Type 'yes': " ok
[ "$ok" = "yes" ] || { echo "aborted"; exit 1; }
rm -rf "$PREFIX"
echo "removed $PREFIX"
