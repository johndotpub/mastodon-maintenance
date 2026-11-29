#!/usr/bin/env bash
#
# Mastodon Maintenance Script
# https://github.com/johndotpub/mastodon-maintenance
#
# Copyright waived via the Unlicense. See LICENSE.
#
# Cleanup and maintenance for a Mastodon instance: domain purging, account
# management, media cleanup, search index maintenance and health checks.
#
# Run `./clean.sh --help` for options and operations; the help text is the
# single source of truth so it cannot drift from this header.
#
# Step functions are dispatched by name through the STEP_FN registry, which
# ShellCheck cannot follow, so its "never invoked" notice is disabled file-wide.
# shellcheck disable=SC2329

set -euo pipefail

readonly SCRIPT_NAME="Mastodon Cleanup Script"
readonly SCRIPT_VERSION="3.0.0"
readonly SCRIPT_AUTHOR="@johndotpub@rewt.link"

# Minimum supported Mastodon version. Verified against lib/mastodon/cli/*.rb
# at this tag; flags used below (e.g. media remove --keep-interacted,
# domains purge --include-subdomains/--purge-domain-blocks) exist here.
readonly MIN_MASTODON_VERSION="4.7.3"
readonly TESTED_MASTODON_VERSION="4.7.6"

# Exit codes. Distinct codes let cron wrappers tell "already running" apart
# from a real failure.
readonly EXIT_OK=0
readonly EXIT_FAILURE=1
readonly EXIT_USAGE=2
readonly EXIT_LOCKED=3

# =============================================================================
# Defaults
# =============================================================================

# Mastodon's own tootctl default. Each parallel command opens up to N+1
# database connections, so a low default is safe on any instance.
readonly DEFAULT_CONCURRENCY=5
readonly DEFAULT_MEDIA_DAYS=90
readonly DEFAULT_PROFILE_MEDIA_DAYS=90
readonly DEFAULT_PREVIEW_CARDS_DAYS=30
readonly DEFAULT_STATUSES_DAYS=90
readonly DEFAULT_INACTIVE_DAYS=730
readonly DEFAULT_DOMAIN_BATCH=25
readonly DEFAULT_DOMAIN_SEVERITY="suspend"
readonly DEFAULT_NOTIFY_MODE="json"
readonly DEFAULT_MAX_DELETIONS=25
readonly DEFAULT_PROBE_TIMEOUT=300

# =============================================================================
# Global state
# =============================================================================

DRY_RUN=false
ASSUME_YES=false
INCLUDE_SUBDOMAINS=false
PURGE_DOMAIN_BLOCKS=false
KEEP_INTERACTED=true
CONCURRENCY=$DEFAULT_CONCURRENCY
MEDIA_DAYS=$DEFAULT_MEDIA_DAYS
PROFILE_MEDIA_DAYS=$DEFAULT_PROFILE_MEDIA_DAYS
PREVIEW_CARDS_DAYS=$DEFAULT_PREVIEW_CARDS_DAYS
STATUSES_DAYS=$DEFAULT_STATUSES_DAYS
INACTIVE_DAYS=$DEFAULT_INACTIVE_DAYS
DOMAIN_BATCH=$DEFAULT_DOMAIN_BATCH
DOMAIN_SEVERITY=$DEFAULT_DOMAIN_SEVERITY
REMOVE_HEADERS_ONLY=false
INCLUDE_FOLLOWS=false
PREVIEW_CARDS_LINK_ONLY=false
SKIP_MEDIA_REMOVE=false
FEEDS_SKIP_FILLED=false
ES_ONLY=""
ES_BATCH_SIZE=""
ES_RESET=false
DELETE_INACTIVE_LOCAL=false
MAX_DELETIONS=$DEFAULT_MAX_DELETIONS
DELETION_LOG="deleted-accounts.log"
PROBE_DOMAINS=false
PROBE_TIMEOUT=$DEFAULT_PROBE_TIMEOUT
VERBOSE=false
QUIET=false
COLOR_MODE="auto"
LOG_FILE=""
MASTODON_DIR=""
EXEC=""
NICE=false
STEP_TIMEOUT=0
NOTIFY_URL=""
NOTIFY_MODE=$DEFAULT_NOTIFY_MODE
JSON_SUMMARY=""
CONFIG_FILE=""
LOCK_FILE=""
DOMAIN_BLOCKS_FILE="domain_blocks.txt"

SELECTED_OPERATIONS=()
SKIP_STEPS=()
PLAN=()

# Command vectors, resolved by resolve_commands().
TOOTCTL=()
RAILS=()
WRAP=()

# Facts gathered by a single Rails boot in probe_environment().
DETECTED_VERSION=""
STORAGE_DRIVER=""
ES_ENABLED=""

# Per-step results for the summary and notifications.
STEP_NAMES=()
STEP_STATUSES=()
STEP_DURATIONS=()
STEP_SKIPPED=false
RUN_STARTED=0

unset MM_LOCK_CREATED MM_TMPDIR

# =============================================================================
# Output
# =============================================================================

RED="" GREEN="" YELLOW="" BLUE="" PURPLE="" NC=""

setup_colors() {
    local use=false
    # Cron mail and log collectors get plain text. NO_COLOR is the
    # cross-tool convention (https://no-color.org).
    if [[ "$COLOR_MODE" != "never" && -t 1 && -z "${NO_COLOR:-}" ]]; then
        use=true
    fi
    if [[ "$use" == "true" ]]; then
        RED='\033[0;31m' GREEN='\033[0;32m' YELLOW='\033[1;33m'
        BLUE='\033[0;34m' PURPLE='\033[0;35m' NC='\033[0m'
    else
        RED="" GREEN="" YELLOW="" BLUE="" PURPLE="" NC=""
    fi
}

log_to_file() {
    if [[ -n "$LOG_FILE" ]]; then
        printf '%s\n' "$1" >> "$LOG_FILE"
    fi
}

print_log() {
    local level="$1" color="$2" message="$3" stream="${4:-1}"
    local timestamp
    timestamp=$(date '+%Y-%m-%d %H:%M:%S')

    # --quiet keeps INFO and SUCCESS out of the terminal (cron mail) but the
    # log file always receives everything.
    if [[ "$QUIET" != "true" || "$level" == "WARNING" || "$level" == "ERROR" ]]; then
        # %b only for the colour codes; the message is printed literally so
        # backslashes in domain names or Rails output are never interpreted.
        printf '%b[%s] [%s]%b %s\n' "$color" "$timestamp" "$level" "$NC" "$message" >&"$stream"
    fi
    log_to_file "[${timestamp}] [${level}] $message"
}

print_info()    { print_log "INFO"    "$BLUE"   "$1"; }
print_success() { print_log "SUCCESS" "$GREEN"  "$1"; }
print_warning() { print_log "WARNING" "$YELLOW" "$1"; }
print_error()   { print_log "ERROR"   "$RED"    "$1" 2; }

print_header() {
    local timestamp
    timestamp=$(date '+%Y-%m-%d %H:%M:%S')
    if [[ "$QUIET" != "true" ]]; then
        printf '%b================================%b\n' "$PURPLE" "$NC"
        printf '%b[%s] %s%b\n' "$PURPLE" "$timestamp" "$1" "$NC"
        printf '%b================================%b\n' "$PURPLE" "$NC"
    fi
    log_to_file "[${timestamp}] [HEADER] $1"
}

# Print captured command output to the terminal and, when logging, the log.
emit() {
    [[ -z "$1" ]] && return 0
    [[ "$QUIET" == "true" ]] || printf '%s\n' "$1"
    log_to_file "$1"
}

usage_error() {
    print_error "$1"
    print_error "Use --help for usage information"
    exit $EXIT_USAGE
}

# =============================================================================
# Utilities
# =============================================================================

command_exists() { command -v "$1" >/dev/null 2>&1; }

now_epoch() { printf '%(%s)T' -1; }

