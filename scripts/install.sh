#!/bin/sh
# Build a Release copy of Clawban and install it in ~/Applications.
set -eu
cd "$(dirname "$0")/.."
command -v xcodegen >/dev/null && xcodegen generate --quiet
if security find-identity -v -p codesigning 2>/dev/null | grep -Fq "Apple Development: Sidhartha Premkumar (FE376MLGWE)"; then
  xcodebuild -project Clawban.xcodeproj -scheme Clawban -configuration Release \
    -derivedDataPath build/DerivedData build -quiet
else
  echo "Note: Apple Development signing identity not found in Keychain; building with ad-hoc signing (-)." >&2
  xcodebuild -project Clawban.xcodeproj -scheme Clawban -configuration Release \
    -derivedDataPath build/DerivedData build -quiet \
    CODE_SIGN_IDENTITY="-" CODE_SIGN_STYLE=Manual DEVELOPMENT_TEAM=""
fi
mkdir -p "$HOME/Applications"
pkill -x Clawban 2>/dev/null || true
rm -rf "$HOME/Applications/Clawban.app"
cp -R build/DerivedData/Build/Products/Release/Clawban.app "$HOME/Applications/"
open "$HOME/Applications/Clawban.app"
echo "Installed ~/Applications/Clawban.app"

# Point Claude Code's `clawban` MCP server at the installed bridge: once for the config dir T3 Code's
# Claude provider uses (CLAUDE_CONFIG_DIR) and once for the default Claude config.
BRIDGE="$HOME/Applications/Clawban.app/Contents/MacOS/clawban-mcp"
CLAUDE=""
for c in "$HOME/.local/bin/claude" /opt/homebrew/bin/claude /usr/local/bin/claude; do
  if [ -x "$c" ]; then CLAUDE="$c"; break; fi
done
if [ -n "$CLAUDE" ]; then
  T3_DIR=$(/usr/bin/python3 -I -c '
import json, os, sys
try:
    d = json.load(open(os.path.expanduser("~/.t3/userdata/settings.json")))
    p = d["providerInstances"]["claudeAgent"]["config"]["homePath"]
    print(os.path.expanduser(p.strip()))
except Exception:
    pass
' 2>/dev/null || true)
  if [ -n "$T3_DIR" ]; then
    CLAUDE_CONFIG_DIR="$T3_DIR" "$CLAUDE" mcp remove --scope user clawban >/dev/null 2>&1 || true
    CLAUDE_CONFIG_DIR="$T3_DIR" "$CLAUDE" mcp add --scope user clawban -- "$BRIDGE" >/dev/null \
      && echo "Registered the clawban MCP server for T3 Code (CLAUDE_CONFIG_DIR=$T3_DIR)"
  fi
  "$CLAUDE" mcp remove --scope user clawban >/dev/null 2>&1 || true
  "$CLAUDE" mcp add --scope user clawban -- "$BRIDGE" >/dev/null \
    && echo "Registered the clawban MCP server for Claude Code"
else
  echo "Claude Code's CLI wasn't found; register the bridge from Clawban → Settings → MCP later."
fi

for r in "$HOME/.local/bin/rex" /opt/homebrew/bin/rex /usr/local/bin/rex \
  "$HOME/Library/Application Support/com.superlogical.rex/RexServer/Versions/Current/Rex Server.app/Contents/MacOS/rex"; do
  if [ -x "$r" ]; then
    echo "Rex detected ($r): enable Rex Runtime, hooks, and Codex/agy MCP from Clawban → Settings → Rex Runtime."
    break
  fi
done
