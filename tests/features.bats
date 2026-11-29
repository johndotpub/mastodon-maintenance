#!/usr/bin/env bats
#
# Tests for the v3.0.0 features: command resolution, multiple operations,
# one confirmation per run, config files, notifications and the run summary.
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
    # Never pick up a real config from the machine running the tests.
    export XDG_CONFIG_HOME="$TEST_TMP/xdg"

    mkdir -p "$TEST_TMP/work"
    cd "$TEST_TMP/work" || return 1
}

teardown() {
    cd / && rm -rf "$TEST_TMP"
}

run_clean() {
    run bash -c "bash '$SCRIPT' \"\$@\" > '$TEST_TMP/out.log' 2>&1 < /dev/null; echo \"rc=\$?\"" -- "$@"
    RC=$(sed -n 's/^rc=//p' <<< "${output}")
    OUT="$(cat "$TEST_TMP/out.log")"
}

count() { grep -c -- "$1" <<< "$OUT" || true; }

# A fake Mastodon checkout whose bin/ wrappers tag their output.
make_install() {
    local dir="$1"
    mkdir -p "$dir/bin"
    printf '#!/usr/bin/env bash\necho "local-bin-tootctl"\nexec "%s" "$@"\n' "$TEST_TMP/bin/tootctl" > "$dir/bin/tootctl"
    printf '#!/usr/bin/env bash\nexec "%s" "$@"\n' "$TEST_TMP/bin/rails" > "$dir/bin/rails"
    chmod +x "$dir/bin/tootctl" "$dir/bin/rails"
}

write_config() {
    printf '%s\n' "$@" > "$TEST_TMP/mm.conf"
    chmod 600 "$TEST_TMP/mm.conf"
}

# --- Command resolution ------------------------------------------------------

@test "bin/tootctl in the current directory is preferred over PATH" {
    make_install "$TEST_TMP/work"
    run_clean --feeds
    [ "$RC" -eq 0 ]
    [[ "$OUT" == *"local-bin-tootctl"* ]]
}

@test "--mastodon-dir runs from that installation" {
    make_install "$TEST_TMP/live"
    run_clean --mastodon-dir "$TEST_TMP/live" --feeds --verbose
    [ "$RC" -eq 0 ]
    [[ "$OUT" == *"local-bin-tootctl"* ]]
    [[ "$OUT" == *"Working directory: $TEST_TMP/live"* ]]
}

@test "--mastodon-dir without bin/ wrappers fails clearly" {
    mkdir -p "$TEST_TMP/empty"
    run_clean --mastodon-dir "$TEST_TMP/empty" --feeds
    [ "$RC" -eq 1 ]
    [[ "$OUT" == *"No executable bin/tootctl"* ]]
}

@test "--exec routes every Mastodon command through the prefix" {
    cat > "$TEST_TMP/bin/fakeexec" <<'SH'
#!/usr/bin/env bash
echo "fakeexec: $*"
cmd="$1"; shift
case "$cmd" in
  bin/tootctl) exec tootctl "$@" ;;
  bin/rails)   exec rails "$@" ;;
esac
SH
    chmod +x "$TEST_TMP/bin/fakeexec"
    run_clean --exec "fakeexec" --feeds --system-health
    [ "$RC" -eq 0 ]
    [[ "$OUT" == *"fakeexec: bin/rails runner"* ]]
    [[ "$OUT" == *"fakeexec: bin/tootctl feeds build"* ]]
}

@test "--exec with a missing command fails clearly" {
    run_clean --exec "no-such-binary exec" --feeds
    [ "$RC" -eq 1 ]
    [[ "$OUT" == *"Exec prefix command not found: no-such-binary"* ]]
}

@test "missing tootctl on PATH points at --mastodon-dir and --exec" {
    rm "$TEST_TMP/bin/tootctl"
    run_clean --feeds
    [ "$RC" -eq 1 ]
    [[ "$OUT" == *"--mastodon-dir"* ]]
    [[ "$OUT" == *"--exec"* ]]
}

@test "an unusable Rails environment stops the run" {
    export MM_STUB_RAILS_FAIL=1
    run_clean --feeds
    [ "$RC" -eq 1 ]
    [[ "$OUT" == *"Rails environment is not usable"* ]]
    [[ "$OUT" != *"stub-tootctl"* ]]
}