# Version comparison: returns 0 if $1 >= $2
# Mastodon::Version.to_s can append a prerelease and/or build metadata
# (e.g. "4.7.3+custom", "4.8.0-beta1"), which would otherwise be evaluated as
# identifiers in arithmetic context and abort under `set -u`. Strip suffixes and
# coerce every component to a number before comparing.
version_ge() {
    local v1="${1%%[-+]*}" v2="${2%%[-+]*}"
    local -a a b
    IFS=. read -r -a a <<< "$v1"
    IFS=. read -r -a b <<< "$v2"
    local i x y
    for i in 0 1 2; do
        x="${a[$i]:-0}"
        y="${b[$i]:-0}"
        [[ "$x" =~ ^[0-9]+$ ]] || x=0
        [[ "$y" =~ ^[0-9]+$ ]] || y=0
        if ((10#$x > 10#$y)); then return 0; fi
        if ((10#$x < 10#$y)); then return 1; fi
    done
    return 0
}

# Validate a numeric value and store it, normalised to base 10, in the named
# variable. A leading zero would otherwise be read as octal by bash arithmetic
# ("0999: value too great for base"), which made range checks silently
# evaluate false. The length cap stops 64-bit wrap-around from sneaking huge
# values past them.
parse_int() {
    local flag="$1" value="$2" var="$3"
    if [[ ! "$value" =~ ^[0-9]{1,6}$ ]]; then
        print_error "Invalid value for $flag: '$value'"
        return 1
    fi
    printf -v "$var" '%d' "$((10#$value))"
}

parse_bool() {
    local flag="$1" value="$2" var="$3"
    case "${value,,}" in
        true|yes|on|1)  printf -v "$var" '%s' true ;;
        false|no|off|0) printf -v "$var" '%s' false ;;
        *)
            print_error "Invalid value for $flag: '$value' (expected true or false)"
            return 1
            ;;
    esac
}

in_list() {
    local needle="$1" item
    shift
    for item in "$@"; do
        [[ "$item" == "$needle" ]] && return 0
    done
    return 1
}

# Show only scheme and host: webhook URLs often carry a secret in the path,
# the query string or user:password@ credentials.
redact_url() {
    local url="$1" authority
    authority="${url#*://}"
    authority="${authority%%[/?#]*}"
    authority="${authority##*@}"
    printf '%s://%s/...' "${url%%://*}" "$authority"
}

json_escape() {
    local s="$1"
    s="${s//\\/\\\\}"
    s="${s//\"/\\\"}"
    s="${s//$'\n'/\\n}"
    s="${s//$'\r'/\\r}"
    s="${s//$'\t'/\\t}"
    printf '%s' "$s"
}

validate_configuration() {
    local var value
    if ((CONCURRENCY < 1 || CONCURRENCY > 32)); then
        print_error "Concurrency must be between 1 and 32 (current: $CONCURRENCY)"
        return 1
    fi

    for var in MEDIA_DAYS PROFILE_MEDIA_DAYS PREVIEW_CARDS_DAYS STATUSES_DAYS INACTIVE_DAYS; do
        value="${!var}"
        if ((value < 1 || value > 3650)); then
            print_error "$var must be between 1 and 3650 days (current: $value)"
            return 1
        fi
    done

    if ((DOMAIN_BATCH < 1 || DOMAIN_BATCH > 500)); then
        print_error "Domain batch size must be between 1 and 500 (current: $DOMAIN_BATCH)"
        return 1
    fi

    if ((PROBE_TIMEOUT < 1)); then
        print_error "Probe timeout must be at least 1 second"
        return 1
    fi

    if [[ -n "$ES_BATCH_SIZE" ]] && ((ES_BATCH_SIZE < 1)); then
        print_error "Elasticsearch batch size must be at least 1"
        return 1
    fi

    return 0
}

# =============================================================================
# Steps and operations
# =============================================================================
#
# A step is one unit of work with its own result in the summary. An operation
# is a named list of steps. Several operations can be combined in one run; the
# resulting plan keeps the first occurrence of each step, so overlapping
# operations never run a step twice.
#
# A step's destructive flag is "yes", "no", or the name of a boolean setting
# that makes it destructive (inactive-delete only deletes with
# DELETE_INACTIVE_LOCAL=true; otherwise it only previews).

declare -A STEP_FN=() STEP_DESTRUCTIVE=() STEP_DESC=()
STEP_ORDER=()

register_step() {
    STEP_FN[$1]="$2"
    STEP_DESTRUCTIVE[$1]="$3"
    STEP_DESC[$1]="$4"
    STEP_ORDER+=("$1")
}

register_step domains         step_domains               yes "Export and purge suspended domains"
register_step cull            cull_accounts              yes "Cull remote accounts that no longer exist"
register_step prune           prune_accounts             yes "Prune remote accounts that never interacted"
register_step media           remove_old_media           yes "Remove cached remote media"
register_step profile-media   remove_old_profile_media   yes "Remove cached remote avatars and headers"
register_step preview-cards   remove_old_preview_cards   yes "Remove cached preview card images"
register_step remote-statuses remove_old_remote_statuses yes "Remove unreferenced remote statuses"
register_step orphaned-media  remove_orphaned_media      yes "Remove media files with no database record"
register_step feeds           build_feeds                no  "Rebuild home and list feeds"
register_step clear-cache     clear_cache                yes "Clear the Rails cache in Redis"
register_step elasticsearch   elasticsearch_maintenance  yes "Deploy and populate search indices"
register_step inactive-list   list_inactive_accounts     no  "List inactive local accounts"
register_step inactive-delete delete_inactive_accounts   DELETE_INACTIVE_LOCAL "Delete inactive local accounts (opt-in)"
register_step media-usage     media_stats                no  "Report media disk usage"
register_step orphans-preview list_orphaned_media        no  "Preview orphaned media (always a dry run)"
register_step domain-list     list_domain_blocks         no  "List domain blocks"
register_step domain-health   check_domain_health        no  "Probe suspended domains for reachability (opt-in)"
register_step system-info     system_info                no  "Instance and software versions"
register_step system-stats    system_stats               no  "Instance statistics"
register_step queue-status    queue_status               no  "Sidekiq queues, retries and latency"
register_step cache-status    cache_status               no  "Redis connectivity and memory"

declare -A OP_STEPS=() OP_DESC=() OP_GROUP=()
OP_ORDER=()
readonly OP_GROUPS="Basic Scheduled Combined Audit"

register_op() {
    OP_GROUP[$1]="$2"
    OP_STEPS[$1]="$3"
    OP_DESC[$1]="$4"
    OP_ORDER+=("$1")
}

register_op domains         Basic     "domains"         "Export and purge suspended domains"
register_op accounts        Basic     "cull prune"      "Clean up remote accounts (cull + prune)"
register_op media           Basic     "media"           "Remove old cached remote media"
register_op profile-media   Basic     "profile-media"   "Remove old cached avatars and headers"
register_op preview-cards   Basic     "preview-cards"   "Remove old preview card images"
register_op remote-statuses Basic     "remote-statuses" "Remove old unreferenced remote statuses"
register_op orphaned-media  Basic     "orphaned-media"  "Remove orphaned media files"
register_op feeds           Basic     "feeds"           "Rebuild all feeds"
register_op clear-cache     Basic     "clear-cache"     "Clear the Rails cache"
register_op elasticsearch   Basic     "elasticsearch"   "Elasticsearch maintenance (search deploy)"

# Presets by how often the work is worth doing. Each one includes the one
# before it, so a single cron line per cadence is enough.
readonly DAILY_STEPS="media profile-media preview-cards"
readonly WEEKLY_STEPS="$DAILY_STEPS prune remote-statuses orphaned-media"
readonly MONTHLY_STEPS="$WEEKLY_STEPS cull elasticsearch"
readonly FULL_STEPS="domains $MONTHLY_STEPS feeds clear-cache"
register_op daily           Scheduled "$DAILY_STEPS"    "Cached media, avatars and preview cards"
register_op weekly          Scheduled "$WEEKLY_STEPS"   "Daily + prune, remote statuses, orphaned media"
register_op monthly         Scheduled "$MONTHLY_STEPS"  "Weekly + cull and search index maintenance"

register_op maintenance     Combined  "$WEEKLY_STEPS"   "Alias of --weekly"
register_op all-media       Combined  "media profile-media preview-cards orphaned-media" \
    "All media operations"
register_op full            Combined  "$FULL_STEPS"     "Every cleanup operation"
register_op deep-cleanup    Combined  "$FULL_STEPS"     "Alias of --full"
register_op account-cleanup Combined  "inactive-list inactive-delete cull prune" \
    "Inactive local accounts (deletion opt-in) + cull + prune"

register_op media-audit     Audit     "media-usage orphans-preview" \
    "Media usage and orphan preview (read-only)"
register_op domain-audit    Audit     "domain-list domain-health" \
    "Domain block list, probe with --probe-domains (read-only)"
register_op system-health   Audit     "system-info system-stats queue-status cache-status" \
    "Instance info, stats, queues and cache (read-only)"

step_is_destructive() {
    local flag="${STEP_DESTRUCTIVE[$1]}"
    case "$flag" in
        yes) return 0 ;;
        no)  return 1 ;;
        *)   [[ "${!flag}" == "true" ]] ;;
    esac
}

is_operation() { [[ -n "${OP_STEPS[$1]:-}" ]]; }
is_step()      { [[ -n "${STEP_FN[$1]:-}" ]]; }

add_operation() {
    in_list "$1" "${SELECTED_OPERATIONS[@]}" || SELECTED_OPERATIONS+=("$1")
}

add_skip() {
    local item
    local -a items
    IFS=', ' read -r -a items <<< "$1"
    for item in "${items[@]}"; do
        [[ -z "$item" ]] && continue
        is_step "$item" || usage_error "Unknown step for --skip: '$item' (see --list-operations)"
        in_list "$item" "${SKIP_STEPS[@]}" || SKIP_STEPS+=("$item")
    done
}

build_plan() {
    local op step
    PLAN=()
    for op in "${SELECTED_OPERATIONS[@]}"; do
        for step in ${OP_STEPS[$op]}; do
            in_list "$step" "${SKIP_STEPS[@]}" && continue
            in_list "$step" "${PLAN[@]}" || PLAN+=("$step")
        done
    done
}

# =============================================================================
# Help
# =============================================================================

operations_table() {
    local group op
    for group in $OP_GROUPS; do
        printf '    %s:\n' "$group"
        for op in "${OP_ORDER[@]}"; do
            [[ "${OP_GROUP[$op]}" == "$group" ]] || continue
            printf '        %-22s %s\n' "--$op" "${OP_DESC[$op]}"
        done
        echo
    done
}

