#!/bin/bash

set -euo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
MACOS_DIR="$(dirname "$TEST_DIR")"
UPDATER_SCRIPT="${MACOS_DIR}/Update-AllPackages_Mac.sh"
SETUP_SCRIPT="${MACOS_DIR}/Setup-PackageUpdateTasks_Mac.sh"
TEST_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/package-update-tests.XXXXXX")"

cleanup() {
    rm -rf "$TEST_ROOT"
}
trap cleanup EXIT

fail() {
    printf 'FAIL: %s\n' "$1" >&2
    exit 1
}

assert_eq() {
    local expected="$1"
    local actual="$2"
    local message="$3"

    if [ "$expected" != "$actual" ]; then
        fail "${message} (expected=${expected}, actual=${actual})"
    fi
}

assert_file_exists() {
    [ -f "$1" ] || fail "Expected file to exist: $1"
}

assert_file_absent() {
    [ ! -e "$1" ] || fail "Expected path to be absent: $1"
}

assert_files_equal() {
    cmp -s "$1" "$2" || fail "Expected files to match: $1 and $2"
}

assert_contains() {
    local file="$1"
    local text="$2"

    grep -F -- "$text" "$file" >/dev/null || fail "Expected ${file} to contain: ${text}"
}

assert_not_contains() {
    local file="$1"
    local text="$2"

    if grep -F -- "$text" "$file" >/dev/null; then
        fail "Expected ${file} not to contain: ${text}"
    fi
}

test_sourcing_does_not_create_log_directory() (
    local fixture_macos_dir="${TEST_ROOT}/hermetic source/system/macos"
    local fixture_updater="${fixture_macos_dir}/Update-AllPackages_Mac.sh"
    local fixture_log_dir="${TEST_ROOT}/hermetic source/system/logs"
    mkdir -p "$fixture_macos_dir"
    cp "$UPDATER_SCRIPT" "$fixture_updater"

    source "$fixture_updater"

    assert_file_absent "$fixture_log_dir"
)

test_summary_exit_codes() (
    source "$UPDATER_SCRIPT"

    local summary_dir="${TEST_ROOT}/summary logs"
    local summary_output="${summary_dir}/summary.out"
    mkdir -p "$summary_dir"
    LOG_FILE="${summary_dir}/updater.log"
    : > "$LOG_FILE"

    SUMMARY_TITLE=""
    show_notification() {
        SUMMARY_TITLE="$1"
    }

    reset_statuses() {
        BREW_STATUS="Success"
        MAS_STATUS="Skipped"
        MACUPDATER_STATUS="Success"
        NPM_STATUS="Success"
        CLAUDE_CODE_STATUS="Success"
        CLAUDE_DESKTOP_STATUS="Auto-update"
        PIP_STATUS="Skipped"
        PIPX_STATUS="Success"
        RUSTUP_STATUS="Success"
        LOG_CLEANUP_STATUS="Success"
    }

    run_summary_case() {
        local expected_status="$1"
        local expected_title="$2"
        local actual_status=0

        SUMMARY_TITLE=""
        if show_summary > "$summary_output"; then
            actual_status=0
        else
            actual_status=$?
        fi

        assert_eq "$expected_status" "$actual_status" "Summary exit status"
        assert_eq "$expected_title" "$SUMMARY_TITLE" "Summary notification title"
    }

    reset_statuses
    run_summary_case "0" "Package Updates Complete"

    reset_statuses
    NPM_STATUS="Warning"
    run_summary_case "2" "Package Updates Completed with Warnings"

    reset_statuses
    BREW_STATUS="Error"
    NPM_STATUS="Warning"
    run_summary_case "1" "Package Updates Completed with Errors"
)

test_claude_code_update_status() (
    source "$UPDATER_SCRIPT"

    local fixture_dir="${TEST_ROOT}/claude update"
    local fake_claude="${fixture_dir}/claude"
    local calls_file="${fixture_dir}/calls"
    mkdir -p "$fixture_dir"
    : > "$calls_file"
    LOG_FILE="${fixture_dir}/updater.log"
    : > "$LOG_FILE"

    cat > "$fake_claude" <<'MOCK'
#!/bin/bash
printf '%s\n' "$1" >> "$CLAUDE_CALLS_FILE"
case "$1" in
    --version)
        printf '2.1.259 (Claude Code)\n'
        ;;
    update)
        if [ "${CLAUDE_UPDATE_FAIL:-0}" -eq 1 ]; then
            printf 'simulated update failure\n' >&2
            exit 1
        fi
        printf 'Claude Code is up to date\n'
        ;;
esac
MOCK
    chmod 755 "$fake_claude"

    CLAUDE_CODE_BINARY="$fake_claude"
    CLAUDE_CALLS_FILE="$calls_file"
    export CLAUDE_CALLS_FILE
    CLAUDE_CODE_STATUS="Skipped"
    update_claude_code > "${fixture_dir}/success.out"

    assert_eq "Success" "$CLAUDE_CODE_STATUS" "Claude Code successful update status"
    assert_contains "$calls_file" "update"
    assert_contains "$calls_file" "--version"

    CLAUDE_UPDATE_FAIL=1
    export CLAUDE_UPDATE_FAIL
    CLAUDE_CODE_STATUS="Skipped"
    if update_claude_code > "${fixture_dir}/failure.out"; then
        fail "Expected Claude Code update failure"
    fi
    assert_eq "Warning" "$CLAUDE_CODE_STATUS" "Claude Code failed update status"
)