@test "the environment is probed with a single Rails boot" {
    cat > "$TEST_TMP/bin/rails" <<SH
#!/usr/bin/env bash
echo boot >> "$TEST_TMP/boots"
exec "$STUBS/rails" "\$@"
SH
    chmod +x "$TEST_TMP/bin/rails"
    run_clean --orphaned-media --elasticsearch --yes
    [ "$RC" -eq 0 ]
    [ "$(wc -l < "$TEST_TMP/boots")" -eq 1 ]
}

# --- Multiple operations and --skip ----------------------------------------

@test "steps shared by two operations run once" {
    run_clean --accounts --maintenance --yes
    [ "$RC" -eq 0 ]
    [ "$(count 'stub-tootctl: accounts cull')" -eq 1 ]
}

@test "--skip removes a step from the plan" {
    run_clean --maintenance --skip feeds,remote-statuses --yes
    [ "$RC" -eq 0 ]
    [[ "$OUT" != *"feeds build"* ]]
    [[ "$OUT" != *"statuses remove"* ]]
    [[ "$OUT" == *"accounts cull"* ]]
}

@test "--skip rejects unknown step names" {
    run_clean --maintenance --skip nonsense --yes
    [ "$RC" -eq 2 ]
    [[ "$OUT" == *"Unknown step for --skip"* ]]
}

@test "skipping every step is a no-op, not an error" {
    run_clean --media --skip media
    [ "$RC" -eq 0 ]
    [[ "$OUT" == *"nothing to do"* ]]
}

@test "list-operations shows the steps of each operation" {
    run_clean --list-operations
    [[ "$OUT" == *"steps: cull prune"* ]]
    [[ "$OUT" == *"[!] destructive"* ]]
}

# --- Confirmation ------------------------------------------------------------

@test "a combined run confirms once, not per step" {
    run_clean --maintenance --yes
    [ "$RC" -eq 0 ]
    [ "$(count 'Proceeding with destructive steps')" -eq 1 ]
}

@test "a refused run deletes nothing" {
    run_clean --feeds --media
    [ "$RC" -eq 1 ]
    [[ "$OUT" == *"Refusing destructive action without --yes"* ]]
    [[ "$OUT" != *"stub-tootctl"* ]]
}

@test "non-destructive operations need no --yes" {
    run_clean --feeds --system-health
    [ "$RC" -eq 0 ]
}

# --- Configuration -----------------------------------------------------------

@test "config file values are applied" {
    write_config "MEDIA_DAYS=45" "CONCURRENCY = 4" "# a comment" "" "KEEP_INTERACTED=false"
    run_clean --config "$TEST_TMP/mm.conf" --media --dry-run
    [ "$RC" -eq 0 ]
    [[ "$OUT" == *"media remove --days 45 --concurrency 4 --dry-run"* ]]
    [[ "$OUT" == *"Config file: $TEST_TMP/mm.conf"* ]]
}

@test "command-line flags override the config file" {
    write_config "MEDIA_DAYS=45"
    run_clean --config "$TEST_TMP/mm.conf" --media-days 12 --media --dry-run
    [[ "$OUT" == *"--days 12"* ]]
}

@test "MM_* environment variables override the config file" {
    write_config "MEDIA_DAYS=45"
    export MM_MEDIA_DAYS=33
    run_clean --config "$TEST_TMP/mm.conf" --media --dry-run
    [[ "$OUT" == *"--days 33"* ]]
}

@test "MM_CONFIG selects the config file" {
    write_config "MEDIA_DAYS=21"
    export MM_CONFIG="$TEST_TMP/mm.conf"
    run_clean --media --dry-run
    [[ "$OUT" == *"--days 21"* ]]
}

@test "the XDG config location is picked up automatically" {
    mkdir -p "$XDG_CONFIG_HOME"
    printf 'MEDIA_DAYS=17\n' > "$XDG_CONFIG_HOME/mastodon-maintenance.conf"
    chmod 600 "$XDG_CONFIG_HOME/mastodon-maintenance.conf"
    run_clean --media --dry-run
    [[ "$OUT" == *"--days 17"* ]]
}

@test "config values are validated like flags" {
    write_config "MEDIA_DAYS=0099x"
    run_clean --config "$TEST_TMP/mm.conf" --media --dry-run
    [ "$RC" -eq 2 ]
    [[ "$OUT" == *"mm.conf:1"* ]]
}

@test "unknown config keys are rejected" {
    write_config "MEDIA_DAZE=10"
    run_clean --config "$TEST_TMP/mm.conf" --media --dry-run
    [ "$RC" -eq 2 ]
    [[ "$OUT" == *"Unknown setting 'MEDIA_DAZE'"* ]]
}

