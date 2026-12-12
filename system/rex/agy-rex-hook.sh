#!/bin/sh
# Antigravity CLI (agy) hook for Rex, registered in ~/.gemini/config/hooks.json:
#   SessionStart:  agy-rex-hook.sh          (report + inject context)
#   PreInvocation: agy-rex-hook.sh report   (report only; SessionStart does not fire when
#                                            a conversation is resumed with --conversation)
# 1. Reports "agy --conversation <id>" to Rex via the Program Resume Protocol (OSC 7577),
#    so the pane comes back in the same conversation after a reboot.
#    Spec: https://www.superlogical.com/rex/docs/build/program-resume.md
#    Rule: resume.trust.agy-conversation in ~/.config/rex/init.lua
# 2. Injects Rex's pane context (what `rex skill setup` gives Claude and Codex).
# agy runs hooks as its own children, so the hook shares the pane's tty and environment.
# Outside a Rex pane it prints {} and does nothing.
mode=${1:-start}
payload=$(cat)
[ -n "${REX_BLOCK:-}" ] || { echo '{}'; exit 0; }

json_get() { printf '%s' "$payload" | python3 -c 'import json,sys;print(json.load(sys.stdin).get(sys.argv[1],""))' "$1" 2>/dev/null; }

conv=$(json_get conversationId)
cwd=$(json_get cwd)
pid=$PPID
[ "$(ps -o comm= -p "$pid" 2>/dev/null)" = agy ] || pid=$(ps -o ppid= -p "$pid" | tr -d ' ')

if [ -n "${OSC7577_TOKEN:-}" ] && [ -n "$conv" ] && [ "$(ps -o comm= -p "$pid" 2>/dev/null)" = agy ]; then
  b64() { printf '%s' "$1" | base64 | tr -d '\n'; }
  body="pid=$pid:time=$(date +%s):argv=$(b64 agy),$(b64 --conversation),$(b64 "$conv")"
  [ -n "$cwd" ] && body="$body:cwd=$(b64 "$cwd")"
  mac=$(printf '%s' "$body:$OSC7577_TOKEN" | shasum -a 256 | cut -d' ' -f1)
  printf '\033]7577;%s:mac=%s\033\\' "$body" "$mac" > /dev/tty 2>/dev/null || true
fi

[ "$mode" = start ] || { echo '{}'; exit 0; }
# Follow the session-naming choice `rex skill setup` made for Claude: its hook passes
# --feature-session-naming=false when naming is off and no flag when it is on.
naming=$(grep -o -- '--feature-session-naming=[a-z]*' "${CLAUDE_CONFIG_DIR:-$HOME/.claude}/settings.json" 2>/dev/null | head -n 1)
rex __internal session-start --agent claude $naming </dev/null 2>/dev/null | python3 -c '
import json, sys
text = sys.stdin.read().strip()
print(json.dumps({"injectSteps": [{"systemMessage": {"systemMessage": text}}]} if text else {}))
' || echo '{}'