test_host_scoped_log_retention() (
    source "$UPDATER_SCRIPT"

    local fixture_dir="${TEST_ROOT}/logs with spaces"
    local host_a="host-a.local"
    local host_b="host-b.local"
    local day=""
    local log_path=""
    local host_a_logs=()
    local host_b_logs=()
    mkdir -p "$fixture_dir"

    LOG_DIR="$fixture_dir"
    SCRIPT_NAME="Update-AllPackages_Mac"
    MACHINE_NAME="$host_a"

    for day in 01 02 03 04 05; do
        log_path="${LOG_DIR}/${SCRIPT_NAME}_${host_a}_2026-08-${day}_01-00.log"
        : > "$log_path"
        /usr/bin/touch -t "202608${day}0100" "$log_path"
        host_a_logs+=("$log_path")
    done

    for day in 01 02 03 04; do
        log_path="${LOG_DIR}/${SCRIPT_NAME}_${host_b}_2026-07-${day}_01-00.log"
        : > "$log_path"
        /usr/bin/touch -t "202607${day}0100" "$log_path"
        host_b_logs+=("$log_path")
    done

    local unrelated_file="${LOG_DIR}/unrelated updater log.log"
    : > "$unrelated_file"
    LOG_FILE="${host_a_logs[4]}"
    LOG_CLEANUP_STATUS="Skipped"

    cleanup_logs >/dev/null

    local host_a_remaining=("${LOG_DIR}/${SCRIPT_NAME}_${host_a}_"*.log)
    local host_b_remaining=("${LOG_DIR}/${SCRIPT_NAME}_${host_b}_"*.log)
    assert_eq "3" "${#host_a_remaining[@]}" "Current-host retained log count"
    assert_eq "4" "${#host_b_remaining[@]}" "Other-host retained log count"
    assert_file_absent "${host_a_logs[0]}"
    assert_file_absent "${host_a_logs[1]}"
    assert_file_exists "${host_a_logs[2]}"
    assert_file_exists "${host_a_logs[3]}"
    assert_file_exists "${host_a_logs[4]}"
    for log_path in "${host_b_logs[@]}"; do
        assert_file_exists "$log_path"
    done
    assert_file_exists "$unrelated_file"
    assert_eq "Success" "$LOG_CLEANUP_STATUS" "Log cleanup status"
)

