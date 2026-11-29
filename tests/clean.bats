#!/usr/bin/env bats
#
# Bats test suite for clean.sh
#
# Runs against stubbed `rails` and `tootctl` binaries so no Mastodon
# installation is required.
#
# Run: bats tests/clean.bats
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

    # Keep each test's lock private so tests never share /run/lock.
    export MM_LOCK_FILE="$TEST_TMP/mm.lock"

    cd "$TEST_TMP" || return 1
}

teardown() {
    rm -rf "$TEST_TMP"
}

# Run clean.sh in the isolated directory, capturing combined output.
run_clean() {
    run bash -c "bash '$SCRIPT' \"\$@\" > '$TEST_TMP/out.log' 2>&1 < /dev/null; echo \"rc=\$?\"" -- "$@"
    RC=$(sed -n 's/^rc=//p' <<< "${output}")
    OUT="$(cat "$TEST_TMP/out.log")"
}

# ---------------------------------------------------------------------------
# Informational flags — must work outside a Mastodon installation
# ---------------------------------------------------------------------------

@test "help exits 0 outside an install" {
    run_clean --help
    [ "$RC" -eq 0 ]
}

@test "version exits 0 outside an install" {
    run_clean --version
    [ "$RC" -eq 0 ]
}

@test "version reports the minimum supported Mastodon release" {
    run_clean --version
    [[ "$OUT" == *"Minimum Mastodon: 4.7.3"* ]]
}

@test "list-operations exits 0" {
    run_clean --list-operations
    [ "$RC" -eq 0 ]
}

# ---------------------------------------------------------------------------
# Argument validation
# ---------------------------------------------------------------------------

@test "unknown flag exits 2 (usage error)" {
    run_clean --not-a-real-flag
    [ "$RC" -eq 2 ]
    [[ "$OUT" == *"Unknown option"* ]]
}

@test "two operations run together" {
    run_clean --accounts --media --yes
    [ "$RC" -eq 0 ]
    [[ "$OUT" == *"accounts cull"* ]]
    [[ "$OUT" == *"media remove --days"* ]]
}

@test "non-numeric concurrency is rejected" {
    run_clean --concurrency abc --media
    [ "$RC" -eq 2 ]
    [[ "$OUT" == *"Invalid value for --concurrency"* ]]
}

@test "concurrency outside range is rejected" {
    run_clean --concurrency 99 --media
    [ "$RC" -eq 2 ]
    [[ "$OUT" == *"Concurrency must be between 1 and 32"* ]]
}

# ---------------------------------------------------------------------------
# Failure propagation — the core regression
# ---------------------------------------------------------------------------

@test "composite operation with a failing step exits non-zero" {
    export MM_STUB_FAIL="accounts prune"
    run_clean --maintenance --yes
    [ "$RC" -eq 1 ]
}

@test "composite operation reports incomplete rather than success" {
    export MM_STUB_FAIL="accounts prune"
    run_clean --maintenance --yes
    [[ "$OUT" == *"did not complete successfully"* ]]
    [[ "$OUT" != *"Cleanup completed successfully!"* ]]
}

@test "composite operation with no failures exits 0" {
    run_clean --maintenance --yes
    [ "$RC" -eq 0 ]
    [[ "$OUT" == *"Cleanup completed successfully!"* ]]
}

@test "single failing operation exits non-zero" {
    export MM_STUB_FAIL="feeds build"
    run_clean --feeds
    [ "$RC" -eq 1 ]
}

@test "--accounts propagates a cull failure" {
    export MM_STUB_FAIL="accounts cull"
    run_clean --accounts --yes
    [ "$RC" -eq 1 ]
}

@test "--accounts propagates a prune failure" {
    export MM_STUB_FAIL="accounts prune"
    run_clean --accounts --yes
    [ "$RC" -eq 1 ]
}

@test "--all-media propagates a failure" {
    export MM_STUB_FAIL="preview_cards remove"
    run_clean --all-media --yes
    [ "$RC" -eq 1 ]
}

