#!/usr/bin/env bats
#
# Tests for the v3.0.0 breaking changes: defaults, scheduled presets,
# read-only audits, opt-in domain probing and opt-in account deletion.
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
    export XDG_CONFIG_HOME="$TEST_TMP/xdg"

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

# --- Defaults ----------------------------------------------------------------

@test "version is 3.0.0" {
    run_clean --version
    [[ "$OUT" == *"v3.0.0"* ]]
}

@test "concurrency defaults to Mastodon's own default of 5" {
    run_clean --media --dry-run
    [[ "$OUT" == *"media remove --days 90 --concurrency 5"* ]]
}

@test "remote statuses default to upstream's 90 days" {
    run_clean --remote-statuses --yes
    [[ "$OUT" == *"statuses remove --days 90"* ]]
}

@test "the inactive threshold defaults to 730 days" {
    run_clean --account-cleanup --dry-run
    [[ "$OUT" == *"Inactive threshold:    730 days"* ]]
}

# --- Scheduled presets -------------------------------------------------------

@test "--daily only touches cached media" {
    run_clean --daily --yes
    [ "$RC" -eq 0 ]
    [[ "$OUT" == *"media remove --days"* ]]
    [[ "$OUT" == *"media remove --prune-profiles"* ]]
    [[ "$OUT" == *"preview_cards remove"* ]]
    [[ "$OUT" != *"accounts"* ]]
    [[ "$OUT" != *"statuses remove"* ]]
}

@test "--weekly adds prune, remote statuses and orphans, not cull" {
    run_clean --weekly --yes
    [ "$RC" -eq 0 ]
    [[ "$OUT" == *"accounts prune"* ]]
    [[ "$OUT" == *"statuses remove"* ]]
    [[ "$OUT" == *"media remove-orphans"* ]]
    [[ "$OUT" != *"accounts cull"* ]]
    [[ "$OUT" != *"search deploy"* ]]
}

@test "--monthly adds cull and search index maintenance" {
    export MM_STUB_ES=true
    run_clean --monthly --yes
    [ "$RC" -eq 0 ]
    [[ "$OUT" == *"accounts cull"* ]]
    [[ "$OUT" == *"search deploy"* ]]
    [[ "$OUT" == *"accounts prune"* ]]
}

@test "--maintenance is an alias of --weekly" {
    run_clean --maintenance --yes
    steps_m=$(grep 'Steps:' <<< "$OUT")
    run_clean --weekly --yes
    steps_w=$(grep 'Steps:' <<< "$OUT")
    [ "${steps_m#*Steps:}" = "${steps_w#*Steps:}" ]
}

@test "--full still runs everything" {
    export MM_STUB_ES=true
    run_clean --full --yes
    [ "$RC" -eq 0 ]
    for cmd in "domains purge" "accounts cull" "accounts prune" "statuses remove" \
               "search deploy" "feeds build" "cache clear"; do
        [[ "$OUT" == *"$cmd"* ]] || { echo "missing: $cmd"; return 1; }
    done
}

# --- Read-only audits --------------------------------------------------------

@test "--media-audit is read-only and needs no --yes" {
    run_clean --media-audit
    [ "$RC" -eq 0 ]
    [[ "$OUT" == *"media usage"* ]]
    [[ "$OUT" == *"media remove-orphans --dry-run"* ]]
    [[ "$OUT" != *"media remove --days"* ]]
}

@test "--domain-audit lists blocks and skips the probe by default" {
    run_clean --domain-audit
    [ "$RC" -eq 0 ]
    [[ "$OUT" == *"SEVERITY"* ]]
    [[ "$OUT" == *"pass --probe-domains"* ]]
    [[ "$OUT" != *"unreachable"* ]]
}

@test "--probe-domains runs the reachability probe" {
    run_clean --domain-audit --probe-domains
    [ "$RC" -eq 0 ]
    [[ "$OUT" == *"unreachable (ConnectionError)"* ]]
}

