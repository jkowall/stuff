# Sourced by ~/.local/bin/codex-{work,personal}. When running inside a Rex pane,
# report "codex resume --last" via the Program Resume Protocol (OSC 7577) so Rex
# relaunches Codex in this pane, with the same CODEX_HOME, after a reboot or
# server restart. Rex only trusts a report whose pid is already running codex, so
# a background helper waits for the wrapper's exec before reporting.
# Spec: https://www.superlogical.com/rex/docs/build/program-resume.md
# Rule:  resume.trust.codex-last in ~/.config/rex/init.lua
rex_codex_report() {
  [ -n "${OSC7577_TOKEN:-}" ] || return 0
  case "${1:-}" in ""|-*|resume) ;; *) return 0 ;; esac   # interactive TUI only, not exec/login/etc.
  local pid=$$ token=$OSC7577_TOKEN dir=$PWD
  (
    b64() { printf '%s' "$1" | base64 | tr -d '\n'; }
    for _ in $(seq 1 50); do                               # up to ~5 s
      case "$(ps -o comm= -p "$pid" 2>/dev/null)" in */codex|codex) break ;; "") exit 0 ;; esac
      sleep 0.1
    done
    body="pid=$pid:time=$(date +%s):argv=$(b64 codex),$(b64 resume),$(b64 --last):cwd=$(b64 "$dir")"
    mac=$(printf '%s' "$body:$token" | shasum -a 256 | cut -d' ' -f1)
    printf '\033]7577;%s:mac=%s\033\\' "$body" "$mac" > /dev/tty 2>/dev/null
  ) </dev/null >/dev/null 2>&1 &
  disown 2>/dev/null || true
}
rex_codex_report "$@"
unset OSC7577_TOKEN