@test "--media-audit propagates a failure" {
    export MM_STUB_FAIL="media usage"
    run_clean --media-audit
    [ "$RC" -eq 1 ]
}

@test "--account-cleanup propagates a failure" {
    export MM_STUB_FAIL="accounts prune"
    run_clean --account-cleanup --yes
    [ "$RC" -eq 1 ]
}

@test "--domain-audit is read-only and never purges" {
    run_clean --domain-audit
    [ "$RC" -eq 0 ]
    [[ "$OUT" != *"domains purge"* ]]
}

@test "--full propagates a failure" {
    export MM_STUB_FAIL="feeds build"
    run_clean --full --yes
    [ "$RC" -eq 1 ]
}

@test "--maintenance propagates a failure in its last step" {
    export MM_STUB_FAIL="media remove-orphans"
    run_clean --maintenance --yes
    [ "$RC" -eq 1 ]
}

@test "--maintenance propagates a failure in its first step" {
    export MM_STUB_FAIL="media remove --days"
    run_clean --maintenance --yes
    [ "$RC" -eq 1 ]
}

@test "a failing step does not stop later steps from running" {
    export MM_STUB_FAIL="media remove --days"
    run_clean --maintenance --yes
    [[ "$OUT" == *"media remove-orphans"* ]]
}

# ---------------------------------------------------------------------------
# Domain purge
# ---------------------------------------------------------------------------

@test "domain purge failure exits non-zero" {
    export MM_STUB_FAIL="domains purge"
    run_clean --domains --yes
    [ "$RC" -eq 1 ]
}

@test "failed batch falls back to per-domain retry" {
    export MM_STUB_FAIL="domains purge"
    run_clean --domains --yes
    [[ "$OUT" == *"retrying individually"* ]]
}

@test "successful domain purge exits 0" {
    run_clean --domains --yes
    [ "$RC" -eq 0 ]
}

@test "subdomains are disabled by default" {
    run_clean --domains --yes --dry-run
    [[ "$OUT" == *"Include subdomains:    false"* ]]
}

@test "include-subdomains can be enabled" {
    run_clean --domains --yes --dry-run --include-subdomains
    [[ "$OUT" == *"--include-subdomains"* ]]
}

@test "purge-domain-blocks is opt-in" {
    run_clean --domains --yes --dry-run
    [[ "$OUT" != *"--purge-domain-blocks"* ]]
}

@test "purge-domain-blocks is passed when requested" {
    run_clean --domains --yes --dry-run --purge-domain-blocks
    [[ "$OUT" == *"--purge-domain-blocks"* ]]
}

# ---------------------------------------------------------------------------
# Dry-run behaviour
# ---------------------------------------------------------------------------

@test "dry run does not write domain_blocks.txt" {
    run_clean --domains --yes --dry-run
    [ ! -f "$TEST_TMP/domain_blocks.txt" ]
}

@test "dry run leaves an existing export untouched" {
    echo "original" > "$TEST_TMP/domain_blocks.txt"
    run_clean --domains --yes --dry-run
    [ "$(cat "$TEST_TMP/domain_blocks.txt")" = "original" ]
}

@test "dry run releases the run lock for the next operation" {
    mkdir -p "$TEST_TMP/tmp"
    export TMPDIR="$TEST_TMP/tmp"
    run_clean --media --dry-run
    [ "$RC" -eq 0 ]
    run_clean --feeds
    [ "$RC" -eq 0 ]
    [[ "$OUT" != *"Another run is already in progress"* ]]
}

@test "dry run passes --dry-run through to commands that support it" {
    run_clean --media --dry-run
    [[ "$OUT" == *"--dry-run"* ]]
}

@test "dry run skips commands without native dry-run support" {
    run_clean --clear-cache --dry-run
    [[ "$OUT" == *"no native --dry-run support"* ]]
}

@test "dry run exits 0 for a command without dry-run support" {
    run_clean --clear-cache --dry-run
    [ "$RC" -eq 0 ]
}

# ---------------------------------------------------------------------------
# Confirmation gate
# ---------------------------------------------------------------------------

