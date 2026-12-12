#!/bin/bash
# Offline tests for backup/settings_backup.sh. Uses only a temp folder.

set -euo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT="$(dirname "$TEST_DIR")/settings_backup.sh"
ROOT="$(mktemp -d "${TMPDIR:-/tmp}/settings-backup-tests.XXXXXX")"
TESTS_RUN=0

cleanup() {
    rm -rf "$ROOT"
}
trap cleanup EXIT

fail() {
    printf 'FAIL: %s\n' "$1" >&2
    exit 1
}

assert() {
    TESTS_RUN=$((TESTS_RUN + 1))
    eval "$1" || fail "$2"
}

# Runs the script against $CONFIG; sets EXIT and OUT (stdout only)
run_settings() {
    EXIT=0
    OUT=$(/bin/bash "$SCRIPT" --config "$CONFIG" "$@" 2>/dev/null) || EXIT=$?
}

get_state() {
    run_settings diff
    printf '%s\n' "$OUT" | awk -v name="$1" '$1 == name { print $2 }'
}

# Isolated git: no global config, signing off, no hooks from the user's setup
export GIT_CONFIG_GLOBAL="${ROOT}/gitconfig" GIT_CONFIG_NOSYSTEM=1
git config --file "$GIT_CONFIG_GLOBAL" user.name "Test"
git config --file "$GIT_CONFIG_GLOBAL" user.email "test@example.invalid"
git config --file "$GIT_CONFIG_GLOBAL" commit.gpgsign false
git config --file "$GIT_CONFIG_GLOBAL" init.defaultBranch main

LIVE="${ROOT}/live dir"
SNAP="${ROOT}/snap"
CONFIG="${ROOT}/manifest.json"
mkdir -p "$LIVE"
printf '{"v":1}\n' > "${LIVE}/a.json"
printf 'b1\n' > "${LIVE}/b.txt"
cat > "$CONFIG" <<EOF
{
  "Destination": "${SNAP}",
  "Items": [
    { "Name": "A", "Path": "${LIVE}/a.json" },
    { "Name": "B", "Path": "${LIVE}/b.txt" },
    { "Name": "Missing", "Path": "${LIVE}/nope.cfg" }
  ]
}
EOF

assert '[ "$(get_state A)" = SnapshotMissing ]' "Diff before backup reports SnapshotMissing"
assert '[ "$(get_state Missing)" = BothMissing ]' "Diff reports BothMissing for absent item"

run_settings backup
assert '[ "$EXIT" -eq 0 ]' "Backup exits 0 even with a missing item"
assert '[ "$(cat "${SNAP}/A/a.json")" = "{\"v\":1}" ]' "Backup copies A"
assert '[ -f "${SNAP}/B/b.txt" ]' "Backup copies B"
assert '[ ! -e "${SNAP}/Missing" ]' "Backup skips missing item"
assert '[ "$(get_state A)" = Same ]' "Diff after backup reports Same"

printf '{"v":2}\n' > "${LIVE}/a.json"
assert '[ "$(get_state A)" = Changed ]' "Diff after live edit reports Changed"

run_settings backup --dry-run --no-commit
assert '[ "$(cat "${SNAP}/A/a.json")" = "{\"v\":1}" ]' "Backup --dry-run leaves snapshot alone"

run_settings restore --only A --dry-run
assert '[ "$(cat "${LIVE}/a.json")" = "{\"v\":2}" ]' "Restore --dry-run leaves live file alone"
assert '! ls "${LIVE}"/a.json.pre-restore-* >/dev/null 2>&1' "Restore --dry-run writes no pre-restore file"

chmod 600 "${LIVE}/a.json"
run_settings restore --only A
assert '[ "$EXIT" -eq 0 ]' "Restore exits 0"
assert '[ "$(cat "${LIVE}/a.json")" = "{\"v\":1}" ]' "Restore puts snapshot back"
SAVED_COUNT=$( (ls "${LIVE}"/a.json.pre-restore-* 2>/dev/null || true) | wc -l | tr -d ' ')
assert '[ "$SAVED_COUNT" -eq 1 ] && [ "$(cat "${LIVE}"/a.json.pre-restore-*)" = "{\"v\":2}" ]' "Restore saves previous live file"
assert '[ "$(stat -f %Lp "${LIVE}/a.json")" = 600 ]' "Restore keeps the live file's permissions"

rm "${LIVE}/b.txt"
assert '[ "$(get_state B)" = LiveMissing ]' "Diff reports LiveMissing"
run_settings restore --only B
assert '[ -f "${LIVE}/b.txt" ]' "Restore recreates a deleted live file"