@test "the config file is parsed, never executed" {
    write_config 'NOTIFY_URL=$(touch '"$TEST_TMP"'/pwned)' 'EXEC=`touch '"$TEST_TMP"'/pwned2`'
    run_clean --config "$TEST_TMP/mm.conf" --version
    run_clean --config "$TEST_TMP/mm.conf" --skip feeds --feeds
    [ ! -e "$TEST_TMP/pwned" ]
    [ ! -e "$TEST_TMP/pwned2" ]
}

@test "a group-writable config file is refused" {
    write_config "MEDIA_DAYS=45"
    chmod 664 "$TEST_TMP/mm.conf"
    run_clean --config "$TEST_TMP/mm.conf" --media --dry-run
    [ "$RC" -eq 2 ]
    [[ "$OUT" == *"writable by group or others"* ]]
}

@test "a missing explicit config file is an error" {
    run_clean --config "$TEST_TMP/nope.conf" --media --dry-run
    [ "$RC" -eq 2 ]
    [[ "$OUT" == *"Config file not found"* ]]
}

@test "SKIP in the config file applies" {
    write_config "SKIP=feeds"
    run_clean --config "$TEST_TMP/mm.conf" --maintenance --yes
    [[ "$OUT" != *"feeds build"* ]]
}

# --- Operation modifiers -----------------------------------------------------

@test "--remove-headers replaces --prune-profiles" {
    run_clean --profile-media --remove-headers --dry-run
    [[ "$OUT" == *"media remove --remove-headers --days"* ]]
    [[ "$OUT" != *"--prune-profiles"* ]]
}

@test "--include-follows is passed to profile media removal" {
    run_clean --profile-media --include-follows --dry-run
    [[ "$OUT" == *"media remove --prune-profiles --include-follows"* ]]
}

@test "--preview-cards-link-only passes --link" {
    run_clean --preview-cards --preview-cards-link-only --dry-run
    [[ "$OUT" == *"preview_cards remove --days 30 --concurrency 16 --link"* ]]
}

@test "--skip-media-remove is passed to statuses remove" {
    run_clean --remote-statuses --skip-media-remove --yes
    [[ "$OUT" == *"statuses remove --days 30 --skip-media-remove"* ]]
}

@test "--feeds-skip-filled passes --skip-filled-timelines" {
    run_clean --feeds --feeds-skip-filled
    [[ "$OUT" == *"feeds build --all --concurrency 16 --skip-filled-timelines"* ]]
}

@test "Elasticsearch options are passed through" {
    export MM_STUB_ES=true
    run_clean --elasticsearch --es-only accounts,statuses --es-batch-size 500 --yes
    [ "$RC" -eq 0 ]
    [[ "$OUT" == *"search deploy --concurrency 16 --only accounts statuses --batch-size 500"* ]]
    [[ "$OUT" != *"--reset-chewy"* ]]
}

@test "--es-reset is opt-in and warns" {
    export MM_STUB_ES=true
    run_clean --elasticsearch --es-reset --yes
    [[ "$OUT" == *"--reset-chewy"* ]]
    [[ "$OUT" == *"erased and rebuilt"* ]]
}

@test "--es-only rejects unknown indices" {
    run_clean --elasticsearch --es-only bogus --yes
    [ "$RC" -eq 2 ]
}

# --- Summary, exit codes and output -----------------------------------------

@test "a step summary is printed with each result" {
    export MM_STUB_FAIL="accounts prune"
    run_clean --accounts --orphaned-media --yes
    [ "$RC" -eq 1 ]
    [[ "$OUT" == *"Step Summary"* ]]
    grep -Eq 'cull +ok' <<< "$OUT"
    grep -Eq 'prune +failed' <<< "$OUT"
}

@test "skipped steps are reported as skipped" {
    run_clean --elasticsearch --yes
    grep -Eq 'elasticsearch +skipped' <<< "$OUT"
}

@test "--json-summary writes a machine-readable result" {
    run_clean --accounts --yes --json-summary "$TEST_TMP/summary.json"
    [ "$RC" -eq 0 ]
    grep -q '"success":true' "$TEST_TMP/summary.json"
    grep -q '"name":"cull","status":"ok"' "$TEST_TMP/summary.json"
    if command -v python3 >/dev/null; then
        python3 -m json.tool "$TEST_TMP/summary.json" >/dev/null
    fi
}

