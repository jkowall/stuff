#!/usr/bin/env bash
# Offline tests for system/rex: installer idempotence and backups, agy hook
# registration, and the Codex wrappers' CODEX_HOME handling. Uses a temp HOME and stub rex/codex commands.
#
#   bash system/rex/tests/test-install.sh
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
fails=0
check() { if eval "$2"; then echo "ok   $1"; else echo "FAIL $1"; fails=$((fails + 1)); fi; }

export HOME="$TMP/home" XDG_CONFIG_HOME=""
unset XDG_CONFIG_HOME CODEX_HOME CLAUDE_CONFIG_DIR OSC7577_TOKEN
mkdir -p "$HOME/.claude-personal" "$HOME/.gemini/config" "$TMP/bin"
echo '{"other": {"Stop": []}}' > "$HOME/.gemini/config/hooks.json"
cat > "$TMP/bin/rex" <<EOF
#!/usr/bin/env bash
echo "\$* CLAUDE_CONFIG_DIR=\${CLAUDE_CONFIG_DIR:-} CODEX_HOME=\${CODEX_HOME:-}" >> "$TMP/rex.log"
EOF
cat > "$TMP/bin/codex" <<'EOF'
#!/usr/bin/env bash
echo "CODEX_HOME=${CODEX_HOME:-} args=$*"
EOF
chmod +x "$TMP/bin/rex" "$TMP/bin/codex"
export PATH="$TMP/bin:$PATH"

out1="$(bash "$HERE/install.sh")"
check "installs init.lua"         "cmp -s '$HERE/init.lua' '$HOME/.config/rex/init.lua'"
check "installs helper"           "cmp -s '$HERE/rex-codex-resume.sh' '$HOME/.local/lib/rex-codex-resume.sh'"
check "wrappers are executable"   "[ -x '$HOME/.local/bin/codex-work' ] && [ -x '$HOME/.local/bin/codex-personal' ]"
check "installs agy hook"        "[ -x '$HOME/.local/lib/agy-rex-hook.sh' ]"
check "registers agy hooks"       "python3 -c 'import json,sys;d=json.load(open(sys.argv[1]));assert d[\"rex\"][\"PreInvocation\"][0][\"command\"].endswith(\" report\")' '$HOME/.gemini/config/hooks.json'"
check "keeps other agy hooks"     "grep -q '\"other\"' '$HOME/.gemini/config/hooks.json'"
check "runs config check"         "grep -q '^config check' '$TMP/rex.log'"
check "skill setup for work"      "grep -q '^skill setup CLAUDE_CONFIG_DIR= CODEX_HOME=\$' '$TMP/rex.log'"
check "skill setup for personal"  "grep -q 'skill setup CLAUDE_CONFIG_DIR=$HOME/.claude-personal CODEX_HOME=$HOME/.codex-personal' '$TMP/rex.log'"
check "reports missing aliases"   "grep -q \"alias codex='codex-work'\" <<<\"\$out1\""

out2="$(bash "$HERE/install.sh")"
check "second run changes nothing" "! grep -qE '^\[(install|backup)\]' <<<\"\$out2\""

echo "-- local edit" >> "$HOME/.config/rex/init.lua"
bash "$HERE/install.sh" >/dev/null
check "backs up a changed file"   "ls '$HOME/.config/rex/' | grep -q '^init.lua.bak-'"
check "restores repo version"     "cmp -s '$HERE/init.lua' '$HOME/.config/rex/init.lua'"

printf "alias codex='codex-work'\nalias codexp='codex-personal'\n" > "$HOME/.zshrc"
out3="$(bash "$HERE/install.sh")"
check "accepts present aliases"   "grep -q 'zshrc aliases' <<<\"\$out3\""

check "personal wrapper sets CODEX_HOME" \
  "[ \"\$('$HOME/.local/bin/codex-personal' resume)\" = 'CODEX_HOME=$HOME/.codex-personal args=resume' ]"
check "work wrapper clears CODEX_HOME" \
  "[ \"\$(CODEX_HOME=/elsewhere '$HOME/.local/bin/codex-work' exec x)\" = 'CODEX_HOME= args=exec x' ]"

check "agy hook is silent outside Rex" \
  "[ \"\$(echo '{}' | env -u REX_BLOCK '$HOME/.local/lib/agy-rex-hook.sh')\" = '{}' ]"
check "agy report mode injects nothing" \
  "[ \"\$(echo '{}' | REX_BLOCK=b '$HOME/.local/lib/agy-rex-hook.sh' report)\" = '{}' ]"

[ "$fails" -eq 0 ] && echo "all passed" || { echo "$fails failed"; exit 1; }
