#!/bin/bash

# SYNOPSIS
#     Weekly package update script for Homebrew, Mac App Store, Claude Code, MacUpdater, npm, pipx, and rustup on macOS.
# DESCRIPTION
#     Updates packages and apps from Homebrew, Mac App Store (via mas), Anthropic's native Claude Code updater,
#     MacUpdater, npm, pipx, and rustup-managed Rust toolchains.
#     Logs all output to a timestamped file and shows desktop notifications.

# ============================================================================
# CONFIGURATION
# ============================================================================

set -o pipefail

# launchd provides a minimal PATH, so include common package manager locations.
# Keep channel-managed CLIs outside Homebrew so formula/cask upgrades cannot replace them.
NPM_CHANNEL_PREFIX="${HOME}/.local"
export HOMEBREW_NO_ENV_HINTS=1
export PATH="${NPM_CHANNEL_PREFIX}/bin:/opt/homebrew/opt/node@24/bin:/usr/local/opt/node@24/bin:/opt/homebrew/bin:/opt/homebrew/sbin:/usr/local/bin:/usr/local/sbin:/usr/bin:/bin:/usr/sbin:/sbin"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
LOG_DIR="$(dirname "$SCRIPT_DIR")/logs"
SCRIPT_NAME="$(basename "${BASH_SOURCE[0]}" .sh)"
MACHINE_NAME="$(hostname)"
TIMESTAMP="$(date +%Y-%m-%d_%H-%M)"
LOG_FILE="${LOG_DIR}/${SCRIPT_NAME}_${MACHINE_NAME}_${TIMESTAMP}.log"
INTERACTIVE_MODE=0
PENDING_ONLY=0
PENDING_FILE="${SCRIPT_DIR}/pending-interactive-update"
# Read by the catch-up job (see Setup-PackageUpdateTasks_Mac.sh) to detect a missed weekly run.
LAST_RUN_STAMP="${SCRIPT_DIR}/last-run-started"
MACUPDATER_CLIENT="/Applications/MacUpdater.app/Contents/Resources/macupdater_client"
MACUPDATER_SCAN_TIMEOUT_SECONDS=120
MACUPDATER_APP_TIMEOUT_SECONDS=900
CLAUDE_CODE_BINARY="${CLAUDE_CODE_BINARY:-${HOME}/.local/bin/claude}"
CLAUDE_DESKTOP_APP="${CLAUDE_DESKTOP_APP:-/Applications/Claude.app}"
BREW_UPDATE_MAX_ATTEMPTS=2
BREW_UPDATE_RETRY_DELAY_SECONDS=15
# Per-command timeouts in seconds. 0 (or a non-number) disables the timeout.
# UPDATE_COMMAND_TIMEOUT_SECONDS applies to every external update command; a set value also governs brew upgrade.
BREW_UPGRADE_TIMEOUT_SECONDS="${BREW_UPGRADE_TIMEOUT_SECONDS:-${UPDATE_COMMAND_TIMEOUT_SECONDS:-7200}}"
UPDATE_COMMAND_TIMEOUT_SECONDS="${UPDATE_COMMAND_TIMEOUT_SECONDS:-1800}"
# Each cask upgrades separately, so one stuck installer cannot use up the whole brew upgrade budget.
BREW_CASK_UPGRADE_TIMEOUT_SECONDS="${BREW_CASK_UPGRADE_TIMEOUT_SECONDS:-1200}"
RUN_WITH_TIMEOUT_KILL_GRACE_SECONDS=10
UPDATE_LOCK_FILE="/tmp/${SCRIPT_NAME}.${UID}.lock"
NPM_GENERIC_ALLOWED_SCRIPTS="@github/keytar,node-pty,pnpm"
NPM_CHANNEL_PACKAGES=(
    "@openai/codex@alpha"
)

ORIGINAL_ARGS=("$@")

while [[ $# -gt 0 ]]; do
    case "$1" in
        --interactive)
            INTERACTIVE_MODE=1
            shift
            ;;
        --interactive-run)
            INTERACTIVE_MODE=1
            shift
            ;;
        --run-pending)
            INTERACTIVE_MODE=1
            PENDING_ONLY=1
            shift
            ;;
        *)
            break
            ;;
    esac
done

# Status tracking
BREW_STATUS="Skipped"
MAS_STATUS="Skipped"
MACUPDATER_STATUS="Skipped"
NPM_STATUS="Skipped"
CLAUDE_CODE_STATUS="Skipped"
CLAUDE_DESKTOP_STATUS="Skipped"
PIP_STATUS="Skipped"
PIPX_STATUS="Skipped"
RUSTUP_STATUS="Skipped"
LOG_CLEANUP_STATUS="Skipped"

# Outdated apps MacUpdater cannot update: one "name<TAB>installed<TAB>newest<TAB>path<TAB>hint" line each.
MACUPDATER_MANUAL_COUNT=0
MACUPDATER_MANUAL_ENTRIES=""
# Per-phase summary text for the last-run JSON, filled by run_phase.
BREW_MESSAGE=""
MAS_MESSAGE=""
MACUPDATER_MESSAGE=""
NPM_MESSAGE=""
CLAUDE_CODE_MESSAGE=""
CLAUDE_DESKTOP_MESSAGE=""
PIP_MESSAGE=""
PIPX_MESSAGE=""
RUSTUP_MESSAGE=""
LOG_CLEANUP_MESSAGE=""
LAST_NOTABLE_MESSAGE=""
LAST_INFO_MESSAGE=""
RUN_STARTED_UTC=""

# ============================================================================
# HELPER FUNCTIONS
# ============================================================================

log() {
    local level="$1"
    local message="$2"
    local timestamp=$(date "+%Y-%m-%d %H:%M:%S")
    local log_entry="[$timestamp] [$level] $message"

    case "$level" in
        Success|Warning|Error) LAST_NOTABLE_MESSAGE="$message" ;;
        Info)
            case "$message" in
                ===*) ;;
                *) LAST_INFO_MESSAGE="$message" ;;
            esac
            ;;
    esac

    if [ -t 1 ]; then
        local color=""
        case "$level" in
            "Info")    color="\033[37m" ;; # White
            "Success") color="\033[32m" ;; # Green
            "Warning") color="\033[33m" ;; # Yellow
            "Error")   color="\033[31m" ;; # Red
        esac
        printf '%b\n' "${color}${log_entry}\033[0m"
    else
        printf '%s\n' "$log_entry"
    fi

    printf '%s\n' "$log_entry" >> "$LOG_FILE"
}

# The log can live in a OneDrive folder (when run from the repo copy). Once OneDrive starts syncing a changed file,
# writes through a descriptor that was already open fail with "Operation timed out", so `tee -a` or a long-lived
# `2>>"$LOG_FILE"` silently drops command output. Every log write therefore opens the file just for that write.

# Like `tee -a "$LOG_FILE"`: copies stdin to stdout and appends each line to the log.
tee_to_log() {
    local line
    while IFS= read -r line || [ -n "$line" ]; do
        printf '%s\n' "$line"
        printf '%s\n' "$line" >> "$LOG_FILE" 2>/dev/null || true
    done
}

# Runs a command with stdout untouched and stderr appended to the log after it finishes.
# Stderr is staged in a local temp file so the log is never held open while the command runs.
run_with_stderr_logged() {
    local stderr_file=""
    if ! stderr_file="$(mktemp -t update-all-packages-stderr)"; then
        "$@" 2>>"$LOG_FILE"
        return $?
    fi

    local command_status=0
    "$@" 2>"$stderr_file" || command_status=$?
    if [ -s "$stderr_file" ]; then
        cat "$stderr_file" >> "$LOG_FILE" 2>/dev/null || true
    fi
    rm -f "$stderr_file"
    return "$command_status"
}

is_data_saver_active() {
    # Check if Low Data Mode is enabled via the macOS Network framework.
    # Returns 0 (true) if constrained/Low Data Mode, 1 (false) otherwise.
    swift - 2>/dev/null <<'SWIFT'
import Network
import Foundation
let semaphore = DispatchSemaphore(value: 0)
let monitor = NWPathMonitor()
var isConstrained = false
monitor.pathUpdateHandler = { path in
    isConstrained = path.isConstrained
    semaphore.signal()
}
monitor.start(queue: DispatchQueue.global())
_ = semaphore.wait(timeout: .now() + 5)
monitor.cancel()
    exit(isConstrained ? 0 : 1)
SWIFT
}

mark_pending_interactive_run() {
    if ! {
        printf 'created_at=%s\n' "$(date '+%Y-%m-%d %H:%M:%S %Z')"
        printf 'script=%s\n' "$0"
        printf 'log=%s\n' "$LOG_FILE"
    } > "$PENDING_FILE"; then
        log "Error" "Unable to save pending interactive update marker: $PENDING_FILE"
        return 1
    fi

    log "Warning" "Saved pending interactive update marker: $PENDING_FILE"
}