@test "--json-summary reports failure" {
    export MM_STUB_FAIL="accounts cull"
    run_clean --accounts --yes --json-summary "$TEST_TMP/summary.json"
    grep -q '"exit_code":1' "$TEST_TMP/summary.json"
    grep -q '"success":false' "$TEST_TMP/summary.json"
}

@test "--quiet keeps INFO lines out of the terminal but in the log" {
    run_clean --feeds --quiet --log-file "$TEST_TMP/run.log"
    [ "$RC" -eq 0 ]
    [[ "$OUT" != *"[INFO]"* ]]
    [[ "$OUT" != *"stub-tootctl"* ]]
    grep -q "\[INFO\]" "$TEST_TMP/run.log"
    grep -q "stub-tootctl: feeds build" "$TEST_TMP/run.log"
}

@test "--quiet still shows errors" {
    export MM_STUB_FAIL="feeds build"
    run_clean --feeds --quiet
    [ "$RC" -eq 1 ]
    [[ "$OUT" == *"[ERROR]"* ]]
}

@test "output is plain text when stdout is not a terminal" {
    run_clean --feeds
    [[ "$OUT" != *$'\033['* ]]
}

@test "--step-timeout aborts a hung command" {
    command -v timeout >/dev/null || skip "timeout not installed"
    export MM_STUB_SLEEP=5
    run_clean --feeds --step-timeout 1
    [ "$RC" -eq 1 ]
    [[ "$OUT" == *"Timed out after 1s"* ]]
}

@test "--nice wraps commands with nice" {
    run_clean --feeds --nice --verbose
    [ "$RC" -eq 0 ]
    [[ "$OUT" == *"Command: nice -n 10"* ]]
}

@test "health checks run during a dry run" {
    run_clean --system-health --dry-run
    [ "$RC" -eq 0 ]
    [[ "$OUT" == *"Sidekiq processes: 2"* ]]
}

@test "media usage runs during a dry run because it only reads" {
    run_clean --media-audit --dry-run
    [[ "$OUT" == *"stub-tootctl: media usage"* ]]
}

# --- Notifications -----------------------------------------------------------