destructive_operations() {
    local op step line="    "
    for op in "${OP_ORDER[@]}"; do
        for step in ${OP_STEPS[$op]}; do
            if [[ "${STEP_DESTRUCTIVE[$step]}" != "no" ]]; then
                if (( ${#line} + ${#op} + 4 > 78 )); then
                    printf '%s\n' "${line% }"
                    line="    "
                fi
                line+="--$op, "
                break
            fi
        done
    done
    printf '%s\n' "${line%, }"
}

show_help() {
    cat << EOF
$SCRIPT_NAME v$SCRIPT_VERSION

Usage: $0 [OPTIONS] OPERATION [OPERATION...]

Cleanup and maintenance for a Mastodon instance (requires Mastodon >= $MIN_MASTODON_VERSION).
Several operations can be combined; each step runs at most once per run.

GENERAL OPTIONS:
    --dry-run                Preview only. Commands with native --dry-run support
                             run with it; others are skipped with a notice.
    --yes, -y                Confirm destructive operations when non-interactive
    --skip STEP[,STEP]       Skip steps of the selected operations
    --config PATH            Read settings from PATH (see CONFIGURATION)
    --mastodon-dir DIR       Mastodon installation directory (default: current
                             directory if it contains bin/tootctl, else PATH)
    --exec PREFIX            Run Mastodon commands through PREFIX, e.g.
                             "docker compose exec -T web"
    --nice                   Run commands with low CPU and I/O priority
    --step-timeout SECONDS   Abort any single command after SECONDS (0 = off)
    --verbose                Verbose output
    --quiet, -q              Only print warnings and errors (logs keep everything)
    --no-color               Disable coloured output (also honours NO_COLOR)
    --log-file [PATH]        Log to file (default: cleanup_<timestamp>.log)
    --json-summary PATH      Write a JSON summary of the run to PATH
    --lock-file PATH         Lock file location (see README for the default)
    --notify-url URL         POST the run result to URL (webhook)
    --notify-mode MODE       json (default) or healthchecks (/start, /fail pings)
    --list-operations        List operations and the steps they run
    --help, -h               Show this help message
    --version, -V            Show version information

RETENTION AND TUNING:
    --concurrency N          Concurrency level (default: $DEFAULT_CONCURRENCY)
    --media-days N           Media retention days (default: $DEFAULT_MEDIA_DAYS)
    --profile-media-days N   Profile media retention days (default: $DEFAULT_PROFILE_MEDIA_DAYS)
    --preview-cards-days N   Preview cards retention days (default: $DEFAULT_PREVIEW_CARDS_DAYS)
    --statuses-days N        Remote statuses retention days (default: $DEFAULT_STATUSES_DAYS)
    --inactive-days N        Inactive threshold, days (default: $DEFAULT_INACTIVE_DAYS)
    --max-deletions N        Refuse to delete more inactive accounts than this
                             in one run (default: $DEFAULT_MAX_DELETIONS)
    --probe-timeout SECONDS  Total time limit for --probe-domains (default: $DEFAULT_PROBE_TIMEOUT)
    --domain-batch N         Domains per tootctl invocation (default: $DEFAULT_DOMAIN_BATCH)

OPERATION MODIFIERS:
    --severity LEVEL         Domain blocks to purge: suspend (default) or
                             all (suspend + silence). noop blocks are never purged
    --include-subdomains     Include subdomains when purging domains (opt-in)
    --purge-domain-blocks    Also delete the DomainBlock rows while purging
    --no-keep-interacted     Do not protect media attached to statuses locals
                             favourited, bookmarked, quoted, replied to, or boosted
    --remove-headers         Profile media: remove headers only, keep avatars
    --include-follows        Profile media: include accounts locals follow or
                             that follow locals
    --preview-cards-link-only  Preview cards: only link-type cards, keep photo
                             and video cards
    --skip-media-remove      Remote statuses: do not also remove unattached media
    --feeds-skip-filled      Feeds: skip timelines that are already filled
    --es-only INDEXES        Elasticsearch: only these indices (comma list of
                             instances, accounts, tags, statuses, public_statuses)
    --es-batch-size N        Elasticsearch: import batch size
    --es-reset               Elasticsearch: reset the index stash, forcing every
                             index to be erased and rebuilt
    --delete-inactive-local  Account cleanup: actually delete inactive local
                             accounts (otherwise they are only listed). Staff,
                             bots, recent posters and recent API users are kept
    --deletion-log PATH      Where deleted handles are recorded (default:
                             deleted-accounts.log, mode 0600)
    --probe-domains          Domain audit: probe suspended domains over HTTPS
                             through Mastodon's own HTTP client

OPERATIONS:
$(operations_table)

DESTRUCTIVE OPERATIONS:
    These delete or rebuild data and require --yes when stdin is not a TTY:
$(destructive_operations)
    On a TTY you are asked once for the whole run.

CONFIGURATION:
    Settings are read in this order, later sources winning: built-in defaults,
    the config file, MM_* environment variables, command-line flags. Every
    setting is available in all three: --media-days, MEDIA_DAYS=, MM_MEDIA_DAYS.
    The config file is the first of --config, \$MM_CONFIG,
    /etc/mastodon-maintenance.conf, ~/.config/mastodon-maintenance.conf.
    It holds KEY=VALUE lines and is parsed, never executed. See
    contrib/mastodon-maintenance.conf.example for every key.

EXIT CODES:
    0 success, 1 a step failed or was refused, 2 usage or configuration error,
    3 another run holds the lock

EXAMPLES:
    $0 --dry-run --weekly
    $0 --daily --yes --quiet
    $0 --media --preview-cards --yes
    $0 --monthly --skip elasticsearch --yes --log-file
    $0 --exec "docker compose exec -T web" --system-health
    $0 --account-cleanup --dry-run
    $0 --domain-audit --probe-domains

EOF
}

show_version() {
    echo "$SCRIPT_NAME v$SCRIPT_VERSION"
    echo "Author: $SCRIPT_AUTHOR"
    echo "Minimum Mastodon: $MIN_MASTODON_VERSION (tested: $TESTED_MASTODON_VERSION)"
}

list_operations() {
    local group op step marker
    echo "Available Operations"
    echo
    for group in $OP_GROUPS; do
        printf '%s Operations:\n' "$group"
        for op in "${OP_ORDER[@]}"; do
            [[ "${OP_GROUP[$op]}" == "$group" ]] || continue
            printf '  %-22s %s\n' "--$op" "${OP_DESC[$op]}"
            printf '  %-22s steps: %s\n' "" "${OP_STEPS[$op]}"
        done
        echo
    done
    echo "Steps (for --skip):"
    for step in "${STEP_ORDER[@]}"; do
        marker="   "
        [[ "${STEP_DESTRUCTIVE[$step]}" != "no" ]] && marker="[!]"
        printf '  %-18s %s %s\n' "$step" "$marker" "${STEP_DESC[$step]}"
    done
    echo
    echo "[!] destructive"
}

# =============================================================================
# Settings: config file, environment, command line
# =============================================================================

# Every setting has exactly one entry here, keyed by the name of the global
# that holds it. The same table drives the config file, the MM_<KEY>
# environment variables and the command-line flag (--media-days sets
# MEDIA_DAYS; booleans also get a --no- form), so adding a setting means one
# line here and one default above.
#
# Types: int, bool, str, skip (a step list), enum (one of the listed values),
# list (several of the listed values).
declare -A SETTING_TYPE=(
    [CONCURRENCY]=int
    [MEDIA_DAYS]=int
    [PROFILE_MEDIA_DAYS]=int
    [PREVIEW_CARDS_DAYS]=int
    [STATUSES_DAYS]=int
    [INACTIVE_DAYS]=int
    [DOMAIN_BATCH]=int
    [STEP_TIMEOUT]=int
    [ES_BATCH_SIZE]=int
    [MAX_DELETIONS]=int
    [PROBE_TIMEOUT]=int
    [DOMAIN_SEVERITY]="enum suspend all"
    [NOTIFY_MODE]="enum json healthchecks"
    [ES_ONLY]="list instances accounts tags statuses public_statuses"
    [INCLUDE_SUBDOMAINS]=bool
    [PURGE_DOMAIN_BLOCKS]=bool
    [KEEP_INTERACTED]=bool
    [REMOVE_HEADERS_ONLY]=bool
    [INCLUDE_FOLLOWS]=bool
    [PREVIEW_CARDS_LINK_ONLY]=bool
    [SKIP_MEDIA_REMOVE]=bool
    [FEEDS_SKIP_FILLED]=bool
    [ES_RESET]=bool
    [DELETE_INACTIVE_LOCAL]=bool
    [PROBE_DOMAINS]=bool
    [NICE]=bool
    [QUIET]=bool
    [VERBOSE]=bool
    [MASTODON_DIR]=str
    [EXEC]=str
    [LOG_FILE]=str
    [JSON_SUMMARY]=str
    [NOTIFY_URL]=str
    [LOCK_FILE]=str
    [DELETION_LOG]=str
    [SKIP]=skip
)

# Flags whose name is not simply the lower-case, dashed form of their key.
declare -A FLAG_ALIAS=(
    [severity]=DOMAIN_SEVERITY
    [remove-headers]=REMOVE_HEADERS_ONLY
)

# flag_key NAME VAR: store the setting key for flag NAME (without --) in VAR.
flag_key() {
    local name="${FLAG_ALIAS[$1]:-$1}"
    name="${name^^}"
    printf -v "$2" '%s' "${name//-/_}"
}

# parse_choice SOURCE VALUE VAR MULTI ALLOWED...: validate one (MULTI=no) or
# several comma-separated (MULTI=yes) values against ALLOWED.
parse_choice() {
    local source="$1" value="$2" var="$3" multi="$4" item
    shift 4
    local -a items=()
    IFS=', ' read -r -a items <<< "$value"
    if (( ${#items[@]} == 0 )) || [[ "$multi" == "no" && ${#items[@]} -ne 1 ]]; then
        print_error "Invalid value for $source: '$value' (expected: $*)"
        return 1
    fi
    for item in "${items[@]}"; do
        if ! in_list "$item" "$@"; then
            print_error "Invalid value for $source: '$item' (expected: $*)"
            return 1
        fi
    done
    printf -v "$var" '%s' "${items[*]}"
}

# Validate VALUE according to the key's type and assign it.
apply_setting() {
    local key="$1" value="$2" source="$3"
    local type="${SETTING_TYPE[$key]:-}"
    local -a allowed
    read -r -a allowed <<< "${type#* }"
    case "$type" in
        int)    parse_int "$source" "$value" "$key" ;;
        bool)   parse_bool "$source" "$value" "$key" ;;
        str)    printf -v "$key" '%s' "$value" ;;
        skip)   add_skip "$value" ;;
        enum\ *) parse_choice "$source" "$value" "$key" no "${allowed[@]}" ;;
        list\ *) parse_choice "$source" "$value" "$key" yes "${allowed[@]}" ;;
        *)
            print_error "Unknown setting '$key' in $source"
            return 1
            ;;
    esac
}

# Find the config file. An explicit --config or $MM_CONFIG must exist; the
# default locations are optional.
locate_config() {
    local explicit="$1" candidate
    if [[ -n "$explicit" ]]; then
        [[ -f "$explicit" ]] || usage_error "Config file not found: $explicit"
        CONFIG_FILE="$explicit"
        return 0
    fi
    for candidate in /etc/mastodon-maintenance.conf \
                     "${XDG_CONFIG_HOME:-${HOME:-/nonexistent}/.config}/mastodon-maintenance.conf"; do
        if [[ -f "$candidate" ]]; then
            CONFIG_FILE="$candidate"
            return 0
        fi
    done
    return 0
}

