#!/usr/bin/env bats
#
# Regression tests for the v3.0.0 correctness fixes.
#
bats_require_minimum_version 1.5.0

setup() {
    REPO_ROOT="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
    SCRIPT="${MM_SCRIPT:-$REPO_ROOT/clean.sh}"
    STUBS="$BATS_TEST_DIRNAME/stubs"

    TEST_TMP="$(mktemp -d)"
    export PATH="$TEST_TMP/bin:$PATH"
    mkdir -p "$TEST_TMP/bin"
    cp "$STUBS/rails" "$STUBS/tootctl" "$TEST_TMP/bin/"
    chmod +x "$TEST_TMP/bin/rails" "$TEST_TMP/bin/tootctl"
    export MM_LOCK_FILE="$TEST_TMP/mm.lock"

    cd "$TEST_TMP" || return 1
}

teardown() {
    cd / && rm -rf "$TEST_TMP"
}

run_clean() {
    run bash -c "bash '$SCRIPT' \"\$@\" > '$TEST_TMP/out.log' 2>&1 < /dev/null; echo \"rc=\$?\"" -- "$@"
    RC=$(sed -n 's/^rc=//p' <<< "${output}")
    OUT="$(cat "$TEST_TMP/out.log")"
}

# --- Domain severity ---------------------------------------------------------

@test "domain purge only targets suspended domains by default" {
    run_clean --domains --yes --dry-run
    [ "$RC" -eq 0 ]
    [[ "$OUT" == *"domains purge bad.example good.example"* ]]
    [[ "$OUT" != *"limited.example"* ]]
}

@test "--severity all includes silenced domains" {
    run_clean --domains --yes --dry-run --severity all
    [ "$RC" -eq 0 ]
    [[ "$OUT" == *"limited.example"* ]]
}

@test "--severity rejects noop and unknown values" {
    run_clean --domains --yes --severity noop
    [ "$RC" -eq 2 ]
    [[ "$OUT" == *"Invalid value for --severity"* ]]
}

# --- Export safety -----------------------------------------------------------

@test "a failed export keeps the previous export" {
    echo "previous" > domain_blocks.txt
    export MM_STUB_EXPORT_FAIL=1
    run_clean --domains --yes
    [ "$RC" -eq 1 ]
    [ "$(cat domain_blocks.txt)" = "previous" ]
    [[ "$OUT" == *"stub export failure"* ]]
}

@test "a successful export replaces the previous export" {
    echo "previous" > domain_blocks.txt
    run_clean --domains --yes
    [ "$RC" -eq 0 ]
    grep -q bad.example domain_blocks.txt
    ! compgen -G 'domain_blocks.txt.tmp.*' >/dev/null
}

@test "export path reaches Ruby via the environment, not the source" {
    run grep -c "File.open('\$DOMAIN_BLOCKS_FILE'" "$SCRIPT"
    [ "$output" -eq 0 ]
}

# --- Numeric parsing ---------------------------------------------------------

@test "leading zeros are normalised, not read as octal" {
    run_clean --concurrency 08 --feeds
    [ "$RC" -eq 0 ]
    [[ "$OUT" == *"--concurrency 8"* ]]
    [[ "$OUT" != *"value too great for base"* ]]
}

@test "leading zeros cannot bypass the range check" {
    run_clean --concurrency 0999 --feeds
    [ "$RC" -eq 2 ]
    [[ "$OUT" == *"Concurrency must be between"* ]]
    [[ "$OUT" != *"stub-tootctl"* ]]
}

@test "values large enough to wrap 64-bit arithmetic are rejected" {
    run_clean --media-days 18446744073709551617 --media --dry-run
    [ "$RC" -eq 2 ]
    [[ "$OUT" == *"Invalid value for --media-days"* ]]
}

@test "a missing numeric value is rejected" {
    run_clean --media --media-days
    [ "$RC" -eq 2 ]
    [[ "$OUT" == *"Invalid value for --media-days"* ]]
}

# --- Run lock ----------------------------------------------------------------

@test "a stale lock from a dead process is replaced" {
    # The PID of a process that has already exited.
    bash -c 'echo $$' > "$MM_LOCK_FILE"
    run_clean --feeds
    [ "$RC" -eq 0 ]
    [[ "$OUT" == *"Removed stale lock"* ]]
    [ ! -e "$MM_LOCK_FILE" ]
}

@test "a lock held by a live process blocks the run" {
    echo $$ > "$MM_LOCK_FILE"
    run_clean --feeds
    [ "$RC" -eq 3 ]
    [[ "$OUT" == *"Another run is already in progress"* ]]
    [ -e "$MM_LOCK_FILE" ]
}

@test "an empty lock file is treated as stale" {
    : > "$MM_LOCK_FILE"
    run_clean --feeds
    [ "$RC" -eq 0 ]
}

@test "MM_LOCKED in the environment no longer bypasses the lock" {
    echo $$ > "$MM_LOCK_FILE"
    export MM_LOCKED=1
    run_clean --feeds
    [ "$RC" -eq 3 ]
}

@test "the lock is released after a run" {
    run_clean --feeds
    [ "$RC" -eq 0 ]
    [ ! -e "$MM_LOCK_FILE" ]
}

@test "the lock does not default to world-writable /tmp" {
    run grep -c 'TMPDIR:-/tmp}/mastodon-maintenance.lock' "$SCRIPT"
    [ "$output" -eq 0 ]
}

# --- Logging -----------------------------------------------------------------