clear_pending_interactive_run() {
    if [ -f "$PENDING_FILE" ]; then
        if ! rm -f "$PENDING_FILE"; then
            log "Error" "Unable to clear pending interactive update marker: $PENDING_FILE"
            return 1
        fi
        log "Info" "Cleared pending interactive update marker: $PENDING_FILE"
    fi
}

launch_interactive_terminal() {
    if [ "$INTERACTIVE_MODE" -ne 1 ]; then
        return 0
    fi

    if [ -t 0 ] || [ -t 1 ]; then
        if ! clear_pending_interactive_run; then
            return 1
        fi
        return 0
    fi

    local script_path
    script_path="${SCRIPT_DIR}/$(basename "${BASH_SOURCE[0]}")"
    local terminal_cmd
    terminal_cmd="bash '${script_path}' --interactive-run"

    # A run waiting on its sudo prompt holds the lock; opening another Terminal would only leave an idle window.
    # Keep the pending marker so the retry job tries again once that run is gone.
    if [ -e "$UPDATE_LOCK_FILE" ] && ! /usr/bin/lockf -s -t 0 "$UPDATE_LOCK_FILE" /usr/bin/true \
        && ! clear_orphaned_update_lock; then
        log "Info" "Another package update run is already active. Not opening another Terminal."
        exit 0
    fi

    log "Info" "Interactive mode requested. Relaunching in Terminal for user interaction."

    if ! /usr/bin/osascript <<OSA
with timeout of 30 seconds
    tell application "Terminal"
        activate
        do script "${terminal_cmd}"
    end tell
end timeout
OSA
    then
        log "Error" "Failed to launch Terminal for interactive update run."
        mark_pending_interactive_run
        return 1
    fi

    exit 0
}

# launchd runs a cached copy because it cannot read OneDrive (TCC). Refresh that copy on every run: prefer the
# local OneDrive copy (includes unpushed edits; readable from Terminal), else GitHub (works under launchd too).
UPDATER_SOURCE_URL="${UPDATER_SOURCE_URL:-https://raw.githubusercontent.com/jkowall/stuff/main/system/macos/Update-AllPackages_Mac.sh}"
UPDATER_SOURCE_PATHS=(
    "${HOME}/Library/CloudStorage/OneDrive-Personal/Stuff/system/macos/Update-AllPackages_Mac.sh"
    "${HOME}/OneDrive/Stuff/system/macos/Update-AllPackages_Mac.sh"
)

refresh_cached_script() {
    [ -z "${UPDATER_REFRESHED:-}" ] || return 0
    # Running from the repo itself rather than the cached copy: nothing to refresh.
    [ ! -f "${SCRIPT_DIR}/Setup-PackageUpdateTasks_Mac.sh" ] || return 0

    local self candidate source="" tmp
    self="${SCRIPT_DIR}/$(basename "${BASH_SOURCE[0]}")"
    tmp="$(mktemp "${SCRIPT_DIR}/.updater-refresh.XXXXXX")" || return 0

    for candidate in "${UPDATER_SOURCE_PATHS[@]}"; do
        if cp "$candidate" "$tmp" 2>/dev/null; then
            source="$candidate"
            break
        fi
    done
    if [ -z "$source" ] && curl -fsSL --max-time 30 -o "$tmp" "$UPDATER_SOURCE_URL" 2>/dev/null; then
        source="$UPDATER_SOURCE_URL"
    fi

    if [ -z "$source" ] || ! /bin/bash -n "$tmp" 2>/dev/null || ! grep -q "PACKAGE UPDATE STARTED" "$tmp"; then
        rm -f "$tmp"
        log "Warning" "Could not refresh cached updater from OneDrive or GitHub. Running cached copy."
        return 0
    fi
    if cmp -s "$tmp" "$self"; then
        rm -f "$tmp"
        return 0
    fi

    # Rename over the cached copy so a run already executing the old file keeps reading its original inode.
    chmod 755 "$tmp"
    if mv -f "$tmp" "$self"; then
        log "Info" "Cached updater refreshed from $source. Restarting on the new version."
        UPDATER_REFRESHED=1 exec /bin/bash "$self" "${ORIGINAL_ARGS[@]}"
    fi
    rm -f "$tmp"
    log "Warning" "Could not replace cached updater at $self. Running cached copy."
}

show_notification() {
    local title="$1"
    local message="$2"

    # macOS native notification via AppleScript
    osascript - "$title" "$message" <<'OSA'
on run argv
    display notification (item 2 of argv) with title (item 1 of argv)
end run
OSA
}

kill_process_tree() {
    local signal="$1"
    local parent_pid="$2"
    local child_pid

    for child_pid in $(pgrep -P "$parent_pid" 2>/dev/null); do
        kill_process_tree "$signal" "$child_pid"
    done
    kill "-${signal}" "$parent_pid" 2>/dev/null || true
}

# Runs a command with a wall-clock limit. Output passes through untouched; exit status 124 means it timed out
# (the timeout notice goes to stderr so callers that merge 2>&1 into tee_to_log capture it). Uses gtimeout/timeout
# when present, otherwise a polling watchdog that kills the command and all its descendants.
# Seconds of 0 or a non-number runs the command without a limit.
run_with_timeout() {
    local timeout_seconds="$1"
    shift

    if [[ ! "$timeout_seconds" =~ ^[0-9]+$ ]] || [ "$timeout_seconds" -eq 0 ]; then
        "$@"
        return $?
    fi

    # GNU timeout moves the command to a background process group, which breaks tty prompts (e.g. sudo in
    # interactive mode). Use it only when there is no tty; otherwise the watchdog keeps the command in the foreground.
    local timeout_bin=""
    if [ "${RUN_WITH_TIMEOUT_FORCE_PORTABLE:-0}" -ne 1 ] && [ ! -t 0 ]; then
        timeout_bin="$(command -v gtimeout || command -v timeout || true)"
    fi

    local command_status=0
    if [ -n "$timeout_bin" ]; then
        "$timeout_bin" "--kill-after=${RUN_WITH_TIMEOUT_KILL_GRACE_SECONDS}" "$timeout_seconds" "$@"
        command_status=$?
        # GNU timeout exits 137 when it had to escalate to KILL after TERM was ignored
        if [ "$command_status" -eq 137 ]; then
            command_status=124
        fi
    else
        "$@" <&0 &
        local command_pid=$!
        local ticks=0
        local limit_ticks=$((timeout_seconds * 5))
        local timed_out=0

        while kill -0 "$command_pid" 2>/dev/null; do
            if [ "$ticks" -ge "$limit_ticks" ]; then
                timed_out=1
                kill_process_tree TERM "$command_pid"
                local grace_ticks=0
                local grace_limit=$((RUN_WITH_TIMEOUT_KILL_GRACE_SECONDS * 5))
                while kill -0 "$command_pid" 2>/dev/null && [ "$grace_ticks" -lt "$grace_limit" ]; do
                    sleep 0.2
                    grace_ticks=$((grace_ticks + 1))
                done
                if kill -0 "$command_pid" 2>/dev/null; then
                    kill_process_tree KILL "$command_pid"
                fi
                break
            fi
            sleep 0.2
            ticks=$((ticks + 1))
        done

        wait "$command_pid" 2>/dev/null
        command_status=$?
        if [ "$timed_out" -eq 1 ]; then
            command_status=124
        fi
    fi

    if [ "$command_status" -eq 124 ]; then
        printf '[%s] [Warning] Command timed out after %ss: %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$timeout_seconds" "$*" >&2
    fi
    return "$command_status"
}

run_logged_with_timeout() {
    local timeout_seconds="$1"
    shift

    run_with_timeout "$timeout_seconds" "$@" 2>&1 | tee_to_log
    return "${PIPESTATUS[0]}"
}

run_phase() {
    local message_var="$1"
    shift

    LAST_NOTABLE_MESSAGE=""
    LAST_INFO_MESSAGE=""
    "$@"
    local phase_status=$?
    printf -v "$message_var" '%s' "${LAST_NOTABLE_MESSAGE:-$LAST_INFO_MESSAGE}"
    return "$phase_status"
}

# The lock is a flock on fd 9, which every process the run starts inherits. A daemon started during a run (e.g.
# `op daemon` from the 1password-cli cask upgrade) keeps that fd and holds the lock after the run ends, so every
# later run would skip as a duplicate. When no holder is an updater run, replace the lock file: flock locks the
# inode, so the orphan keeps a lock on a deleted file that blocks nothing. Returns 0 if it replaced the file.
clear_orphaned_update_lock() {
    [ -e "$UPDATE_LOCK_FILE" ] || return 1
    local pid command holders=""
    for pid in $(lsof -t "$UPDATE_LOCK_FILE" 2>/dev/null); do
        command="$(ps -o command= -p "$pid" 2>/dev/null)" || continue
        case "$command" in
            *"${SCRIPT_NAME}"*) return 1 ;;
        esac
        holders="${holders:+${holders}, }${pid} ($(ps -o comm= -p "$pid" 2>/dev/null | sed 's#.*/##'))"
    done
    [ -n "$holders" ] || return 1
    log "Warning" "Package update lock is held only by processes outside any update run: ${holders}. Replacing the lock file."
    rm -f "$UPDATE_LOCK_FILE"
}