test_launchd_rendering() (
    local fake_home="${TEST_ROOT}/home with spaces"
    local mock_bin="${TEST_ROOT}/mock bin"
    local launchctl_calls="${TEST_ROOT}/launchctl.calls"
    mkdir -p "$fake_home" "$mock_bin"
    : > "$launchctl_calls"

    cat > "${mock_bin}/launchctl" <<'MOCK'
#!/bin/bash
for argument in "$@"; do
    printf '%s\t' "$argument"
done >> "$LAUNCHCTL_CALLS"
printf '\n' >> "$LAUNCHCTL_CALLS"
MOCK
    chmod 755 "${mock_bin}/launchctl"

    HOME="$fake_home"
    PATH="${mock_bin}:/usr/bin:/bin:/usr/sbin:/sbin"
    LAUNCHCTL_CALLS="$launchctl_calls"
    export HOME PATH LAUNCHCTL_CALLS
    source "$SETUP_SCRIPT"

    local test_uid
    test_uid="$(id -u)"
    local main_bootstrap="bootstrap"$'\t'"gui/${test_uid}"$'\t'"${PLIST_PATH}"$'\t'
    local pending_bootstrap="bootstrap"$'\t'"gui/${test_uid}"$'\t'"${PENDING_PLIST_PATH}"$'\t'

    mkdir -p "$PLIST_DIR" "$RUNNER_DIR"
    : > "$PENDING_PLIST_PATH"
    : > "$PENDING_FILE"
    : > "$launchctl_calls"
    INTERACTIVE_MODE=0
    install_schedule > "${TEST_ROOT}/default-setup.out"

    /usr/bin/plutil -lint "$PLIST_PATH" >/dev/null
    assert_files_equal "$UPDATER_SCRIPT" "$CACHED_UPDATE_SCRIPT"
    assert_not_contains "$PLIST_PATH" "<string>--interactive</string>"
    assert_contains "$PLIST_PATH" "<key>Weekday</key>"
    assert_contains "$PLIST_PATH" "<integer>6</integer>"
    assert_contains "$PLIST_PATH" "<key>Hour</key>"
    assert_contains "$PLIST_PATH" "<integer>1</integer>"
    assert_contains "$PLIST_PATH" "<key>Minute</key>"
    assert_contains "$PLIST_PATH" "<integer>0</integer>"
    assert_contains "$PLIST_PATH" "<key>StandardOutPath</key>"
    assert_contains "$PLIST_PATH" "<string>/dev/null</string>"
    assert_contains "$PLIST_PATH" "<string>${LAUNCHD_LOG}</string>"
    assert_file_absent "$PENDING_PLIST_PATH"
    assert_file_absent "$PENDING_FILE"
    assert_contains "$launchctl_calls" "$main_bootstrap"
    assert_not_contains "$launchctl_calls" "$pending_bootstrap"

    : > "$launchctl_calls"
    INTERACTIVE_MODE=1
    install_schedule > "${TEST_ROOT}/interactive-setup.out"

    /usr/bin/plutil -lint "$PLIST_PATH" >/dev/null
    /usr/bin/plutil -lint "$PENDING_PLIST_PATH" >/dev/null
    assert_contains "$PLIST_PATH" "<string>--interactive</string>"
    assert_contains "$PENDING_PLIST_PATH" "<string>--run-pending</string>"
    assert_contains "$PENDING_PLIST_PATH" "<key>RunAtLoad</key>"
    assert_contains "$PENDING_PLIST_PATH" "<true/>"
    assert_contains "$PENDING_PLIST_PATH" "<key>StartInterval</key>"
    assert_contains "$PENDING_PLIST_PATH" "<integer>900</integer>"
    assert_contains "$PENDING_PLIST_PATH" "<key>WatchPaths</key>"
    assert_contains "$PENDING_PLIST_PATH" "<string>${PENDING_FILE}</string>"
    assert_contains "$PENDING_PLIST_PATH" "<string>/dev/null</string>"
    assert_contains "$PENDING_PLIST_PATH" "<string>${LAUNCHD_LOG}</string>"
    assert_contains "$launchctl_calls" "$main_bootstrap"
    assert_contains "$launchctl_calls" "$pending_bootstrap"

    : > "$PENDING_FILE"
    : > "$launchctl_calls"
    INTERACTIVE_MODE=0
    install_schedule > "${TEST_ROOT}/reinstall-setup.out"

    /usr/bin/plutil -lint "$PLIST_PATH" >/dev/null
    assert_not_contains "$PLIST_PATH" "<string>--interactive</string>"
    assert_file_absent "$PENDING_PLIST_PATH"
    assert_file_absent "$PENDING_FILE"
    assert_contains "$launchctl_calls" "$main_bootstrap"
    assert_not_contains "$launchctl_calls" "$pending_bootstrap"

    # Catch-up job: always installed, runs at load and periodically, carries --interactive in interactive mode.
    local catchup_bootstrap="bootstrap"$'\t'"gui/${test_uid}"$'\t'"${CATCHUP_PLIST_PATH}"$'\t'
    /usr/bin/plutil -lint "$CATCHUP_PLIST_PATH" >/dev/null
    assert_contains "$CATCHUP_PLIST_PATH" "<string>--catch-up</string>"
    assert_contains "$CATCHUP_PLIST_PATH" "<key>RunAtLoad</key>"
    assert_contains "$CATCHUP_PLIST_PATH" "<key>StartInterval</key>"
    assert_contains "$CATCHUP_PLIST_PATH" "<integer>${CATCHUP_CHECK_INTERVAL_SECONDS}</integer>"
    assert_not_contains "$CATCHUP_PLIST_PATH" "<string>--interactive</string>"
    assert_contains "$launchctl_calls" "$catchup_bootstrap"
    assert_file_exists "$LAST_RUN_STAMP"
    INTERACTIVE_MODE=1
    install_schedule > "${TEST_ROOT}/interactive-catchup.out"
    /usr/bin/plutil -lint "$CATCHUP_PLIST_PATH" >/dev/null
    assert_contains "$CATCHUP_PLIST_PATH" "<string>--interactive</string>"

    # run.sh --catch-up: run only when the latest Saturday 01:00 slot passed with no run since 12h before it.
    local args_file="${TEST_ROOT}/catchup-args"
    printf '#!/bin/bash\nprintf "%%s\\n" "$*" > "%s"\n' "$args_file" > "$CACHED_UPDATE_SCRIPT"
    at() { date -j -f '%Y-%m-%d %H:%M:%S' "$1" +%s; }
    stamp_at() { touch -t "$(date -j -f '%Y-%m-%d %H:%M:%S' "$1" +%Y%m%d%H%M.%S)" "$LAST_RUN_STAMP"; }
    catchup_case() {
        # <now> <stamp or "none"> <expect run|skip> <message> [runner args...]
        local now="$1" stamp="$2" expect="$3" message="$4"
        shift 4
        rm -f "$args_file" "$CATCHUP_ATTEMPT_FILE"
        if [ "$stamp" = "none" ]; then rm -f "$LAST_RUN_STAMP"; else stamp_at "$stamp"; fi
        CATCHUP_NOW="$(at "$now")" /bin/bash "$RUNNER_PATH" --catch-up "$@"
        if [ "$expect" = "run" ]; then
            assert_file_exists "$args_file"
        else
            assert_file_absent "$args_file"
        fi
    }
    # 2026-12-19 is a Saturday.
    catchup_case "2026-12-19 08:07:00" "2026-12-12 01:00:05" run  "slot missed while asleep" --interactive
    assert_eq "--interactive" "$(cat "$args_file")" "catch-up passes args through without --catch-up"
    assert_contains "$LAUNCHD_LOG" "Catch-up: no run started for the Sat 2026-12-19 01:00 slot"
    catchup_case "2026-12-19 08:07:00" "2026-12-19 01:00:05" skip "scheduled run happened"
    catchup_case "2026-12-19 08:07:00" "2026-12-18 19:08:00" skip "manual run the evening before covers the slot"
    catchup_case "2026-12-19 08:07:00" "2026-12-18 12:00:00" run  "run over 12h before the slot does not cover it"
    catchup_case "2026-12-19 01:05:00" "2026-12-12 01:00:05" skip "grace period leaves the slot to the scheduled job"
    catchup_case "2026-12-19 01:05:00" "2026-12-05 01:00:05" run  "grace period still catches up the previous week"
    catchup_case "2026-12-19 00:30:00" "2026-12-12 01:00:05" skip "slot later today is not due"
    catchup_case "2026-12-25 23:00:00" "2026-12-19 01:00:05" skip "Friday before the next slot is not due"
    catchup_case "2027-01-04 09:00:00" "2026-12-19 01:00:05" run  "weeks off catches up once"
    catchup_case "2026-12-19 08:07:00" none                  run  "no record of any run"
    # Attempt throttle: the updater may exit before recording a run (Low Data Mode); retry after 6h, not every check.
    catchup_case "2026-12-19 08:07:00" "2026-12-12 01:00:05" run  "first attempt"
    rm -f "$args_file"
    CATCHUP_NOW="$(at "2026-12-19 08:37:00")" /bin/bash "$RUNNER_PATH" --catch-up
    assert_file_absent "$args_file"
    CATCHUP_NOW="$(at "2026-12-19 14:07:00")" /bin/bash "$RUNNER_PATH" --catch-up
    assert_file_exists "$args_file"

    remove_schedule > "${TEST_ROOT}/remove.out"
    assert_file_absent "$CATCHUP_PLIST_PATH"
    assert_file_absent "$RUNNER_DIR"
)