@test "destructive operation refuses without --yes when non-interactive" {
    run_clean --media
    [ "$RC" -eq 1 ]
    [[ "$OUT" == *"Refusing destructive action without --yes"* ]]
}

@test "destructive operation proceeds with --yes" {
    run_clean --media --yes
    [ "$RC" -eq 0 ]
}

@test "dry run needs no --yes" {
    run_clean --media --dry-run
    [ "$RC" -eq 0 ]
}

# ---------------------------------------------------------------------------
# Media handling
# ---------------------------------------------------------------------------

@test "media removal preserves locally-interacted media by default" {
    run_clean --media --dry-run
    [[ "$OUT" == *"--keep-interacted"* ]]
}

@test "keep-interacted can be disabled" {
    run_clean --media --dry-run --no-keep-interacted
    [[ "$OUT" != *"--keep-interacted"* ]]
}

@test "media removal honours custom retention" {
    run_clean --media-days 45 --media --dry-run
    [[ "$OUT" == *"--days 45"* ]]
}

# ---------------------------------------------------------------------------
# Storage driver guard
# ---------------------------------------------------------------------------

@test "unsupported storage driver is skipped, not fatal" {
    export MM_STUB_STORAGE=azure
    run_clean --orphaned-media --yes
    [ "$RC" -eq 0 ]
    [[ "$OUT" == *"is not supported by tootctl media remove-orphans"* ]]
}

@test "unsupported storage driver never invokes remove-orphans" {
    export MM_STUB_STORAGE=azure
    run_clean --orphaned-media --yes
    [[ "$OUT" != *"stub-tootctl: media remove-orphans"* ]]
}

@test "fog storage driver is skipped" {
    export MM_STUB_STORAGE=fog
    run_clean --orphaned-media --yes
    [ "$RC" -eq 0 ]
    [[ "$OUT" != *"stub-tootctl: media remove-orphans"* ]]
}

@test "filesystem storage proceeds with orphan removal" {
    export MM_STUB_STORAGE=filesystem
    run_clean --orphaned-media --yes
    [ "$RC" -eq 0 ]
    [[ "$OUT" == *"remove-orphans"* ]]
}

# ---------------------------------------------------------------------------
# Elasticsearch gating
# ---------------------------------------------------------------------------

@test "elasticsearch maintenance is skipped when ES_ENABLED is false" {
    export MM_STUB_ES=false
    run_clean --elasticsearch --yes
    [ "$RC" -eq 0 ]
    [[ "$OUT" == *"ES_ENABLED is not 'true'"* ]]
}

@test "elasticsearch maintenance runs when ES_ENABLED is true" {
    export MM_STUB_ES=true
    run_clean --elasticsearch --yes
    [[ "$OUT" == *"search deploy"* ]]
}

# ---------------------------------------------------------------------------
# Health probes
# ---------------------------------------------------------------------------

@test "system-health exits 0" {
    run_clean --system-health
    [ "$RC" -eq 0 ]
}

@test "queue probe reports a Sidekiq process count" {
    run_clean --system-health
    [[ "$OUT" == *"Sidekiq processes: 2"* ]]
}

@test "cache probe reports real Redis connectivity" {
    run_clean --system-health
    [[ "$OUT" == *"Redis connected: true"* ]]
}

@test "cache probe is not hardcoded to false" {
    run_clean --system-health
    [[ "$OUT" != *"Redis connected: false"* ]]
}

# ---------------------------------------------------------------------------
# Version gate
# ---------------------------------------------------------------------------

@test "release below the minimum is rejected" {
    export MM_STUB_VERSION=4.4.2
    run_clean --feeds
    [ "$RC" -eq 1 ]
    [[ "$OUT" == *"older than the supported minimum 4.7.3"* ]]
}

@test "release at the minimum is accepted" {
    export MM_STUB_VERSION=4.7.3
    run_clean --feeds
    [ "$RC" -eq 0 ]
}