@test "the probe uses Mastodon's Request class with a time limit" {
    run grep -c "Request.new(:head" "$SCRIPT"
    [ "$output" -eq 1 ]
    run grep -c "Net::HTTP" "$SCRIPT"
    [ "$output" -eq 0 ]
}

# --- Inactive account deletion ----------------------------------------------

@test "--account-cleanup lists but does not delete without the opt-in" {
    run_clean --account-cleanup --yes
    [ "$RC" -eq 0 ]
    [[ "$OUT" == *"Total inactive: 1"* ]]
    [[ "$OUT" == *"pass --delete-inactive-local"* ]]
    [[ "$OUT" != *"DELETED"* ]]
    grep -Eq 'inactive-delete +skipped' <<< "$OUT"
}

@test "--yes alone does not confirm account deletion" {
    run_clean --account-cleanup --yes
    [[ "$OUT" != *"destructive steps (--yes supplied): inactive-delete"* ]]
}

@test "the opt-in adds account deletion to the confirmation" {
    run_clean --account-cleanup --delete-inactive-local
    [ "$RC" -eq 1 ]
    [[ "$OUT" == *"Refusing destructive action without --yes"*"inactive-delete"* ]]
    [[ "$OUT" != *"DELETED"* ]]
}

@test "deletion with the opt-in records every handle" {
    run_clean --account-cleanup --delete-inactive-local --yes
    [ "$RC" -eq 0 ]
    [[ "$OUT" == *"DELETED alice"* ]]
    grep -q " alice$" deleted-accounts.log
    [ "$(stat -c '%a' deleted-accounts.log)" = "600" ]
}

@test "--deletion-log sets the audit file" {
    run_clean --account-cleanup --delete-inactive-local --yes --deletion-log "$TEST_TMP/audit.log"
    grep -q " alice$" "$TEST_TMP/audit.log"
}

@test "exceeding --max-deletions deletes nothing and fails" {
    export MM_STUB_TOO_MANY=1
    run_clean --account-cleanup --delete-inactive-local --yes
    [ "$RC" -eq 1 ]
    [[ "$OUT" == *"exceed --max-deletions"* ]]
    [ ! -s deleted-accounts.log ]
}

@test "a dry run previews deletion even without the opt-in" {
    run_clean --account-cleanup --dry-run
    [ "$RC" -eq 0 ]
    [[ "$OUT" == *"[DRY RUN] would delete alice"* ]]
}

@test "deletion excludes staff, bots, recent posters and recent API users" {
    for guard in "role_id: nil" "a.bot?" "a.suspended?" "last_status_at" "last_used_at"; do
        grep -qF "$guard" "$SCRIPT" || { echo "missing guard: $guard"; return 1; }
    done
}

@test "an existing deletion log is tightened to 0600" {
    echo "earlier" > deleted-accounts.log
    chmod 644 deleted-accounts.log
    run_clean --account-cleanup --delete-inactive-local --yes
    [ "$RC" -eq 0 ]
    [ "$(stat -c '%a' deleted-accounts.log)" = "600" ]
    grep -q earlier deleted-accounts.log
}

@test "the recent-token check is one subquery, not a query per user" {
    run grep -c "where.not(id: recent_api)" "$SCRIPT"
    [ "$output" -eq 1 ]
    run grep -c "where.not(resource_owner_id: nil)" "$SCRIPT"
    [ "$output" -eq 1 ]
}

@test "revoked tokens with recent use still protect the account" {
    run grep -c "AccessToken.where(revoked_at: nil)" "$SCRIPT"
    [ "$output" -eq 0 ]
}

@test "a deletion log that cannot be written fails the step" {
    [ "$(id -u)" -eq 0 ] && skip "root can write anywhere"
    mkdir -p "$TEST_TMP/ro"
    chmod 500 "$TEST_TMP/ro"
    run_clean --account-cleanup --delete-inactive-local --yes --deletion-log "$TEST_TMP/ro/audit.log"
    [ "$RC" -eq 1 ]
    [[ "$OUT" == *"Could not record deleted handles"* ]]
    [[ "$OUT" == *"DELETED alice"* ]]
}