test_run_with_timeout() (
    source "$UPDATER_SCRIPT"
    RUN_WITH_TIMEOUT_KILL_GRACE_SECONDS=2

    local fixture_dir="${TEST_ROOT}/timeout helper"
    mkdir -p "$fixture_dir"
    LOG_FILE="${fixture_dir}/updater.log"
    : > "$LOG_FILE"

    local mode=""
    local rc=0
    local output=""
    local started=0
    local elapsed=0
    local child_pid=""
    local waited=0
    local pid_file="${fixture_dir}/child.pid"
    local stderr_file="${fixture_dir}/stderr"

    for mode in native portable; do
        if [ "$mode" = "portable" ]; then
            RUN_WITH_TIMEOUT_FORCE_PORTABLE=1
        else
            RUN_WITH_TIMEOUT_FORCE_PORTABLE=0
        fi

        rc=0
        output="$(run_with_timeout 5 bash -c 'echo hello; exit 3' </dev/null)" || rc=$?
        assert_eq "3" "$rc" "[${mode}] exit status passes through"
        assert_eq "hello" "$output" "[${mode}] output passes through"

        rc=0
        run_with_timeout 0 bash -c 'exit 7' </dev/null || rc=$?
        assert_eq "7" "$rc" "[${mode}] zero disables the timeout"
        rc=0
        run_with_timeout not-a-number bash -c 'exit 8' </dev/null || rc=$?
        assert_eq "8" "$rc" "[${mode}] non-numeric value disables the timeout"

        rm -f "$pid_file"
        started=$SECONDS
        rc=0
        run_with_timeout 1 bash -c 'sleep 60 & echo $! > "$1"; wait' _ "$pid_file" </dev/null 2>"$stderr_file" || rc=$?
        elapsed=$((SECONDS - started))
        assert_eq "124" "$rc" "[${mode}] timed-out command returns 124"
        [ "$elapsed" -lt 15 ] || fail "[${mode}] timeout took too long to fire (${elapsed}s)"
        assert_contains "$stderr_file" "timed out after 1s"

        child_pid="$(cat "$pid_file")"
        waited=0
        while kill -0 "$child_pid" 2>/dev/null && [ "$waited" -lt 25 ]; do
            sleep 0.2
            waited=$((waited + 1))
        done
        if kill -0 "$child_pid" 2>/dev/null; then
            kill -9 "$child_pid" 2>/dev/null || true
            fail "[${mode}] timeout left a descendant process running"
        fi
    done

    RUN_WITH_TIMEOUT_FORCE_PORTABLE=1
    rc=0
    run_logged_with_timeout 1 bash -c 'echo started; sleep 30' </dev/null >/dev/null || rc=$?
    assert_eq "124" "$rc" "Logged timeout returns 124"
    assert_contains "$LOG_FILE" "started"
    assert_contains "$LOG_FILE" "timed out after 1s"
)

# OneDrive fails writes through a log descriptor held open while it syncs the file. The log helpers must reopen
# the log for each write: swapping the file mid-command shows whether a writer is still holding the old one.
test_log_writes_do_not_hold_log_open() (
    source "$UPDATER_SCRIPT"

    local fixture_dir="${TEST_ROOT}/log reopen"
    mkdir -p "$fixture_dir"
    LOG_FILE="${fixture_dir}/updater.log"
    : > "$LOG_FILE"
    export LOG_FILE

    local output=""
    output="$({ echo first; mv "$LOG_FILE" "${LOG_FILE}.old"; : > "$LOG_FILE"; printf 'second'; } | tee_to_log)"
    assert_eq "$(printf 'first\nsecond')" "$output" "tee_to_log passes output through"
    assert_contains "${LOG_FILE}.old" "first"
    assert_contains "$LOG_FILE" "second"

    : > "$LOG_FILE"
    local rc=0
    output="$(run_with_stderr_logged bash -c 'echo out; echo err1 >&2; mv "$1" "$1.old2"; : > "$1"; echo err2 >&2; exit 5' _ "$LOG_FILE")" || rc=$?
    assert_eq "5" "$rc" "run_with_stderr_logged keeps exit status"
    assert_eq "out" "$output" "run_with_stderr_logged leaves stdout alone"
    assert_contains "$LOG_FILE" "err1"
    assert_contains "$LOG_FILE" "err2"

    : > "$LOG_FILE"
    RUN_WITH_TIMEOUT_FORCE_PORTABLE=1
    run_logged_with_timeout 5 bash -c 'echo one; mv "$1" "$1.old3"; : > "$1"; echo two >&2' _ "$LOG_FILE" </dev/null >/dev/null
    assert_contains "$LOG_FILE" "two"
)

# Casks upgrade one at a time; stale records are skipped with a warning and apps that already updated themselves
# are not reinstalled. brew is a stub that records the commands it receives.
test_brew_cask_upgrades() (
    source "$UPDATER_SCRIPT"

    local fixture_dir="${TEST_ROOT}/brew casks"
    local app_dir="${fixture_dir}/Applications"
    local bin_dir="${fixture_dir}/bin"
    mkdir -p "$app_dir" "$bin_dir"
    LOG_FILE="${fixture_dir}/updater.log"
    : > "$LOG_FILE"
    BREW_CASK_APP_DIRS="$app_dir"

    local name=""
    local version=""
    for name in Old:1.0 SelfUpdated:2.0 Stuck:1.0; do
        version="${name#*:}"
        name="${name%%:*}"
        mkdir -p "${app_dir}/${name}.app/Contents"
        python3 -c 'import plistlib,sys; p=sys.argv[1]; plistlib.dump({"CFBundleShortVersionString": sys.argv[2]}, open(p, "wb"))' \
            "${app_dir}/${name}.app/Contents/Info.plist" "$version"
    done

    cat > "${bin_dir}/brew" <<'BREW'
#!/bin/bash
printf '%s\n' "$*" >> "${BREW_CALLS}"
case "$*" in
    "outdated --cask --greedy-auto-updates --json=v2")
        printf '%s' '{"casks":[{"name":"old","installed_versions":["1.0"],"current_version":"2.0,abc"},{"name":"selfupdated","installed_versions":["1.0"],"current_version":"2.0"},{"name":"gone","installed_versions":["1.0"],"current_version":"2.0"},{"name":"stuck","installed_versions":["1.0"],"current_version":"2.0"}]}' ;;
    "info --cask --installed --json=v2")
        printf '%s' '{"casks":[{"token":"old","artifacts":[{"app":["Old.app"]}]},{"token":"selfupdated","artifacts":[{"app":[{"target":"SelfUpdated.app"}]}]},{"token":"gone","artifacts":[{"app":["Gone.app"]}]},{"token":"stuck","artifacts":[{"app":["Stuck.app"]}]},{"token":"pkgonly","artifacts":[{"pkg":["x.pkg"]}]}]}' ;;
    "upgrade --cask --greedy-auto-updates stuck") sleep 30 ;;
    "upgrade --cask --greedy-auto-updates old") cat > "${BREW_STDIN}"; echo "upgraded old" ;;
