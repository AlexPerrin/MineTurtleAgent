#!/usr/bin/env bash
# One-time dev tool install for Ubuntu/WSL. Needs sudo (run it yourself: ./scripts/install_tools.sh).
set -euo pipefail

# 1. System packages: Lua 5.2 (closest to CC's Cobalt), plus the shared libs CraftOS-PC needs.
sudo apt-get update
sudo apt-get install -y lua5.2 liblua5.2-dev libpulse0 libxss1 libsdl2-2.0-0 unzip curl git python3

# 2. CraftOS-PC 2.8.3 (headless CC emulator), checksum-verified, extracted (no FUSE needed).
D="$HOME/.local/opt/craftos-pc"
B=https://github.com/MCJack123/craftos2/releases/download/v2.8.3
mkdir -p "$D" "$HOME/.local/bin"
cd "$D"
curl -fsSLO "$B/CraftOS-PC.x86_64.AppImage"
curl -fsSLO "$B/sha256-hashes.txt"
grep -i 'AppImage' sha256-hashes.txt | sha256sum -c -
chmod +x CraftOS-PC.x86_64.AppImage
rm -rf squashfs-root
./CraftOS-PC.x86_64.AppImage --appimage-extract >/dev/null

# 3. Wrapper: always passes the ROM path (omitting --rom, or passing -a, fails in this build).
cat > "$HOME/.local/bin/craftos" <<WRAP
#!/bin/sh
D="$D"
S="\$D/squashfs-root"
export LD_LIBRARY_PATH="\$S/usr/lib:\$LD_LIBRARY_PATH"
exec "\$S/usr/bin/craftos" --rom "\$S/usr/share/craftos" "\$@"
WRAP
chmod +x "$HOME/.local/bin/craftos"

# 4. Smoke test: headless run, result written through a mounted dir.
T="$(mktemp -d)"
"$HOME/.local/bin/craftos" --headless --mount-rw "t=$T" \
  --exec 'local f=fs.open("t/out.txt","w") f.write(_HOST) f.close() os.shutdown()' >/dev/null 2>&1 || true
echo "craftos: $(cat "$T/out.txt" 2>/dev/null || echo FAILED)"
echo "lua:     $(lua5.2 -v)"
case ":$PATH:" in *":$HOME/.local/bin:"*) ;; *) echo 'Add to ~/.bashrc:  export PATH="$HOME/.local/bin:$PATH"';; esac