acquire_update_lock() {
    exec 9>"$UPDATE_LOCK_FILE"
    local open_status=$?
    if [ "$open_status" -ne 0 ]; then
        log "Error" "Unable to open package update lock: $UPDATE_LOCK_FILE"
        return 1
    fi

    /usr/bin/lockf -s -t 0 9
    local lock_status=$?
    case "$lock_status" in
        0)
            return 0
            ;;
        75)
            exec 9>&-
            if [ -z "${UPDATE_LOCK_RETRIED:-}" ] && clear_orphaned_update_lock; then
                UPDATE_LOCK_RETRIED=1
                acquire_update_lock
                return $?
            fi
            log "Warning" "Another package update run is already active. Skipping this run."
            return 2
            ;;
        *)
            exec 9>&-
            log "Error" "Unable to acquire package update lock: $UPDATE_LOCK_FILE"
            return 1
            ;;
    esac
}

# Prints one tab-separated line per installed cask that needs attention:
#   stale    <token>  <app names>                 Homebrew records it, but its app is gone (removed by hand)
#   current  <token>  <app version>               outdated per Homebrew, but the app already updated itself
#   upgrade  <token>  <installed> <latest>        upgrade it
# Arguments: `brew outdated --cask --greedy-auto-updates --json=v2` file, `brew info --cask --installed --json=v2` file.
plan_brew_cask_upgrades() {
    python3 - "$1" "$2" "${BREW_CASK_APP_DIRS:-/Applications:${HOME}/Applications}" <<'PY'
import json
import os
import plistlib
import sys

outdated_path, info_path, app_dirs = sys.argv[1], sys.argv[2], sys.argv[3].split(":")
with open(outdated_path, encoding="utf-8") as f:
    outdated = json.load(f).get("casks", [])
with open(info_path, encoding="utf-8") as f:
    installed = json.load(f).get("casks", [])


def app_names(cask):
    names = []
    for artifact in cask.get("artifacts", []):
        if not isinstance(artifact, dict):
            continue
        for entry in artifact.get("app", []):
            if isinstance(entry, str):
                names.append(os.path.basename(entry))
            elif isinstance(entry, dict) and entry.get("target"):
                names.append(os.path.basename(entry["target"]))
    return names


def find_app(name):
    for app_dir in app_dirs:
        path = os.path.join(app_dir, name)
        if os.path.isdir(path):
            return path
    return None


def bundle_version(path):
    try:
        with open(os.path.join(path, "Contents", "Info.plist"), "rb") as f:
            return str(plistlib.load(f).get("CFBundleShortVersionString") or "")
    except (OSError, plistlib.InvalidFileException, ValueError):
        return ""


apps_by_token = {cask.get("token"): app_names(cask) for cask in installed}
stale = set()
for token, names in apps_by_token.items():
    if names and not any(find_app(name) for name in names):
        stale.add(token)
        print("\t".join(["stale", token, ", ".join(names)]))

for cask in outdated:
    token = cask.get("name") or cask.get("token") or ""
    if not token or token in stale:
        continue
    latest = str(cask.get("current_version") or "")
    installed_versions = cask.get("installed_versions") or [""]
    names = apps_by_token.get(token, [])
    paths = [p for p in (find_app(n) for n in names) if p]
    app_version = bundle_version(paths[0]) if paths else ""
    if app_version and app_version == latest.split(",")[0]:
        print("\t".join(["current", token, app_version]))
        continue
    print("\t".join(["upgrade", token, str(installed_versions[-1]).split(",")[0], latest.split(",")[0]]))
PY
}

# Casks upgrade one at a time with their own limit, so one stuck installer (or one waiting on a dialog) is named in
# the log and cannot hold up the rest. --greedy-auto-updates includes apps that have their own updater, because those
# updaters stall (Brave fell five major versions behind while Homebrew skipped it).
# Returns 0 when clean, 1 for warnings (failed upgrades, stale casks), 2 when an upgrade timed out.
upgrade_brew_casks() {
    local outdated_file=""
    local info_file=""
    outdated_file="$(mktemp "${TMPDIR:-/tmp}/brew-outdated.XXXXXX")" || return 1
    info_file="$(mktemp "${TMPDIR:-/tmp}/brew-info.XXXXXX")" || { rm -f "$outdated_file"; return 1; }

    local plan=""
    if ! run_with_stderr_logged run_with_timeout "$UPDATE_COMMAND_TIMEOUT_SECONDS" brew outdated --cask --greedy-auto-updates --json=v2 > "$outdated_file" ||
        ! run_with_stderr_logged run_with_timeout "$UPDATE_COMMAND_TIMEOUT_SECONDS" brew info --cask --installed --json=v2 > "$info_file" ||
        ! plan="$(run_with_stderr_logged plan_brew_cask_upgrades "$outdated_file" "$info_file")"; then
        rm -f "$outdated_file" "$info_file"
        log "Warning" "Unable to work out which Homebrew casks need upgrading."
        return 1
    fi
    rm -f "$outdated_file" "$info_file"

    local result=0
    local upgraded=0
    local failed=0
    local action=""
    local token=""
    local detail=""
    local latest=""
    local cask_rc=0
    # Read the plan on fd 3 so brew keeps the terminal as stdin. Otherwise run_with_timeout sees no tty and uses
    # timeout(1), whose background process group gets brew killed by SIGHUP at the sudo prompt.
    while IFS=$'\t' read -r action token detail latest <&3; do
        case "$action" in
            stale)
                result=$(( result > 1 ? result : 1 ))
                log "Warning" "Homebrew still records cask '${token}', but ${detail} is gone. Not upgrading it; remove the record with: brew uninstall --cask ${token}"
                ;;
            current)
                log "Info" "Cask ${token} is already ${detail} through its own updater. Skipping."
                ;;
            upgrade)
                log "Info" "Running: brew upgrade --cask --greedy-auto-updates ${token} (${detail} -> ${latest})"
                cask_rc=0
                run_logged_with_timeout "$BREW_CASK_UPGRADE_TIMEOUT_SECONDS" brew upgrade --cask --greedy-auto-updates "$token" || cask_rc=$?
                if [ "$cask_rc" -eq 0 ]; then
                    upgraded=$((upgraded + 1))
                elif [ "$cask_rc" -eq 124 ]; then
                    failed=$((failed + 1))
                    result=2
                    log "Error" "Cask ${token} upgrade timed out after ${BREW_CASK_UPGRADE_TIMEOUT_SECONDS}s."
                else
                    failed=$((failed + 1))
                    result=$(( result > 1 ? result : 1 ))
                    log "Warning" "Cask ${token} upgrade failed (it may need sudo: run the updater with --interactive)."
                fi
                ;;
        esac
    done 3<<< "$plan"

    log "Info" "Homebrew casks: ${upgraded} upgraded, ${failed} failed."
    return "$result"
}