@test "--log-file captures tootctl output, not just script messages" {
    run_clean --log-file "$TEST_TMP/run.log" --feeds
    [ "$RC" -eq 0 ]
    grep -q "stub-tootctl: feeds build" "$TEST_TMP/run.log"
}

@test "--log-file appends instead of truncating" {
    echo "earlier run" > "$TEST_TMP/run.log"
    run_clean --log-file "$TEST_TMP/run.log" --feeds
    grep -q "earlier run" "$TEST_TMP/run.log"
}

@test "--log-file creates the log with mode 0600" {
    run_clean --log-file "$TEST_TMP/new.log" --feeds
    [ "$(stat -c '%a' "$TEST_TMP/new.log")" = "600" ]
}

@test "--log-file records rails runner output" {
    run_clean --log-file "$TEST_TMP/run.log" --domain-audit --yes --dry-run
    grep -q "bad.example" "$TEST_TMP/run.log"
}

@test "a failing command's status survives the log pipe" {
    export MM_STUB_FAIL="feeds build"
    run_clean --log-file "$TEST_TMP/run.log" --feeds
    [ "$RC" -eq 1 ]
}

@test "the log file is free of colour escape codes" {
    run_clean --log-file "$TEST_TMP/run.log" --feeds
    ! grep -q $'\033' "$TEST_TMP/run.log"
}

# --- Versions and docs -------------------------------------------------------

@test "the current stable release does not trigger the newer-than-tested warning" {
    export MM_STUB_VERSION=4.7.6
    run_clean --feeds
    [ "$RC" -eq 0 ]
    [[ "$OUT" != *"newer than the tested version"* ]]
}

@test "help lists --media and --accounts as destructive" {
    run_clean --help
    destructive="${OUT#*DESTRUCTIVE OPERATIONS:}"
    [[ "$destructive" == *"--media,"* ]]
    [[ "$destructive" == *"--accounts,"* ]]
    [[ "$destructive" == *"--maintenance,"* ]]
}

@test "messages are printed literally, not as escape sequences" {
    run grep -c 'echo -e "\${color}' "$SCRIPT"
    [ "$output" -eq 0 ]
}

@test "a failed export skips the purge instead of using a stale file" {
    echo "stale.example" > domain_blocks.txt
    export MM_STUB_EXPORT_FAIL=1
    run_clean --domains --yes
    [ "$RC" -eq 1 ]
    [[ "$OUT" != *"stub-tootctl: domains purge"* ]]
}

@test "a failed export's diagnostic reaches the log" {
    export MM_STUB_EXPORT_FAIL=1
    run_clean --domains --yes --log-file "$TEST_TMP/run.log"
    grep -q "stub export failure" "$TEST_TMP/run.log"
}

@test "a lock held by another user's live process blocks the run" {
    # PID 1 always exists; for a non-root user kill -0 fails with EPERM.
    echo 1 > "$MM_LOCK_FILE"
    run_clean --feeds
    [ "$RC" -ne 0 ]
    [[ "$OUT" == *"Another run is already in progress"* ]]
}

@test "an in-progress stale-lock recovery is not raced" {
    bash -c 'echo $$' > "$MM_LOCK_FILE"
    mkdir "$MM_LOCK_FILE.recover"
    run_clean --feeds
    [ "$RC" -ne 0 ]
    [[ "$OUT" == *"Lock recovery in progress"* ]]
    [[ "$OUT" != *"stub-tootctl"* ]]
}

@test "the lock file is never empty while held" {
    export MM_STUB_SLEEP=2
    bash "$SCRIPT" --feeds >/dev/null 2>&1 &
    pid=$!
    for _ in $(seq 1 50); do [ -e "$MM_LOCK_FILE" ] && break; sleep 0.1; done
    content="$(cat "$MM_LOCK_FILE")"
    wait "$pid"
    [ -n "$content" ]
}

@test "an unwritable lock directory is reported clearly" {
    [ "$(id -u)" -eq 0 ] && skip "root can write anywhere"
    mkdir -p "$TEST_TMP/ro"
    chmod 500 "$TEST_TMP/ro"
    export MM_LOCK_FILE="$TEST_TMP/ro/mm.lock"
    run_clean --feeds
    [ "$RC" -eq 1 ]
    [[ "$OUT" == *"Cannot create lock file"* ]]
}

@test "a directory at the lock path is refused, not treated as a lock" {
    mkdir "$MM_LOCK_FILE"
    run_clean --feeds
    [ "$RC" -eq 1 ]
    [[ "$OUT" == *"is a directory"* ]]
    [[ "$OUT" != *"stub-tootctl"* ]]
}

@test "an abandoned recovery guard is cleared after a minute" {
    bash -c 'echo $$' > "$MM_LOCK_FILE"
    mkdir "$MM_LOCK_FILE.recover"
    touch -d '5 minutes ago' "$MM_LOCK_FILE.recover"
    run_clean --feeds
    [ "$RC" -eq 0 ]
    [[ "$OUT" == *"Removed stale lock"* ]]
}

@test "a failed rename of the export skips the purge" {
    printf '#!/bin/sh\nexit 1\n' > "$TEST_TMP/bin/mv"
    chmod +x "$TEST_TMP/bin/mv"
    run_clean --domains --yes
    [ "$RC" -eq 1 ]
    [[ "$OUT" == *"Could not write"* ]]
    [[ "$OUT" != *"stub-tootctl: domains purge"* ]]
}