make_fake_curl() {
    cat > "$TEST_TMP/bin/curl" <<SH
#!/usr/bin/env bash
url="\${@: -1}"
body=""
while (( \$# > 0 )); do
  [[ "\$1" == "--data-binary" ]] && body="\$2"
  shift
done
echo "\$url" >> "$TEST_TMP/curl.urls"
printf '%s\n' "\$body" >> "$TEST_TMP/curl.bodies"
exit \${MM_FAKE_CURL_RC:-0}
SH
    chmod +x "$TEST_TMP/bin/curl"
}

@test "json notifications post the run summary once" {
    make_fake_curl
    run_clean --feeds --notify-url "https://hooks.example/abc/secret-token"
    [ "$RC" -eq 0 ]
    [ "$(wc -l < "$TEST_TMP/curl.urls")" -eq 1 ]
    grep -q '"success":true' "$TEST_TMP/curl.bodies"
}

@test "notification URLs are redacted in output" {
    make_fake_curl
    run_clean --feeds --notify-url "https://hooks.example/abc/secret-token"
    [[ "$OUT" == *"https://hooks.example/..."* ]]
    [[ "$OUT" != *"secret-token"* ]]
}

@test "healthchecks mode pings /start and then success" {
    make_fake_curl
    run_clean --feeds --notify-url "https://hc.example/ping/uuid" --notify-mode healthchecks
    [ "$RC" -eq 0 ]
    [ "$(sed -n 1p "$TEST_TMP/curl.urls")" = "https://hc.example/ping/uuid/start" ]
    [ "$(sed -n 2p "$TEST_TMP/curl.urls")" = "https://hc.example/ping/uuid" ]
}

@test "healthchecks mode pings /fail on failure" {
    make_fake_curl
    export MM_STUB_FAIL="feeds build"
    run_clean --feeds --notify-url "https://hc.example/ping/uuid" --notify-mode healthchecks
    [ "$RC" -eq 1 ]
    [ "$(tail -n 1 "$TEST_TMP/curl.urls")" = "https://hc.example/ping/uuid/fail" ]
}

@test "a refused run still notifies failure" {
    make_fake_curl
    run_clean --media --notify-url "https://hc.example/ping/uuid" --notify-mode healthchecks
    [ "$RC" -eq 1 ]
    [ "$(tail -n 1 "$TEST_TMP/curl.urls")" = "https://hc.example/ping/uuid/fail" ]
}

@test "a failing webhook does not fail the run" {
    make_fake_curl
    export MM_FAKE_CURL_RC=22
    run_clean --feeds --notify-url "https://hooks.example/x"
    [ "$RC" -eq 0 ]
    [[ "$OUT" == *"Notification to https://hooks.example/... failed"* ]]
}

@test "the example config documents every setting key" {
    keys=$(sed -n '/^declare -A SETTING_TYPE=(/,/^)/s/^ *\[\([A-Z_]*\)\]=.*/\1/p' "$SCRIPT")
    [ -n "$keys" ]
    for key in $keys; do
        grep -q "^#\?$key=" "$REPO_ROOT/contrib/mastodon-maintenance.conf.example" || {
            echo "undocumented key: $key"; return 1; }
    done
}

@test "the example config parses cleanly when fully uncommented" {
    sed -e 's/^#\([A-Z_]*=\)/\1/' \
        -e '/^LOG_FILE=/d' -e '/^JSON_SUMMARY=/d' -e '/^LOCK_FILE=/d' -e '/^NOTIFY_URL=/d' \
        "$REPO_ROOT/contrib/mastodon-maintenance.conf.example" > "$TEST_TMP/mm.conf"
    chmod 600 "$TEST_TMP/mm.conf"
    run_clean --config "$TEST_TMP/mm.conf" --skip feeds --feeds
    [ "$RC" -eq 0 ]
}

@test "every setting has a matching flag" {
    run_clean --lock-file "$TEST_TMP/other.lock" --notify-mode healthchecks --no-include-subdomains --feeds
    [ "$RC" -eq 0 ]
}

@test "--no- only applies to boolean settings" {
    run_clean --no-media-days --feeds
    [ "$RC" -eq 2 ]
    [[ "$OUT" == *"Unknown option: --no-media-days"* ]]
}

@test "--config without a value is a usage error" {
    run_clean --feeds --config
    [ "$RC" -eq 2 ]
}

# --- Review follow-ups -------------------------------------------------------

@test "credentials and query tokens are redacted from webhook URLs" {
    make_fake_curl
    run_clean --feeds --verbose --notify-url "https://user:s3cret@hooks.example/p?token=abc#frag"
    [[ "$OUT" == *"https://hooks.example/..."* ]]
    [[ "$OUT" != *"s3cret"* ]]
    [[ "$OUT" != *"token=abc"* ]]
}

@test "a prerequisite failure still notifies and writes the summary" {
    make_fake_curl
    export MM_STUB_RAILS_FAIL=1
    run_clean --feeds --notify-url "https://hc.example/ping/uuid" --notify-mode healthchecks \
        --json-summary "$TEST_TMP/summary.json"
    [ "$RC" -eq 1 ]
    [ "$(sed -n 1p "$TEST_TMP/curl.urls")" = "https://hc.example/ping/uuid/start" ]
    [ "$(tail -n 1 "$TEST_TMP/curl.urls")" = "https://hc.example/ping/uuid/fail" ]
    grep -q '"success":false' "$TEST_TMP/summary.json"
}

@test "a failed rename of the export fails the domains step" {
    # Simulate a full or read-only filesystem at rename time.
    printf '#!/bin/sh\nexit 1\n' > "$TEST_TMP/bin/mv"
    chmod +x "$TEST_TMP/bin/mv"
    run_clean --domains --yes
    [ "$RC" -eq 1 ]
    [[ "$OUT" == *"Could not write"* ]]
    [[ "$OUT" != *"stub-tootctl: domains purge"* ]]
}

@test "MM_LOCK_FILE overrides the lock location" {
    export MM_LOCK_FILE="$TEST_TMP/custom.lock"
    echo $$ > "$MM_LOCK_FILE"
    run_clean --feeds
    [ "$RC" -eq 3 ]
    [[ "$OUT" == *"lock: $TEST_TMP/custom.lock"* ]]
}

@test "a value flag followed by another flag is a usage error" {
    run_clean --notify-url --feeds
    [ "$RC" -eq 2 ]
    [[ "$OUT" == *"Invalid value for --notify-url: (missing)"* ]]
}

@test "a root:group 0640 config file is accepted" {
    write_config "MEDIA_DAYS=45"
    chmod 640 "$TEST_TMP/mm.conf"
    run_clean --config "$TEST_TMP/mm.conf" --media --dry-run
    [ "$RC" -eq 0 ]
}