esac
BREW
    chmod +x "${bin_dir}/brew"
    export BREW_CALLS="${fixture_dir}/calls"
    : > "$BREW_CALLS"
    export BREW_STDIN="${fixture_dir}/stdin"
    PATH="${bin_dir}:${PATH}"
    BREW_CASK_UPGRADE_TIMEOUT_SECONDS=1
    RUN_WITH_TIMEOUT_KILL_GRACE_SECONDS=1

    local rc=0
    printf 'caller stdin\n' > "${fixture_dir}/caller-stdin"
    upgrade_brew_casks <"${fixture_dir}/caller-stdin" >/dev/null 2>&1 || rc=$?
    assert_eq "2" "$rc" "A timed-out cask upgrade reports a timeout"
    # A sudo prompt inside brew needs the caller's terminal, not the upgrade plan, on stdin.
    assert_eq "caller stdin" "$(cat "$BREW_STDIN")" "Cask upgrades keep the caller's stdin"
    assert_contains "$BREW_CALLS" "upgrade --cask --greedy-auto-updates old"
    assert_contains "$BREW_CALLS" "upgrade --cask --greedy-auto-updates stuck"
    assert_not_contains "$BREW_CALLS" "upgrade --cask --greedy-auto-updates selfupdated"
    assert_not_contains "$BREW_CALLS" "upgrade --cask --greedy-auto-updates gone"
    assert_not_contains "$LOG_FILE" "pkgonly"
    assert_contains "$LOG_FILE" "upgraded old"
    assert_contains "$LOG_FILE" "brew uninstall --cask gone"
    assert_contains "$LOG_FILE" "Cask selfupdated is already 2.0 through its own updater"
    assert_contains "$LOG_FILE" "Cask stuck upgrade timed out after 1s"
    assert_contains "$LOG_FILE" "1 upgraded, 1 failed"
)

test_phase_timeout_sets_error_status() (
    source "$UPDATER_SCRIPT"

    local fixture_dir="${TEST_ROOT}/phase timeout"
    local mock_bin="${fixture_dir}/bin"
    mkdir -p "$mock_bin"
    LOG_FILE="${fixture_dir}/updater.log"
    : > "$LOG_FILE"

    cat > "${mock_bin}/mas" <<'MOCK'
#!/bin/bash
sleep 30
MOCK
    chmod 755 "${mock_bin}/mas"
    printf '#!/bin/bash\nexit 0\n' > "${mock_bin}/sudo"
    chmod 755 "${mock_bin}/sudo"

    PATH="${mock_bin}:${PATH}"
    UPDATE_COMMAND_TIMEOUT_SECONDS=1
    RUN_WITH_TIMEOUT_KILL_GRACE_SECONDS=2
    MAS_STATUS="Skipped"
    update_mas >/dev/null </dev/null

    assert_eq "Error" "$MAS_STATUS" "Timed-out phase status"
    assert_contains "$LOG_FILE" "mas upgrade timed out after 1s"
)

test_mas_skipped_without_sudo() (
    source "$UPDATER_SCRIPT"

    local fixture_dir="${TEST_ROOT}/mas no sudo"
    local mock_bin="${fixture_dir}/bin"
    mkdir -p "$mock_bin"
    LOG_FILE="${fixture_dir}/updater.log"
    : > "$LOG_FILE"

    printf '#!/bin/bash\ntouch "%s/mas-ran"\n' "$fixture_dir" > "${mock_bin}/mas"
    printf '#!/bin/bash\nexit 1\n' > "${mock_bin}/sudo"
    chmod 755 "${mock_bin}/mas" "${mock_bin}/sudo"

    PATH="${mock_bin}:${PATH}"
    MAS_STATUS="Skipped"
    update_mas >/dev/null </dev/null

    assert_eq "Warning" "$MAS_STATUS" "mas without sudo status"
    assert_contains "$LOG_FILE" "Skipping mas upgrade"
    [ ! -e "${fixture_dir}/mas-ran" ] || fail "mas ran without sudo credentials"
)

test_relaunch_skipped_while_locked() (
    source "$UPDATER_SCRIPT"

    local fixture_dir="${TEST_ROOT}/relaunch locked"
    mkdir -p "$fixture_dir"
    LOG_FILE="${fixture_dir}/updater.log"
    : > "$LOG_FILE"
    UPDATE_LOCK_FILE="${fixture_dir}/update.lock"
    : > "$UPDATE_LOCK_FILE"
    INTERACTIVE_MODE=1

    # The holder's command line names the updater, as a real run's does.
    /usr/bin/lockf -s -t 0 "$UPDATE_LOCK_FILE" /bin/bash -c 'sleep 5' "${SCRIPT_NAME}-holder" &
    local holder_pid=$!
    sleep 1

    local rc=0
    ( launch_interactive_terminal ) </dev/null >/dev/null 2>&1 || rc=$?
    kill "$holder_pid" 2>/dev/null || true
    wait "$holder_pid" 2>/dev/null || true

    assert_eq "0" "$rc" "locked relaunch exit status"
    assert_contains "$LOG_FILE" "Not opening another Terminal"
    if grep -q "Relaunching in Terminal" "$LOG_FILE"; then
        fail "Terminal relaunched while another run held the lock"
    fi
)