run_settings diff --only Nope
assert '[ "$EXIT" -eq 1 ]' "Unknown --only name exits 1"

run_settings diff --only A,B
assert '[ "$(printf "%s\n" "$OUT" | grep -c -E "^(A|B) ")" -eq 2 ] && ! printf "%s\n" "$OUT" | grep -q "^Missing "' "--only accepts a comma-separated list"

EXIT=0; /bin/bash "$SCRIPT" --config "${ROOT}/absent.json" 2>/dev/null || EXIT=$?
assert '[ "$EXIT" -eq 1 ]' "Missing config exits 1"

printf '{ not json' > "${ROOT}/bad.json"
EXIT=0; /bin/bash "$SCRIPT" --config "${ROOT}/bad.json" 2>/dev/null || EXIT=$?
assert '[ "$EXIT" -eq 1 ]' "Invalid config exits 1"

# ~ and $HOME expand in Destination and Path
FAKE_HOME="${ROOT}/home"
mkdir -p "$FAKE_HOME"
printf 'h\n' > "${FAKE_HOME}/.homerc"
cat > "${ROOT}/home.json" <<'EOF'
{ "Destination": "~/snap", "Items": [ { "Name": "H", "Path": "$HOME/.homerc" } ] }
EOF
EXIT=0; HOME="$FAKE_HOME" /bin/bash "$SCRIPT" --config "${ROOT}/home.json" --no-commit 2>/dev/null || EXIT=$?
assert '[ "$EXIT" -eq 0 ] && [ -f "${FAKE_HOME}/snap/H/.homerc" ]' "~ and \$HOME expand in the manifest"

# Commit and push: snapshot inside a git repo with a local bare remote
REMOTE="${ROOT}/remote.git"
REPO="${ROOT}/repo"
git init -q --bare "$REMOTE"
git clone -q "$REMOTE" "$REPO" 2>/dev/null
printf 'unrelated\n' > "${REPO}/other.txt"
git -C "$REPO" add other.txt
git -C "$REPO" commit -q -m init
git -C "$REPO" push -q -u origin HEAD 2>/dev/null
printf 'unrelated, uncommitted\n' > "${REPO}/other.txt"
cat > "$CONFIG" <<EOF
{ "Destination": "${REPO}/Settings", "Items": [ { "Name": "A", "Path": "${LIVE}/a.json" } ] }
EOF

run_settings backup --no-commit
assert '[ "$(git -C "$REPO" rev-list --count HEAD)" -eq 1 ]' "Backup --no-commit does not commit"

run_settings backup
assert '[ "$EXIT" -eq 0 ]' "Backup with git exits 0"
assert '[ "$(git -C "$REPO" rev-list --count HEAD)" -eq 2 ]' "Backup commits the snapshot"
assert '[ "$(git -C "$REPO" rev-parse HEAD)" = "$(git -C "$REMOTE" rev-parse HEAD)" ]' "Backup pushes the commit"
assert 'git -C "$REPO" status --short | grep -q "other\.txt"' "Backup leaves unrelated changes uncommitted"
assert '[ "$(git -C "$REPO" show --name-only --format= HEAD)" = "Settings/A/a.json" ]' "Commit holds only the snapshot"

run_settings backup
assert '[ "$(git -C "$REPO" rev-list --count HEAD)" -eq 2 ]' "Unchanged backup makes no commit"

# Another machine pushed first: Backup rebases and retries once
OTHER="${ROOT}/other-clone"
git clone -q "$REMOTE" "$OTHER" 2>/dev/null
mkdir -p "${OTHER}/Settings/windows"
printf 'w\n' > "${OTHER}/Settings/windows/w.txt"
git -C "$OTHER" add -A
git -C "$OTHER" commit -q -m "windows snapshot"
git -C "$OTHER" push -q 2>/dev/null
printf '{"v":3}\n' > "${LIVE}/a.json"
run_settings backup
assert '[ "$EXIT" -eq 0 ]' "Backup after a rejected push exits 0"
assert '[ "$(git -C "$REPO" rev-parse HEAD)" = "$(git -C "$REMOTE" rev-parse HEAD)" ]' "Backup retries the push after rebasing"
assert '[ "$(git -C "$REMOTE" rev-list --count HEAD)" -eq 4 ]' "Remote holds both machines' commits"
assert 'git -C "$REPO" status --short | grep -q "other\.txt"' "Rebase keeps unrelated changes (autostash)"

printf 'PASS: %s assertions\n' "$TESTS_RUN"