update_brew() {
    if ! command -v brew >/dev/null 2>&1; then
        log "Warning" "Homebrew not found. Skipping."
        return
    fi

    log "Info" "============================================================"
    log "Info" "STARTING HOMEBREW UPDATES"
    log "Info" "============================================================"

    local brew_update_succeeded=0
    local brew_update_attempt=1
    local brew_rc=0
    local brew_timed_out=0
    while [ "$brew_update_attempt" -le "$BREW_UPDATE_MAX_ATTEMPTS" ]; do
        log "Info" "Running: brew update (attempt ${brew_update_attempt}/${BREW_UPDATE_MAX_ATTEMPTS})"
        brew_rc=0
        run_logged_with_timeout "$UPDATE_COMMAND_TIMEOUT_SECONDS" brew update || brew_rc=$?
        if [ "$brew_rc" -eq 0 ]; then
            brew_update_succeeded=1
            break
        fi

        # A hang is not a transient network error, so do not retry it.
        if [ "$brew_rc" -eq 124 ]; then
            brew_timed_out=1
            break
        fi

        if [ "$brew_update_attempt" -lt "$BREW_UPDATE_MAX_ATTEMPTS" ]; then
            log "Warning" "Brew update failed; retrying once in ${BREW_UPDATE_RETRY_DELAY_SECONDS} seconds in case the network is still recovering."
            sleep "$BREW_UPDATE_RETRY_DELAY_SECONDS"
        fi
        brew_update_attempt=$((brew_update_attempt + 1))
    done

    if [ "$brew_update_succeeded" -ne 1 ]; then
        BREW_STATUS="Error"
        if [ "$brew_timed_out" -eq 1 ]; then
            log "Error" "Brew update timed out after ${UPDATE_COMMAND_TIMEOUT_SECONDS}s."
        else
            log "Error" "Brew update failed after ${BREW_UPDATE_MAX_ATTEMPTS} attempts."
        fi
        return
    fi

    local brew_warning=0

    # brew block-buffers its output into a pipe, so a hang shows nothing in the log. Record what is outdated
    # first, so a stuck run still says which package it was working on.
    log "Info" "Outdated Homebrew packages (casks include self-updating apps):"
    run_logged_with_timeout "$UPDATE_COMMAND_TIMEOUT_SECONDS" brew outdated --verbose --greedy-auto-updates || true

    log "Info" "Running: brew upgrade --formula"
    brew_rc=0
    run_logged_with_timeout "$BREW_UPGRADE_TIMEOUT_SECONDS" brew upgrade --formula || brew_rc=$?
    if [ "$brew_rc" -ne 0 ]; then
        if [ "$brew_rc" -eq 124 ]; then
            BREW_STATUS="Error"
            log "Error" "Brew formula upgrade timed out after ${BREW_UPGRADE_TIMEOUT_SECONDS}s."
        else
            BREW_STATUS="Warning"
            log "Warning" "Brew formula upgrade encountered issues."
        fi
        return
    fi

    local brew_error=0
    local cask_result=0
    upgrade_brew_casks || cask_result=$?
    case "$cask_result" in
        0) ;;
        2) brew_error=1 ;;
        *) brew_warning=1 ;;
    esac

    log "Info" "Running: brew cleanup"
    brew_rc=0
    run_logged_with_timeout "$UPDATE_COMMAND_TIMEOUT_SECONDS" brew cleanup || brew_rc=$?
    if [ "$brew_rc" -eq 124 ]; then
        BREW_STATUS="Error"
        log "Error" "Brew cleanup timed out after ${UPDATE_COMMAND_TIMEOUT_SECONDS}s."
        return
    elif [ "$brew_rc" -ne 0 ]; then
        brew_warning=1
        log "Warning" "Brew cleanup encountered issues."
    fi

    if [ "$brew_error" -eq 1 ]; then
        BREW_STATUS="Error"
        log "Error" "Homebrew updates completed, but a cask upgrade timed out."
    elif [ "$brew_warning" -eq 0 ]; then
        BREW_STATUS="Success"
        log "Success" "Homebrew updates completed successfully"
    else
        BREW_STATUS="Warning"
        log "Warning" "Homebrew updates completed with one or more warnings."
    fi
}

update_claude_code() {
    if [ ! -x "$CLAUDE_CODE_BINARY" ]; then
        log "Info" "Anthropic-native Claude Code not found at ${CLAUDE_CODE_BINARY}. Skipping."
        return 0
    fi

    log "Info" "============================================================"
    log "Info" "STARTING CLAUDE CODE UPDATE"
    log "Info" "============================================================"

    local current_version=""
    current_version="$(run_with_stderr_logged "$CLAUDE_CODE_BINARY" --version)" || true
    if [ -n "$current_version" ]; then
        current_version="${current_version%%$'\n'*}"
        log "Info" "Current Claude Code: $current_version"
    fi

    log "Info" "Running: ${CLAUDE_CODE_BINARY} update"
    local claude_rc=0
    run_logged_with_timeout "$UPDATE_COMMAND_TIMEOUT_SECONDS" "$CLAUDE_CODE_BINARY" update || claude_rc=$?
    if [ "$claude_rc" -eq 124 ]; then
        CLAUDE_CODE_STATUS="Error"
        log "Error" "Claude Code native update timed out after ${UPDATE_COMMAND_TIMEOUT_SECONDS}s."
        return 1
    elif [ "$claude_rc" -ne 0 ]; then
        CLAUDE_CODE_STATUS="Warning"
        log "Warning" "Claude Code native update encountered issues."
        return 1
    fi

    local updated_version=""
    if ! updated_version="$(run_with_stderr_logged "$CLAUDE_CODE_BINARY" --version)" || [ -z "$updated_version" ]; then
        CLAUDE_CODE_STATUS="Warning"
        log "Warning" "Claude Code updated, but version verification failed."
        return 1
    fi

    updated_version="${updated_version%%$'\n'*}"
    CLAUDE_CODE_STATUS="Success"
    log "Success" "Claude Code is current on the configured release channel: $updated_version"
}

update_or_audit_claude_desktop() {
    if command -v brew >/dev/null 2>&1 && brew list --cask claude >/dev/null 2>&1; then
        log "Info" "Running: brew upgrade --cask --greedy-auto-updates claude"
        local desktop_rc=0
        run_logged_with_timeout "$UPDATE_COMMAND_TIMEOUT_SECONDS" brew upgrade --cask --greedy-auto-updates claude || desktop_rc=$?
        if [ "$desktop_rc" -eq 0 ]; then
            CLAUDE_DESKTOP_STATUS="Success"
            log "Success" "Claude Desktop is up-to-date through Homebrew."
            return 0
        fi

        if [ "$desktop_rc" -eq 124 ]; then
            CLAUDE_DESKTOP_STATUS="Error"
            log "Error" "Claude Desktop Homebrew update timed out after ${UPDATE_COMMAND_TIMEOUT_SECONDS}s."
        else
            CLAUDE_DESKTOP_STATUS="Warning"
            log "Warning" "Claude Desktop Homebrew update encountered issues."
        fi
        return 1
    fi

    if [ ! -d "$CLAUDE_DESKTOP_APP" ]; then
        log "Info" "Claude Desktop is not installed. Skipping."
        return 0
    fi

    local desktop_version="unknown"
    desktop_version="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "${CLAUDE_DESKTOP_APP}/Contents/Info.plist" 2>/dev/null)" || desktop_version="unknown"

    local desktop_auto_updates_disabled=""
    desktop_auto_updates_disabled="$(/usr/bin/defaults read com.anthropic.claudefordesktop disableAutoUpdates 2>/dev/null)" || true
    case "$desktop_auto_updates_disabled" in
        1|true|TRUE|yes|YES)
            CLAUDE_DESKTOP_STATUS="Warning"
            log "Warning" "Claude Desktop ${desktop_version} is installed, but its vendor auto-updater is disabled."
            return 1
            ;;
    esac

    CLAUDE_DESKTOP_STATUS="Auto-update"
    log "Info" "Claude Desktop ${desktop_version} uses Anthropic's built-in auto-updater; no supported headless update command is available."
}

update_mas() {
    if ! command -v mas >/dev/null 2>&1; then
        log "Info" "mas (Mac App Store CLI) not installed. Skipping."
        return
    fi

    log "Info" "============================================================"
    log "Info" "STARTING MAC APP STORE UPDATES"
    log "Info" "============================================================"

    # mas escalates with sudo. Wait for the password however long it takes, keeping the pending marker so a
    # reboot or closed Terminal re-launches the update later instead of silently skipping the App Store.
    if ! sudo -n true 2>/dev/null; then
        if [ ! -t 0 ]; then
            MAS_STATUS="Warning"
            log "Warning" "No sudo credentials and no terminal to prompt on. Skipping mas upgrade."
            return
        fi
        mark_pending_interactive_run || true
        log "Info" "Waiting for sudo password (mas upgrade). A pending retry stays queued until it is entered."
        if ! sudo -v; then
            MAS_STATUS="Warning"
            log "Warning" "sudo authentication failed. Skipping mas upgrade; the pending retry stays queued."
            return
        fi
        clear_pending_interactive_run || true
    fi

    log "Info" "Running: mas upgrade"
    local mas_rc=0
    run_logged_with_timeout "$UPDATE_COMMAND_TIMEOUT_SECONDS" mas upgrade || mas_rc=$?
    if [ "$mas_rc" -eq 0 ]; then
        MAS_STATUS="Success"
        log "Success" "App Store updates completed successfully"
    elif [ "$mas_rc" -eq 124 ]; then
        MAS_STATUS="Error"
        log "Error" "mas upgrade timed out after ${UPDATE_COMMAND_TIMEOUT_SECONDS}s."
    else
        MAS_STATUS="Warning"
        log "Warning" "mas upgrade encountered issues (or no updates available)."
    fi
}

