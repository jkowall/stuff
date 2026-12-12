#!/usr/bin/env bash
# Install the Rex config and Codex resume wrappers from this folder, then set up
# Rex's agent skill and hooks for the work and personal profiles.
# Safe to re-run: unchanged files are skipped, changed ones are backed up first.
#
#   bash system/rex/install.sh
set -euo pipefail

SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REX_DIR="${XDG_CONFIG_HOME:-$HOME/.config}/rex"
STAMP="$(date +%Y%m%d_%H%M%S)"

log() { printf '%s\n' "$*"; }

# install_file SOURCE DEST MODE: copy unless identical; back up a differing DEST.
install_file() {
  local src=$1 dest=$2 mode=$3
  mkdir -p "$(dirname "$dest")"
  if [ -f "$dest" ] && cmp -s "$src" "$dest"; then
    log "[same]    $dest"
    return 0
  fi
  if [ -e "$dest" ]; then
    cp -p "$dest" "$dest.bak-$STAMP"
    log "[backup]  $dest.bak-$STAMP"
  fi
  cp "$src" "$dest"
  chmod "$mode" "$dest"
  log "[install] $dest"
}

install_file "$SRC/init.lua"            "$REX_DIR/init.lua"                   644
install_file "$SRC/rex-codex-resume.sh" "$HOME/.local/lib/rex-codex-resume.sh" 644
install_file "$SRC/codex-work"          "$HOME/.local/bin/codex-work"          755
install_file "$SRC/codex-personal"      "$HOME/.local/bin/codex-personal"      755
install_file "$SRC/agy-rex-hook.sh"     "$HOME/.local/lib/agy-rex-hook.sh"     755

# Antigravity CLI: register the hook under the "rex" key of its user hooks.json,
# leaving any other named hooks in the file alone.
if command -v agy >/dev/null 2>&1 || [ -d "$HOME/.gemini/config" ]; then
  result=$(python3 - "$HOME/.gemini/config/hooks.json" <<'EOF'
import json, os, sys
path = sys.argv[1]
want = {
    "SessionStart": [{"type": "command", "command": "~/.local/lib/agy-rex-hook.sh", "timeout": 5}],
    "PreInvocation": [{"type": "command", "command": "~/.local/lib/agy-rex-hook.sh report", "timeout": 5}],
}
hooks = json.load(open(path)) if os.path.exists(path) else {}
if hooks.get("rex") == want:
    print("same")
else:
    hooks["rex"] = want
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "w") as f:
        json.dump(hooks, f, indent=2)
        f.write("\n")
    print("install")
EOF
)
  log "[$result]$([ "$result" = same ] && echo '    ' || echo ' ')$HOME/.gemini/config/hooks.json (rex)"
fi

if command -v rex >/dev/null 2>&1; then
  REX_CONFIG="$REX_DIR/init.lua" rex config check >/dev/null || {
    log "[error]   rex config check failed for $REX_DIR/init.lua"; exit 1; }
  log "[ok]      rex config check"
  # The server does not watch init.lua. Reload fails harmlessly if no server is running.
  if rex --autostart=false config reload >/dev/null 2>&1; then
    log "[ok]      rex config reload"
  else
    log "[skip]    rex config reload (no running server; it reads init.lua at start)"
  fi
  # The skill and hooks follow the installed Rex version, so regenerate instead of copying.
  env -u CLAUDE_CONFIG_DIR -u CODEX_HOME rex skill setup >/dev/null && log "[ok]      rex skill setup (work)"
  if [ -d "$HOME/.claude-personal" ] || [ -d "$HOME/.codex-personal" ]; then
    CLAUDE_CONFIG_DIR="$HOME/.claude-personal" CODEX_HOME="$HOME/.codex-personal" \
      rex skill setup >/dev/null && log "[ok]      rex skill setup (personal)"
  fi
else
  log "[skip]    rex not on PATH: install Rex, then re-run this script"
fi

# Aliases live in ~/.zshrc with the rest of the shell setup; report, don't edit.
missing=0
for line in "alias codex='codex-work'" "alias codexp='codex-personal'"; do
  if ! grep -qxF "$line" "$HOME/.zshrc" 2>/dev/null; then
    [ "$missing" -eq 0 ] && log "[todo]    add to ~/.zshrc so Codex panes resume:"
    log "            $line"
    missing=1
  fi
done
[ "$missing" -eq 0 ] && log "[ok]      ~/.zshrc aliases"
log "Approve the Rex hook with /hooks in each Codex profile if Codex asks."