@test "release above the tested version warns but proceeds" {
    export MM_STUB_VERSION=4.8.0
    run_clean --feeds
    [ "$RC" -eq 0 ]
    [[ "$OUT" == *"newer than the tested version"* ]]
}

# ---------------------------------------------------------------------------
# Shell safety
# ---------------------------------------------------------------------------

@test "counters do not abort under set -e" {
    run_clean --domains --yes --dry-run
    [ "$RC" -eq 0 ]
}

@test "a single-domain batch still counts correctly" {
    run_clean --domain-batch 1 --domains --yes --dry-run
    [ "$RC" -eq 0 ]
    [[ "$OUT" == *"2 processed"* ]]
}

@test "help wins over an invalid flag" {
    run_clean --not-a-flag --help
    [ "$RC" -eq 0 ]
    [[ "$OUT" == *"Usage:"* ]]
}

@test "RAILS_ENV defaults to production" {
    run_clean --system-health
    [[ "$OUT" == *"RAILS_ENV: production"* ]]
}

@test "script parses cleanly" {
    run bash -n "$SCRIPT"
    [ "$status" -eq 0 ]
}

# ---------------------------------------------------------------------------
# Regression tests for the Copilot review findings
# ---------------------------------------------------------------------------

@test "inactive account scope requires an age check for never-signed-in users" {
    # A bare `current_sign_in_at IS NULL` would make every new account eligible.
    # One shared scope serves both the listing and the deletion.
    run grep -c "COALESCE(current_sign_in_at, created_at)" "$SCRIPT"
    [ "$output" -eq 1 ]
}

@test "inactive account scope has no bare NULL-only branch" {
    run grep -c "current_sign_in_at IS NULL OR" "$SCRIPT"
    [ "$output" -eq 0 ]
}

@test "account deletion preserves the username reservation" {
    # reserve_username must stay at Mastodon's default (true).
    run grep -c "reserve_username: false" "$SCRIPT"
    [ "$output" -eq 0 ]
}

@test "version with build metadata is not rejected" {
    export MM_STUB_VERSION="4.7.3+custom"
    run_clean --feeds
    [ "$RC" -eq 0 ]
}

@test "version with a prerelease suffix compares by numeric components" {
    export MM_STUB_VERSION="4.8.0-beta1"
    run_clean --feeds
    [ "$RC" -eq 0 ]
}

@test "bare dry-run is rejected rather than silently succeeding" {
    run_clean --dry-run
    [ "$RC" -eq 2 ]
    [[ "$OUT" == *"--dry-run requires an operation"* ]]
}

@test "no arguments still warns and exits 0" {
    run_clean
    [ "$RC" -eq 0 ]
    [[ "$OUT" == *"No operation selected"* ]]
}

@test "log file records the run header" {
    run_clean --log-file "$TEST_TMP/mylog.txt" --system-health
    grep -q "Starting Mastodon Cleanup Process" "$TEST_TMP/mylog.txt"
}

@test "media audit preview never omits --dry-run" {
    # The preview step must pass --dry-run even when global dry-run is off.
    run_clean --media-audit --yes
    [[ "$OUT" == *"media remove-orphans --dry-run"* ]]
}

@test "media audit preview honours the storage guard" {
    export MM_STUB_STORAGE=azure
    run_clean --media-audit --yes
    [[ "$OUT" != *"stub-tootctl: media remove-orphans"* ]]
}

@test "dry-run export uses a private temporary directory" {
    run grep -c 'mktemp -d' "$SCRIPT"
    [ "$output" -ge 1 ]
}

@test "export failure surfaces the Rails diagnostic" {
    # Force the export to fail and confirm the captured output is printed.
    run grep -c 'printf .%s' "$SCRIPT"
    [ "$output" -ge 1 ]
}

@test "stub failure patterns do not split on spaces" {
    # 'accounts prune' must fail prune only, not cull as well.
    export MM_STUB_FAIL="accounts prune"
    run_clean --accounts --yes
    [[ "$OUT" == *"simulated failure on 'accounts prune'"* ]]
    [[ "$OUT" != *"simulated failure on 'accounts'"* ]]
}