test_orphaned_lock_replaced() (
    source "$UPDATER_SCRIPT"

    local fixture_dir="${TEST_ROOT}/orphaned lock"
    mkdir -p "$fixture_dir"
    LOG_FILE="${fixture_dir}/updater.log"
    : > "$LOG_FILE"
    UPDATE_LOCK_FILE="${fixture_dir}/update.lock"

    # A live update run holds the lock: still a duplicate.
    /usr/bin/lockf -s -t 0 "$UPDATE_LOCK_FILE" /bin/bash -c 'sleep 5' "${SCRIPT_NAME}-holder" &
    local holder_pid=$!
    sleep 1
    local rc=0
    ( acquire_update_lock ) || rc=$?
    kill "$holder_pid" 2>/dev/null || true
    wait "$holder_pid" 2>/dev/null || true
    assert_eq "2" "$rc" "lock held by an update run"
    assert_contains "$LOG_FILE" "already active"

    # Only an orphan that inherited the fd (like op daemon) holds it: replace the file and take the lock.
    : > "$LOG_FILE"
    /bin/bash -c 'exec 9>"$1"; /usr/bin/lockf -s -t 0 9; exec sleep 5' orphan "$UPDATE_LOCK_FILE" &
    holder_pid=$!
    sleep 1
    /usr/bin/lockf -s -t 0 "$UPDATE_LOCK_FILE" /usr/bin/true && fail "orphan fixture did not hold the lock"
    rc=0
    ( acquire_update_lock && /usr/bin/lockf -s -t 0 "$UPDATE_LOCK_FILE" /usr/bin/true && exit 9; exit 0 ) || rc=$?
    kill "$holder_pid" 2>/dev/null || true
    wait "$holder_pid" 2>/dev/null || true
    assert_eq "0" "$rc" "orphaned lock replaced and held"
    assert_contains "$LOG_FILE" "held only by processes outside any update run: ${holder_pid} (sleep)"
)

test_refresh_cached_script() (
    source "$UPDATER_SCRIPT"

    local fixture_dir="${TEST_ROOT}/refresh cached"
    local cached_dir="${fixture_dir}/Application Scripts"
    local bin_dir="${fixture_dir}/bin"
    local marker="${fixture_dir}/ran"
    mkdir -p "$cached_dir" "$bin_dir"
    LOG_FILE="${fixture_dir}/updater.log"
    SCRIPT_DIR="$cached_dir"
    ORIGINAL_ARGS=(--fixture)

    write_fixture() {
        printf '#!/bin/bash\n# PACKAGE UPDATE STARTED\necho %s > "%s"\n' "$2" "$marker" > "$1"
    }
    reset_case() {
        : > "$LOG_FILE"
        rm -f "$marker" "${fixture_dir}/onedrive.sh"
        write_fixture "${cached_dir}/Update-AllPackages_Mac.sh" old
    }
    run_refresh() {
        ( PATH="${bin_dir}:${PATH}"; refresh_cached_script; echo kept > "$marker" ) </dev/null >/dev/null 2>&1 || true
    }
    UPDATER_SOURCE_PATHS=("${fixture_dir}/missing.sh" "${fixture_dir}/onedrive.sh")

    # OneDrive copy wins and the updater restarts on it.
    reset_case
    write_fixture "${fixture_dir}/onedrive.sh" onedrive
    printf '#!/bin/bash\nexit 99\n' > "${bin_dir}/curl"
    chmod +x "${bin_dir}/curl"
    run_refresh
    assert_eq "onedrive" "$(cat "$marker")" "OneDrive refresh restarted on new copy"
    assert_files_equal "${fixture_dir}/onedrive.sh" "${cached_dir}/Update-AllPackages_Mac.sh"

    # OneDrive unreadable (launchd/TCC): fall back to GitHub.
    reset_case
    cat > "${bin_dir}/curl" <<EOF
#!/bin/bash
while [ "\$1" != "-o" ]; do shift; done
printf '#!/bin/bash\n# PACKAGE UPDATE STARTED\necho github > "%s"\n' "$marker" > "\$2"
EOF
    run_refresh
    assert_eq "github" "$(cat "$marker")" "GitHub refresh restarted on new copy"
    assert_contains "$LOG_FILE" "refreshed from https://raw.githubusercontent.com/"

    # A download that fails the syntax check never replaces the cached copy.
    reset_case
    printf '#!/bin/bash\nwhile [ "$1" != "-o" ]; do shift; done\necho "if then PACKAGE UPDATE STARTED" > "$2"\n' > "${bin_dir}/curl"
    run_refresh
    assert_eq "kept" "$(cat "$marker")" "invalid download keeps running"
    assert_contains "${cached_dir}/Update-AllPackages_Mac.sh" "echo old"
    assert_contains "$LOG_FILE" "Running cached copy"
    [ -z "$(ls -A "$cached_dir" | grep '^\.updater-refresh')" ] || fail "refresh left a temp file behind"
)

test_run_phase_messages() (
    source "$UPDATER_SCRIPT"

    local fixture_dir="${TEST_ROOT}/phase messages"
    mkdir -p "$fixture_dir"
    LOG_FILE="${fixture_dir}/updater.log"
    : > "$LOG_FILE"

    notable_phase() {
        log "Info" "============================================================"
        log "Info" "Checking things"
        log "Success" "Everything is fine"
        log "Info" "trailing detail"
    }
    quiet_phase() {
        log "Info" "STARTING THING"
        log "Info" "thing not installed. Skipping."
        log "Info" "============================================================"
    }

    run_phase PHASE_RESULT notable_phase >/dev/null
    assert_eq "Everything is fine" "$PHASE_RESULT" "Phase message prefers the last Success/Warning/Error line"
    run_phase PHASE_RESULT quiet_phase >/dev/null
    assert_eq "thing not installed. Skipping." "$PHASE_RESULT" "Phase message falls back to the last Info line"
)