# Suggests how to get a manual MacUpdater app onto Homebrew. Cask tokens follow Homebrew's naming convention
# ("iStat Menus" -> istat-menus); a match only counts when that cask installs the same .app.
homebrew_hint_for_app() {
    local app_name="$1"
    local app_path="$2"
    local fallback="Update it from the vendor."

    if ! command -v brew >/dev/null 2>&1; then
        printf '%s\n' "$fallback"
        return 0
    fi

    local token=""
    token="$(printf '%s' "$app_name" | tr '[:upper:]' '[:lower:]' | sed -e 's/[^a-z0-9.+]\{1,\}/-/g' -e 's/^-//' -e 's/-$//')"
    local info_json=""
    if [ -z "$token" ] || ! info_json="$(HOMEBREW_NO_AUTO_UPDATE=1 run_with_timeout 60 brew info --cask --json=v2 "$token" 2>/dev/null)"; then
        printf '%s\n' "$fallback"
        return 0
    fi

    BREW_CASK_INFO="$info_json" python3 - "$token" "$app_path" "$fallback" <<'PY' || printf '%s\n' "$fallback"
import json
import os
import plistlib
import sys

token, app_path, fallback = sys.argv[1:4]
cask = json.loads(os.environ["BREW_CASK_INFO"])["casks"][0]
apps = []
for artifact in cask.get("artifacts", []):
    if isinstance(artifact, dict):
        for entry in artifact.get("app", []):
            target = entry if isinstance(entry, str) else (entry or {}).get("target", "")
            if target:
                apps.append(os.path.basename(target))
app_file = os.path.basename(app_path)
# .pkg-based casks list no .app, so fall back to the cask's display name.
if app_file not in apps and os.path.splitext(app_file)[0] not in (cask.get("name") or []):
    print(fallback)
    sys.exit(0)

latest = str(cask.get("version") or "").split(",")[0]
recorded = str(cask.get("installed") or "").split(",")[0]
if not recorded:
    print(f"Homebrew has it: brew install --cask --force {token} replaces it with {latest} and keeps it updated.")
    sys.exit(0)
if recorded != latest:
    print(f"Managed by Homebrew cask {token}; the next run upgrades it to {latest}.")
    sys.exit(0)

try:
    with open(os.path.join(app_path, "Contents", "Info.plist"), "rb") as f:
        app_version = str(plistlib.load(f).get("CFBundleShortVersionString") or "")
except (OSError, plistlib.InvalidFileException, ValueError):
    app_version = ""
if app_version and app_version != latest:
    # Usually an app adopted into Homebrew at an old version: Homebrew believes it is current.
    print(f"Homebrew cask {token} lists {latest} but the app is {app_version}; run: brew reinstall --cask {token}")
else:
    print(f"Managed by Homebrew cask {token}, which does not have this version yet.")
PY
}

update_macupdater_apps() {
    if [ ! -x "$MACUPDATER_CLIENT" ]; then
        log "Info" "MacUpdater CLI not found. Skipping."
        return
    fi

    log "Info" "============================================================"
    log "Info" "STARTING MACUPDATER APP UPDATES"
    log "Info" "============================================================"

    local scan_warning=0
    log "Info" "Running: macupdater_client scan --outdated --quiet"
    if run_logged_with_timeout "$MACUPDATER_SCAN_TIMEOUT_SECONDS" "$MACUPDATER_CLIENT" scan --outdated --quiet; then
        log "Success" "MacUpdater scan completed successfully"
    else
        scan_warning=1
        log "Warning" "MacUpdater live scan failed. Falling back to cached MacUpdater app list."
    fi

    local list_file
    list_file="$(mktemp "${TMPDIR:-/tmp}/macupdater-list.XXXXXX")" || {
        MACUPDATER_STATUS="Error"
        log "Error" "Unable to create temporary file for MacUpdater app list."
        return
    }

    if ! run_with_stderr_logged run_with_timeout "$MACUPDATER_SCAN_TIMEOUT_SECONDS" "$MACUPDATER_CLIENT" list --hide-uptodate-apps --hide-mas-apps --json --quiet > "$list_file"; then
        MACUPDATER_STATUS="Warning"
        log "Warning" "MacUpdater app list failed or timed out."
        rm -f "$list_file"
        return
    fi

    local app_counts
    if ! app_counts="$(run_with_stderr_logged python3 - "$list_file" <<'PY'
import json
import sys

with open(sys.argv[1], "r", encoding="utf-8") as f:
    data = json.load(f)

if not isinstance(data, dict) or not isinstance(data.get("apps"), list):
    raise ValueError("MacUpdater JSON does not contain an apps list")
if any(not isinstance(app, dict) for app in data["apps"]):
    raise ValueError("MacUpdater JSON contains an invalid app entry")

auto_apps = [
    app for app in data.get("apps", [])
    if app.get("outdated") and app.get("auto_updatable") and app.get("installed_path")
]
manual_apps = [
    app for app in data.get("apps", [])
    if app.get("outdated") and not app.get("auto_updatable") and app.get("installed_path")
]
print(f"{len(auto_apps)}\t{len(manual_apps)}")
PY
)"; then
        MACUPDATER_STATUS="Warning"
        log "Warning" "Unable to parse or validate the MacUpdater JSON app list."
        rm -f "$list_file"
        return
    fi

    local app_count=""
    local manual_count=""
    IFS=$'\t' read -r app_count manual_count <<< "$app_counts"
    if [[ ! "$app_count" =~ ^[0-9]+$ || ! "$manual_count" =~ ^[0-9]+$ ]]; then
        MACUPDATER_STATUS="Warning"
        log "Warning" "MacUpdater returned invalid app counts after JSON parsing."
        rm -f "$list_file"
        return
    fi

    MACUPDATER_MANUAL_COUNT="$manual_count"
    MACUPDATER_MANUAL_ENTRIES=""
    if [ "$manual_count" -gt 0 ]; then
        log "Warning" "MacUpdater found $manual_count outdated non-auto-updatable app(s) that need manual or vendor-specific updates."
        local manual_lines=""
        local manual_hint=""
        manual_lines="$(python3 - "$list_file" <<'PY'
import json
import sys

with open(sys.argv[1], "r", encoding="utf-8") as f:
    data = json.load(f)

for app in data.get("apps", []):
    if app.get("outdated") and not app.get("auto_updatable") and app.get("installed_path"):
        print("\t".join([
            str(app.get("name") or ""),
            str(app.get("installed_version") or ""),
            str(app.get("newest_version") or ""),
            str(app.get("installed_path") or ""),
        ]))
PY
)" || manual_lines=""
        while IFS=$'\t' read -r app_name installed_version newest_version app_path; do
            [ -n "$app_name" ] || continue
            manual_hint="$(homebrew_hint_for_app "$app_name" "$app_path")"
            log "Warning" "Manual MacUpdater update remains: ${app_name} (${installed_version} -> ${newest_version}) at ${app_path}. ${manual_hint}"
            MACUPDATER_MANUAL_ENTRIES+="${app_name}"$'\t'"${installed_version}"$'\t'"${newest_version}"$'\t'"${app_path}"$'\t'"${manual_hint}"$'\n'
        done <<< "$manual_lines"
    fi

    if [ "$app_count" -eq 0 ]; then
        if [ "$manual_count" -gt 0 ]; then
            MACUPDATER_STATUS="Warning"
            log "Warning" "MacUpdater found no auto-updatable non-MAS app updates, but manual updates remain."
        elif [ "$scan_warning" -eq 1 ]; then
            MACUPDATER_STATUS="Warning"
            log "Warning" "MacUpdater cached data found no non-MAS app updates, but the live scan failed."
        else
            MACUPDATER_STATUS="Success"
            log "Success" "MacUpdater found no non-MAS app updates."
        fi
        rm -f "$list_file"
        return
    fi

    log "Info" "MacUpdater found $app_count auto-updatable non-MAS app update(s)."
    log "Info" "Running apps may be skipped by MacUpdater; they will not be force-quit by this script."

    local updates_file
    updates_file="$(mktemp "${TMPDIR:-/tmp}/macupdater-updates.XXXXXX")" || {
        MACUPDATER_STATUS="Error"
        log "Error" "Unable to create temporary file for MacUpdater updates."
        rm -f "$list_file"
        return
    }

    if ! run_with_stderr_logged python3 - "$list_file" > "$updates_file" <<'PY'
import json
import sys

with open(sys.argv[1], "r", encoding="utf-8") as f:
    data = json.load(f)

for app in data.get("apps", []):
    if app.get("outdated") and app.get("auto_updatable") and app.get("installed_path"):
        print("\t".join([
            str(app.get("name") or ""),
            str(app.get("installed_version") or ""),
            str(app.get("newest_version") or ""),
            str(app.get("installed_path") or ""),
        ]))
PY
    then
        MACUPDATER_STATUS="Warning"
        log "Warning" "Unable to prepare the parsed MacUpdater update list."
        rm -f "$list_file" "$updates_file"
        return
    fi

    local updated=0
    local failed=0
    local app_name=""
    local installed_version=""
    local newest_version=""
    local app_path=""

    while IFS=$'\t' read -r app_name installed_version newest_version app_path; do
        [ -n "$app_path" ] || continue
        log "Info" "MacUpdater updating: ${app_name} (${installed_version} -> ${newest_version}) at ${app_path}"

        if run_logged_with_timeout "$MACUPDATER_APP_TIMEOUT_SECONDS" "$MACUPDATER_CLIENT" update --quiet "$app_path"; then
            updated=$((updated + 1))
            log "Success" "MacUpdater update completed for: ${app_name}"
        else
            failed=$((failed + 1))
            log "Warning" "MacUpdater update failed or was skipped for: ${app_name}"
        fi
    done < "$updates_file"

    rm -f "$list_file" "$updates_file"

    if [ "$failed" -gt 0 ] || [ "$manual_count" -gt 0 ] || [ "$scan_warning" -eq 1 ]; then
        MACUPDATER_STATUS="Warning"
        log "Warning" "MacUpdater completed with $updated updated, $failed failed/skipped, $manual_count manual update(s), and live-scan warning=$scan_warning."
    else
        MACUPDATER_STATUS="Success"
        log "Success" "MacUpdater completed successfully ($updated updated)."
    fi
}

