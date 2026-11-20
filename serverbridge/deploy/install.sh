#!/usr/bin/env bash
# Install the turtlebridge MCP server on the GAME SERVER HOST (run by the owner, on alex-server).
#
#   bash install.sh SRC_DIR [PREFIX]
#
#   SRC_DIR  directory holding serverbridge/ and data/ (e.g. ~/turtlebridge-src, copied from the PC)
#   PREFIX   install directory you control (default: ~/turtlebridge). Must NOT be inside the
#            Minecraft server directory.
#
# Environment (optional):
#   TB_SERVER_DIR  Minecraft server dir to READ (default /opt/minecraft/atm10/data)
#   TB_OWN_TEAM    FTB team UUID of the colony (can be set later in PREFIX/turtlebridge.env)
#
# What it does: creates PREFIX/.venv, installs turtlebridge + pinned deps, copies the static
# data JSON into PREFIX/data, writes PREFIX/turtlebridge.env and PREFIX/bin/turtlebridge-stdio,
# then runs a read-only self-check. It never writes to TB_SERVER_DIR, never touches the game.
set -euo pipefail

SRC=${1:?usage: install.sh SRC_DIR [PREFIX]}
PREFIX=${2:-$HOME/turtlebridge}
SERVER_DIR=${TB_SERVER_DIR:-/opt/minecraft/atm10/data}
OWN_TEAM=${TB_OWN_TEAM:-}

SRC=$(cd "$SRC" && pwd)
mkdir -p "$PREFIX"
PREFIX=$(cd "$PREFIX" && pwd)
SERVER_REAL=$(cd "$SERVER_DIR" 2>/dev/null && pwd -P || echo "$SERVER_DIR")

case "$PREFIX/" in
  "$SERVER_REAL"/*|/opt/minecraft/*) echo "refusing: PREFIX must not be inside the Minecraft server dir" >&2; exit 1 ;;
esac
[ -f "$SRC/serverbridge/pyproject.toml" ] || { echo "no serverbridge/ in $SRC" >&2; exit 1; }
[ -f "$SRC/data/recipe_index.json" ] || { echo "no data/recipe_index.json in $SRC" >&2; exit 1; }
python3 -c 'import sys; sys.exit(sys.version_info < (3, 11))' || { echo "need python >= 3.11" >&2; exit 1; }

echo "== venv + packages -> $PREFIX/.venv"
python3 -m venv "$PREFIX/.venv"
"$PREFIX/.venv/bin/pip" install -q --upgrade pip
"$PREFIX/.venv/bin/pip" install -q -r "$SRC/serverbridge/deploy/requirements.lock"
"$PREFIX/.venv/bin/pip" install -q --no-deps "$SRC/serverbridge"

echo "== static data -> $PREFIX/data"
mkdir -p "$PREFIX/data"
for f in recipe_index.json loot_index.json atm_star_closure.json atm_star_raw_totals.json; do
  [ -f "$SRC/data/$f" ] && cp "$SRC/data/$f" "$PREFIX/data/$f"
done

echo "== config -> $PREFIX/turtlebridge.env"
if [ ! -f "$PREFIX/turtlebridge.env" ]; then
  cat > "$PREFIX/turtlebridge.env" <<EOF
# Read by bin/turtlebridge-stdio. Paths are only READ.
TB_SERVER_DIR=$SERVER_DIR
TB_OWN_TEAM=$OWN_TEAM
EOF
else
  echo "   (kept existing turtlebridge.env)"
fi

echo "== launcher -> $PREFIX/bin/turtlebridge-stdio"
mkdir -p "$PREFIX/bin"
cat > "$PREFIX/bin/turtlebridge-stdio" <<'EOF'
#!/usr/bin/env bash
# MCP stdio launcher. stdout is the MCP channel: nothing else may print to it.
set -euo pipefail
HERE=$(cd "$(dirname "$0")/.." && pwd)
# shellcheck disable=SC1091
. "$HERE/turtlebridge.env"
args=(--data-dir "$HERE/data" --server-dir "$TB_SERVER_DIR")
[ -n "${TB_OWN_TEAM:-}" ] && args+=(--own-team "$TB_OWN_TEAM")
exec "$HERE/.venv/bin/python" -I -m turtlebridge.server "${args[@]}" "$@"
EOF
chmod 755 "$PREFIX/bin/turtlebridge-stdio"

echo "== read-only self-check"
"$PREFIX/bin/turtlebridge-stdio" --self-check
echo
echo "Done. From your PC:"
echo "  claude mcp add --scope user --transport stdio turtlebridge -- ssh -T -o BatchMode=yes -o ServerAliveInterval=30 alex-server ${PREFIX#$HOME/}/bin/turtlebridge-stdio"