# The config file can point the script at another directory or command
# prefix, so refuse one that someone other than its owner could have edited.
check_config_permissions() {
    local file="$1" owner perms
    owner=$(stat -c '%u' -- "$file" 2>/dev/null || stat -f '%u' -- "$file")
    perms=$(stat -c '%a' -- "$file" 2>/dev/null || stat -f '%Lp' -- "$file")
    if [[ "$owner" != "0" && "$owner" != "$EUID" ]]; then
        usage_error "Refusing config file $file: owned by uid $owner, not root or the current user"
    fi
    if (( (8#$perms & 8#022) != 0 )); then
        usage_error "Refusing config file $file: writable by group or others (mode $perms)"
    fi
}

load_config() {
    [[ -z "$CONFIG_FILE" ]] && return 0
    check_config_permissions "$CONFIG_FILE"

    local line key value lineno=0
    while IFS= read -r line || [[ -n "$line" ]]; do
        lineno=$((lineno + 1))
        line="${line%$'\r'}"
        # Strip leading whitespace; skip blanks and comments.
        line="${line#"${line%%[![:space:]]*}"}"
        [[ -z "$line" || "$line" == \#* ]] && continue
        if [[ ! "$line" =~ ^([A-Z_]+)[[:space:]]*=[[:space:]]*(.*)$ ]]; then
            usage_error "$CONFIG_FILE:$lineno: expected KEY=VALUE"
        fi
        key="${BASH_REMATCH[1]}"
        value="${BASH_REMATCH[2]}"
        value="${value%"${value##*[![:space:]]}"}"
        # Optional matching quotes around the value.
        if [[ "$value" =~ ^\"(.*)\"$ || "$value" =~ ^\'(.*)\'$ ]]; then
            value="${BASH_REMATCH[1]}"
        fi
        apply_setting "$key" "$value" "$CONFIG_FILE:$lineno" || exit $EXIT_USAGE
    done < "$CONFIG_FILE"
}

load_environment() {
    local key var
    for key in "${!SETTING_TYPE[@]}"; do
        var="MM_$key"
        if [[ -n "${!var+set}" ]]; then
            apply_setting "$key" "${!var}" "$var" || exit $EXIT_USAGE
        fi
    done
}

# Flags that are not settings are handled first; every other --flag is either
# an operation or a setting from SETTING_TYPE.
parse_arguments() {
    local arg key
    while (( $# > 0 )); do
        arg="$1"
        shift
        case "$arg" in
            --dry-run)  DRY_RUN=true ;;
            --yes|-y)   ASSUME_YES=true ;;
            --quiet|-q) QUIET=true ;;
            --no-color) COLOR_MODE=never ;;
            --config)
                # Already loaded by locate_config; just consume the value.
                (( $# > 0 )) || usage_error "Invalid value for --config: (missing)"
                shift
                ;;
            --log-file)
                # The path is optional: a following word that is not a flag.
                if [[ -n "${1:-}" && "$1" != -* ]]; then
                    LOG_FILE="$1"
                    shift
                else
                    LOG_FILE="cleanup_$(date +%Y%m%d_%H%M%S).log"
                fi
                ;;
            --*)
                if is_operation "${arg#--}"; then
                    add_operation "${arg#--}"
                    continue
                fi
                flag_key "${arg#--}" key
                case "${SETTING_TYPE[$key]:-}" in
                    bool)
                        apply_setting "$key" true "$arg" || exit $EXIT_USAGE
                        ;;
                    "")
                        flag_key "${arg#--no-}" key
                        if [[ "$arg" != --no-* || "${SETTING_TYPE[$key]:-}" != "bool" ]]; then
                            usage_error "Unknown option: $arg"
                        fi
                        apply_setting "$key" false "$arg" || exit $EXIT_USAGE
                        ;;
                    *)
                        # A following flag is never a value: `--notify-url --feeds`
                        # must fail, not silently swallow the operation.
                        if (( $# == 0 )) || [[ "$1" == --* ]]; then
                            usage_error "Invalid value for $arg: (missing)"
                        fi
                        apply_setting "$key" "$1" "$arg" || exit $EXIT_USAGE
                        shift
                        ;;
                esac
                ;;
            *)
                usage_error "Unknown option: $arg"
                ;;
        esac
    done
}

# Handle informational flags before any environment checks, so --help and
# --version work outside a Mastodon installation.
preflight_informational() {
    local arg
    for arg in "$@"; do
        case "$arg" in
            --help|-h)          show_help; exit $EXIT_OK ;;
            --version|-V)       show_version; exit $EXIT_OK ;;
            --list-operations)  list_operations; exit $EXIT_OK ;;
        esac
    done
}