get_npm_installed_version() {
    local prefix="$1"
    local package_name="$2"

    run_with_stderr_logged npm list -g --prefix "$prefix" "$package_name" --depth=0 --json | run_with_stderr_logged python3 -c '
import json
import sys

data = json.load(sys.stdin)
print(data.get("dependencies", {}).get(sys.argv[1], {}).get("version", ""))
' "$package_name"
}

# A second copy of a channel package in another npm prefix (Homebrew node or an nvm
# version) is never updated here, because the generic loop skips managed packages, and
# nvm puts its bin first on interactive PATHs. The stale copy then shadows the channel
# binary in terminals. Warn rather than uninstall: the other prefix belongs to the user.
warn_shadowing_npm_channel_package() {
    local package_name="$1"
    local nvm_dir="${NVM_DIR:-${HOME}/.nvm}"
    local default_prefix=""
    default_prefix="$(npm prefix -g 2>/dev/null)" || default_prefix=""

    local found=0
    local prefix manifest stale_version
    for prefix in "$default_prefix" "$nvm_dir"/versions/node/*; do
        [ -n "$prefix" ] && [ -d "$prefix" ] || continue
        [ "$prefix" -ef "$NPM_CHANNEL_PREFIX" ] && continue
        manifest="${prefix}/lib/node_modules/${package_name}/package.json"
        [ -f "$manifest" ] || continue
        stale_version="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("version", ""))' "$manifest" 2>/dev/null)" || stale_version=""
        log "Warning" "Unmanaged copy of ${package_name}@${stale_version:-unknown} in ${prefix} can shadow ${NPM_CHANNEL_PREFIX}/bin on PATH. Remove it with: ${prefix}/bin/npm uninstall -g ${package_name}"
        found=1
    done

    [ "$found" -eq 0 ]
}

verify_npm_channel_package() {
    local package_name="$1"
    local expected_version="$2"
    local binary_path="$3"
    local installed_version=""
    local version_output=""

    installed_version="$(get_npm_installed_version "$NPM_CHANNEL_PREFIX" "$package_name")" || true
    if [ "$installed_version" != "$expected_version" ]; then
        log "Warning" "NPM channel package version verification failed for ${package_name}: expected ${expected_version}, found ${installed_version:-missing}."
        return 1
    fi

    if [ ! -x "$binary_path" ]; then
        log "Warning" "NPM channel executable is missing or not executable: $binary_path"
        return 1
    fi

    if ! version_output="$("$binary_path" --version 2>&1)" || [ -z "$version_output" ]; then
        log "Warning" "NPM channel executable health check failed: $binary_path --version"
        return 1
    fi

    if [[ "$version_output" != *"$expected_version"* ]]; then
        log "Warning" "NPM channel executable version verification failed for ${package_name}: expected ${expected_version}, output was ${version_output}."
        return 1
    fi

    version_output="${version_output%%$'\n'*}"
    log "Info" "Verified NPM channel package ${package_name}@${installed_version}; executable reports: ${version_output}"
    return 0
}

# Interactive Codex sessions run through a per-CODEX_HOME app-server daemon with its own pinned copy of the
# CLI, so the npm update alone leaves it on the old version (and the server hides newer models from it).
# Re-pin each daemon that differs from the CLI. This restarts the daemon and interrupts running Codex work.
CODEX_DAEMON_HOMES=("${HOME}/.codex" "${HOME}/.codex-personal")

sync_codex_daemons() {
    local binary_path="$1"
    local cli_version="$2"
    local failed=0 home daemon_version

    for home in "${CODEX_DAEMON_HOMES[@]}"; do
        [ -d "${home}/packages/app-server-daemon" ] || continue
        daemon_version="$(CODEX_HOME="$home" run_with_timeout 60 "$binary_path" app-server daemon version 2>/dev/null \
            | sed -n 's/.*"managedCodexVersion":"\([^"]*\)".*/\1/p')" || true
        if [ "$daemon_version" = "$cli_version" ]; then
            continue
        fi
        log "Info" "Re-pinning Codex app-server daemon in ${home} from ${daemon_version:-unknown} to ${cli_version}"
        if CODEX_HOME="$home" run_logged_with_timeout "$UPDATE_COMMAND_TIMEOUT_SECONDS" \
            "$binary_path" app-server daemon update --from-cli -y >/dev/null; then
            log "Success" "Codex app-server daemon in ${home} pinned to ${cli_version}"
        else
            failed=1
            log "Warning" "Codex app-server daemon update failed in ${home}"
        fi
    done
    return "$failed"
}

update_npm() {
    if ! command -v npm >/dev/null 2>&1; then
        log "Info" "NPM not installed. Skipping."
        return
    fi

    log "Info" "============================================================"
    log "Info" "STARTING NPM GLOBAL UPDATES"
    log "Info" "============================================================"

    log "Info" "Checking for outdated NPM packages..."
    # npm outdated exits with 1 if packages are outdated
    local outdated_json=""
    local outdated_rc=0
    outdated_json=$(run_with_stderr_logged run_with_timeout "$UPDATE_COMMAND_TIMEOUT_SECONDS" npm outdated -g --json) || outdated_rc=$?
    if [ "$outdated_rc" -eq 124 ]; then
        NPM_STATUS="Error"
        log "Error" "npm outdated timed out after ${UPDATE_COMMAND_TIMEOUT_SECONDS}s."
        return
    fi

    if ! OUTDATED=$(python3 -c '
import json
import sys

data = json.load(sys.stdin)
if "error" in data:
    raise ValueError("npm outdated returned an error")

managed_packages = {
    package_spec.rsplit("@", 1)[0]
    for package_spec in sys.argv[1:]
}
managed_packages.add("npm")
managed_packages.add("@anthropic-ai/claude-code")

for package, versions in data.items():
    if package in managed_packages:
        continue
    if isinstance(versions, dict) and versions.get("latest"):
        print("{}@{}".format(package, versions["latest"]))
' "${NPM_CHANNEL_PACKAGES[@]}" <<< "$outdated_json"); then
        NPM_STATUS="Warning"
        log "Warning" "Unable to parse the NPM outdated package list."
        return
    fi

    local package_args=()
    if [ -n "$OUTDATED" ]; then
        while IFS= read -r package_spec; do
            [ -n "$package_spec" ] && package_args+=("$package_spec")
        done <<< "$OUTDATED"
    fi

    local attempted=0
    local failed=0
    local timed_out=0
    local install_rc=0
    local package_spec
    for package_spec in "${package_args[@]}"; do
        attempted=$((attempted + 1))
        log "Info" "Updating NPM global package: $package_spec"
        install_rc=0
        run_logged_with_timeout "$UPDATE_COMMAND_TIMEOUT_SECONDS" npm install -g --strict-allow-scripts --allow-scripts="$NPM_GENERIC_ALLOWED_SCRIPTS" "$package_spec" || install_rc=$?
        if [ "$install_rc" -eq 0 ]; then
            log "Success" "NPM global package updated: $package_spec"
        else
            failed=$((failed + 1))
            if [ "$install_rc" -eq 124 ]; then
                timed_out=1
                log "Error" "NPM global package update timed out after ${UPDATE_COMMAND_TIMEOUT_SECONDS}s: $package_spec"
            else
                log "Warning" "NPM global package update failed: $package_spec"
            fi
        fi
    done

    # npm install --prefix lstat()s <prefix>/lib and fails with ENOENT when only bin exists.
    if ! mkdir -p "${NPM_CHANNEL_PREFIX}/bin" "${NPM_CHANNEL_PREFIX}/lib"; then
        NPM_STATUS="Warning"
        log "Warning" "Unable to create NPM channel prefix: $NPM_CHANNEL_PREFIX"
        return
    fi

    for package_spec in "${NPM_CHANNEL_PACKAGES[@]}"; do
        local package_name="${package_spec%@*}"
        local binary_name=""
        case "$package_name" in
            "@openai/codex") binary_name="codex" ;;
            *)
                failed=$((failed + 1))
                log "Warning" "No executable health check is configured for NPM channel package: $package_name"
                continue
                ;;
        esac

        if ! warn_shadowing_npm_channel_package "$package_name"; then
            failed=$((failed + 1))
        fi

        local current_version=""
        current_version="$(get_npm_installed_version "$NPM_CHANNEL_PREFIX" "$package_name")" || true

        local channel_version=""
        local view_rc=0
        channel_version=$(run_with_stderr_logged run_with_timeout "$UPDATE_COMMAND_TIMEOUT_SECONDS" npm view "$package_spec" version) || view_rc=$?
        if [ "$view_rc" -ne 0 ]; then
            failed=$((failed + 1))
            if [ "$view_rc" -eq 124 ]; then
                timed_out=1
                log "Error" "Resolving NPM release channel timed out after ${UPDATE_COMMAND_TIMEOUT_SECONDS}s: $package_spec"
            else
                log "Warning" "Unable to resolve NPM release channel: $package_spec"
            fi
            continue
        fi

        local binary_path="${NPM_CHANNEL_PREFIX}/bin/${binary_name}"
        if [ "$current_version" = "$channel_version" ] \
            && verify_npm_channel_package "$package_name" "$channel_version" "$binary_path"; then
            log "Success" "NPM channel package is current and healthy: ${package_name}@${channel_version}"
            if [ "$package_name" = "@openai/codex" ] && ! sync_codex_daemons "$binary_path" "$channel_version"; then
                failed=$((failed + 1))
            fi
            continue
        fi

        attempted=$((attempted + 1))
        log "Info" "Updating NPM channel package in ${NPM_CHANNEL_PREFIX}: $package_spec"
        install_rc=0
        run_logged_with_timeout "$UPDATE_COMMAND_TIMEOUT_SECONDS" npm install -g --prefix "$NPM_CHANNEL_PREFIX" --strict-allow-scripts "$package_spec" || install_rc=$?
        if [ "$install_rc" -eq 0 ] \
            && verify_npm_channel_package "$package_name" "$channel_version" "$binary_path"; then
            log "Success" "NPM channel package updated and verified: ${package_name}@${channel_version}"
            if [ "$package_name" = "@openai/codex" ] && ! sync_codex_daemons "$binary_path" "$channel_version"; then
                failed=$((failed + 1))
            fi
        else
            failed=$((failed + 1))
            if [ "$install_rc" -eq 124 ]; then
                timed_out=1
                log "Error" "NPM channel package update timed out after ${UPDATE_COMMAND_TIMEOUT_SECONDS}s: $package_spec"
            else
                log "Warning" "NPM channel package update or verification failed: $package_spec"
            fi
        fi
    done

    if [ "$timed_out" -eq 1 ]; then
        NPM_STATUS="Error"
        log "Error" "NPM updates timed out; $failed failure(s)."
    elif [ "$failed" -gt 0 ]; then
        NPM_STATUS="Warning"
        log "Warning" "NPM updates completed with $failed failure(s)."
    elif [ "$attempted" -gt 0 ]; then
        NPM_STATUS="Success"
        log "Success" "NPM global updates completed successfully"
    else
        NPM_STATUS="Success"
        log "Success" "NPM global packages are already up-to-date"
    fi
}