test_last_run_json() (
    source "$UPDATER_SCRIPT"

    local fixture_dir="${TEST_ROOT}/last run"
    mkdir -p "$fixture_dir"
    LOG_DIR="$fixture_dir"
    SCRIPT_DIR="$MACOS_DIR"
    SCRIPT_NAME="Update-AllPackages_Mac"
    MACHINE_NAME="host-a.local"
    LOG_FILE="${fixture_dir}/updater.log"
    : > "$LOG_FILE"

    BREW_STATUS="Success"
    BREW_MESSAGE=$'Homebrew "quoted" back\\slash\ttab caf\xc3\xa9'
    MAS_STATUS="Skipped"
    MAS_MESSAGE=""
    MACUPDATER_STATUS="Success"
    MACUPDATER_MESSAGE="MacUpdater found no non-MAS app updates."
    NPM_STATUS="Warning"
    NPM_MESSAGE=$'first line\nsecond line'
    CLAUDE_CODE_STATUS="Success"
    CLAUDE_CODE_MESSAGE="ok"
    CLAUDE_DESKTOP_STATUS="Auto-update"
    CLAUDE_DESKTOP_MESSAGE="ok"
    PIP_STATUS="Skipped"
    PIP_MESSAGE="ok"
    PIPX_STATUS="Success"
    PIPX_MESSAGE="ok"
    RUSTUP_STATUS="Success"
    RUSTUP_MESSAGE="ok"
    LOG_CLEANUP_STATUS="Success"
    LOG_CLEANUP_MESSAGE="ok"
    MACUPDATER_MANUAL_ENTRIES=$'VMware Fusion\t26.0.0\t26.0.1\t/Applications/VMware Fusion.app\tUpdate it from the vendor.\n'

    local json_path="${LOG_DIR}/Update-AllPackages_Mac_host-a.local_last-run.json"
    write_last_run_json 2 "2026-10-03T09:46:13Z" "2026-10-03T09:46:39Z"

    assert_file_exists "$json_path"
    assert_file_absent "${json_path}.tmp"

    local expected_sha=""
    expected_sha="$(file_sha256 "$UPDATER_SCRIPT")"
    EXPECTED_BREW_MESSAGE="$BREW_MESSAGE" EXPECTED_NPM_MESSAGE="$NPM_MESSAGE" \
        EXPECTED_SHA="$expected_sha" EXPECTED_LOG_FILE="$LOG_FILE" EXPECTED_SOURCE="${MACOS_DIR}/Update-AllPackages_Mac.sh" \
        python3 - "$json_path" <<'PY' || fail "last-run JSON content check failed"
import json
import os
import sys

with open(sys.argv[1], "r", encoding="utf-8") as f:
    data = json.load(f)

assert data["schemaVersion"] == 1
assert data["script"] == "Update-AllPackages_Mac"
assert data["machine"] == "host-a.local"
assert data["startedAtUtc"] == "2026-10-03T09:46:13Z"
assert data["updatesCompletedAtUtc"] == "2026-10-03T09:46:39Z"
assert data["exitCode"] == 2 and isinstance(data["exitCode"], int)
assert data["outcome"] == "warning"
assert data["logFile"] == os.environ["EXPECTED_LOG_FILE"]
assert data["source"]["path"] == os.environ["EXPECTED_SOURCE"]
assert data["source"]["sha256"] == os.environ["EXPECTED_SHA"] and len(data["source"]["sha256"]) == 64
assert list(data["phases"]) == [
    "Brew", "Mas", "MacUpdater", "Npm", "ClaudeCode",
    "ClaudeDesktop", "Pip", "Pipx", "Rustup", "LogCleanup",
]
assert data["phases"]["Brew"] == {"status": "Success", "message": os.environ["EXPECTED_BREW_MESSAGE"]}
assert data["phases"]["Npm"] == {"status": "Warning", "message": os.environ["EXPECTED_NPM_MESSAGE"]}
assert data["phases"]["Mas"] == {"status": "Skipped", "message": ""}
assert data["manualUpdates"] == [{
    "name": "VMware Fusion", "installedVersion": "26.0.0", "newestVersion": "26.0.1",
    "path": "/Applications/VMware Fusion.app", "hint": "Update it from the vendor.",
}]
PY

    local code=""
    local expected_outcome=""
    local actual_outcome=""
    for code in 0 1 2; do
        case "$code" in
            0) expected_outcome="clean" ;;
            1) expected_outcome="error" ;;
            2) expected_outcome="warning" ;;
        esac
        write_last_run_json "$code" "2026-10-03T09:46:13Z" "2026-10-03T09:46:39Z"
        actual_outcome="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["outcome"])' "$json_path")"
        assert_eq "$expected_outcome" "$actual_outcome" "Outcome for exit code ${code}"
    done
)

test_pip_skips_bulk_upgrades() (
    source "$UPDATER_SCRIPT"

    local fixture_dir="${TEST_ROOT}/pip skip"
    local mock_bin="${fixture_dir}/bin"
    local calls_file="${fixture_dir}/pip3.calls"
    mkdir -p "$mock_bin"
    : > "$calls_file"
    LOG_FILE="${fixture_dir}/updater.log"
    : > "$LOG_FILE"

    cat > "${mock_bin}/pip3" <<'MOCK'
#!/bin/bash
printf '%s\n' "$*" >> "$PIP3_CALLS_FILE"
MOCK
    chmod 755 "${mock_bin}/pip3"

    PATH="${mock_bin}:${PATH}"
    PIP3_CALLS_FILE="$calls_file"
    export PIP3_CALLS_FILE
    PIP_STATUS="Success"
    update_pip >/dev/null

    assert_eq "Skipped" "$PIP_STATUS" "pip bulk update status"
    [ ! -s "$calls_file" ] || fail "update_pip must not invoke pip3 (calls: $(cat "$calls_file"))"
)

test_uv_tool_fallback_without_pipx() (
    source "$UPDATER_SCRIPT"

    local fixture_dir="${TEST_ROOT}/uv fallback"
    local mock_bin="${fixture_dir}/bin"
    local calls_file="${fixture_dir}/uv.calls"
    mkdir -p "$mock_bin"
    : > "$calls_file"
    LOG_FILE="${fixture_dir}/updater.log"
    : > "$LOG_FILE"

    cat > "${mock_bin}/uv" <<'MOCK'
#!/bin/bash
printf '%s\n' "$*" >> "$UV_CALLS_FILE"
MOCK
    chmod 755 "${mock_bin}/uv"

    PATH="${mock_bin}:/usr/bin:/bin"
    if command -v pipx >/dev/null 2>&1; then
        printf 'SKIP: pipx is installed in the base PATH; cannot test the uv fallback here\n'
        return 0
    fi

    UV_CALLS_FILE="$calls_file"
    export UV_CALLS_FILE
    PIPX_STATUS="Skipped"
    update_pipx >/dev/null </dev/null

    assert_eq "Success" "$PIPX_STATUS" "uv fallback status"
    assert_contains "$calls_file" "tool upgrade --all"
)