find_config_arg() {
    while (( $# > 0 )); do
        if [[ "$1" == "--config" ]]; then
            printf '%s' "${2:-}"
            return 0
        fi
        shift
    done
    printf '%s' "${MM_CONFIG:-}"
}

# =============================================================================
# Command resolution and execution
# =============================================================================

# Work out how to call tootctl and rails. A standard source install keeps them
# in bin/ inside the Mastodon directory, which is not on PATH, so prefer that.
resolve_commands() {
    if [[ -n "$MASTODON_DIR" ]]; then
        cd -- "$MASTODON_DIR" 2>/dev/null || {
            print_error "Cannot enter Mastodon directory: $MASTODON_DIR"
            finish $EXIT_FAILURE
        }
    fi

    if [[ -n "$EXEC" ]]; then
        local -a prefix
        read -r -a prefix <<< "$EXEC"
        command_exists "${prefix[0]}" || {
            print_error "Exec prefix command not found: ${prefix[0]}"
            finish $EXIT_FAILURE
        }
        TOOTCTL=("${prefix[@]}" bin/tootctl)
        RAILS=("${prefix[@]}" bin/rails)
        return 0
    fi

    if [[ -x bin/tootctl && -x bin/rails ]]; then
        TOOTCTL=("$PWD/bin/tootctl")
        RAILS=("$PWD/bin/rails")
        return 0
    fi

    if [[ -n "$MASTODON_DIR" ]]; then
        print_error "No executable bin/tootctl and bin/rails in $MASTODON_DIR"
        finish $EXIT_FAILURE
    fi

    local missing=() cmd
    for cmd in rails tootctl; do
        command_exists "$cmd" || missing+=("$cmd")
    done
    if (( ${#missing[@]} > 0 )); then
        print_error "Missing required commands: ${missing[*]}"
        print_error "Run from your Mastodon directory, or pass --mastodon-dir DIR."
        print_error "For Docker, pass --exec \"docker compose exec -T web\"."
        finish $EXIT_FAILURE
    fi
    TOOTCTL=(tootctl)
    RAILS=(rails)
}

# Optional wrappers applied to every Mastodon command.
setup_wrappers() {
    WRAP=()
    if (( STEP_TIMEOUT > 0 )); then
        if command_exists timeout; then
            WRAP+=(timeout -k 60 "$STEP_TIMEOUT")
        else
            print_warning "timeout not found; --step-timeout ignored"
        fi
    fi
    if [[ "$NICE" == "true" ]]; then
        WRAP+=(nice -n 10)
        if command_exists ionice; then
            WRAP+=(ionice -c 3)
        fi
        if [[ -n "$EXEC" ]]; then
            print_warning "--nice with --exec only lowers the priority of the exec client, not the container"
        fi
    fi
}

rails_runner() {
    "${WRAP[@]}" "${RAILS[@]}" runner "$@" </dev/null
}

# with_dry_run VALUE COMMAND...: run COMMAND with DRY_RUN forced to VALUE,
# for steps whose behaviour must not follow the global setting (an orphan
# preview is always a dry run; media usage only reads, so it always runs).
with_dry_run() {
    local saved="$DRY_RUN" rc=0
    DRY_RUN="$1"
    shift
    "$@" || rc=1
    DRY_RUN="$saved"
    return "$rc"
}

mark_skipped() {
    STEP_SKIPPED=true
    print_warning "$1"
}

# Run a command, sending its output to the terminal and, when --log-file is
# active, to the log as well.
run_logged() {
    local description="$1"
    shift

    # Quiet: output goes only to the log (or nowhere). Otherwise it goes to
    # the terminal, and to the log too when there is one.
    local exit_code=0
    if [[ "$QUIET" == "true" ]]; then
        "$@" </dev/null >> "${LOG_FILE:-/dev/null}" 2>&1 || exit_code=$?
    elif [[ -n "$LOG_FILE" ]]; then
        "$@" </dev/null 2>&1 | tee -a "$LOG_FILE" || exit_code=$?
    else
        "$@" </dev/null 2>&1 || exit_code=$?
    fi

    if (( exit_code == 0 )); then
        print_success "Completed: $description"
        return 0
    fi
    if (( exit_code == 124 && STEP_TIMEOUT > 0 )); then
        print_error "Timed out after ${STEP_TIMEOUT}s: $description"
    else
        print_error "Failed: $description (exit code: $exit_code)"
    fi
    return 1
}

# run_cmd MODE DESCRIPTION COMMAND...
#   native  - the command supports --dry-run, so a dry run passes it through
#             and Mastodon itself reports what it would do.
#   nodry   - no preview mode exists, so a dry run prints and skips it.
run_cmd() {
    local mode="$1" description="$2"
    shift 2
    local -a args=("$@")

    print_info "Executing: $description"

    if [[ "$DRY_RUN" == "true" ]]; then
        if [[ "$mode" == "native" ]]; then
            args+=(--dry-run)
        else
            mark_skipped "DRY RUN: skipped (no native --dry-run support): ${args[*]}"
            return 0
        fi
    fi

    if [[ "$VERBOSE" == "true" ]]; then
        print_info "Command: ${WRAP[*]:+${WRAP[*]} }${args[*]}"
        print_info "Working directory: $(pwd)"
    fi

    run_logged "$description" "${WRAP[@]}" "${args[@]}"
}

tootctl_cmd() {
    local mode="$1" description="$2"
    shift 2
    run_cmd "$mode" "$description" "${TOOTCTL[@]}" "$@"
}

# =============================================================================
# Prerequisites
# =============================================================================

# One Rails boot gathers everything later steps need: usability, version,
# storage driver and Elasticsearch state. Each boot costs 10 to 30 seconds.
probe_environment() {
    local output="" line
    output=$(rails_runner "# mm:probe
        puts \"version=#{Mastodon::Version.to_s}\"
        puts \"storage=#{Paperclip::Attachment.default_options[:storage]}\"
        puts \"es=#{ENV['ES_ENABLED'] == 'true'}\"
        puts 'probe=ok'
    " 2>&1) || true

    if [[ "$output" != *"probe=ok"* ]]; then
        print_error "Rails environment is not usable."
        print_error "Ensure you are in the Mastodon installation directory and"
        print_error "that the database is reachable with RAILS_ENV=${RAILS_ENV:-production}."
        emit "$output"
        finish $EXIT_FAILURE
    fi

    while IFS= read -r line; do
        case "$line" in
            version=*) DETECTED_VERSION="${line#version=}" ;;
            storage=*) STORAGE_DRIVER="${line#storage=}" ;;
            es=*)      ES_ENABLED="${line#es=}" ;;
        esac
    done <<< "$output"
    DETECTED_VERSION="${DETECTED_VERSION//[[:space:]]/}"
    STORAGE_DRIVER="${STORAGE_DRIVER//[[:space:]]/}"
    ES_ENABLED="${ES_ENABLED//[[:space:]]/}"
}

check_prerequisites() {
    print_header "Checking Prerequisites"

    resolve_commands
    setup_wrappers
    print_info "tootctl: ${TOOTCTL[*]}"

    if [[ -z "$EXEC" && "$EUID" -eq 0 ]]; then
        print_warning "Running as root. Mastodon commands should run as the mastodon user,"
        print_warning "otherwise new files under public/system may end up owned by root."
    fi

    # RAILS_ENV must be explicit. Without it tootctl defaults to development,
    # where production gems are absent, producing "uninitialized constant"
    # errors rather than a clear failure.
    if [[ -z "${RAILS_ENV:-}" ]]; then
        export RAILS_ENV="production"
        print_info "RAILS_ENV not set; defaulting to production"
    fi
    print_info "RAILS_ENV: $RAILS_ENV"
    if [[ "$RAILS_ENV" != "production" ]]; then
        print_warning "RAILS_ENV is '$RAILS_ENV', not 'production'. Verify this is intended."
    fi

    probe_environment

    if [[ -z "$DETECTED_VERSION" ]]; then
        print_warning "Could not determine Mastodon version; continuing without a version check"
    else
        print_info "Mastodon version: $DETECTED_VERSION (minimum supported: $MIN_MASTODON_VERSION)"
        if ! version_ge "$DETECTED_VERSION" "$MIN_MASTODON_VERSION"; then
            print_error "Mastodon $DETECTED_VERSION is older than the supported minimum $MIN_MASTODON_VERSION"
            print_error "This script uses flags that do not exist on older releases."
            finish $EXIT_FAILURE
        fi
        if [[ "${DETECTED_VERSION%%[-+]*}" != "$TESTED_MASTODON_VERSION" ]] \
            && version_ge "$DETECTED_VERSION" "$TESTED_MASTODON_VERSION"; then
            print_warning "Mastodon $DETECTED_VERSION is newer than the tested version $TESTED_MASTODON_VERSION; verify flags before automating."
        fi
    fi
    print_info "Storage driver: ${STORAGE_DRIVER:-unknown}"
    print_info "Elasticsearch enabled: ${ES_ENABLED:-unknown}"

    print_success "All prerequisites satisfied"
}

# =============================================================================
# Confirmation
# =============================================================================

# One confirmation for the whole run, listing every destructive step, instead
# of a prompt per step. Dry runs never need confirmation. On a TTY the operator
# is prompted; in automation --yes must be supplied explicitly.
confirm_plan() {
    local step destructive=()
    for step in "${PLAN[@]}"; do
        step_is_destructive "$step" && destructive+=("$step")
    done

    (( ${#destructive[@]} == 0 )) && return 0
    [[ "$DRY_RUN" == "true" ]] && return 0

    local summary="${destructive[*]}"
    if [[ "$ASSUME_YES" == "true" ]]; then
        print_warning "Proceeding with destructive steps (--yes supplied): $summary"
        return 0
    fi

    if [[ -t 0 ]]; then
        print_warning "The following steps permanently delete or rebuild data:"
        for step in "${destructive[@]}"; do
            print_warning "  - $step: ${STEP_DESC[$step]}"
        done
        print_warning "This cannot be undone. Type 'yes' to continue."
        local reply=""
        read -r reply || true
        if [[ "$reply" == "yes" ]]; then
            return 0
        fi
        print_error "Confirmation declined"
        return 1
    fi

    print_error "Refusing destructive action without --yes (non-interactive): $summary"
    return 1
}

# =============================================================================
# Steps
# =============================================================================
#
# Each step returns 0 on success and 1 on failure. A step that decides not to
# run (unsupported storage, Elasticsearch disabled, dry run without native
# support) calls mark_skipped and returns 0.

export_domain_blocks() {
    # Severity filter. Purging deletes every account and status from a domain,
    # which only matches the intent of a suspend block. Silenced (limited)
    # domains are included only with --severity all; noop blocks (reject media
    # or reports only) are never purged.
    local severities="'suspend'" label="suspend"
    if [[ "$DOMAIN_SEVERITY" == "all" ]]; then
        severities="'suspend', 'silence'"
        label="suspend, silence"
    fi

    # Rails prints the list on stdout and this shell writes the file, so the
    # export works the same through --exec (where the container has its own
    # filesystem). A sibling temporary file renamed into place means a failed
    # export never destroys the previous one.
    local tmp_file="${DOMAIN_BLOCKS_FILE}.tmp.$$" err_file="${DOMAIN_BLOCKS_FILE}.err.$$"
    rm -f -- "$tmp_file" "$err_file"

    local rc=0
    ( umask 077
      rails_runner "# mm:export-domain-blocks
        DomainBlock.where(severity: [$severities]).order(:domain).pluck(:domain).each { |d| puts d }
      " > "$tmp_file" 2> "$err_file" ) || rc=$?

    if (( rc != 0 )); then
        print_error "Failed to export domain blocks"
        # Surface the Rails diagnostic; otherwise SQL/permission errors are lost.
        if [[ -s "$err_file" ]]; then
            printf '%s\n' "$(cat -- "$err_file")" >&2
            log_to_file "$(cat -- "$err_file")"
        fi
        rm -f -- "$tmp_file" "$err_file"
        return 1
    fi
    rm -f -- "$err_file"

    local count=0 line
    while IFS= read -r line || [[ -n "$line" ]]; do
        [[ -n "$line" ]] && count=$((count + 1))
    done < "$tmp_file"

    if [[ -f "$DOMAIN_BLOCKS_FILE" ]]; then
        print_info "Replacing existing $DOMAIN_BLOCKS_FILE"
    fi
    # Steps run in an `||` context where errexit is off, so check explicitly.
    if ! mv -f -- "$tmp_file" "$DOMAIN_BLOCKS_FILE"; then
        print_error "Could not write $DOMAIN_BLOCKS_FILE"
        rm -f -- "$tmp_file"
        return 1
    fi

    print_info "Exported $count domain(s) with severity: $label"
    print_success "Exported domain blocks to $DOMAIN_BLOCKS_FILE"
    return 0
}

purge_domains() {
    print_header "Purging Blocked Domains"

    if [[ ! -f "$DOMAIN_BLOCKS_FILE" ]]; then
        print_error "Domain blocks file not found: $DOMAIN_BLOCKS_FILE"
        return 1
    fi

    # Read the file and normalise entries into an array. Only the first CSV
    # field is used, so Mastodon's admin CSV export also works as input.
    local -a domains=()
    local line domain_name
    while IFS= read -r line || [[ -n "$line" ]]; do
        if [[ -z "$line" || "$line" =~ ^[[:space:]]*# ]]; then
            continue
        fi
        domain_name="${line%%,*}"
        domain_name="${domain_name#"${domain_name%%[![:space:]]*}"}"
        domain_name="${domain_name%"${domain_name##*[![:space:]]}"}"
        if [[ -n "$domain_name" ]]; then
            domains+=("$domain_name")
        fi
    done < "$DOMAIN_BLOCKS_FILE"

    local total=${#domains[@]}
    if (( total == 0 )); then
        print_warning "No domains found to process"
        return 0
    fi

    print_info "Purging $total domain(s) in batches of $DOMAIN_BATCH"

    local processed=0 errors=0 offset=0
    local -a shared_flags=( --concurrency "$CONCURRENCY" )
    if [[ "$INCLUDE_SUBDOMAINS" == "true" ]]; then
        shared_flags+=( --include-subdomains )
    fi
    if [[ "$PURGE_DOMAIN_BLOCKS" == "true" ]]; then
        shared_flags+=( --purge-domain-blocks )
    fi

    while (( offset < total )); do
        local -a batch=( "${domains[@]:offset:DOMAIN_BATCH}" )
        local batch_desc="Purge domains $(( processed + 1 ))..$(( processed + ${#batch[@]} )) of $total"

        if tootctl_cmd native "$batch_desc" domains purge "${batch[@]}" "${shared_flags[@]}"; then
            processed=$(( processed + ${#batch[@]} ))
        else
            # Batch failed: retry one at a time so the failing domains are
            # identifiable rather than losing the whole batch.
            print_warning "Batch failed; retrying individually to attribute errors"
            local d
            for d in "${batch[@]}"; do
                if ! tootctl_cmd native "Purge domain: $d" domains purge "$d" "${shared_flags[@]}"; then
                    errors=$(( errors + 1 ))
                fi
                processed=$(( processed + 1 ))
            done
        fi

        offset=$(( offset + DOMAIN_BATCH ))
    done

    print_success "Domain purge completed: $processed processed, $errors errors"

    if (( errors > 0 )); then
        print_error "$errors domain(s) failed to purge"
        return 1
    fi
    return 0
}

step_domains() {
    export_domain_blocks || return 1
    purge_domains
}

cull_accounts() {
    print_header "Culling Non-existent Accounts"
    tootctl_cmd native "Cull non-existent accounts" \
        accounts cull --concurrency "$CONCURRENCY"
}

prune_accounts() {
    print_header "Pruning Non-interactive Accounts"
    tootctl_cmd native "Prune non-interactive accounts" \
        accounts prune --concurrency "$CONCURRENCY"
}

remove_old_media() {
    print_header "Removing Old Media Files"

    local -a flags=( --days "$MEDIA_DAYS" --concurrency "$CONCURRENCY" )
    if [[ "$KEEP_INTERACTED" == "true" ]]; then
        flags+=( --keep-interacted )
    fi

    tootctl_cmd native "Remove media files older than $MEDIA_DAYS days" \
        media remove "${flags[@]}"
}

remove_old_profile_media() {
    print_header "Removing Old Profile Media"

    # --prune-profiles and --remove-headers are mutually exclusive in tootctl,
    # and either one skips regular attachments.
    local -a flags=( --prune-profiles )
    local what="profile media"
    if [[ "$REMOVE_HEADERS_ONLY" == "true" ]]; then
        flags=( --remove-headers )
        what="profile headers"
    fi
    if [[ "$INCLUDE_FOLLOWS" == "true" ]]; then
        flags+=( --include-follows )
    fi

    tootctl_cmd native "Remove $what older than $PROFILE_MEDIA_DAYS days" \
        media remove "${flags[@]}" \
        --days "$PROFILE_MEDIA_DAYS" \
        --concurrency "$CONCURRENCY"
}

remove_old_preview_cards() {
    print_header "Removing Old Preview Cards"
    local -a flags=( --days "$PREVIEW_CARDS_DAYS" --concurrency "$CONCURRENCY" )
    if [[ "$PREVIEW_CARDS_LINK_ONLY" == "true" ]]; then
        flags+=( --link )
    fi
    tootctl_cmd native "Remove preview cards older than $PREVIEW_CARDS_DAYS days" \
        preview_cards remove "${flags[@]}"
}

remove_old_remote_statuses() {
    print_header "Removing Old Remote Statuses"
    local -a flags=( --days "$STATUSES_DAYS" )
    if [[ "$SKIP_MEDIA_REMOVE" == "true" ]]; then
        flags+=( --skip-media-remove )
    fi
    # statuses remove has no --dry-run, so this is print-and-skip.
    tootctl_cmd nodry "Remove remote statuses older than $STATUSES_DAYS days" \
        statuses remove "${flags[@]}"
}

# remove-orphans only implements :s3 and :filesystem; :fog and :azure fail
# hard. Returns 1 (after marking the step skipped) when it cannot run.
orphans_supported() {
    case "$STORAGE_DRIVER" in
        s3)
            print_info "Storage driver: s3 (listing requests may incur provider charges)"
            return 0
            ;;
        filesystem)
            print_info "Storage driver: filesystem"
            return 0
            ;;
        fog|azure|"")
            mark_skipped "Storage driver '${STORAGE_DRIVER:-unknown}' is not supported by tootctl media remove-orphans"
            return 1
            ;;
        *)
            mark_skipped "Unrecognised storage driver '$STORAGE_DRIVER'; skipping orphaned media removal"
            return 1
            ;;
    esac
}

remove_orphaned_media() {
    print_header "Removing Orphaned Media"
    orphans_supported || return 0
    tootctl_cmd native "Remove orphaned media files" media remove-orphans
}

list_orphaned_media() {
    # `media list-orphans` does not exist. remove-orphans --dry-run is the
    # supported preview; force it regardless of the global dry-run setting.
    print_header "Previewing Orphaned Media"
    orphans_supported || return 0
    with_dry_run true tootctl_cmd native "Preview orphaned media" media remove-orphans
}

build_feeds() {
    print_header "Building All Feeds"
    print_info "Regenerating home and list feeds for all active users"
    local -a flags=( --all --concurrency "$CONCURRENCY" )
    if [[ "$FEEDS_SKIP_FILLED" == "true" ]]; then
        flags+=( --skip-filled-timelines )
    fi
    tootctl_cmd native "Build all feeds" feeds build "${flags[@]}"
}

clear_cache() {
    print_header "Clearing Cache"
    # cache clear has no --dry-run. It clears Rails.cache (the cache:
    # namespace), not Sidekiq queues or feeds.
    tootctl_cmd nodry "Clear cache" cache clear
}

elasticsearch_maintenance() {
    print_header "Elasticsearch Maintenance"

    if [[ "$ES_ENABLED" != "true" ]]; then
        mark_skipped "ES_ENABLED is not 'true'; skipping Elasticsearch maintenance"
        return 0
    fi

    local -a flags=( --concurrency "$CONCURRENCY" )
    if [[ -n "$ES_ONLY" ]]; then
        local idx
        flags+=( --only )
        for idx in $ES_ONLY; do
            flags+=( "$idx" )
        done
    fi
    if [[ -n "$ES_BATCH_SIZE" ]]; then
        flags+=( --batch-size "$ES_BATCH_SIZE" )
    fi
    if [[ "$ES_RESET" == "true" ]]; then
        print_warning "--es-reset: every index will be erased and rebuilt from scratch"
        flags+=( --reset-chewy )
    fi

    # search deploy has no --dry-run. Indices whose specification changed are
    # erased and rebuilt; unchanged ones are re-imported and cleaned.
    tootctl_cmd nodry "Elasticsearch maintenance (search deploy)" \
        search deploy "${flags[@]}"
}

# --- Rails runner steps -----------------------------------------------------
# These replace subcommands that do not exist in Mastodon's CLI.

# Run Ruby via rails runner, print its output, and report the result.
runner_step() {
    local description="$1" code="$2"
    local output="" rc=0
    if [[ "$VERBOSE" == "true" ]]; then
        print_info "Command: ${WRAP[*]:+${WRAP[*]} }${RAILS[*]} runner <ruby: $description>"
        print_info "Working directory: $(pwd)"
    fi
    output=$(rails_runner "$code" 2>&1) || rc=$?
    emit "$output"
    if (( rc != 0 )); then
        print_error "Failed to $description"
        return 1
    fi
    return 0
}

# Ruby shared by the listing and deletion steps, so both always agree on who
# is eligible. An account is only a candidate when every signal says it is
# abandoned:
#   - no web sign-in within the threshold; COALESCE makes a never-signed-in
#     account wait the threshold from registration instead of being eligible
#     at once
#   - not disabled, suspended, a bot, or holding any role (owner, admin,
#     moderator or custom roles)
#   - no status posted within the threshold
#   - no OAuth token used within the threshold (apps and bots that post
#     through the API never sign in on the web)
inactive_candidates_ruby() {
    cat <<RUBY
        cutoff = ${INACTIVE_DAYS}.days.ago
        # Users with a token used within the threshold are excluded in SQL (one
        # subquery, not one query per user). Revoked tokens count too: recent
        # use is recent activity. NULL owners (client-credential tokens) are
        # filtered out, since NOT IN against a NULL would match nobody.
        recent_api = Doorkeeper::AccessToken.where('last_used_at > ?', cutoff)
                                            .where.not(resource_owner_id: nil)
                                            .select(:resource_owner_id)
        scope  = User.where('COALESCE(current_sign_in_at, created_at) < ?', cutoff)
                     .where(disabled: false, role_id: nil)
                     .where.not(id: recent_api)
                     .includes(account: :account_stat)
        # Remaining checks read preloaded attributes, so they add no queries.
        candidates = scope.find_each.select do |u|
          a = u.account
          next false if a.nil? || a.bot? || a.suspended?
          (a.account_stat&.last_status_at || Time.at(0)) <= cutoff
        end
RUBY
}

list_inactive_accounts() {
    print_header "Listing Inactive Accounts"
    print_info "Local accounts with no sign-in, post or API use within $INACTIVE_DAYS days"
    print_info "Staff, bots, suspended and disabled accounts are never included"

    runner_step "list inactive accounts" "# mm:inactive-list
$(inactive_candidates_ruby)
        candidates.each do |u|
          puts format('%-30s %s', u.account.acct, u.current_sign_in_at || 'never signed in')
        end
        puts \"Total inactive: #{candidates.size}\"
    "
}

delete_inactive_accounts() {
    print_header "Deleting Inactive Accounts"

    local dry="$DRY_RUN"
    if [[ "$DELETE_INACTIVE_LOCAL" != "true" ]]; then
        if [[ "$DRY_RUN" != "true" ]]; then
            mark_skipped "Not deleting the inactive accounts shown above; pass --delete-inactive-local (with --yes) to delete them"
            return 0
        fi
        print_info "Preview only; deletion also needs --delete-inactive-local"
    fi
    print_warning "Deletion is permanent. At most $MAX_DELETIONS account(s) per run (--max-deletions)."

    # The Ruby side refuses the whole batch above the limit, so a wrong
    # threshold cannot wipe out a large part of the instance in one run.
    local output="" rc=0 line count=0
    output=$(rails_runner "# mm:inactive-delete
$(inactive_candidates_ruby)
        dry = ($dry)
        if candidates.size > $MAX_DELETIONS && !dry
          puts \"ABORT: #{candidates.size} candidates exceed --max-deletions $MAX_DELETIONS\"
          exit 3
        end
        candidates.each do |u|
          if dry
            puts \"[DRY RUN] would delete #{u.account.acct}\"
          else
            # reserve_username stays at its default (true) so the handle is not
            # released for reuse, matching tootctl accounts delete.
            DeleteAccountService.new.call(u.account, reserve_email: false)
            puts \"DELETED #{u.account.acct}\"
          end
        end
        puts \"#{dry ? 'Would delete' : 'Deleted'} #{candidates.size} inactive account(s)\"
    " 2>&1) || rc=$?
    emit "$output"

    # Record every deleted handle: DeleteAccountService cannot be undone, so
    # this file is the only trail of what was removed. umask only covers a new
    # file, so an existing log is tightened to 0600 too.
    # A failure to record deletions fails the step: the accounts are gone, so
    # the operator must be told the trail is incomplete.
    local log_failed=false
    if [[ "$output" == *$'\n'"DELETED "* || "$output" == "DELETED "* ]]; then
        if ! { ( umask 077; : >> "$DELETION_LOG" ) && chmod 600 -- "$DELETION_LOG"; } 2>/dev/null; then
            log_failed=true
        fi
    fi
    while IFS= read -r line; do
        if [[ "$line" == "DELETED "* ]]; then
            count=$((count + 1))
            if [[ "$log_failed" == "false" ]] && ! printf '%s %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" \
                    "${line#DELETED }" >> "$DELETION_LOG" 2>/dev/null; then
                log_failed=true
            fi
        fi
    done <<< "$output"
    if [[ "$log_failed" == "true" ]]; then
        print_error "Could not record deleted handles in $DELETION_LOG; the list above is the only record"
        return 1
    fi
    if (( count > 0 )); then
        print_info "Recorded $count deleted handle(s) in $DELETION_LOG"
    fi

    if (( rc != 0 )); then
        print_error "Failed to delete inactive accounts"
        return 1
    fi
    return 0
}

media_stats() {
    print_header "Media Statistics"
    # `media stats` does not exist; `media usage` is the real command. It only
    # reads, so it also runs during a dry run.
    with_dry_run false tootctl_cmd nodry "Media usage statistics" media usage
}

list_domain_blocks() {
    print_header "Listing Domain Blocks"
    runner_step "list domain blocks" "# mm:domain-list
        rows = DomainBlock.order(:severity, :domain).pluck(:domain, :severity)
        puts format('%-40s %s', 'DOMAIN', 'SEVERITY')
        rows.each { |d, s| puts format('%-40s %s', d, s) }
        puts \"Total: #{rows.size}\"
    "
}

check_domain_health() {
    print_header "Checking Domain Health"
    if [[ "$PROBE_DOMAINS" != "true" ]]; then
        mark_skipped "Not probing suspended domains; pass --probe-domains to enable"
        return 0
    fi
    print_info "Probing suspended domains (up to ${PROBE_TIMEOUT}s, $CONCURRENCY at a time)"
    print_warning "This contacts every suspended server from this host."

    # Mastodon's Request class applies its proxy settings, timeouts and
    # private-address blocking, so a blocked domain that resolves to an
    # internal address is never contacted.
    runner_step "check domain health" "# mm:domain-health
        domains = DomainBlock.where(severity: :suspend).order(:domain).pluck(:domain)
        if domains.empty?
          puts 'No suspended domains to check'
          exit 0
        end
        results  = Concurrent::Map.new
        pool     = Concurrent::FixedThreadPool.new($CONCURRENCY)
        deadline = Time.now + $PROBE_TIMEOUT
        domains.each do |d|
          pool.post do
            next if Time.now > deadline
            results[d] = begin
              Request.new(:head, \"https://#{d}/\").perform { |res| res.code.to_s }
            rescue Mastodon::PrivateNetworkAddressError
              'blocked (private address)'
            rescue => e
              \"unreachable (#{e.class.name.demodulize})\"
            end
          end
        end
        pool.shutdown
        pool.kill unless pool.wait_for_termination([deadline - Time.now, 1].max)
        ok = 0
        domains.each do |d|
          status = results[d] || 'not probed (time limit)'
          ok += 1 if status.match?(/\\A\\d/)
          puts format('%-40s %s', d, status)
        end
        puts \"Reachable: #{ok}, other: #{domains.size - ok}\"
    "
}

# --- Health probes ----------------------------------------------------------
# Read-only, so they also run during a dry run.

system_info() {
    print_header "System Information"
    runner_step "collect system information" "# mm:system-info
        puts 'Mastodon Instance Information:'
        puts 'Rails environment:   ' + Rails.env
        puts 'Database adapter:    ' + ActiveRecord::Base.connection.adapter_name
        puts 'Mastodon version:    ' + Mastodon::Version.to_s
        puts 'Ruby version:        ' + RUBY_VERSION
        puts 'Rails version:       ' + Rails.version
        pg = (ActiveRecord::Base.connection.select_value('SELECT version()') rescue 'unknown')
        puts 'PostgreSQL version:  ' + pg.to_s.split(',').first.to_s
        size = (ActiveRecord::Base.connection.select_value('SELECT pg_size_pretty(pg_database_size(current_database()))') rescue 'unknown')
        puts 'Database size:       ' + size.to_s
        puts 'Storage driver:      ' + Paperclip::Attachment.default_options[:storage].to_s
        puts 'Elasticsearch:       ' + (ENV['ES_ENABLED'] == 'true' ? 'enabled' : 'disabled')
    "
}

system_stats() {
    print_header "System Statistics"
    # Exact COUNT(*) on statuses and media scans the whole table, which takes
    # minutes on a large instance. Planner estimates are instant and close
    # enough for a health check.
    runner_step "collect instance statistics" "# mm:system-stats
        est = lambda do |table|
          ActiveRecord::Base.connection.select_value(
            \"SELECT GREATEST(reltuples, 0)::bigint FROM pg_class WHERE relname = '#{table}'\"
          ).to_i
        end
        puts 'Instance Statistics (~ = planner estimate):'
        puts 'Users:              ' + User.count.to_s
        puts 'Active users (30d): ' + User.where('current_sign_in_at > ?', 30.days.ago).count.to_s
        puts 'Local accounts:     ' + Account.local.count.to_s
        puts 'Accounts:          ~' + est.call('accounts').to_s
        puts 'Statuses:          ~' + est.call('statuses').to_s
        puts 'Media attachments: ~' + est.call('media_attachments').to_s
        puts 'Preview cards:     ~' + est.call('preview_cards').to_s
        known = (Instance.count rescue 'unknown')
        puts 'Known instances:    ' + known.to_s
        puts 'Domain blocks:      ' + DomainBlock.count.to_s
    "
}

queue_status() {
    print_header "Queue Status"
    # Sidekiq::ProcessSet lives in sidekiq/api, which is not loaded by a bare
    # `require 'sidekiq'`. Require it explicitly.
    runner_step "collect queue status" "# mm:queue-status
        begin
          require 'sidekiq/api'
          stats = Sidekiq::Stats.new
          puts 'Queue Status:'
          puts 'Sidekiq processes: ' + Sidekiq::ProcessSet.new.size.to_s
          puts 'Enqueued jobs:     ' + stats.enqueued.to_s
          puts 'Scheduled jobs:    ' + stats.scheduled_size.to_s
          puts 'Retry set:         ' + stats.retry_size.to_s
          puts 'Dead set:          ' + stats.dead_size.to_s
          Sidekiq::Queue.all.each do |q|
            puts format('  %-20s size %-8d latency %.1fs', q.name, q.size, q.latency)
          end
        rescue LoadError
          puts 'Sidekiq API not available'
        end
    "
}

cache_status() {
    print_header "Cache Status"
    # Rails.cache.redis returns a ConnectionPool, which has no #ping; use #with.
    runner_step "collect cache status" "# mm:cache-status
        puts 'Cache Status:'
        pool = Rails.cache.redis
        run = ->(&blk) { pool.respond_to?(:with) ? pool.with(&blk) : blk.call(pool) }
        alive  = (run.call { |c| c.ping == 'PONG' } rescue false)
        keys   = (run.call { |c| c.dbsize } rescue 'unknown')
        memory = (run.call { |c| c.info('memory')['used_memory_human'] } rescue 'unknown')
        puts 'Redis connected: ' + (alive ? 'true' : 'false')
        # dbsize counts every key in the cache Redis database, which may be
        # shared with Sidekiq and feeds unless CACHE_REDIS_* is set.
        puts 'Keys in cache DB: ' + keys.to_s
        puts 'Memory used:      ' + memory.to_s
        exit 1 unless alive
    "
}

# =============================================================================
# Execution, summary and notifications
# =============================================================================

record_step() {
    STEP_NAMES+=("$1")
    STEP_STATUSES+=("$2")
    STEP_DURATIONS+=("$3")
}

execute_plan() {
    local step started status rc=0 step_rc
    for step in "${PLAN[@]}"; do
        STEP_SKIPPED=false
        started=$(now_epoch)
        step_rc=0
        "${STEP_FN[$step]}" || step_rc=1
        if (( step_rc != 0 )); then
            status="failed"
            rc=1
        elif [[ "$STEP_SKIPPED" == "true" ]]; then
            status="skipped"
        else
            status="ok"
        fi
        record_step "$step" "$status" "$(( $(now_epoch) - started ))"
    done
    return "$rc"
}

print_summary() {
    (( ${#STEP_NAMES[@]} == 0 )) && return 0
    local i line
    print_header "Step Summary"
    for i in "${!STEP_NAMES[@]}"; do
        line=$(printf '%-18s %-8s %6ss' "${STEP_NAMES[$i]}" "${STEP_STATUSES[$i]}" "${STEP_DURATIONS[$i]}")
        case "${STEP_STATUSES[$i]}" in
            failed)  print_error "$line" ;;
            skipped) print_warning "$line" ;;
            *)       print_info "$line" ;;
        esac
    done
}

summary_json() {
    local exit_code="$1" i steps="" sep="" ops="" op
    for i in "${!STEP_NAMES[@]}"; do
        steps+="${sep}{\"name\":\"$(json_escape "${STEP_NAMES[$i]}")\",\"status\":\"${STEP_STATUSES[$i]}\",\"duration_seconds\":${STEP_DURATIONS[$i]}}"
        sep=","
    done
    sep=""
    for op in "${SELECTED_OPERATIONS[@]}"; do
        ops+="${sep}\"$(json_escape "$op")\""
        sep=","
    done
    printf '{"script":"%s","version":"%s","host":"%s","mastodon_version":"%s","operations":[%s],"dry_run":%s,"exit_code":%d,"success":%s,"started_at":%d,"duration_seconds":%d,"steps":[%s]}\n' \
        "$(json_escape "$SCRIPT_NAME")" "$SCRIPT_VERSION" \
        "$(json_escape "$(hostname 2>/dev/null || echo unknown)")" \
        "$(json_escape "$DETECTED_VERSION")" "$ops" "$DRY_RUN" "$exit_code" \
        "$([[ "$exit_code" == "0" ]] && echo true || echo false)" \
        "$RUN_STARTED" "$(( $(now_epoch) - RUN_STARTED ))" "$steps"
}

write_json_summary() {
    [[ -z "$JSON_SUMMARY" ]] && return 0
    if ( umask 077; summary_json "$1" > "$JSON_SUMMARY" ); then
        print_info "JSON summary written to $JSON_SUMMARY"
    else
        print_warning "Could not write JSON summary to $JSON_SUMMARY"
    fi
}

# notify EVENT [EXIT_CODE]. EVENT is start or finish. Delivery problems are
# warnings: a down webhook must never fail the maintenance run itself.
notify() {
    local event="$1" exit_code="${2:-0}"
    [[ -z "$NOTIFY_URL" ]] && return 0
    if ! command_exists curl; then
        print_warning "curl not found; cannot send notification"
        return 0
    fi

    local url="$NOTIFY_URL" body="" content_type="application/json"

    if [[ "$NOTIFY_MODE" == "healthchecks" ]]; then
        url="${NOTIFY_URL%/}"
        content_type="text/plain"
        if [[ "$event" == "start" ]]; then
            url+="/start"
        elif [[ "$exit_code" != "0" ]]; then
            url+="/fail"
        fi
        if [[ "$event" == "finish" ]]; then
            local i
            for i in "${!STEP_NAMES[@]}"; do
                body+="${STEP_NAMES[$i]} ${STEP_STATUSES[$i]} ${STEP_DURATIONS[$i]}s"$'\n'
            done
        fi
    else
        # JSON mode only reports the finished run.
        [[ "$event" == "start" ]] && return 0
        body="$(summary_json "$exit_code")"
    fi

    if curl -fsS --max-time 10 --retry 2 -o /dev/null -X POST \
        -H "Content-Type: $content_type" --data-binary "$body" -- "$url" 2>/dev/null; then
        if [[ "$VERBOSE" == "true" ]]; then
            print_info "Notification sent to $(redact_url "$NOTIFY_URL")"
        fi
    else
        print_warning "Notification to $(redact_url "$NOTIFY_URL") failed"
    fi
    return 0
}

# =============================================================================
# Locking
# =============================================================================
# Serialise runs so two overlapping cron jobs cannot purge concurrently.
# Pure bash: `set -C` (noclobber) makes the redirection an atomic O_EXCL create,
# so no external binary is spawned. The lock holds the owner's PID, so a lock
# left behind by a run that was killed (SIGKILL, OOM, reboot) is detected as
# stale and replaced instead of blocking every later run.

# A fixed path in world-writable /tmp lets any local user pre-create the lock
# and block maintenance, so prefer root-managed or per-user runtime
# directories.
default_lockfile() {
    if [[ "$EUID" -eq 0 && -d /run && -w /run ]]; then
        printf '%s' "/run/mastodon-maintenance.lock"
    elif [[ -n "${XDG_RUNTIME_DIR:-}" && -d "$XDG_RUNTIME_DIR" && -w "$XDG_RUNTIME_DIR" ]]; then
        printf '%s' "$XDG_RUNTIME_DIR/mastodon-maintenance.lock"
    else
        printf '%s' "$PWD/.mastodon-maintenance.lock"
    fi
}

# Invoked via trap.
cleanup_run() {
    if [[ -n "${MM_LOCK_CREATED:-}" ]]; then
        rm -f -- "$LOCK_FILE"
    fi
    if [[ -n "${MM_TMPDIR:-}" ]]; then
        rm -rf -- "$MM_TMPDIR"
    fi
}

# Returns 0 when the PID is a live process. kill -0 also fails with EPERM for
# a live process owned by another user, so that error counts as alive; /proc
# and ps cover the rest, so this also holds on macOS and the BSDs.
pid_alive() {
    local pid="$1" err=""
    [[ "$pid" =~ ^[0-9]+$ ]] || return 1
    err=$(kill -0 "$pid" 2>&1) && return 0
    [[ "$err" == *[Pp]ermi* ]] && return 0
    [[ -d "/proc/$pid" ]] && return 0
    ps -p "$pid" >/dev/null 2>&1
}

# Claim the lock with its owner PID already inside. The PID goes into a
# private temporary file (created with noclobber, so it cannot follow a
# planted symlink) and is hard-linked into place. link(2) fails if the lock
# exists, so creation and content are published in one atomic step and no
# other run can ever observe an empty lock.
try_create_lock() {
    # ln into an existing directory would "succeed" by linking inside it, so
    # a directory at the lock path is an error, not a lock.
    if [[ -d "$LOCK_FILE" ]]; then
        return 3
    fi
    local tmp="$LOCK_FILE.$$.tmp" had_noclobber=false rc=0
    [[ -o noclobber ]] && had_noclobber=true
    set -C
    { printf '%s\n' "$$" > "$tmp"; } 2>/dev/null || rc=2
    [[ "$had_noclobber" == "true" ]] || set +C
    (( rc == 0 )) || return $rc
    ln -- "$tmp" "$LOCK_FILE" 2>/dev/null || rc=1
    rm -f -- "$tmp"
    # Verify the exact path now holds this run's PID.
    if (( rc == 0 )); then
        local owner=""
        IFS= read -r owner < "$LOCK_FILE" 2>/dev/null || true
        [[ -f "$LOCK_FILE" && "$owner" == "$$" ]] || rc=1
    fi
    return $rc
}

# Remove a lock whose owner is dead, safely against other runs doing the
# same. A guard directory (mkdir is atomic) admits one recoverer at a time,
# and the lock is only removed if it still names the dead PID that was read
# before taking the guard, so a fresh lock claimed in between is never lost.
recover_stale_lock() {
    local stale_pid="$1" guard="$LOCK_FILE.recover" current="" rc=1
    # Recovery takes milliseconds, so a guard older than a minute was left by
    # a run killed mid-recovery; clear it rather than refusing forever.
    if [[ -d "$guard" ]] && [[ -n "$(find "$guard" -maxdepth 0 -mmin +1 2>/dev/null)" ]]; then
        rmdir -- "$guard" 2>/dev/null || true
    fi
    mkdir -- "$guard" 2>/dev/null || return 1
    IFS= read -r current < "$LOCK_FILE" 2>/dev/null || true
    if [[ "$current" == "$stale_pid" ]] && ! pid_alive "$current"; then
        rm -f -- "$LOCK_FILE"
        rc=0
    fi
    rmdir -- "$guard" 2>/dev/null || true
    return $rc
}

acquire_lock() {
    [[ -n "$LOCK_FILE" ]] || LOCK_FILE="$(default_lockfile)"

    local holder="" attempt rc
    for attempt in 1 2; do
        rc=0
        try_create_lock || rc=$?
        if (( rc == 0 )); then
            MM_LOCK_CREATED=1
            return 0
        fi
        if (( rc == 3 )); then
            print_error "Lock path $LOCK_FILE is a directory; remove it or set MM_LOCK_FILE"
            exit 1
        fi
        if (( rc == 2 )); then
            print_error "Cannot create lock file in $(dirname -- "$LOCK_FILE"); set MM_LOCK_FILE to a writable path"
            exit 1
        fi

        holder=""
        IFS= read -r holder < "$LOCK_FILE" 2>/dev/null || true
        if [[ "$attempt" == "1" ]] && ! pid_alive "$holder"; then
            if recover_stale_lock "$holder"; then
                print_warning "Removed stale lock $LOCK_FILE (pid ${holder:-unknown} is not running)"
                continue
            fi
            if [[ -d "$LOCK_FILE.recover" ]]; then
                print_error "Lock recovery in progress ($LOCK_FILE.recover); it is cleared automatically after a minute."
                exit $EXIT_LOCKED
            fi
        fi
        break
    done

    print_error "Another run is already in progress (lock: $LOCK_FILE${holder:+, pid $holder})"
    exit $EXIT_LOCKED
}

# =============================================================================
# Main
# =============================================================================

finish() {
    local rc="$1"
    print_summary
    write_json_summary "$rc"
    notify finish "$rc"

    if (( rc == 0 )); then
        print_header "Cleanup Process Complete"
        print_info "Operations: ${SELECTED_OPERATIONS[*]}"
        print_info "Completed at: $(date)"
        print_success "Cleanup completed successfully!"
        exit $EXIT_OK
    fi
    print_header "Cleanup Process Incomplete"
    print_error "Operation '${SELECTED_OPERATIONS[*]}' did not complete successfully"
    print_error "Review the failures above before re-running."
    print_info "Completed at: $(date)"
    exit $EXIT_FAILURE
}

main() {
    preflight_informational "$@"

    # Settings: defaults < config file < MM_* environment < command line.
    locate_config "$(find_config_arg "$@")"
    load_config
    load_environment
    parse_arguments "$@"
    setup_colors

    # Resolve relative output paths now, before any change into the Mastodon
    # directory, so they land where the operator ran the command.
    local var
    for var in LOG_FILE JSON_SUMMARY DELETION_LOG; do
        if [[ -n "${!var}" && "${!var}" != /* ]]; then
            printf -v "$var" '%s' "$PWD/${!var}"
        fi
    done

    build_plan

    # Acquire the run lock BEFORE touching the log file, so a rejected second
    # invocation never writes into the active run's log.
    if (( ${#PLAN[@]} > 0 )); then
        acquire_lock
        trap 'cleanup_run' EXIT
    fi

    if [[ -n "$LOG_FILE" ]]; then
        # Append rather than truncate, so a fixed --log-file path keeps its
        # history. The log can contain account handles, so create it 0600.
        ( umask 077; : >> "$LOG_FILE" ) 2>/dev/null || {
            local unwritable="$LOG_FILE"
            LOG_FILE=""
            print_error "Cannot write log file: $unwritable"
            exit $EXIT_USAGE
        }
        printf '=== %s v%s - %s ===\n' "$SCRIPT_NAME" "$SCRIPT_VERSION" "$(date)" >> "$LOG_FILE"
    fi

    RUN_STARTED=$(now_epoch)
    print_header "Starting Mastodon Cleanup Process"
    print_info "Script version: $SCRIPT_VERSION"
    print_info "Started at: $(date)"
    if [[ -n "$CONFIG_FILE" ]]; then
        print_info "Config file: $CONFIG_FILE"
    fi

    validate_configuration || exit $EXIT_USAGE

    if (( ${#SELECTED_OPERATIONS[@]} == 0 )); then
        # A bare --dry-run is an attempt to preview something; make it an error
        # rather than silently succeeding. A plain invocation with no flags is
        # still just a warning, since "what do I do?" is a reasonable question.
        if [[ "$DRY_RUN" == "true" ]]; then
            print_error "--dry-run requires an operation."
            print_error "Example: $0 --dry-run --full"
            exit $EXIT_USAGE
        fi
        print_warning "No operation selected. Use --help to see available operations."
        exit $EXIT_OK
    fi

    if (( ${#PLAN[@]} == 0 )); then
        print_warning "Every step of the selected operations was skipped; nothing to do."
        exit $EXIT_OK
    fi

    # During a dry run, export into a private temporary directory so the preview
    # works without touching the operator's existing export. mktemp -d gives a
    # 0700 directory, which avoids both a predictable path and a world-readable
    # blocklist under a permissive umask.
    if [[ "$DRY_RUN" == "true" ]]; then
        MM_TMPDIR="$(mktemp -d "${TMPDIR:-/tmp}/mm-dryrun.XXXXXX")"
        DOMAIN_BLOCKS_FILE="$MM_TMPDIR/domain_blocks.txt"
    fi

    # Start the notification lifecycle before the prerequisites, so a missing
    # command or an unusable Rails environment still reaches monitoring.
    notify start
    check_prerequisites

    print_header "Configuration Summary"
    print_info "Operations:            ${SELECTED_OPERATIONS[*]}"
    print_info "Steps:                 ${PLAN[*]}"
    if (( ${#SKIP_STEPS[@]} > 0 )); then
        print_info "Skipped steps:         ${SKIP_STEPS[*]}"
    fi
    print_info "Dry run:               $DRY_RUN"
    print_info "Assume yes:            $ASSUME_YES"
    print_info "Include subdomains:    $INCLUDE_SUBDOMAINS"
    print_info "Purge domain blocks:   $PURGE_DOMAIN_BLOCKS"
    print_info "Domain severity:       $DOMAIN_SEVERITY"
    print_info "Keep interacted media: $KEEP_INTERACTED"
    print_info "Concurrency:           $CONCURRENCY"
    print_info "Domain batch:          $DOMAIN_BATCH"
    print_info "Media retention:       $MEDIA_DAYS days"
    print_info "Profile media:         $PROFILE_MEDIA_DAYS days"
    print_info "Preview cards:         $PREVIEW_CARDS_DAYS days"
    print_info "Remote statuses:       $STATUSES_DAYS days"
    print_info "Inactive threshold:    $INACTIVE_DAYS days"
    if in_list inactive-delete "${PLAN[@]}"; then
        print_info "Delete inactive local: $DELETE_INACTIVE_LOCAL (max $MAX_DELETIONS, log $DELETION_LOG)"
    fi
    print_info "Log file:              ${LOG_FILE:-none}"
    if [[ -n "$NOTIFY_URL" ]]; then
        print_info "Notify:                $NOTIFY_MODE to $(redact_url "$NOTIFY_URL")"
    fi

    confirm_plan || finish $EXIT_FAILURE

    # No `if` wrapper here: wrapping the dispatcher in a condition suspends
    # errexit for the entire call tree and hides failures.
    local rc=0
    execute_plan || rc=1
    finish "$rc"
}

main "$@"