update_pip() {
    if ! command -v pip3 >/dev/null 2>&1; then
        log "Info" "pip3 not installed. Skipping."
        PIP_STATUS="Skipped"
        return
    fi

    log "Info" "============================================================"
    log "Info" "STARTING PIP UPDATES"
    log "Info" "============================================================"

    log "Info" "Skipping bulk pip package updates to avoid managed-environment dependency conflicts."
    log "Info" "Use pipx directly for app/tool updates when available."
    PIP_STATUS="Skipped"
}

update_uv_tools() {
    log "Info" "============================================================"
    log "Info" "STARTING UV TOOL UPDATES"
    log "Info" "============================================================"

    log "Info" "Running: uv tool upgrade --all"
    local uv_rc=0
    run_logged_with_timeout "$UPDATE_COMMAND_TIMEOUT_SECONDS" uv tool upgrade --all || uv_rc=$?
    if [ "$uv_rc" -eq 0 ]; then
        PIPX_STATUS="Success"
        log "Success" "uv tool upgrades completed successfully"
    elif [ "$uv_rc" -eq 124 ]; then
        PIPX_STATUS="Error"
        log "Error" "uv tool upgrade --all timed out after ${UPDATE_COMMAND_TIMEOUT_SECONDS}s."
    else
        PIPX_STATUS="Warning"
        log "Warning" "uv tool upgrade --all encountered issues."
    fi
}

update_pipx() {
    if ! command -v pipx >/dev/null 2>&1; then
        if command -v uv >/dev/null 2>&1; then
            log "Info" "pipx not installed. Falling back to uv tools."
            update_uv_tools
            return
        fi
        log "Info" "pipx and uv not installed. Skipping."
        return
    fi

    log "Info" "============================================================"
    log "Info" "STARTING PIPX UPDATES"
    log "Info" "============================================================"

    log "Info" "Running: pipx upgrade-all"
    local pipx_rc=0
    run_logged_with_timeout "$UPDATE_COMMAND_TIMEOUT_SECONDS" pipx upgrade-all || pipx_rc=$?
    if [ "$pipx_rc" -eq 0 ]; then
        PIPX_STATUS="Success"
        log "Success" "pipx upgrades completed successfully"
    elif [ "$pipx_rc" -eq 124 ]; then
        PIPX_STATUS="Error"
        log "Error" "pipx upgrade-all timed out after ${UPDATE_COMMAND_TIMEOUT_SECONDS}s."
    else
        PIPX_STATUS="Warning"
        log "Warning" "pipx upgrade-all encountered issues."
    fi
}

update_rustup() {
    if ! command -v rustup >/dev/null 2>&1; then
        log "Info" "rustup not installed. Skipping."
        return
    fi

    log "Info" "============================================================"
    log "Info" "STARTING RUSTUP UPDATES"
    log "Info" "============================================================"

    log "Info" "Checking for rustup and toolchain updates..."
    local check_output=""
    local check_status=0
    check_output="$(run_with_timeout "$UPDATE_COMMAND_TIMEOUT_SECONDS" rustup check 2>&1)"
    check_status=$?
    printf '%s\n' "$check_output" | tee_to_log

    if [ "$check_status" -eq 124 ]; then
        RUSTUP_STATUS="Error"
        log "Error" "rustup check timed out after ${UPDATE_COMMAND_TIMEOUT_SECONDS}s."
        return
    fi

    if echo "$check_output" | grep -qi "update available"; then
        log "Info" "Running: rustup update"
        local rustup_rc=0
        run_logged_with_timeout "$UPDATE_COMMAND_TIMEOUT_SECONDS" rustup update || rustup_rc=$?
        if [ "$rustup_rc" -eq 0 ]; then
            RUSTUP_STATUS="Success"
            log "Success" "rustup updates completed successfully"
        elif [ "$rustup_rc" -eq 124 ]; then
            RUSTUP_STATUS="Error"
            log "Error" "rustup update timed out after ${UPDATE_COMMAND_TIMEOUT_SECONDS}s."
        else
            RUSTUP_STATUS="Warning"
            log "Warning" "rustup update encountered issues."
        fi
    else
        if [ "$check_status" -ne 0 ]; then
            RUSTUP_STATUS="Warning"
            log "Warning" "rustup check encountered issues."
            return
        fi

        RUSTUP_STATUS="Success"
        log "Success" "Rust toolchains are already up-to-date"
    fi
}

show_summary() {
    echo ""
    log "Info" "============================================================"
    log "Info" "UPDATE SUMMARY"
    log "Info" "============================================================"

    local has_errors=0
    local has_warnings=0
    local summary_lines=(
        "Homebrew:  $BREW_STATUS"
        "App Store: $MAS_STATUS"
        "MacUpdater: $MACUPDATER_STATUS"
        "NPM:       $NPM_STATUS"
        "Claude Code: $CLAUDE_CODE_STATUS"
        "Claude Desktop: $CLAUDE_DESKTOP_STATUS"
        "PIP:       $PIP_STATUS"
        "PIPX:      $PIPX_STATUS"
        "Rustup:    $RUSTUP_STATUS"
        "Log cleanup: $LOG_CLEANUP_STATUS"
    )
    local statuses=(
        "$BREW_STATUS"
        "$MAS_STATUS"
        "$MACUPDATER_STATUS"
        "$NPM_STATUS"
        "$CLAUDE_CODE_STATUS"
        "$CLAUDE_DESKTOP_STATUS"
        "$PIP_STATUS"
        "$PIPX_STATUS"
        "$RUSTUP_STATUS"
        "$LOG_CLEANUP_STATUS"
    )
    local summary_message
    local status

    if [ "$MACUPDATER_MANUAL_COUNT" -gt 0 ] 2>/dev/null; then
        summary_lines+=("Manual app updates: $MACUPDATER_MANUAL_COUNT (see log)")
    fi

    printf '%s\n' "${summary_lines[@]}" | tee_to_log
    summary_message="$(printf '%s\n' "${summary_lines[@]}")"

    for status in "${statuses[@]}"; do
        case "$status" in
            "Error") has_errors=1 ;;
            "Warning") has_warnings=1 ;;
        esac
    done

    log "Info" "============================================================"
    log "Info" "Log file saved to: $LOG_FILE"

    if [ "$has_errors" -eq 1 ]; then
        log "Error" "Package updates completed with errors."
        show_notification "Package Updates Completed with Errors" "$summary_message" || true
        return 1
    elif [ "$has_warnings" -eq 1 ]; then
        log "Warning" "Package updates completed with warnings."
        show_notification "Package Updates Completed with Warnings" "$summary_message" || true
        return 2
    else
        log "Success" "Package updates completed cleanly."
        show_notification "Package Updates Complete" "$summary_message" || true
        return 0
    fi
}

