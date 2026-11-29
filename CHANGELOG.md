# Changelog

All notable changes to this project are documented here.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

## [3.0.0] - 2026-11-29

Safety, features and new defaults. Read "Upgrading to 3.0" in the README
before updating scheduled jobs.

### Breaking

- **`--maintenance` is now an alias of `--weekly`.** New presets group work by
  how often it is worth doing: `--daily` (cached media, avatars, preview
  cards), `--weekly` (daily + prune, remote statuses, orphaned media) and
  `--monthly` (weekly + cull and search index maintenance). `accounts cull`
  contacts every stale remote account and `search deploy` re-imports every
  index, so neither belongs in a frequent job. `feeds build --all` left the
  routine set: Mastodon maintains feeds itself. `--full` still runs everything.
- **Defaults now follow Mastodon's own:** `--concurrency` 16 to 5,
  `--statuses-days` 30 to 90. `--inactive-days` 365 to 730.
- **`--account-cleanup` no longer deletes local accounts by default.** It
  lists them; deletion needs `--delete-inactive-local` as well as `--yes`.
  Candidates now exclude staff and any role holder, bots, suspended
  accounts, accounts that posted within the threshold, and accounts with an
  OAuth token used within the threshold. More candidates than
  `--max-deletions` (default 25) aborts the deletion, and every deleted
  handle is appended to `--deletion-log` (mode 0600).
- **`--media-audit` and `--domain-audit` are read-only.** They previously
  deleted orphans and old media, or purged domains, right after "auditing".
- **Domain probing is opt-in** with `--probe-domains`. It now uses Mastodon's
  `Request` class (proxy settings, timeouts, private-address blocking), runs
  `--concurrency` probes in parallel and stops after `--probe-timeout`
  seconds (default 300), instead of probing sequentially with raw
  `Net::HTTP`.

### Fixed

- **`--domains` purged silenced and noop domain blocks.** The export read every
  `DomainBlock` row regardless of severity, so a domain that was only limited,
  or only had its media rejected, had every account and status deleted. Only
  `suspend` blocks are purged now; `--severity all` adds silenced domains, and
  `noop` blocks are never purged.
- **Numeric flags with a leading zero bypassed validation.** Bash read `0999`
  as octal, the range check errored and evaluated false, and the raw value was
  passed to `tootctl`. Values are now normalised to base 10 and capped at six
  digits, which also stops 64-bit wrap-around from slipping past range checks.
- **A killed run left a lock that blocked every later run.** The lock now holds
  the owner's PID and a lock whose process is gone is replaced. The lock is claimed
  atomically with the PID already inside, stale-lock recovery is guarded
  against concurrent recoverers, and the liveness check also works on macOS
  and for processes owned by other users. The lock moved out of
  world-writable `/tmp` (see README), and `MM_LOCKED` in the environment no
  longer bypasses it.
- **`--log-file` missed the actual results.** `tootctl` and `rails runner`
  output now reaches the log. Logs are appended to instead of truncated and
  created with mode `0600`.
- **A failed domain export destroyed the previous export.** Exports are now
  written to a temporary file and renamed into place, and a failed export
  skips the purge so a stale file is never used. The export path reaches
  Ruby through the environment instead of being interpolated into the source.
- The help text and README listed only some of the operations that require
  `--yes`; every destructive operation is now listed.
- Messages are printed with `printf` rather than `echo -e`, so backslashes in
  output are never interpreted as escapes.
- The README still described `flock`-based locking, removed in an earlier fix.
- The README gave the wrong reason for the Bash 4.4 minimum.

### Changed

- Startup probes (Rails usability, version, storage driver, Elasticsearch) run
  in one Rails boot instead of four.
- `accounts cull` and `accounts prune` now receive `--concurrency`.
- Read-only steps (health checks, `media usage`) run during a dry run.
- The domain export is produced on Rails' stdout and written by the script, so
  it works through `--exec` where the container has its own filesystem.
- `stdbuf` is no longer used. It only affects C stdio buffering, which Ruby
  does not use.
- The operation list is defined once and the help text is generated from it.
- Settings are defined once in a typed table that drives the flags, the config
  file and the environment, so all three always accept the same settings and
  validate them identically.
- Tested Mastodon version raised to 4.7.6 (latest stable). The CLI is
  unchanged from 4.7.3 apart from an `accounts modify` option this script does
  not use.
- CI: `actions/checkout` pinned to a commit SHA; the unpinned
  `ludeeus/action-shellcheck@master` replaced with the runner's own
  `shellcheck`; added a Bash 4.4 test job.

### Added

- `--daily`, `--weekly`, `--monthly` presets; `--delete-inactive-local`,
  `--max-deletions`, `--deletion-log`, `--probe-domains`, `--probe-timeout`.
