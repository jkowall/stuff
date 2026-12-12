#!/bin/bash
#
# Small-settings backup, diff, and restore (macOS twin of settings_backup.ps1)
#
# Copies the settings files listed in a JSON manifest (shell, git, ssh config, AI CLI
# settings, terminal config) into a snapshot folder in the Private repo, where git
# keeps the history. Diff compares live files with the snapshot. Restore copies the
# snapshot back, saving each live file it replaces as <file>.pre-restore-<timestamp>.
# When the snapshot folder is in a git repo, Backup commits the snapshot folder only
# (other changes in the repo are left alone) and pushes. Signing follows the repo's
# own commit.gpgsign setting.
#
# Usage: settings_backup.sh [backup|diff|restore] [--config PATH] [--only NAME[,NAME]]
#                           [--dry-run] [--no-commit]
#
#   backup       Default. Copy changed live files into the snapshot, commit, push.
#   diff         Same / Changed / LiveMissing / SnapshotMissing / BothMissing per item.
#   restore      Copy the snapshot over live files that differ.
#   --config     Manifest path. Default: ~/Private/Configs/settings_backup_mac.json
#   --only       Limit the run to these item names (repeat or comma-separate).
#   --dry-run    Report what backup or restore would do; change nothing.
#   --no-commit  Backup copies files but does not commit or push.
#
# Runs on the macOS system bash 3.2. Needs python3, shasum, git.

set -uo pipefail

ACTION="backup"
CONFIG_PATH="${HOME}/Private/Configs/settings_backup_mac.json"
ONLY=""
DRY_RUN=0
NO_COMMIT=0

log() {
    printf '%s [%s] %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "${2:-INFO}" "$1" >&2
}

action_title() {
    case "$ACTION" in
        backup) printf 'Backup' ;;
        diff) printf 'Diff' ;;
        restore) printf 'Restore' ;;
    esac
}

die() {
    log "SETTINGS $(action_title | tr '[:lower:]' '[:upper:]') FAILED: $1" "ERROR"
    exit 1
}

usage() {
    sed -n '13,22p' "$0" | sed 's/^# \{0,1\}//' >&2
    exit 1
}

hash_or_empty() {
    if [ -f "$1" ]; then
        shasum -a 256 "$1" | awk '{print $1}'
    fi
}

# Runs git; on failure exits with git's own message
run_git() {
    local out
    if ! out=$(git "$@" 2>&1); then
        die "git $* failed: ${out}"
    fi
    printf '%s' "$out"
}

while [ $# -gt 0 ]; do
    case "$1" in
        backup|Backup|diff|Diff|restore|Restore)
            ACTION=$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]') ;;
        --config)
            [ $# -ge 2 ] || usage
            CONFIG_PATH="$2"; shift ;;
        --only)
            [ $# -ge 2 ] || usage
            ONLY="${ONLY}$(printf '%s' "$2" | tr ',' '\n')"$'\n'; shift ;;
        --dry-run) DRY_RUN=1 ;;
        --no-commit) NO_COMMIT=1 ;;
        -h|--help) usage ;;
        *) log "Unknown argument: $1" "ERROR"; usage ;;
    esac
    shift
done

# Validate the manifest and print the destination, then one "name<TAB>live<TAB>snapshot" line per item
MANIFEST=$(ONLY="$ONLY" python3 - "$CONFIG_PATH" 2>&1 <<'PY'
import json, os, re, sys

def fail(message):
    print(message)
    sys.exit(1)

path = sys.argv[1]
if not os.path.isfile(path):
    fail("Config file not found: %s" % path)
try:
    with open(path, encoding="utf-8-sig") as handle:
        config = json.load(handle)
except ValueError as error:
    fail("Invalid JSON in %s: %s" % (path, error))
if not isinstance(config, dict) or not config.get("Destination"):
    fail("Config is missing Destination")
if not config.get("Items"):
    fail("Config has no Items")

def expand(value):
    return os.path.expanduser(os.path.expandvars(value))

destination = expand(config["Destination"])
items = []
for item in config["Items"]:
    if not isinstance(item, dict) or not item.get("Name") or not item.get("Path"):
        fail("Every item needs Name and Path")
    if not re.match(r"^[A-Za-z0-9._-]+$", item["Name"]):
        fail("Invalid item name: %s" % item["Name"])
    live = expand(item["Path"])
    if "\t" in live or "\n" in live:
        fail("Invalid path for %s" % item["Name"])
    snapshot = os.path.join(destination, item["Name"], os.path.basename(live))
    items.append((item["Name"], live, snapshot))

names = [name for name, _, _ in items]
duplicates = sorted(set(name for name in names if names.count(name) > 1))
if duplicates:
    fail("Duplicate item names: %s" % ", ".join(duplicates))

only = [name.strip() for name in os.environ.get("ONLY", "").split("\n") if name.strip()]
if only:
    unknown = [name for name in only if name not in names]
    if unknown:
        fail("Unknown item(s): %s" % ", ".join(unknown))
    items = [item for item in items if item[0] in only]

print(destination)
for item in items:
    print("\t".join(item))
PY
) || die "$MANIFEST"

