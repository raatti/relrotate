# Changelog

## 0.4.8 (2026-12-14)

- New: `POLICY` in `relrotate.conf` is the update policy for every app on the host (`patch`, `minor` or `major`; default `minor`, so nothing changes). A recipe's own `POLICY` wins, then relrotate.conf, then `minor`; `--policy` still wins for one run. An invalid value in relrotate.conf exits 2. `relrotate adopt` no longer writes `POLICY="minor"` into a new recipe: it writes the commented line `#POLICY="minor"   # default from relrotate.conf`, and the shipped example recipes comment out their `POLICY="minor"` too (those with another value keep it, with the reason). `doctor` says where the policy comes from: `policy=minor (relrotate.conf)`, `(recipe)` or `(default)`. Existing hosts are unchanged, as their recipes still set `POLICY`; removing the line makes a recipe follow relrotate.conf (#277).

- New recipe setting `ROLLBACK=yes|no` (default `yes`, so nothing changes), for apps whose data cannot go back after the new version has started, such as a forward-only database migration. With `no`, a failed `post_flip` hook, restart or health check does not revert: the new version stays, is recorded as installed (the old one as previous, so `relrotate rollback` still works) and is marked unhealthy; `last-result` says `UNHEALTHY: X selected, REASON; no automatic rollback (ROLLBACK=no)`, one alert "X needs attention (ROLLBACK=no)" goes out, and every timer run rechecks it. A flip that stops half-way is still reverted, and blocks updates when that fails. `ROLLBACK=no` wins over `ON_SECURITY_FAILURE=maintenance`, and `doctor` notes the combination. Another value is a recipe error (exit 2). A recipe should not check `RELROTATE_VERSION` or replace internal functions such as `fail_after_flip`: use a setting (#274).
- **Behaviour change:** an update that failed on a live version that was already failing its health check was reported as "FAILED X and ROLLBACK FAILED", as if the release had broken the app, and every timer run tried the same release again (pulling it, restarting twice). Before an update, relrotate now checks the live version once (one attempt, no delay; not for `-n`, not when there is nothing to install, not under the maintenance page). If that fails it logs `event=baseline-unhealthy`, writes the `unhealthy` mark and goes on with the update. When the update fails and the old version is still unhealthy, the mail is "X not verified: OLD already unhealthy", saying the cause is probably outside the release, and `last-result` says `not verified: X (REASON; OLD already unhealthy)`. The candidate is recorded in the new state file `unhealthy-tried`; while `unhealthy` stays set, a timer run does not try the same candidate again (`event=unhealthy-baseline-skip`, exit 1, no mail). A newer release, a passing recheck, or `update` by hand tries again. `unhealthy-tried` goes with `unhealthy`, `status` shows `UNHEALTHY-TRIED(X)`, and `status --json` has an `unhealthy_tried` field. From a healthy version the alert is unchanged (#266).
## 0.4.7 (2026-12-14)

- New: `relrotate update APP --policy patch|minor|major` (also with `-n`, and `check`) uses that level instead of the recipe's `POLICY` for one run, so a release outside the policy can be installed without editing the recipe and setting it back. Nothing is written to the recipe; `held`, `MIN_AGE_DAYS`, verification, the health check and rollback apply as usual. The run logs `event=policy-override`, and the `updated` result and mail say `policy=LEVEL, given on the command line`. Other commands, `update-all` included, exit 2. The out-of-policy mail now names the command (#267).

## 0.4.6 (2026-12-04)

- New: `relrotate timers` lists when each enabled app's timer runs in the 4-hour cycle and marks apps within 10 minutes of each other; `relrotate timers spread` gives each its own evenly spaced minute with a drop-in, `50-spread.conf`. After that, `enable` and `disable` spread again, and `doctor` notes timers that are close together (#260).
- **Behaviour change:** every app on a host checked for releases in the same half hour, which could use up GitHub's 60 requests an hour without a token. Each app's timer now has its own fixed slot in the first 3 hours of the 4-hour window (`RandomizedDelaySec=3h`, `FixedRandomDelay=true`). The delay also applies to a schedule set with `systemctl edit`, and to the catch-up run after downtime; add `RandomizedDelaySec=0` to an override that must run on time (#259).
- **Behaviour change:** a failed release check was repeated on every timer run. A timer run of `update` (and so `update-all`) now skips the release check for 4 hours after a failure, then 8, 16 and at most 24, until a check succeeds; a skipped run logs `event=check-backoff` and exits 0, or 1 while the live version is still unhealthy. A rate limit is waited out until its reset time, at most 24 hours. `check`, `update -n`, `doctor`, an `update` run by hand and every run while the maintenance page is up ignore the pause, `status` and `doctor` show it, and the mail says when the next try is. The pause is the new state file `check-backoff`, and `status --json` has a `check_backoff` field (#259).
- A failed release request now says why, in the log, `last-result` and the mail: a rate limit with its reset time (and, for GitHub without a token, `GITHUB_TOKEN_FILE`), the HTTP status, curl's exit status, or an unreadable token file. curl no longer waits out a long `Retry-After` inside a run (#259).

## 0.4.5 (2026-11-29)

- **Behaviour change:** a recipe whose last command fails (e.g. a closing `[[ -e FILE ]] && VAR=...` line when FILE is missing) made `update`, `check` and `rollback` exit 1 with no relrotate log line, while `doctor` said the recipe loads. It is now a recipe error: exit 2, an `err` line naming the recipe file and the status, and `doctor` reports it. `adopt` still exits 1 for a recipe it cannot load, now with the same message. Only the status of the recipe's last command counts, as in `doctor` (#225).
- When an update failed or was interrupted before install while the maintenance page was up, the alert said the old version was still running, and it reset the record that the MAINTENANCE alert had been sent, so the two alerts could alternate on every run. The alert and `last-result` now say the maintenance page is serving, and the MAINTENANCE alert is not repeated (#226).
- Events queued under `NOTIFY_POLICY=digest` or `failures` were never sent after the policy went back to `each`. `update-all` now sends them whatever the policy, and `doctor` mentions waiting events (#227).
- A directory or other non-regular file in place of a state file made `status` exit 1 with a `cat` error, and a `held` directory skipped updates forever with an empty reason. It now counts as not set (#228).
- The README now says `help` ignores extra arguments and exits 0 (#229).
- **Behaviour change:** a recipe with `VERIFY=checksums-file` and no `CHECKSUM_ASSET` loaded and passed `doctor`, then failed every run at download with exit 1. It is now a recipe error at load: exit 2, and `doctor` says the recipe does not load. The README no longer claims a default `CHECKSUM_ASSET` for `checksums-file`; `sha256-sidecar` keeps `<asset>.sha256` (#244).
- **Behaviour change:** a gpg signature check (`VERIFY` with `gpg`, or `checksums-file` with `CHECKSUM_SIG_ASSET`) with an empty or relative `GPG_KEYRING` failed only at download, with exit 1. It is now a recipe error at load: exit 2, and `doctor` says the recipe does not load (#252).
- When the record that an alert was already sent cannot be written (full or read-only filesystem), every mail-once alert now ends with the same sentence, saying it repeats on every run until the named file can be written. The "release check failed" mail used to say "Could not write check-failed in …" instead. The mail about a release outside `POLICY` used to repeat on every run with no word in the mail; it now writes its record before it is sent and says so (#239).
- Internal: the tests are split into `tests/harness.sh` and one file per area in `tests/areas/`; `tests/run.sh NAME...` runs only those areas (#236). Recipe loading moved into `lib/recipe.sh` (#237), every recorded result and alert into `lib/outcome.sh` (#238), and `update-all` and `doctor` ask `lib/notify.sh` whether a summary is due (#240). No change in behaviour.
- The README now matches the code: app names may start with `_`, `forgejo:https://...` is a documented source that works like `gitea:` (same token), and chat messages are cut at 1900 characters for Discord and Telegram, 3500 for ntfy and 60000 for webhooks (#245).
- `docs/HLD.md`: a high-level design document for new maintainers and reviewers (#242).

## 0.4.4 (2026-11-28)

- The summary batch and its send progress are now one file, `.outbox.batch` in the state directory, written in one step; it replaces `.outbox.sending` and `.outbox.sending.sent`, and a waiting batch is carried over, with its progress, by the first summary run after the upgrade (#208).
- **Behaviour change:** an empty or unset `MAIL_TO` now means mail to the local `root` account; before, it meant no mail. Journal-only hosts, and hosts that want chat destinations only, must set `MAIL_TO=none` in `relrotate.conf`; without a sendmail, the default makes `doctor` fail and a summary stay unsent. With `NOTIFY_POLICY=digest` or `failures` and no destination at all (`MAIL_TO=none`, no `NOTIFY`), the summary dropped the queued alerts and logged `digest-sent`; it now keeps them (at most the newest 1000), logs a warning, and `digest` and `update-all` exit 1 (#213).
- When the summary had nothing to send and could not remove its empty batch (`.outbox.sending`), it logged an empty summary as a success; it now logs a warning naming the file, and `digest` and `update-all` exit 1 (#212).
- When the record that a failure before install had been alerted (`failed-notified`) could not be written (full or read-only filesystem), the same notification was sent on every run with no log line; the failed write is now logged and the notification says it repeats until the file can be written (#211).
- When a state file could not be written (e.g. a full filesystem), a leftover `NAME.tmp` stayed in the state directory, and when a directory stood where the state file belongs, the write was reported as successful although nothing was recorded; the temporary file is now removed, and both count as a failed write (#214).
- When the summary could not save its send progress (`.outbox.sending.sent`), it went unchecked, and after the oldest events had been trimmed from a batch that kept failing, a later summary could skip events a destination had never received; a failed save now logs a warning naming the file and makes `digest` and `update-all` exit 1, and the batch is trimmed only after the new progress is saved, so events may be sent twice instead (#205).
- When the summary had been sent but its batch (`.outbox.sending`) or send progress (`.outbox.sending.sent`) could not be removed, or the queued events had been copied for sending but the queue could not be emptied, `update-all` could exit 0 with no relrotate log line and a later summary could send the same events again; `digest` and `update-all` now log a warning naming the file and exit 1. A queue that cannot be emptied keeps its events for the next summary, and while leftover send progress cannot be removed, no summary is sent (#203).
- `relrotate update-all` now exits 1 when its end-of-run summary could not be sent everywhere, held events back or failed, also when every app's run succeeded; before, an unsent or held-back summary left the exit status 0. The apps' updates and the retry of the unsent summary are unchanged (#200).
- When a waiting summary batch (`.outbox.sending`) could not be read (permissions, ownership or a read error) and nothing new was queued, the summary deleted it, losing the events, and logged an empty summary as a success; the batch and its send progress are now kept, the file is logged, a notification is sent at once on every run while it lasts, and the summary exits 1, so `update-all` does too (#198).
- When the summary could not open its queue file (full or read-only filesystem, or no permission), `update-all` logged an empty summary and the summary step succeeded, and `digest` ended with only a shell error; both now log the file, send a notification at once, on every run while it lasts, and exit 1; a batch already waiting is still sent (#196).
- When the summary could not open its lock file (full or read-only filesystem, or no permission), `update-all` logged "another relrotate digest is running" and `digest` ended with only a shell error; both now log the file that cannot be opened and send a notification at once, on every run while it lasts (#191).
- When the summary queue ended in a half-written line with no newline, the summary dropped that line without counting it in the "dropped unreadable summary lines" warning, so with no other unreadable line nothing was logged; it is now counted (#192).
- When the summary could not read its batch of queued notifications (e.g. a half-written line left there by an earlier version), it sent an empty message and deleted the batch, losing the events; the readable ones are now sent and the unreadable lines logged as dropped, and when nothing can be shown, nothing is sent and the batch is kept (#189).
- After a half-written line in the summary queue (a write cut short, e.g. by a full filesystem), the next queued notification was joined to it and never sent; it now starts on its own line (#184).
- When the queued notifications could not be copied for sending (full filesystem), the summary run by `update-all` still emptied the queue and lost them; the queue is now kept for the next summary, and the run logs a warning (#185).
- When `update` could not create its work directory (full or read-only filesystem), the run ended with only `mktemp`'s error: no relrotate log line and no notification; it is now a failure before install, logged and alerted (#187).
- When the lock file in the state directory could not be opened, `update`, `rollback`, `adopt`, `hold`, `unhold` and `unskip` ended with only a shell error; they now log it and send a notification, on every run while it lasts (a dry run only logs) (#187).
- A state directory whose mode could not be set (read-only filesystem, or not the user's own) ended every command with only `chmod`'s error; it is now logged and the command continues. A state directory that cannot be created is now logged as such (#187).
- When `hold`, `unhold` or `unskip` could not write or remove its marker, it ended with only a shell error; it now logs `state-write-failed` (#187).
- When `adopt` could not write or remove its state, it ended with only a shell error; it now logs and alerts as `update` does (#187).
- When `update` could not write its release check bookkeeping (`last-check`, `waiting`, `notified`, `check-failed`, `skip` or `last-result ok`; full or read-only filesystem), the run ended there with no relrotate log line or notification, and with most of them an available update was not installed; the failed write is now logged and the run continues (#181).
- With `NOTIFY_POLICY=digest` or `failures`, a notification that could not be queued for the summary (full or read-only filesystem) was dropped, including the `state-write-failed` and "release check failed" alerts; it is now sent at once (#182).
- When a failed release check could not write its state (`check-failed` or `last-result`; full or read-only filesystem), the "release check failed" notification was not sent; it is now sent and the failed write logged. While `check-failed` cannot be written, every failing run sends it (#179).
- When the health recheck of a version marked unhealthy could not write its result (`last-result`; full or read-only filesystem), the run ended with no `state-write-failed` log line and no notification, and after a passed recheck the "healthy again" notification was lost; it now logs and alerts (#177).
- When a state marker could not be removed (full or read-only filesystem) after an update, a revert or a `rollback` had changed files, or when a health recheck passed, the run ended with no `state-write-failed` log line and no notification; it now logs and alerts (#175).
- When the final result (`last-result`) could not be written (full or read-only filesystem), the outcome's notification was lost with no `state-write-failed` log line, and a stop (TERM/INT) during an update or rollback with an unwritable state directory could exit 1 or leave its failed writes unreported; both now log and alert, and the stop still exits 143 or 130 (#173).
- When `rollback` had changed files and could not write the version or a failure mark (full or read-only filesystem), the run ended with no `state-write-failed` log line and no notification; it now logs and alerts as `update` does, also for a failed `unhealthy` mark after an automatic revert (#172).
- With `ON_SECURITY_FAILURE=maintenance`, a security release (or any retry during maintenance) whose flip failed half-way was reverted to the old version, ending maintenance; the maintenance page now goes up instead (#166).
- With maintenance set for a failed security release, a `rollback` after a newer release's retry was interrupted or not fully reverted skipped the older release, so the timer could install the newer one again; the release last tried is now skipped (#163).
- After changing `ON_SECURITY_FAILURE` back to `rollback` during maintenance, a failed retry put the old version back but left `MAINTENANCE` set, so it was never health-checked again and a later maintenance page sent no alert; the revert now ends maintenance (#160).
- While maintenance was set, `update` could health-check the maintenance page or the failed release and mail the old version, marked unhealthy, as "healthy again"; that recheck now waits until maintenance ends (#157).
- Enough retries of a failed release could prune the backups taken before its first attempt, with either `ON_SECURITY_FAILURE` setting; a further backup from the same installed version now ends in `.retry.<ext>`, and the two kinds are each pruned to `BACKUP_KEEP` (#156, #162).
- Backup pruning went by file modification time, so a copied back or touched backup could push out a newer one; it now goes by the time in the file name (#167).
- With a failed security release still live or the maintenance page up, a `current_version()` hook could stop the retries (and, with the release live, record `ok`); updates now start from the recorded version and retry it (#153).
- With the maintenance page not up and a `current_version()` hook reporting the failed security release, `rollback` recorded that release as installed; it now goes back to the recorded version and skips the release (#149).
- Running an interrupted rollback from the maintenance page again did not skip the failed security release, so the timer could install it again; it is now skipped unless `--no-skip` (#150).
- After a rollback from the maintenance page, a second rollback went back to the failed security release; it now goes to the version before (#147).
- A failing health check no longer waits one extra HEALTH_DELAY before the revert (#141).

## 0.4.3 (2026-11-28)

- Example recipes for ollama (symlink layout for its binary and library
  tree, with the one-time move of an `install.sh` install) and forgejo-mcp
  (container, releases and images on a self-hosted Forgejo).

- `ON_SECURITY_FAILURE=maintenance` (symlink layout): a security release
  (its notes match `SECURITY_REGEX`) that fails after the flip is not
  rolled back to the vulnerable version. A maintenance page goes up,
  `status` shows `MAINTENANCE(<version>)`, and every timer run retries.
  The web-app examples (Roundcube, FreshRSS, element-web, cinny, Adminer)
  set it (#131).

- `relrotate unskip <app>` clears the skip a manual rollback writes, and
  `relrotate rollback --no-skip <app>` goes back without writing it. The
  help, the rollback message, README and CONTRIBUTING say that a rollback
  skips the version it leaves (#130).

- New example recipes: gitleaks and fabric (danielmiessler/fabric), single
  binaries from a tarball. Their asset names use their own arch words
  (`x64`, `x86_64`), so each recipe maps `uname -m` itself.
- `relrotate adopt relrotate` on an RPM install wrote the `install.sh`
  recipe and could not read the version. It now picks the recipe for the
  kind of install, as `relrotate setup` does, and from a git checkout it
  writes none (exit 2) (#127).
- `status` kept showing a failure that `adopt` had resolved. `adopt <app>
  <ver>` now records "adopted <ver> by hand" as the last result and clears
  the failure marks. `adopt <app>` with the version already recorded
  replaces an earlier failed result, but leaves an `unhealthy`,
  `incomplete` or `maintenance` mark alone and says how to clear it (#128).

## 0.4.2 (2026-11-21)

- Every command exited 1 without a message on a host with no MTA
  (`/usr/sbin/sendmail`, `/usr/lib/sendmail`); the lookup can no longer end
  the run (#117).
- relrotate can update itself. `relrotate setup` asks, default no; on yes it
  writes `apps.d/relrotate.conf` from the shipped example for an `install.sh`
  or an RPM install and enables `relrotate@relrotate.timer`. Releases are
  installed only with a good signature on `SHA256SUMS` (#115).
- `install.sh` keeps the installed tree in `PREFIX/lib/relrotate-releases/`
  with the symlink `PREFIX/lib/relrotate-current`, and installs the signing
  keyring to `PREFIX/share/relrotate/` (#115, #116). New: `STATEDIR`, and
  `ALLOW_NONROOT=yes` for a staged install.
- The release RPM is signed and `SHA256SUMS` has a detached signature,
  `SHA256SUMS.asc`; the public key is `RPM-GPG-KEY-relrotate` in the
  repository (#116).
- `tests/check.sh` builds the RPM only on an RPM build host; it failed on
  Ubuntu, which has `rpmbuild` but none of the build packages (#113).
- No shipped recipe sets `MIN_AGE_DAYS`: the npmplus example had 3, and so
  had the self-update recipes before release. Updates install at once
  unless you set it (#123).

## 0.4.1 (2026-11-21)

- Releases carry `relrotate-X.Y.Z-1.noarch.rpm` for RHEL 9/10, their clones
  and Fedora, built from `relrotate.spec` by the release workflow; unsigned,
  listed in `SHA256SUMS` (#109).

## 0.4.0 (2026-11-20)

- `VERSION_REGEX` with groups `v1`..`v4` reads date-style tags
  (`2026-11-18-r1` is version `2026.11.18.1`); the container layout reads the
  installed version from the quadlet with the same rule. New example recipe:
  npmplus (#92).
- `relrotate adopt <app>` without a version takes over an existing install:
  it writes the recipe (shipped example or `--source`) from the quadlet or
  unit found on the host, records the installed version, lists old updaters
  and runs the `doctor` checks (#88).
- The backup hooks in the headscale, lldap, vaultwarden and immich examples
  are commented out: backups are opt-in (#88).
- Security: with `QUADLET_USER` set, the quadlet is read and written by that
  account, never by root. Before, root created and renamed files in the
  owner's directory, where a planted symlink could redirect them (#105).
- `relrotate enable <app>` / `disable <app>` turn the app's timer on and off,
  so the unit name `relrotate@<app>.timer` need not be typed (#87).
- The release check no longer hangs for minutes on a large release list
  (headscale's is 2.5 MB); `doctor` says when it asks the release API (#90).
- `doctor` says whether a recipe takes a backup before updates and how to
  turn that off; the README says backups are optional (#93).
- `install.sh` and `relrotate enable` remind that mail and chat notifications
  are off until `MAIL_TO` or `NOTIFY` is set (#95).
- `relrotate setup` asks for a mail address and a chat destination (discord,
  ntfy, webhook) and writes them; `install.sh` runs it on a terminal when
  no notifications are set (#97).

## 0.3.0 (2026-11-17)

Upgrade notes (behaviour that changes for existing setups):

- `relrotate` exits 2 on unknown options or extra arguments, and on a bare
  call; `-n` is refused for `adopt` and `rollback`.
- Recipes that fail to load now: `HEALTH_RETRIES=0`, a non-number `KEEP`
  or `HEALTH_DELAY`, a relative `GPG_KEYRING`, an app name starting with `.`.
- A token file that is set but missing is an error, not a silent
  unauthenticated request; tokens are never sent to an `http://` SOURCE.
- An empty release list (`[]`) is a failed check (mailed once), not
  "up to date".
- The timer runs at 00/04/08/... plus up to 30 min, and catches up after
  downtime; a drop-in that set `OnUnitActiveSec=` should set `OnCalendar=`.
- With `ALLOW_PRERELEASE=yes`, release dirs named like `1.3.0-rc1` count
  for `KEEP` pruning; without it, suffixed dirs are never touched.
- **Hooks now run with errexit** (`post_extract`, `pre_update`, `post_flip`,
  `healthcheck`, `on_rollback`): the first failing step fails the hook,
  where before only the last step counted. End a step that may fail with
  `|| true`. Hooks run in a subshell, so they can no longer set variables
  for relrotate or for a later hook, and `exit` in a hook fails only it.

- Notifications: `NOTIFY=(kind:file ...)` sends to Discord, Telegram, ntfy
  or a JSON webhook besides mail; the secret stays in a root-only file and
  reaches curl on stdin. `NOTIFY_POLICY=each|failures|digest` sends
  failures at once and the rest in one summary per host
  (`relrotate digest`, `relrotate-digest.timer`, and the end of
  `update-all`).
- `MIN_AGE_DAYS`: a release installs only once it is that many days old
  (per recipe or global; a release without a date waits).
- `relrotate hold <app> [reason]` / `unhold <app>`.
- `relrotate status`: `HELD`, `CHECK-FAILED`, `SKIP` and `WAITING` flags;
  `status --json`.
- `relrotate doctor [app]`: recipe, newest release assets and checksum or
  signature files, paths, keyrings and notification setup, without
  changing anything.
- Containers: the digest of the replaced image is recorded and a rollback
  points the tag back at it; `PIN_DIGEST=yes` writes
  `Image=name:tag@sha256:...`.
- Backup helpers for hooks: `backup_sqlite DB [NAME]` and
  `backup_pg CONTAINER [DBUSER] [NAME]`, with `BACKUP_DIR` and
  `BACKUP_KEEP`; a failed or empty backup stops the update. The headscale,
  lldap, vaultwarden and immich examples use them, in the same backup
  directories as before. Upgrade note for those recipes: the directory is
  made 0700 and new backups 0600; the newest `BACKUP_KEEP` (5) backups of
  the new shape are kept, which includes existing vaultwarden
  `db-<version>-<stamp>.sqlite3` and immich `immich-<version>-<stamp>.sql.gz`
  files, so older ones of those are pruned; headscale (`.sqlite`) and lldap
  (`.db`) backups of the old names are left alone.
- `CHECKSUM_SIG_ASSET`: verify a signed checksum file (`SHA256SUMS.asc`)
  with gpgv before its hash.
- An unhealthy live version (a rollback whose health check failed) is
  marked `unhealthy`: `status` shows it, each timer run checks its health
  again, a later "ok" no longer hides it, and recovery is recorded and
  mailed once. `status` shows `UNHEALTHY(v)` and `INCOMPLETE(...)` flags
  before `last=`. A failed release check is mailed once per episode via a
  `check-failed` marker, so results written in between cannot restart it.
  A rollback where only a hook failed says "with problems",
  not UNHEALTHY. An automatic rollback that cannot switch back at all
  leaves the files on the new version, so it now blocks updates like an
  incomplete one (`relrotate rollback` finishes it).
- CLI: unknown options and extra arguments are rejected with the usage
  (exit 2) instead of ignored (`update app --dryrun` no longer runs live);
  `-n` is refused for `adopt` and `rollback`; bare `relrotate` prints the
  usage and exits 2. App names must start with a letter or digit (`.` and
  `..` are refused), also for `status <name>`. `adopt` takes the app lock.
  `update-all` gives each child `</dev/null` and passes `-v`.
- `HEALTH_RETRIES`, `HEALTH_DELAY` and `KEEP` are validated (`HEALTH_RETRIES=0`
  used to revert every update).
- Log values escape newlines and carriage returns, so a value cannot forge a
  log line; `app=` is quoted like other values.
- The run lock (fd 9) is closed for hooks, `sendmail` and `podman`, so a
  daemon forked by them cannot hold it forever. `sendmail` has a 60 s timeout.
- `TERM`/`INT` are trapped in `update` and `rollback` (exit 143/130): before
  anything changed the run records that; once files may change (from the
  start of the flip, or any rollback) the `incomplete` marker is written
  (updates blocked, `relrotate rollback` reverts) and mail is sent; after the
  outcome is recorded a signal leaves it alone.
- Mail: no abort when `hostname` is missing (falls back to
  `/proc/sys/kernel/hostname`); `MAIL_TO` set without a sendmail is a warning.
- Docs: hooks run without errexit (chain with `&&`; example recipes fixed),
  `RELROTATE_*` and sudo in SECURITY.md, uninstall section, `timeout` listed.
- Timer: `OnCalendar=*-*-* 00/4:00:00` with `RandomizedDelaySec` and
  `Persistent=true` (it did nothing without `OnCalendar`).
- `install.sh`: units use the configured `PREFIX`; `restorecon` covers
  `share/` and a failure is a warning before `daemon-reload`; the missing-tool
  hint names `util-linux` for flock.
- `examples/strict.conf`: optional paths (`-`), quadlet dirs and
  `/usr/local/bin`, notes on what `ProtectHome` breaks. Untested on a host.
- Release checks: an API failure, an empty response, or a list with
  releases but none usable (changed tag scheme) now fails loudly: `update`
  records `check failed: <reason>` in `last-result` and mails once, not on
  every timer run. The newest 100 GitHub (50 Gitea) releases are read, not
  30. A release with a null tag name is skipped. A tag with a trailing
  newline no longer passes. For downloading layouts, releases without the
  `ASSET` are passed over and a warning names the newest one lacking it.
- Versions: leading zeros are decimal (`2024.08.1`, `1.010.0`).
  `ALLOW_PRERELEASE=yes` accepts `X.Y.Z-rc1` tags and sorts them below the
  final release; `POLICY` uses the numeric part. `&` in a tag or version
  no longer breaks template expansion on bash 5.2.
- Tokens and curl: a token is never sent over `http://`; new optional
  `GITEA_TOKEN_HOSTS` limits the Gitea token to named hosts; an unreadable
  token file is an error. curl gets `--proto =https` (http only for an
  http `SOURCE`), `--proto-redir =https` and `--` before URLs.
- Verification: an empty `VERIFY` fails closed; checksum and sidecar files
  with CRLF line ends or a `./name` entry work; `GPG_KEYRING` must be an
  absolute path.
- Tests: the curl wrapper drops relrotate's own `--proto`/`--proto-redir`/`--`
  arguments and still imposes `=file`; a proto setting in `--config` is
  still refused.
- Container layout: backups are named per quadlet path, so two
  `CONTAINERS` entries with the same file name in different directories
  no longer share one backup. Backups from 0.2.0 are still found.
- A rollback that put some files back but then failed (a copy or
  `daemon-reload` error) is now reported as incomplete, instead of
  "nothing was switched, <version> is still live". The recorded versions
  stay as they were, `update` is blocked, and `relrotate rollback` retries
  the same rollback; `adopt` clears the block. A shared 0.2.0 backup is not
  used for two quadlets with the same file name; their images are rebuilt
  from the templates instead.
- Tests: `tests/run.sh` re-runs itself under `env -i` with a fake HOME, a
  PATH of stubs plus a short allowlist of host tools, and a preflight that
  refuses to start if sudo, a package manager, ssh, or a real
  systemctl/podman/runuser/curl is reachable. A stale `RELROTATE_TEST_T`
  in the environment cannot skip the scrub. The curl wrapper ignores
  `~/.curlrc` and runs the real curl with `--proto =file`, so no URL from
  the arguments or a `--config` can reach the network.
- Archive safety: `extract_to` now decides the format once and lists tar
  and zip archives before extracting, whatever the asset is called
  (`EXTRACT=tgz` on an extensionless asset was never checked, zip never).
  A listing that fails refuses the archive. After extraction, a symlink
  that is absolute or resolves outside the release refuses it too (tar and
  zip alike; checked on disk, so odd member names cannot hide one), and the
  refused tree is removed. Hardlinks are contained by GNU tar, which strips
  `/` and `..` from their targets; the tests cover both.
- CI (Forgejo): pull requests and pushes to `main` run only
  `tests/check.sh lint`, installing shellcheck only if the runner lacks
  it; the tests run once per release tag or on request. (#81)
- CI: the Forgejo workflow pins `actions/checkout` to the same commit as
  GitHub's (v7.0.1 on both code.forgejo.org and github.com).
- Docs: `CONTRIBUTING.md`, issue forms and a pull request template.
- CI: read-only `contents` permission and no persisted checkout
  credentials; GitHub's checkout action pinned to a commit, kept current
  by Dependabot.
- Releases: pushing a `v*` tag on GitHub builds `relrotate-X.Y.Z.tar.gz`
  (unpacks to `relrotate-X.Y.Z/`) and `SHA256SUMS`, and opens a draft
  release with that version's changelog section.
- Docs: Debian and Ubuntu are marked unverified.
- Internal: `lib/state.sh` owns the per-app state markers (set, get, clear,
  what blocks updates); no behaviour change. (#33)
- Internal: `lib/outcome.sh` decides the markers, last-result and alert after a
  revert; the health check result is a flag, not matched from text; no
  behaviour change. (#34)
- Internal: the layout seam is sealed: `stage` reports "already live" to the
  transaction instead of exiting, and `doctor` is a layout operation; no
  behaviour change. (#35)
- Internal: `lib/verify.sh` owns the VERIFY method list and what each needs from
  the release; `doctor` shares it, and fetches the release list once; no
  behaviour change. (#36)
- Internal: `lib/notify.sh` owns the notification policy, the outbox and the
  digest; each chat kind is a small payload adapter and one function makes the
  curl call; no behaviour change. (#37)
- A `VERIFY` with no method or an unknown one (`VERIFY=" "`, `gpg bogus`) is a recipe
  error (exit 2) when the recipe loads; it used to install unverified or fail at download. (#43)
- A failing `current_version` no longer kills `update`, `check` or `doctor` without a
  log line: `update` and `check` exit 1 naming it, `doctor` reports a FAIL, and
  `rollback` uses the recorded installed version. (#44)
- The installed version must be a version: a leading `v` and surrounding
  whitespace are dropped (`v1.2.3`, a CR in a hand-edited `installed` file),
  anything else from `current_version`, the state or `adopt` (`app 1.0.0`,
  `latest`) is refused with exit 2 instead of making every run "up to date"
  forever. `rollback` falls back to the recorded version. (#45)
- Release asset names that are not plain file names (a `/`, `.`, `..`, empty)
  are refused before anything is downloaded, so a hostile release API cannot
  write outside the work directory; downloads run with `curl --globoff`. (#46)
- Version comparison: a release version with a component of more than 9 digits is
  dropped like any unparsable tag (it used to wrap around in the policy check),
  and versions that differ only in spelling (`1.9`, `1.9.0`, `01.9.0`) are equal
  for the newer-than test and for `skip`. Recorded names keep the tag spelling. (#47)
- Archives: an archive with a member that is not a file, directory or link (FIFO,
  device) is refused before extracting; tar runs with `--no-same-owner`
  so as root archive owners are not kept, and setuid/setgid bits are removed
  from the extracted tree; other modes are kept whatever the umask. (#48)
- Containers: an update refuses when a quadlet's `Image=` is not on the recorded
  version (a run killed after the flip), instead of overwriting the old
  version's backup with the new quadlet; the log says what was found and to
  run `relrotate adopt` or restore the quadlet by hand. Recipes with a constant tag (`:latest`), a digest-only
  `Image=` line or trailing blanks on it are not affected. (#49)
- `rollback` records `skip` before `installed` and `previous`, so a run killed
  in between cannot leave the timer reinstalling the version just rolled away from. (#50)
- When the state directory cannot be written after the flip (full or read-only
  filesystem), the update logs `event=state-write-failed` and sends an alert saying
  which version is live and to run `relrotate adopt` once fixed, instead of
  dying silently with exit 1. (#51)
- Binary layout: the backup of the running binary and the stored new version are
  written under a `.part` name and moved into place, so a kill mid-copy no longer
  leaves a truncated file that `rollback` would install. At the start of a real
  update (lock held) leftover `work.*` dirs in the state dir and, for the symlink
  layout, `*.relrotate-new` dirs in `RELEASES_DIR` are removed. (#52)
- Containers with a tag that never names the version (`:latest`): when a later pull
  fails, or the quadlet rewrite or `daemon-reload` fails after the pulls, the tags the
  pulls moved are pointed back at the digests recorded before the pull, so a
  restart or reboot does not run the image of an update that "changed nothing"
  (a retag that fails is logged as an error). (#53)
- With several units in `SERVICE`, a revert tries every unit even when one restart
  fails, so none is left stopped; the update itself still stops at the first
  failing restart, so later units never run the new version. (#54)
- The summary no longer stalls on a destination that keeps failing: every
  destination gets the events it has not had yet, once each; a failing one
  keeps what it missed (at most the newest 1000, with a warning when older
  ones are dropped) and gets it when it works again. A queue line that is JSON
  but no event is dropped like a torn one. (#55)
- A release whose asset or image is not there yet no longer alerts on every timer
  run: a failure before the install (and a run stopped before the switch) alerts
  once per version and reason, and again only when the reason changes or after a
  success (state file `failed-notified`). (#56)
- A hanging notification destination holds the app lock for at most 20 s per send
  (was 60 s: two dead destinations and two events kept an update busy for four
  minutes). The payload (chat id, message text) goes to curl on stdin with the
  URL, so it no longer shows in `ps`. (#57)
- `relrotate` finds its libraries in `PREFIX/lib/relrotate` when installed with a
  `PREFIX` other than `/usr/local`; `install.sh` says what is installed and what to
  run by hand when `systemctl daemon-reload` fails, instead of exiting silently. (#58)
- `doctor` fails (and names the file) for a config dir, `apps.d`, `relrotate.conf`,
  recipe or GPG keyring that is not owned by root or the invoking user, or is group- or world-writable, and for
  token and notify files that group or others can read. Updates still run. (#59)
- container layout: the quadlet edit follows a symlink (the link stays a link and the
  target is updated), rewrites only the last `Image=` of `[Container]` (the one systemd uses; a line continued with a trailing backslash is refused) (not comments or
  other sections), accepts `Image = x` with blanks around the `=` and no longer treats `&`
  or `\` in the image as sed syntax; one parser serves detect, the guard and the rewrite. (#60)
- Docs: README states the bash 5.1 floor and has a "Known limits" section (sandbox
  options not confirmed on a real host, lingering for `QUADLET_USER`, podman on Debian 12,
  `MIN_AGE_DAYS`, "already live" after a crash, constant tags, no download size cap). (#61)

## 0.2.1 (2026-11-14)

- symlink layout: refuse to restage a release that is already live. After
  a failed rollback the new release stays live while state still names the
  old version; the next run picked the live version again and `rm -rf`'d the
  directory being served. Now it changes nothing and mails the
  `relrotate adopt` command to run.

## 0.2.0 (2026-11-13)

First public release.

- Layouts: `symlink` (web apps in versioned release directories),
  `binary` (single executables, the pre-relrotate binary kept for
  rollback) and `container` (podman quadlet `Image=` tags).
- Container sets: `CONTAINERS=()` pulls every image first, flips all
  quadlets with one daemon-reload and rolls them back together.
- Release sources: GitHub and Gitea/Forgejo/Codeberg, with optional API
  tokens and a plain `relrotate/<version>` User-Agent.
- Verification: `api-digest`, `sha256-sidecar`, `checksums-file`, `gpg`,
  several at once, or an explicit `none`.
- Policy: `patch`, `minor`, `major`; for `0.x` versions `minor` means
  patches only. Out-of-policy releases get one mail, not an install.
- Every failure after the flip rolls back; a failing `on_rollback` hook,
  restart or health check during a rollback is reported, not hidden.
  `relrotate rollback` records what actually runs and skips the version
  it rolled away from until a newer release appears.
- Dry run (`update -n`) downloads and verifies only.
- Assets: tar (gz, xz, bz2, zst), zip, and single `.gz`/`.xz`/`.bz2` files.
- 20 example recipes, each checked against the project's real releases.
- systemd template service and timer, one per app.