- Release workflow: tagged releases attach `clean.sh` and `SHA256SUMS`, and
  the README installs a pinned, checksum-verified release.
- `--severity suspend|all` to choose which domain blocks `--domains` purges.
- `MM_LOCK_FILE` to override the lock location.
- **Several operations per run.** `--media --preview-cards` now works; a step
  shared by several operations runs once. `--skip STEP[,STEP]` drops steps
  from the plan, and `--list-operations` shows each operation's steps.
- **One confirmation per run.** Destructive steps are listed and confirmed once
  up front instead of prompting per step, and a refused run deletes nothing.
- **Source and Docker installs.** `bin/tootctl` and `bin/rails` in the current
  directory or `--mastodon-dir` are used before `PATH`, and `--exec PREFIX`
  runs every Mastodon command through a wrapper such as
  `docker compose exec -T web`.
- **Config file and environment.** `KEY=VALUE` config from `--config`,
  `$MM_CONFIG`, `/etc/mastodon-maintenance.conf` or
  `~/.config/mastodon-maintenance.conf`, plus `MM_*` environment variables.
  Parsed, never executed, and refused if group- or world-writable.
- **Notifications.** `--notify-url` with `--notify-mode json` (POST the run
  summary) or `healthchecks` (`/start`, success, `/fail` pings). URLs are
  redacted in output, and a failing webhook never fails the run.
- **Run summary.** A per-step result and duration table at the end of every
  run, and `--json-summary PATH` for machines.
- **Exit codes**: 0 success, 1 failure, 2 usage or configuration error,
  3 another run holds the lock.
- `--quiet`, `--no-color` (colour is now off automatically without a TTY, and
  `NO_COLOR` is honoured), `--nice`, `--step-timeout`, `-y`, `-q`.
- Pass-through modifiers: `--remove-headers`, `--include-follows`,
  `--preview-cards-link-only`, `--skip-media-remove`, `--feeds-skip-filled`,
  `--es-only`, `--es-batch-size`, `--es-reset`.
- A warning when Mastodon commands would run as root.
- Richer `--system-health`: database size, active users, retry and dead set
  sizes, per-queue latency, Redis memory, and planner estimates instead of
  full-table counts.
- `contrib/`: example config, crontab, and a templated systemd service and timer.

## [2.0.0] - 2026-10-27

Correctness release. Every `tootctl` invocation was re-verified against the
Mastodon CLI source at tag `v4.7.3` (`lib/mastodon/cli/*.rb`). The published
`tootctl` documentation does not yet cover every command and flag present in
that source; where the two disagree, this release follows the source.

### Changed

- **Minimum Mastodon is now 4.7.3**, up from 4.4.2, and is enforced at startup
  with a clear error instead of failing partway through an operation. This is a
  breaking change for older installations.
- **Destructive operations require `--yes` when stdin is not a TTY.** On an
  interactive terminal the script prompts. In cron or CI it refuses and exits
  non-zero. Existing scheduled jobs need `--yes` added once.
- **`--include-subdomains` is now off by default.** It previously defaulted to
  on and could not be disabled, so a plain `--domains` run also purged every
  subdomain of every blocked domain.
- **`--deep-cleanup` is now an alias of `--full`.** The two previously differed
  without either being a genuine superset; `--full` now includes cache clearing.
- `--log-file` accepts an optional path argument.
- Retention validation widened from 1–365 to 1–3650 days.
- `--help` text and the README now match actual behaviour.

### Added

- `--yes` for non-interactive confirmation of destructive operations.
- `--purge-domain-blocks` to also delete `DomainBlock` rows while purging.
  Off by default, because those rows are what prevent re-federation.
- `--no-keep-interacted` to opt out of protecting locally-engaged media.
  `--keep-interacted` is applied by default when removing media.
- `--inactive-days` to configure the inactive-account threshold (default 365).
- `--domain-batch` to control how many domains are passed per `tootctl` call.
- `RAILS_ENV` defaults to `production` when unset, with a warning if it is
  set to something else.
- Startup version gate against the minimum supported Mastodon release.
- `flock`-based run locking so overlapping cron jobs cannot collide.
- Storage-driver detection before orphaned media removal.
- `CHANGELOG.md`, backfilled from earlier releases.

### Fixed

- **Six `tootctl` subcommands that never existed have been replaced.**
  `accounts list`, `accounts delete --inactive`, `media stats`,
  `media list-orphans`, `domains list`, and `domains check` are absent from
  Mastodon's CLI at both 4.4.2 and 4.7.3. They are replaced with supported
  commands (`media usage`, `media remove-orphans --dry-run`) and `rails runner`
  queries. As a result `--account-cleanup`, `--media-audit`, `--domain-audit`,
  and `--system-health` now work.