DESTINATION=$(printf '%s\n' "$MANIFEST" | head -n 1)
ITEMS=$(printf '%s\n' "$MANIFEST" | tail -n +2)
ITEM_COUNT=$(printf '%s' "$ITEMS" | grep -c . || true)

log "=== Settings $(action_title): ${ITEM_COUNT} item(s), snapshot ${DESTINATION} ==="
TIMESTAMP=$(date '+%Y%m%d_%H%M%S')

if [ "$ACTION" = "diff" ]; then
    printf '%-26s %-16s %s\n' "Name" "State" "Live"
fi

while IFS=$'\t' read -r NAME LIVE SNAPSHOT; do
    [ -n "$NAME" ] || continue
    LIVE_HASH=$(hash_or_empty "$LIVE")
    SNAP_HASH=$(hash_or_empty "$SNAPSHOT")

    case "$ACTION" in
        backup)
            if [ -z "$LIVE_HASH" ]; then log "${NAME}: not found, skipped (${LIVE})" "WARN"; continue; fi
            if [ "$LIVE_HASH" = "$SNAP_HASH" ]; then log "${NAME}: unchanged"; continue; fi
            if [ "$DRY_RUN" -eq 1 ]; then log "${NAME}: would save ${LIVE} to ${SNAPSHOT}"; continue; fi
            mkdir -p "$(dirname "$SNAPSHOT")" || die "cannot create $(dirname "$SNAPSHOT")"
            cp "$LIVE" "$SNAPSHOT" || die "cannot copy ${LIVE}"
            log "${NAME}: saved"
            ;;
        diff)
            if [ -z "$LIVE_HASH" ] && [ -z "$SNAP_HASH" ]; then STATE="BothMissing"
            elif [ -z "$SNAP_HASH" ]; then STATE="SnapshotMissing"
            elif [ -z "$LIVE_HASH" ]; then STATE="LiveMissing"
            elif [ "$LIVE_HASH" = "$SNAP_HASH" ]; then STATE="Same"
            else STATE="Changed"
            fi
            printf '%-26s %-16s %s\n' "$NAME" "$STATE" "$LIVE"
            ;;
        restore)
            if [ -z "$SNAP_HASH" ]; then log "${NAME}: no snapshot, skipped" "WARN"; continue; fi
            if [ "$LIVE_HASH" = "$SNAP_HASH" ]; then log "${NAME}: already matches snapshot"; continue; fi
            if [ "$DRY_RUN" -eq 1 ]; then log "${NAME}: would restore ${LIVE} from ${SNAPSHOT}"; continue; fi
            if [ -n "$LIVE_HASH" ]; then
                SAVED="${LIVE}.pre-restore-${TIMESTAMP}"
                cp -p "$LIVE" "$SAVED" || die "cannot save ${LIVE}"
                log "${NAME}: previous file saved as ${SAVED}"
            else
                mkdir -p "$(dirname "$LIVE")" || die "cannot create $(dirname "$LIVE")"
            fi
            # Plain cp into an existing file keeps the live file's permissions (e.g. ~/.ssh/config)
            cp "$SNAPSHOT" "$LIVE" || die "cannot restore ${LIVE}"
            log "${NAME}: restored"
            ;;
    esac
done <<< "$ITEMS"

if [ "$ACTION" = "backup" ] && [ "$NO_COMMIT" -eq 0 ] && [ "$DRY_RUN" -eq 0 ] && [ -d "$DESTINATION" ]; then
    if ! git -C "$DESTINATION" rev-parse --show-toplevel >/dev/null 2>&1; then
        log "${DESTINATION} is not in a git repo; nothing committed"
    else
        # Pathspec "." limits add and commit to the snapshot folder
        CHANGES=$(run_git -C "$DESTINATION" status --short --untracked-files=all -- .) || exit 1
        if [ -n "$CHANGES" ]; then
            printf '%s\n' "$CHANGES" | sed 's/^/  /' >&2
            run_git -C "$DESTINATION" add -A -- . >/dev/null || exit 1
            run_git -C "$DESTINATION" commit -q -m "Settings backup: $(hostname -s) $(date '+%Y-%m-%d %H:%M')" -- . >/dev/null || exit 1
            log "Committed $(printf '%s\n' "$CHANGES" | grep -c .) snapshot change(s)"
        else
            log "Snapshot matches the last commit"
        fi

        # Push every run, so a commit left behind by an earlier failed push still goes out
        if ! git -C "$DESTINATION" rev-parse --abbrev-ref '@{u}' >/dev/null 2>&1; then
            log "No upstream branch; not pushed" "WARN"
        else
            if ! git -C "$DESTINATION" push -q >/dev/null 2>&1; then
                # Usually another machine pushed first; its snapshots live in a different folder
                log "Push rejected; rebasing on the remote and retrying"
                run_git -C "$DESTINATION" pull -q --rebase --autostash >/dev/null || exit 1
                run_git -C "$DESTINATION" push -q >/dev/null || exit 1
            fi
            log "Pushed"
        fi
    fi
fi

exit 0