cleanup_logs() {
    log "Info" "Cleaning up old log files (keeping most recent 3)..."

    local log_files=()
    local log_file
    for log_file in "${LOG_DIR}/${SCRIPT_NAME}_${MACHINE_NAME}_"*.log; do
        [ -f "$log_file" ] && log_files+=("$log_file")
    done

    while [ "${#log_files[@]}" -gt 3 ]; do
        local oldest_log="${log_files[0]}"
        for log_file in "${log_files[@]}"; do
            if [ "$log_file" -ot "$oldest_log" ]; then
                oldest_log="$log_file"
            fi
        done

        if ! rm -f -- "$oldest_log"; then
            LOG_CLEANUP_STATUS="Warning"
            log "Warning" "Unable to remove old updater log: $oldest_log"
            return
        fi

        local remaining_logs=()
        for log_file in "${log_files[@]}"; do
            if [ "$log_file" != "$oldest_log" ]; then
                remaining_logs+=("$log_file")
            fi
        done
        log_files=("${remaining_logs[@]}")
    done

    LOG_CLEANUP_STATUS="Success"
}

file_sha256() {
    if command -v shasum >/dev/null 2>&1; then
        shasum -a 256 "$1" | awk '{print $1}'
    elif command -v sha256sum >/dev/null 2>&1; then
        sha256sum "$1" | awk '{print $1}'
    else
        return 1
    fi
}

# Mirrors the Windows updater's *_last-run.json so all platforms can be checked the same way.
write_last_run_json() {
    local exit_code="$1"
    local started_utc="$2"
    local completed_utc="$3"
    local output_path="${LOG_DIR}/${SCRIPT_NAME}_${MACHINE_NAME}_last-run.json"
    local source_path="${SCRIPT_DIR}/${SCRIPT_NAME}.sh"
    local source_sha256=""
    local outcome="error"

    case "$exit_code" in
        0) outcome="clean" ;;
        2) outcome="warning" ;;
    esac
    source_sha256="$(file_sha256 "$source_path" 2>/dev/null)" || source_sha256=""

    if ! MACUPDATER_MANUAL_ENTRIES="$MACUPDATER_MANUAL_ENTRIES" run_with_stderr_logged python3 - "$output_path" "$SCRIPT_NAME" "$MACHINE_NAME" "$started_utc" "$completed_utc" \
        "$exit_code" "$outcome" "$LOG_FILE" "$source_path" "$source_sha256" \
        "Brew" "$BREW_STATUS" "$BREW_MESSAGE" \
        "Mas" "$MAS_STATUS" "$MAS_MESSAGE" \
        "MacUpdater" "$MACUPDATER_STATUS" "$MACUPDATER_MESSAGE" \
        "Npm" "$NPM_STATUS" "$NPM_MESSAGE" \
        "ClaudeCode" "$CLAUDE_CODE_STATUS" "$CLAUDE_CODE_MESSAGE" \
        "ClaudeDesktop" "$CLAUDE_DESKTOP_STATUS" "$CLAUDE_DESKTOP_MESSAGE" \
        "Pip" "$PIP_STATUS" "$PIP_MESSAGE" \
        "Pipx" "$PIPX_STATUS" "$PIPX_MESSAGE" \
        "Rustup" "$RUSTUP_STATUS" "$RUSTUP_MESSAGE" \
        "LogCleanup" "$LOG_CLEANUP_STATUS" "$LOG_CLEANUP_MESSAGE" \
        <<'PY'
import json
import os
import sys

args = sys.argv[1:]
(path, script, machine, started, completed, exit_code, outcome, log_file,
 source_path, source_sha256) = args[:10]
phase_args = args[10:]

document = {
    "schemaVersion": 1,
    "script": script,
    "machine": machine,
    "startedAtUtc": started,
    "updatesCompletedAtUtc": completed,
    "exitCode": int(exit_code),
    "outcome": outcome,
    "logFile": log_file,
    "source": {"path": source_path, "sha256": source_sha256},
    "phases": {
        phase_args[i]: {"status": phase_args[i + 1], "message": phase_args[i + 2]}
        for i in range(0, len(phase_args), 3)
    },
    "manualUpdates": [
        dict(zip(("name", "installedVersion", "newestVersion", "path", "hint"), line.split("\t")))
        for line in os.environ.get("MACUPDATER_MANUAL_ENTRIES", "").splitlines()
        if line.count("\t") == 4
    ],
}

temp_path = path + ".tmp"
with open(temp_path, "w", encoding="utf-8") as f:
    json.dump(document, f, indent=4, ensure_ascii=False)
    f.write("\n")
os.replace(temp_path, path)
PY
    then
        log "Warning" "Unable to write last-run status file: $output_path"
        return 1
    fi
}

# ============================================================================
# MAIN EXECUTION
# ============================================================================

main() {
# Ensure log directory exists
if ! mkdir -p "$LOG_DIR"; then
    printf 'Error: unable to create log directory: %s\n' "$LOG_DIR" >&2
    exit 1
fi

if [ "$PENDING_ONLY" -eq 1 ] && [ ! -f "$PENDING_FILE" ]; then
    exit 0
fi

# Ensure log file exists
if ! touch "$LOG_FILE"; then
    printf 'Error: unable to create log file: %s\n' "$LOG_FILE" >&2
    exit 1
fi

log "Info" "============================================================"
log "Info" "PACKAGE UPDATE STARTED (User=$(whoami))"
log "Info" "Script Directory: $SCRIPT_DIR"
log "Info" "Log File: $LOG_FILE"
log "Info" "============================================================"

refresh_cached_script

if ! launch_interactive_terminal; then
    log "Error" "Interactive launch failed."
    exit 1
fi

# Check for Data Saver / Low Data Mode
if is_data_saver_active; then
    log "Warning" "Low Data Mode (Data Saver) detected. Skipping auto updates to conserve data."
    show_notification "Package Updates Skipped" "Low Data Mode detected. Updates deferred to save data."
    exit 0
fi

acquire_update_lock
LOCK_STATUS=$?
if [ "$LOCK_STATUS" -ne 0 ]; then
    if [ "$LOCK_STATUS" -eq 2 ]; then
        if [ "$INTERACTIVE_MODE" -eq 1 ]; then
            if ! mark_pending_interactive_run; then
                LOCK_STATUS=1
            fi
        fi
        if [ "$LOCK_STATUS" -eq 2 ]; then
            show_notification "Package Updates Already Running" "Skipped a duplicate package update run." || true
        else
            show_notification "Package Updates Could Not Start" "Another update is running, and the interactive retry could not be saved." || true
        fi
    else
        show_notification "Package Updates Could Not Start" "Unable to acquire the package update lock." || true
    fi
    exit "$LOCK_STATUS"
fi

RUN_STARTED_UTC="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
# Only the scheduled (cached) copy records runs; a manual run from the repo must not write into it.
if [ ! -f "${SCRIPT_DIR}/Setup-PackageUpdateTasks_Mac.sh" ]; then
    touch "$LAST_RUN_STAMP" 2>/dev/null || log "Warning" "Could not record run start in $LAST_RUN_STAMP."
fi

# Cleanup
run_phase LOG_CLEANUP_MESSAGE cleanup_logs

# Show start notification
show_notification "Package Updates" "Starting updates for Homebrew, App Store, Claude Code, MacUpdater, npm, pipx/uv, and rustup..."

# Run Updates
run_phase BREW_MESSAGE update_brew
run_phase CLAUDE_DESKTOP_MESSAGE update_or_audit_claude_desktop
run_phase MAS_MESSAGE update_mas
run_phase MACUPDATER_MESSAGE update_macupdater_apps
run_phase NPM_MESSAGE update_npm
run_phase CLAUDE_CODE_MESSAGE update_claude_code
run_phase PIP_MESSAGE update_pip
run_phase PIPX_MESSAGE update_pipx
run_phase RUSTUP_MESSAGE update_rustup
UPDATES_COMPLETED_UTC="$(date -u +%Y-%m-%dT%H:%M:%SZ)"

# Summary
show_summary
FINAL_EXIT_CODE=$?

write_last_run_json "$FINAL_EXIT_CODE" "$RUN_STARTED_UTC" "$UPDATES_COMPLETED_UTC" || true

echo ""
log "Info" "Update process completed."
if [ -t 0 ]; then
    read -r -p "Press Enter to close..."
fi

exit "$FINAL_EXIT_CODE"
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
    main "$@"
fi