- **Failures were reported as success.** The operation dispatcher was wrapped in
  an `if`, which suspends `set -e` for the entire call tree, and each group
  returned only its last command's status. A composite operation could fail
  several steps and still exit 0. Each step now reports its own result and any
  failure fails the run.
- **`--dry-run` with no operation selected did nothing** while exiting 0, making
  the documented first-run example a no-op.
- **`--dry-run` still mutated the filesystem.** Domain block export bypassed the
  dry-run gate and deleted then rewrote `domain_blocks.txt`. Export is now
  correctly skipped, and the previous file is only removed once a new export is
  committed.
- **Dry-run previews were dead code.** `purge_domains` appended `--dry-run` to
  the command, but the generic gate skipped execution before it could run.
  Commands with native `--dry-run` support now execute with it and produce a real
  preview; commands without it are printed and skipped with a notice.
- **`--help` and `--version` failed outside a Mastodon installation**, because
  prerequisite checks ran before argument parsing.
- **Domain purges ran one full Rails boot per domain**, taking hours on large
  blocklists. Domains are now batched, with per-domain retry only when a batch
  fails, so failures remain attributable.
- **Domain entries were parsed with `echo | cut | xargs`**, which mangles quotes
  and backslashes. Replaced with parameter expansion.
- **Queue and cache health probes always reported negative results.**
  `Sidekiq::ProcessSet` requires `sidekiq/api`, which is not loaded by a bare
  `require 'sidekiq'`. `Rails.cache.redis` returns a `ConnectionPool`, which has
  no `#ping`, and the error was silently rescued into a hardcoded `false`.
  Both probes now report real values.
- **A documented example could never work.**
  `./clean.sh --accounts --orphaned-media` always errored, because only one
  operation may be selected. The example has been removed.
- **`stdbuf` was an undeclared hard dependency.** It is now optional and detected
  at startup rather than failing every operation with exit 127.
- **`error_count` was computed and then ignored**, so a domain purge where every
  domain failed still returned success.
- **Arithmetic counters used `((x++))`**, which returns non-zero on the 0→1
  increment and aborts under `set -e`. Replaced with explicit assignment. This
  was previously masked by the dispatcher bug above.
- **`elasticsearch_maintenance` ran unconditionally**, failing on instances
  without Elasticsearch enabled. It is now gated on `ES_ENABLED=true`.
- **`tootctl search deploy` is never run in dry-run mode.** It has no `--dry-run`
  support and erases index data when the index specification has changed.
- **`--orphaned-media` failed on unsupported storage drivers.** `remove-orphans`
  only implements S3 and filesystem storage and fails hard on fog and Azure. The
  driver is now detected and the step skipped with a warning.
- **The Rails error message during domain export was discarded** by `2>/dev/null`.
- **README code fences were unbalanced.** The Basic Operations block was never
  closed, so the Combined Operations section rendered inside it.
- **README and LICENSE disagreed on licensing.** The README claimed MIT while
  the LICENSE file is the Unlicense. The README now matches the LICENSE.

### Notes

- `--concurrency` still defaults to 16. Mastodon resizes its connection pool to
  `concurrency + 1` for these commands, so this is safe, but it remains heavier
  than the upstream default of 5.
- `--preview-cards-days` remains at 30. Mastodon recommends not pruning preview
  cards newer than 14 days, so 30 is within the safe range, though more
  aggressive than the upstream default of 180.
- `--statuses-days` remains at 30, below the upstream default of 90.

## [1.0.2] - 2025-08-03

### Added

- Elasticsearch maintenance operations via `tootctl search deploy`
- System health check improvements
- Comprehensive function documentation
- README improvements with additional examples

### Changed

- Improved error handling with Rails runner try/catch blocks
- Enhanced configuration validation (concurrency 1–32, retention days 1–365)
- Enhanced error messages and user guidance

## [1.0.1] - 2025-08-03

### Changed

- Simplified script architecture for improved reliability and easier maintenance

## [1.0.0] - 2025-08-03

### Added

- Initial release with comprehensive maintenance operations: domain purging,
  account cleanup, media cleanup, and feed rebuilding

[Unreleased]: https://github.com/johndotpub/mastodon-maintenance/compare/v3.0.0...HEAD
[3.0.0]: https://github.com/johndotpub/mastodon-maintenance/compare/v2.0.0...v3.0.0
[2.0.0]: https://github.com/johndotpub/mastodon-maintenance/releases/tag/v2.0.0
[1.0.2]: https://github.com/johndotpub/mastodon-maintenance/compare/v1.0.1...v1.0.2
[1.0.1]: https://github.com/johndotpub/mastodon-maintenance/compare/v1.0.0...v1.0.1
[1.0.0]: https://github.com/johndotpub/mastodon-maintenance/commits/v1.0.0