test_npm_channel_shadow_warning() (
    source "$UPDATER_SCRIPT"

    local fixture_dir="${TEST_ROOT}/npm shadow"
    local mock_bin="${fixture_dir}/bin"
    mkdir -p "$mock_bin"
    LOG_FILE="${fixture_dir}/updater.log"
    : > "$LOG_FILE"
    NPM_CHANNEL_PREFIX="${fixture_dir}/channel"
    NVM_DIR="${fixture_dir}/nvm"
    mkdir -p "${NPM_CHANNEL_PREFIX}/lib/node_modules/@openai/codex" "${fixture_dir}/brew"
    printf '{"version":"0.176.0"}' > "${NPM_CHANNEL_PREFIX}/lib/node_modules/@openai/codex/package.json"

    cat > "${mock_bin}/npm" <<MOCK
#!/bin/bash
[ "\$*" = "prefix -g" ] && printf '%s\n' "${fixture_dir}/brew"
MOCK
    chmod 755 "${mock_bin}/npm"
    PATH="${mock_bin}:${PATH}"

    warn_shadowing_npm_channel_package "@openai/codex" >/dev/null \
        || fail "no other copy must not warn"
    assert_not_contains "$LOG_FILE" "Unmanaged copy"

    local stale="${NVM_DIR}/versions/node/v24.0.0/lib/node_modules/@openai/codex"
    mkdir -p "$stale"
    printf '{"version":"0.146.0"}' > "${stale}/package.json"
    if warn_shadowing_npm_channel_package "@openai/codex" >/dev/null; then
        fail "stale nvm copy must report a failure"
    fi
    assert_contains "$LOG_FILE" "Unmanaged copy of @openai/codex@0.146.0 in ${NVM_DIR}/versions/node/v24.0.0"
)

test_codex_daemon_sync() (
    source "$UPDATER_SCRIPT"

    local fixture_dir="${TEST_ROOT}/codex daemons"
    local calls_file="${fixture_dir}/calls"
    mkdir -p "${fixture_dir}/current/packages/app-server-daemon" \
        "${fixture_dir}/stale/packages/app-server-daemon" "${fixture_dir}/absent"
    LOG_FILE="${fixture_dir}/updater.log"
    : > "$LOG_FILE"
    : > "$calls_file"
    CODEX_DAEMON_HOMES=("${fixture_dir}/current" "${fixture_dir}/stale" "${fixture_dir}/absent")

    local mock_codex="${fixture_dir}/codex"
    cat > "$mock_codex" <<MOCK
#!/bin/bash
printf '%s %s\n' "\$CODEX_HOME" "\$*" >> "$calls_file"
case "\$CODEX_HOME" in
    */current) v="0.178.0" ;;
    *) v="0.162.0" ;;
esac
[ "\$*" = "app-server daemon version" ] && printf '{"status":"running","managedCodexVersion":"%s"}\n' "\$v"
exit 0
MOCK
    chmod 755 "$mock_codex"

    sync_codex_daemons "$mock_codex" "0.178.0" >/dev/null || fail "daemon sync must succeed"
    assert_contains "$calls_file" "${fixture_dir}/stale app-server daemon update --from-cli -y"
    assert_not_contains "$calls_file" "${fixture_dir}/current app-server daemon update"
    assert_not_contains "$calls_file" "${fixture_dir}/absent"
    assert_contains "$LOG_FILE" "from 0.162.0 to 0.178.0"
)

assert_contains "$UPDATER_SCRIPT" 'if [ "${BASH_SOURCE[0]}" = "$0" ]; then'
assert_contains "$SETUP_SCRIPT" 'if [ "${BASH_SOURCE[0]}" = "$0" ]; then'
assert_contains "$UPDATER_SCRIPT" 'managed_packages.add("@anthropic-ai/claude-code")'
assert_not_contains "$UPDATER_SCRIPT" '@anthropic-ai/claude-code@next'
test_sourcing_does_not_create_log_directory
printf 'PASS: updater sourcing has no filesystem writes\n'
test_summary_exit_codes
printf 'PASS: summary exit statuses\n'
test_claude_code_update_status
printf 'PASS: Claude Code native update statuses\n'
test_host_scoped_log_retention
printf 'PASS: host-scoped path-safe log retention\n'
test_run_with_timeout
printf 'PASS: timeout helper (native and portable paths)\n'
test_log_writes_do_not_hold_log_open
printf 'PASS: log writes reopen the log file (OneDrive-safe)\n'
test_brew_cask_upgrades
printf 'PASS: per-cask greedy upgrades skip stale and self-updated apps\n'
test_phase_timeout_sets_error_status
test_mas_skipped_without_sudo
printf 'PASS: timed-out phase reports Error\n'
test_mas_skipped_without_sudo
printf 'PASS: mas skipped without sudo credentials\n'
test_relaunch_skipped_while_locked
printf 'PASS: no Terminal relaunch while another run holds the lock\n'
test_orphaned_lock_replaced
printf 'PASS: lock held only by an orphaned daemon is replaced\n'
test_refresh_cached_script
printf 'PASS: cached updater refresh from OneDrive, then GitHub\n'
test_run_phase_messages
printf 'PASS: phase message capture\n'
test_last_run_json
printf 'PASS: last-run JSON\n'
assert_not_contains "$UPDATER_SCRIPT" 'pip3 install'
assert_not_contains "$UPDATER_SCRIPT" 'pip3 list'
test_pip_skips_bulk_upgrades
printf 'PASS: pip bulk upgrades stay skipped\n'
test_uv_tool_fallback_without_pipx
printf 'PASS: uv tool fallback\n'
test_npm_channel_shadow_warning
printf 'PASS: stale npm channel copies in other prefixes are flagged\n'
test_codex_daemon_sync
printf 'PASS: stale Codex app-server daemons are re-pinned to the CLI\n'
if [ -x /usr/bin/plutil ]; then
    test_launchd_rendering
    printf 'PASS: launchd rendering policy\n'
else
    printf 'SKIP: launchd rendering policy (needs macOS plutil)\n'
fi
