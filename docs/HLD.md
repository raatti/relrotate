# relrotate: high-level design

This document gives a new maintainer or an ops reviewer the whole picture in
about fifteen minutes, before they read code. It describes relrotate 0.4.8
(see [CHANGELOG.md](../CHANGELOG.md)).
What the tool does for its users is in [README.md](../README.md). This
document explains how the parts fit together and why they are built that way.
If this document and the code disagree, the code wins: please fix the document.

## 1. Purpose and scope

### The problem

Many self-hosted apps live outside the distro package manager: a Go binary in
`/usr/local/bin`, a PHP app under `/var/www`, a pinned container tag in a
podman quadlet. Nobody updates them on a schedule, so they fall behind their
upstream releases, security releases included. relrotate is "logrotate, but
for releases": on a systemd timer it picks the newest release each app's
policy allows, verifies it, installs it next to the old one, flips over,
health-checks it, rolls back (or shows a maintenance page) on failure, and
tells someone.

**For whom:** the admin of a few RHEL-family hosts with a handful of
self-hosted apps, and the person on call at 3 a.m. who has to read the tool
without learning a new language.

### Goals

- Stay on upstream releases within a policy (`patch`, `minor`, `major`) per app.
- Never install an unverified download unless the recipe says `VERIFY=none`.
- A failed update leaves a working app: the old version, or a maintenance page.
- The records on disk match what runs. If they cannot, updates stop and a
  person is told.
- One recipe file and one timer per app.
- Small and readable: Bash 5.1 (the RHEL 9 floor), `curl`, `jq`, coreutils.

### Non-goals

From the README's "Known limits" and what the code leaves out on purpose:

- **Verifying container images.** That is the job of the registry and of a
  podman signature policy. `PIN_DIGEST=yes` only pins what was pulled.
- **Telling a finished run from a killed one with a constant tag** such as
  `:latest`: the tag names the same version before and after.
- **Recovering alone after a crash right after a symlink switch.** The next
  run says "already live"; the admin checks it and runs `adopt`.
- **A download size cap**, and restarting the `MIN_AGE_DAYS` wait when a file
  is re-uploaded to an old release.
- **A strict systemd sandbox by default** (`examples/strict.conf` is untested).
- **Distributions outside the RHEL family** (Debian and Ubuntu are unverified)
  and release sources other than GitHub and Gitea/Forgejo/Codeberg.

## 2. System context

```mermaid
flowchart LR
    admin(["Admin"])
    timers["systemd timers<br/>relrotate@app.timer<br/>relrotate-digest.timer"]
    rr["relrotate<br/>runs as root"]
    conf[("/etc/relrotate<br/>relrotate.conf, apps.d")]
    state[("/var/lib/relrotate<br/>state per app, outbox")]
    gh["GitHub releases API"]
    gt["Gitea, Forgejo or Codeberg<br/>releases API"]
    reg["Container registry"]
    app[("App on disk<br/>release dirs, binary, quadlet")]
    sysd["systemd units of the app<br/>web server or podman"]
    mta["sendmail, any MTA"]
    chat["NOTIFY destinations<br/>discord, telegram, ntfy, webhook"]
    journal[("systemd journal<br/>logfmt lines")]

    admin -- "commands, recipes" --> rr
    admin -- "edits" --> conf
    timers -- "update app, digest" --> rr
    rr -- "reads" --> conf
    rr -- "reads and writes" --> state
    rr -- "release list, assets over https" --> gh
    rr -- "release list, assets over https" --> gt
    rr -- "podman pull" --> reg
    rr -- "stage, flip, revert" --> app
    rr -- "restart, is-active, daemon-reload" --> sysd
    sysd -- "serves" --> app
    rr -- "mail" --> mta
    rr -- "curl POST" --> chat
    rr -- "stderr" --> journal
    mta -- "mail" --> admin
    chat -- "messages" --> admin
```

Notes on the context:

- relrotate is a one-shot command, not a daemon. The timers carry the schedule.
- Sources are `github:owner/repo` and `gitea:https://host/owner/repo` (Gitea,
  Forgejo, Codeberg). `forgejo:` is a documented alias of `gitea:`
  (`fetch_releases` and `--source` take both). Releases are normalised to one JSON shape, so nothing downstream cares
  which forge it was.
- relrotate does not know the web server. It restarts the units in `SERVICE`;
  the web server serves whatever `TARGET` points at.
- For rootless containers (`QUADLET_USER`), podman and `systemctl --user` run
  as that user, never as root.

## 3. Building blocks

```mermaid
flowchart TB
    main["relrotate<br/>CLI, parsing, commands,<br/>doctor, status"]
    common["common.sh<br/>log, config, lock, hooks,<br/>restart, health, versions"]
    source["source.sh<br/>release APIs, policy pick"]
    verify["verify.sh<br/>download, VERIFY methods"]
    txn["transaction.sh<br/>update and rollback steps,<br/>TXN_PHASE, signals"]
    outcome["outcome.sh<br/>every recorded result and alert,<br/>alert_once, state-write policy"]
    marks["marks.sh<br/>failure marks, rollback target,<br/>maintenance questions"]
    state["state.sh<br/>raw atomic state files"]
    layout["layout.sh<br/>dispatcher, extract, prune"]
    lsym["layout-symlink.sh"]
    lbin["layout-binary.sh"]
    lcon["layout-container.sh"]
    recipe["recipe.sh<br/>load and validate a recipe,<br/>installed version, update blocker"]
    notify["notify.sh<br/>policy, mail, chat adapters"]
    spool["spool.sh<br/>outbox queue and batch"]
    adopt["adopt.sh<br/>take over an existing install"]
    backup["backup.sh<br/>backup helpers for hooks"]
    appt["timers.sh<br/>timer listing and spread"]

    main --> common
    main --> source
    main --> txn
    main --> adopt
    main --> layout
    main --> recipe
    main --> appt
    txn --> verify
    txn --> layout
    txn --> outcome
    txn --> marks
    outcome --> state
    outcome --> marks
    outcome --> notify
    marks --> state
    layout --> lsym
    layout --> lbin
    layout --> lcon
    lsym --> verify
    lbin --> verify
    recipe --> layout
    recipe --> marks
    notify --> spool
    source --> outcome
    adopt --> source
    adopt --> layout
    adopt --> recipe
    backup -.->|called from recipe hooks| common
```

The main script sources every module at start, in a fixed order, `recipe.sh`
after the layouts and before `outcome.sh`. They all share one shell, so "seam" here means a set of functions and the globals they
agree on, not a process boundary.

| Module | Responsibility | Main seam |
|---|---|---|
| `relrotate` | Parses arguments, dispatches commands, runs `status`, `doctor` and the `update-all` loop. | `cmd_<command>`; exit codes 0, 1 and 2. |
| `lib/common.sh` | Logging in logfmt, the global config, the app lock, hook running, service restart, the health check, version comparison and policy. | `log`, `die`, `run_hook`, `restart_service`, `run_healthcheck`, `allowed_by_policy`. |
| `lib/source.sh` | Asks the release API, normalises releases, picks the candidate, marks security releases, records a failed check. | `fetch_releases`, `pick_candidate`; releases as `[{tag, version, prerelease, assets}]`. |
| `lib/verify.sh` | Downloads the asset and runs every `VERIFY` method in turn. | `download_and_verify`; one `verify_<method>` per method; sets `FAIL_STEP`. |
| `lib/layout.sh` | Dispatches each layout operation to an adapter. Holds safe archive extraction and pruning. | `layout <op>`, which calls `layout_<LAYOUT>_<op>`; `layout_supports`. |
| `lib/layout-*.sh` | One adapter per layout: symlink, binary, container. | `validate`, `needs_download`, `sweep`, `detect`, `stage`, `flip`, `revert`, `prune`, `doctor`, optional `maintenance`. |
| `lib/recipe.sh` | Sets the recipe defaults, sources the recipe and validates it (exit 2). Says which version is installed and whether the app can update. | `load_recipe`, `valid_app_name`, `installed_version`, `recipe_probe`, `recipe_update_blocker`. |
| `lib/transaction.sh` | Runs the steps of `update` and `rollback` in order. Tracks the phase; `on_signal` handles TERM and INT. | `transaction_apply`, `transaction_rollback`, `revert_to`, `commit_result`, `on_signal`; sets `TXN_PHASE`, `REVERT_CASE`. |
| `lib/outcome.sh` | Every recorded result and alert is an outcome function here. Owns the policy for a failed state write and the "alert once" rule. | `outcome_*`, `alert_once`, `notify_once`, `state_write`, `state_remove`. |
| `lib/marks.sh` | The failure marks, which event clears which, the rollback target, and questions asked while the maintenance page is up. | `marks_clear EVENT`, `rollback_target`, `maint_*`. |
| `lib/state.sh` | Raw reads and atomic writes of one file per state marker. | `state_set`, `state_get`, `state_has`, `state_clear`, `state_blocked`. |
| `lib/notify.sh` | Applies `NOTIFY_POLICY`, sends mail and chat messages, sends the summary. | `notify`, `deliver`, `digest_flush`, `notify_digest_wanted`, `notify_digest_due`; adapters `notify_<kind>`; `notify_curl`. |
| `lib/spool.sh` | The queue and the batch of events waiting for the summary. | `spool_append`, `spool_claim`, `spool_pending`, `spool_ack`, `spool_finish`. |
| `lib/adopt.sh` | `adopt <app>` without a version: writes a recipe from what the host shows and records the installed version. | `adopt_takeover`; records through `outcome_adopted` and `outcome_adopt_history`. |
| `lib/backup.sh` | `backup_sqlite` and `backup_pg` for recipe hooks. | A helper that fails returns 1, which fails the hook. |
| `lib/timers.sh` | The app timers: the listing, the near pairs and the spread drop-ins. | `timer_rows`, `timer_near`, `timers_list`, `timers_spread`, `spread_active`. |

### Globals that cross module seams

Bash has no module scope, so these globals are part of the interfaces. Read
them as named arguments that live for one run.

| Global | Set by | Read by | Meaning |
|---|---|---|---|
| `STATE_DIR` | `load_recipe` (`lib/recipe.sh`) | state, layouts, outcome, backup | `/var/lib/relrotate/<app>`. |
| `POLICY_DEFAULT`, `POLICY_SOURCE` | `load_global_conf` (`lib/common.sh`) | `load_recipe` | The `POLICY` of `relrotate.conf` (else `minor`) and where it came from (`relrotate.conf` or `default`). `load_recipe` starts a recipe from it; a recipe that sets `POLICY` wins, then `--policy`. `RECIPE_POLICY_SOURCE` (`recipe`, `relrotate.conf`, `default`) is what `doctor` shows. |
| `STATE_ROOT` | `relrotate` | notify, spool | `/var/lib/relrotate`, where the outbox lives. |
| `OLD_VERSION` | `cmd_update`, `rollback_target` | transaction, layouts, outcome, hooks | The version to go back to. |
| `VERSION` | `cmd_update`, `rollback_target` | transaction, layouts, verify, outcome, hooks | The version being installed or left. |
| `TXN_PHASE` | transaction (`pre`, `switched`, `done`) | `on_signal`, `state_failed` in outcome | How far files have changed. Decides what an interrupt or a failed write does. |
| `STATE_ON_DISK` | a local of each outcome function (`pre_install_serving` sets the caller's) | `state_failed`, through the calling outcome | What is on disk now, for the alert about a lost write. There is no global. |
| `RECIPE_CUR`, `RECIPE_VERSION_STATE`, `RECIPE_BLOCKED` | `recipe_update_blocker` | `cmd_update`, `doctor_app` | The installed version, whether it is `ok`, `unknown`, `unreadable` or `invalid`, and the version of an incomplete rollback. |
| `FAIL_STEP` | verify (`download`, `verify-<method>`) | `notify_once` | Makes the `failed-notified` key finer, so a checksum mismatch is not hidden by an earlier download failure. |
| `REVERT_CASE`, `REVERT_PROBLEMS` | `revert_to` | `outcome_update_reverted`, `outcome_rollback` | `clean`, `problems`, `unhealthy`, `incomplete` or `unswitched`, plus what failed. |
| `HOOK_RC`, `HEALTHY` | `run_hook`, `run_healthcheck` | transaction | The result of a hook and of the health check. |
| `RELEASE_DIR`, `WORK`, `DOWNLOAD`, `TAG` | transaction, verify, stage | layouts, hooks | Paths and the tag for this run. |

## 4. The update transaction

One `relrotate update <app>`, as the timer runs it:

```mermaid
sequenceDiagram
    autonumber
    participant T as systemd timer
    participant M as relrotate main
    participant R as recipe.sh
    participant S as source.sh
    participant X as transaction.sh
    participant V as verify.sh
    participant L as layout adapter
    participant O as outcome.sh
    participant N as notify.sh

    T->>M: update app
    M->>R: load_recipe, validate (exit 2 on a bad recipe)
    M->>M: take app lock
    M->>R: recipe_update_blocker
    R-->>M: installed version, refuse if unknown or blocked by incomplete
    opt version marked unhealthy and no maintenance
        M->>O: recheck health, outcome_recheck
    end
    Note over M: stops here while check-backoff pauses release checks
    M->>S: fetch_releases, pick_candidate
    S-->>M: candidate or none
    alt no candidate or held
        M-->>T: exit 0, or 1 while still unhealthy
    end
    alt timer run, still unhealthy, candidate equals unhealthy-tried
        M-->>T: event=unhealthy-baseline-skip, exit 1, no mail
    end
    opt not rechecked above, not a dry run, no maintenance
        M->>M: one health check, no delay; a failure marks unhealthy and sets BASELINE_UNHEALTHY
    end
    M->>X: transaction_apply
    X->>L: sweep leftovers of a killed run
    Note over X: TXN_PHASE is pre
    X->>V: download_and_verify
    X->>L: stage
    X->>X: hooks post_extract and pre_update
    Note over X: TXN_PHASE is switched
    X->>L: flip
    X->>X: hook post_flip, restart, health check
    alt healthy
        X->>O: outcome_updated
        O->>O: write previous and installed, clear marks
        O->>O: commit_result updated, TXN_PHASE is done
        O->>L: prune beyond KEEP
        O->>N: notify updated
    else failure after the flip
        X->>L: revert to OLD_VERSION, or put the maintenance page up
        X->>O: outcome_update_reverted or outcome_maintenance (ROLLBACK=no: outcome_update_kept)
        O->>N: notify failure
    end
```

When the revert ends `unhealthy` and the live version was already failing
before the update (`BASELINE_UNHEALTHY`, set by `cmd_update` from the recheck
or the one-attempt baseline check), `outcome_update_reverted` records
`unhealthy-tried` and sends "X not verified: OLD already unhealthy" instead
of "FAILED X and ROLLBACK FAILED": the release is not known to be at fault,
and a timer run does not try the same candidate again (#266).

With `ROLLBACK=no` (`fail_after_flip` checks it first, so it wins over the
maintenance page), a failed `post_flip`, restart or health check is not
reverted: `outcome_update_kept` records `previous` = `OLD_VERSION`,
`installed` = `VERSION` and the `unhealthy` mark (after `marks_clear kept`),
writes `last-result` and sends one alert. The existing unhealthy recheck in
`cmd_update` then follows it: it checks `installed`, and `BASELINE_UNHEALTHY`
and `unhealthy-tried` stay out of it (`unhealthy-tried` is only written by a
revert; `kept` clears a stale one). A half-way flip (before `post_flip`) is
not kept: it reverts as always, and blocks updates when that fails. The
reason for a setting rather than a recipe override of `fail_after_flip`: a
recipe that replaces an internal function breaks when it changes (#274).

The rule behind the steps is written at the top of `lib/transaction.sh`:
**before the flip, a failure changes nothing and says so; after the flip,
every failure reverts.** A revert carries on past a failing `on_rollback`
hook, restart or health check, and reports all of them.

Why the order matters:

- **Download and verify come before anything on disk changes.** A bad
  checksum costs nothing but a mail.
- **Staging happens next to the live version**, never over it. A killed run
  leaves `*.relrotate-new` or `work.*` leftovers, which the next run sweeps
  while it holds the app lock.
- **Hooks that can veto run before the flip.** `post_extract` and `pre_update`
  (a database backup, a migration check) abort with nothing changed.
- **The state is written only after a successful update**, so a failed
  version is retried on the next run instead of being skipped for good.
- **Writing `last-result` is the commit point.** `commit_result` moves the
  phase to `done`, so a signal during the mail does not rewrite the record.
- **The transaction only runs steps.** What is recorded and who is told is
  decided in `lib/outcome.sh`, one function per kind of ending
  (`outcome_updated`, `outcome_nothing_changed`, `outcome_update_reverted`,
  `outcome_maintenance`, `outcome_interrupted_pre`, and so on), called from
  where the run ends. A new kind of ending is one more function there.

### Transaction phases

```mermaid
stateDiagram-v2
    [*] --> pre: set when transaction.sh loads
    pre --> switched: just before the flip
    switched --> pre: flip returned 1, nothing changed
    switched --> done: commit_result
    pre --> done: commit_result of a pre-flip failure
    done --> [*]

    note right of pre
        TERM or INT records interrupted, nothing changed.
        A failure records failed, nothing changed, alerts once.
        A failed state write is only logged.
    end note
    note right of switched
        TERM or INT writes the incomplete mark, updates blocked.
        A failure reverts to OLD_VERSION,
        or shows the maintenance page for a security release.
        A failed state write is logged and alerted.
    end note
    note right of done
        The outcome is recorded. A signal leaves it as it is.
        A failed state write is logged and alerted.
    end note
```

What each phase means when something goes wrong:

| Phase | Files | Interrupt (TERM, INT) | Failure | Failed state write |
|---|---|---|---|---|
| `pre` | Not changed yet. It is also the value outside a transaction, where no signal trap is set. | `on_signal` calls `outcome_interrupted_pre`: records "interrupted before install of V, nothing changed", alerts once, exits 143 or 130. | `fail_update` calls `outcome_nothing_changed`: records "failed V (reason), nothing changed", alerts once per version and reason, exits 1. | Logged only. |
| `switched` | May be between `OLD_VERSION` and `VERSION`. A manual rollback starts here. | `outcome_interrupted_switched` writes `incomplete`, records that updates are blocked, alerts, then `on_signal` exits 143 or 130. | `fail_after_flip`: revert (`outcome_update_reverted`), or the maintenance page (`outcome_maintenance`) when `maint_wants_page`. A revert that does not finish writes `incomplete` and blocks updates. | Logged and alerted with `STATE_ON_DISK`. |
| `done` | Match the record. | `on_signal` calls no outcome and exits. | Not reached. | Logged and alerted. |

`on_signal` decides nothing about what is recorded. It logs the signal, exits
at once on a dry run, calls one outcome function for the phase, and exits with
the signal's code. Commands that record what is already live without a
transaction (`outcome_adopted`, `outcome_adopt_history`, `outcome_recheck`) set
a local `TXN_PHASE=done`, so a lost write is alerted.

## 5. Layouts

A layout says what "install" and "flip" mean for one kind of app. The
transaction does not know the layouts. It calls `layout <op>`, and the
dispatcher in `lib/layout.sh` calls `layout_<LAYOUT>_<op>` in the adapter.

```mermaid
flowchart LR
    txn["transaction.sh<br/>and main"] -- "layout op args" --> disp["layout.sh<br/>dispatcher"]
    disp -- "layout_symlink_op" --> sym["layout-symlink.sh"]
    disp -- "layout_binary_op" --> bin["layout-binary.sh"]
    disp -- "layout_container_op" --> con["layout-container.sh"]
    disp -.->|layout_supports maintenance| sym
```

The operations and their return codes are the contract:

| Op | Contract |
|---|---|
| `validate` | Check the recipe for this layout; `die 2` on errors. |
| `needs_download` | True when a release asset must be downloaded first. |
| `sweep` | Remove what a killed run left. The app lock is held. |
| `detect` | Print the installed version if the layout can tell. |
| `stage` | Make `VERSION` ready to flip to; nothing live changes. 0 staged, 1 failed, 3 `VERSION` is already live while the state names `OLD_VERSION`. |
| `flip` | Make `VERSION` live. 0 done, 1 nothing changed, 2 changed and could not be undone. |
| `revert VER` | Make `VER` live again, with the same codes. |
| `prune` | Drop old versions beyond `KEEP`, never the live or previous one. |
| `maintenance` | Optional. Make a "down for maintenance" page live. |
| `doctor` | Check this layout's paths. |

Return code 2 of `flip` is why the phase moves to `switched` *before* the
flip: a half-way flip is handled like any other failure after the flip.

### The three adapters

| Layout | Stage | Flip | Revert | Old versions |
|---|---|---|---|---|
| `symlink` | Extract to `RELEASES_DIR/<version>.relrotate-new`, add `LINKS` and `COPY`, chown, rename into place, `restorecon`. | Make a new symlink beside `TARGET`, then `mv -T` it over `TARGET`. One rename, so a reader sees the old tree or the new one, never neither. | Same rename towards the old release directory. | `RELEASES_DIR/<version>/`. |
| `binary` | Extract, pick the one file or `ARCHIVE_MEMBER`, store it as `STATE_DIR/bin/<version>/<name>`. On the first run, also keep the binary installed now. | Copy the stored binary to `TARGET.relrotate-new`, then `mv` it over `TARGET`. | Same, from the store. | `STATE_DIR/bin/`. |
| `container` | Check every quadlet is on the recorded version, record each running image's digest, pull every image (as `QUADLET_USER` when set), back up each quadlet. | Rewrite `Image=` in every quadlet of the set, then one `daemon-reload`. On any error, undo the set. | Put the quadlet backups back, point the tag at the recorded digest, `daemon-reload`. | The quadlet backups in `STATE_DIR`. |

Why these choices:

- **Flip by rename** (symlink, binary): a rename on one filesystem is atomic,
  so the new link or file is made next to `TARGET` first.
- **The binary layout keeps the binary that was there before the first run**,
  so even the first update can be rolled back.
- **The container layout pulls every image before any quadlet changes**, so a
  missing image aborts with nothing changed. A set of containers that must
  share one version (Immich) flips and rolls back together.
- **Only the symlink adapter has `maintenance`** (`TARGET` points at
  `RELEASES_DIR/.maintenance/index.html`). `load_recipe` refuses
  `ON_SECURITY_FAILURE=maintenance` for any other layout (`layout_supports`).
- **A new layout is one more adapter file**; the test "layout seam: a fourth
  adapter drives the transaction" checks the seam.

Archive extraction (`extract_to`) is shared. It refuses absolute and `..`
paths, special files and symlinks that leave the tree, and strips setuid and
setgid bits.

## 6. State and data

### Per-app state directory

Each app has `/var/lib/relrotate/<app>/`, mode 0750. There is one small file
per marker. "Set" means the file is a regular file and not empty; a directory
in its place counts as not set.

| File | Meaning |
|---|---|
| `installed` | The version relrotate believes is live. |
| `previous` | The version before it; where a manual rollback goes. |
| `last-check` | Time of the last good release check. |
| `last-result` | One line on how the last run ended. Writing it is the commit point. |
| `waiting` | A release held back by `MIN_AGE_DAYS`, and when it is ripe. |
| `notified` | The newest out-of-policy release already mailed. |
| `check-failed` | A release-check failure episode already mailed. |
| `check-backoff` | "UNTIL_EPOCH FAILURES": a timer run of `update` skips the release check until then (not by hand, not under the maintenance page) (4 h doubling to 24 h, or a rate limit's reset). A good check removes it. |
| `held` | Updates skipped, with the reason (`relrotate hold`). |
| `incomplete` | The version a partial revert was going to. Blocks updates. |
| `maintenance` | The failed security release the maintenance page is up for. |
| `unhealthy` | A live version whose health check failed. Rechecked every run. |
| `unhealthy-tried` | The candidate that failed while `unhealthy` was already set (or found by the baseline check). A timer run does not try it again while `unhealthy` is set. Cleared with `unhealthy`. |
| `failed-notified` | "VERSION REASON [STEP]" of the last pre-install alert: one alert per version and reason. |
| `skip` | A version a manual rollback left. Updates do not install it. |

Other things in the directory: `lock` (the app lock, `flock` on fd 9),
`work.*` (the work directory of a run), `bin/` (binary layout store), quadlet
backups and image digests (container layout), and `backups/` (the default
`BACKUP_DIR`).

Which event clears which mark is one table, `marks_clear` in `lib/marks.sh`:

| Event | Clears |
|---|---|
| `updated` | `unhealthy`, `unhealthy-tried`, `failed-notified`, `maintenance` |
| `rolled-back` | `incomplete`, `failed-notified`, `maintenance` |
| `reverted` | `failed-notified`, `maintenance` |
| `kept` | `unhealthy-tried`, `failed-notified`, `maintenance` (`ROLLBACK=no`; `unhealthy` is then written for the kept version) |
| `adopted` | `incomplete`, `unhealthy`, `unhealthy-tried`, `failed-notified`, `maintenance` |
| `history` | `failed-notified` |
| `unskip` | `skip` |

### One write seam

```mermaid
flowchart LR
    callers["the outcome functions,<br/>marks_clear, main"] --> sw["state_write and state_remove<br/>outcome.sh"]
    sw --> raw["state_set and state_clear<br/>state.sh"]
    sw -- "on failure" --> pol["state_failed<br/>policy by TXN_PHASE"]
    pol -- "pre" --> logonly["log only"]
    pol -- "switched or done" --> alert["log and alert<br/>with STATE_ON_DISK of the outcome"]
    cr["commit_result"] --> raw
    ao["alert_once"] --> raw
```

- `state_set` writes `NAME.tmp` and renames it over `NAME` with `mv -T`. A
  crash never leaves an empty `installed`, and a directory at `NAME` fails the
  write instead of swallowing the file.
- Every other write goes through `state_write` and `state_remove`, which apply
  one policy by phase. The policy is decided by how far files have changed,
  not at each call site.
- Two writes call `state_set` directly, on purpose. `commit_result` moves the
  phase to `done` first, so a lost outcome is alerted in every phase.
  `alert_once` says a lost dedupe marker in the alert it is about to send,
  instead of sending a second alert.
- What is on disk, for the alert about a lost write, is `STATE_ON_DISK`. It is
  a local of each outcome function, set where the files change and before the
  writes it describes. `state_failed` reads it from the calling outcome by
  Bash's dynamic scope, and says `unknown` when no outcome set it. There is no
  global and no `state_on_disk` function.

### The notification outbox

The outbox lives in `STATE_ROOT`, shared by all apps:

- **`.outbox`**, the queue: one JSON line per event
  (`{t, app, level, subject, body}`), appended under its own lock. A
  half-written last line is ended first, so the next event does not join it.
- **`.outbox.batch`**, the batch being sent, with its progress in the same
  file: one `COUNT DEST` line per destination, a `--` line, then the event
  lines. The batch is only ever replaced whole (one temp file, one rename),
  so its counts always belong to its lines. It replaced the two files
  `.outbox.sending` and `.outbox.sending.sent` in 0.4.4; the first summary
  run after the upgrade carries an old batch over.

A summary run claims the queue under the digest lock, moving it into the
batch. For each destination it sends the lines that destination has not had,
records the new count, and drops the batch only when every destination has
all of it. Unreadable lines are left out and counted in a warning. At most
the newest 1000 events are kept (`DIGEST_KEEP`).

### Logs

Every event is one logfmt line on stderr, which systemd puts in the journal:

```
relrotate level=info app=forgejo event=updated from=17.0.0 to=17.0.1
```

`journalctl -u 'relrotate@*' -o cat` reads them, and a Loki query with
`| logfmt | level="err"` makes an alert rule. Debug lines appear only with
`-v`.

## 7. Notifications

```mermaid
flowchart TB
    ev["notify SUBJECT BODY level"] --> q{"notify_queues<br/>by NOTIFY_POLICY"}
    q -- "send now" --> del["deliver"]
    q -- "queue" --> sa["spool_append to .outbox"]
    sa -- "queue failed" --> del
    del --> mail["send_mail via sendmail<br/>if MAIL_TO set"]
    del --> chat["send_chat per NOTIFY entry<br/>notify_kind adapter, notify_curl"]
    timer["relrotate-digest.timer<br/>relrotate digest"] --> flush["digest_flush"]
    ua["end of update-all"] --> due{"notify_digest_due"}
    due -- "yes" --> flush
    flush --> claim["spool_claim<br/>.outbox into .outbox.batch"]
    claim --> per["per destination<br/>spool_pending, deliver_to, spool_ack"]
    per --> fin["spool_finish"]
```

### Two paths

- **Immediate.** `notify` sends at once to mail and every `NOTIFY`
  destination. A failed destination is a journal warning and never changes
  the result of an update.
- **Summary.** `relrotate digest` (the digest timer) and the end of
  `update-all` (when `notify_digest_due` says so) send one message per destination: events needing attention
  first, in full, then one line per other event. A summary that misses a
  destination is kept for the next one, and makes `digest` and `update-all`
  exit 1.

### NOTIFY_POLICY

`NOTIFY_POLICY` is decided only in `lib/notify.sh`, by three small functions:
`notify_queues` (does this event wait for the summary), `notify_digest_wanted`
(does the policy keep a summary) and `notify_digest_due` (should `update-all`
send one now: the policy keeps a summary, or `spool_waiting` finds queued
events). `update-all` and `doctor` ask them instead of reading the policy.

| Policy | Alerts | Info events (updated, recovered, new major) |
|---|---|---|
| `each` (default) | at once | at once |
| `failures` | at once | summary |
| `digest` | summary | summary |

Events queued under an earlier policy are still sent by `update-all` after
the policy goes back to `each` (`notify_digest_due` is true while
`spool_waiting`), and `doctor` mentions them (#227). An event
that cannot be queued (full or read-only filesystem) is sent at once.

### MAIL_TO default

An empty or unset `MAIL_TO` means mail to the local `root` account;
`MAIL_TO=none` turns mail off. `load_global_conf` resolves this once, so every
reader sees the effective value. Why: a fresh install that mails nobody hides
its failures, and where root's mail goes is already the MTA's job
(`/etc/aliases`). The cost is that a host without an MTA fails `doctor` until
the admin sets `MAIL_TO=none`. `relrotate setup` still asks, because the root
default is not a choice anyone made.

### Destinations

`NOTIFY=(kind:/absolute/file ...)` with kinds `discord`, `telegram`, `ntfy`
and `webhook`. Each kind is an adapter `notify_<kind>` that sets the URL,
payload, content type and headers; `notify_curl` is the one curl call, and the
URL and payload reach curl on stdin. A new kind is one more adapter. Text is
cut per kind: 1900 characters for discord and telegram, 3500 for ntfy, 60000
for a webhook.

### Alert dedupe

A failure that repeats on every timer run must not mail every four hours.
One helper, `alert_once MARKER MODE KEY SUBJECT BODY [level]` in
`lib/outcome.sh`, is the rule for every marker that stops a repeat mail:

- **Mode `key`** mails when the marker differs from `KEY`, so a new key is a
  new episode. **Mode `episode`** mails when the marker is absent, and
  rewrites it with `KEY` on every call, so `status` shows the latest one.
- **The marker is written first**, then the alert goes out. A lost write is
  logged, and the alert carries a Correction sentence saying it will repeat
  on every run until the marker can be written. It is never a second alert.

Three markers use it:

| Marker | Mode | Caller | Meaning |
|---|---|---|---|
| `failed-notified` | `key` | `notify_once` | A failure before the install alerts once per version, reason and step. Shared with the MAINTENANCE alert. A success clears it. |
| `check-failed` | `episode` | `outcome_check_failed` (from `fetch_fail`) | A failed release check alerts once until a check succeeds. |
| `notified` | `key` | `outcome_major_available` | An out-of-policy release is mailed once per version. |

A new marker copies one of the two modes. The marker file names are state
interface, so they did not change when the rule was unified (#239).

## 8. Security

### What runs as root

relrotate runs as root from `relrotate@.service`. It installs software into
the places recipes name, so it needs to. The unit uses light hardening only
(`PrivateTmp`, `ProtectKernelTunables`, `ProtectKernelModules`,
`ProtectControlGroups`, `LockPersonality`, `RestrictRealtime`).
`NoNewPrivileges` is deliberately not set, because Postfix's setgid `postdrop`
then hangs the mail. `examples/strict.conf` is an untested stricter drop-in.

Root steps back where it can:

- With `QUADLET_USER`, every read and write of a rootless quadlet, the pull
  and `systemctl --user` are done by that account. Root only works on copies
  in its own state directory, because the owner could plant a symlink (0.4.0).
- Hooks run with the run lock closed (fd 9), so a daemon they start does not
  keep relrotate locked.

### Recipes and hooks are trusted code

Recipes are shell, sourced as root by `load_recipe`, which then validates the
values it needs (exit 2 for a bad one) and dies with exit 2 if the recipe's
last command fails, so a recipe that stops half way is never called loaded.
An app name comes from `valid_app_name`: letters, digits and `_` first, then
also `.` and `-`, and never a leading dot, so the state directory cannot be
`/var/lib/relrotate` itself or its parent.
Whoever can write
`/etc/relrotate/apps.d/` can run code as root, by design (SECURITY.md).
`doctor` checks that the config directory, `apps.d`, `relrotate.conf`, and the
keyring are owned by root (or the invoking user) and not writable by group or
others. Hooks run in a subshell with `set -e`, so the first failing step fails
the hook, and they cannot set variables for relrotate. `adopt` writes only
values made of `A-Z a-z 0-9 . _ / : @ + -` into a recipe.

`RELROTATE_*` environment variables name programs relrotate runs as root.
Sudo rules for relrotate must not keep the caller's environment.

### Verification of downloads

`VERIFY` is a space-separated list; every method must pass.

| Method | Checks |
|---|---|
| `api-digest` | The sha256 digest the release API gives for the asset. |
| `sha256-sidecar` | A separate `<asset>.sha256` file (`CHECKSUM_ASSET`). |
| `checksums-file` | One `SHA256SUMS` file for all assets, named by `CHECKSUM_ASSET`, which has no default. With `CHECKSUM_SIG_ASSET`, that file's detached signature is checked with `gpgv` first. |
| `gpg` | A detached signature of the asset, checked with `gpgv` against `GPG_KEYRING`. |
| `none` | Explicit opt-out, logged as a warning on every run. |

A recipe that cannot verify is refused when it loads, not at the first
download. `load_recipe` runs `layout validate`, and the symlink and binary
adapters call `verify_validate`, which exits 2 for an empty `VERIFY`, an
unknown method, `checksums-file` without `CHECKSUM_ASSET`, and a signature
check (`gpg`, or `checksums-file` with `CHECKSUM_SIG_ASSET`) without an
absolute `GPG_KEYRING` (#244, #252). Whether the keyring file is readable is
machine state, so the run and `doctor` check that. `doctor` reports a
recipe error as "recipe does not load" (`recipe_probe`). Any key in the
keyring is accepted, so the README asks for one keyring per app (the examples
use `/etc/relrotate/keys/<app>.gpg`). Asset names from release data must not
contain `/`, so they stay inside the work directory.

### Network and secrets

- curl may speak only https, also on redirects (http only when the recipe's
  own `SOURCE` is http). Every URL from release data follows `--`.
- API tokens and `NOTIFY` secrets (webhook URLs, bot tokens) reach curl on
  stdin, never on its command line where `ps` shows them, and are never
  logged. A token is never sent over http; a token file that is set but
  unreadable is an error. `GITEA_TOKEN_HOSTS` limits the Gitea token to named
  hosts.
- `doctor` fails a token or notify file that group or others can read.
  `setup` writes it with umask 077 and mode 0600.
- Discord mentions are disabled, since message text partly comes from
  upstream release data (tags).

### The self-update trust chain

```mermaid
flowchart LR
    key["Release signing key<br/>fingerprint in README"] --> kr["relrotate-keyring.gpg<br/>installed with relrotate"]
    key --> rpmkey["RPM-GPG-KEY-relrotate<br/>for rpm --import"]
    rel["GitHub release<br/>SHA256SUMS, SHA256SUMS.asc"] --> chk["checksums-file<br/>gpgv against the keyring"]
    kr --> chk
    chk --> hash["sha256 of tarball or RPM<br/>must be listed"]
    hash --> inst["install.sh or dnf install"]
```

- The self-update is one more app (`apps.d/relrotate.conf`), off by default.
  `relrotate setup` asks.
- A release installs only when `SHA256SUMS` carries a good signature from the
  shipped keyring and lists the file's hash.
- `tests/check.sh` checks that the keyring is the armored key and that the
  README names its fingerprint.
- The release RPM is itself signed from 0.4.2; the admin checks a first,
  manual download with `rpm -K`.
- The signing key lives as a secret in the GitHub release workflow, which
  only opens a draft release. Publishing is manual.

## 9. Deployment and operations

### Packaging

| | `install.sh` | RPM (`relrotate.spec`) |
|---|---|---|
| Program | `PREFIX/sbin/relrotate`, default `/usr/local` | `/usr/sbin/relrotate` |
| Modules | `PREFIX/lib/relrotate/` | `/usr/lib/relrotate/` |
| Examples, keyring | `PREFIX/share/relrotate/` | `/usr/share/relrotate/` |
| Units | `/etc/systemd/system` | `%{_unitdir}` |
| Config, state | `/etc/relrotate` (0750), `/var/lib/relrotate` (0750) | the same |
| Release tree | `PREFIX/lib/relrotate-releases/<version>`, with `PREFIX/lib/relrotate-current` | none |
| Self-update recipe | `relrotate.conf`, symlink layout, runs the new `install.sh` | `relrotate-rpm.conf`, binary layout, `dnf install` in `pre_update` |

`install.sh` never overwrites existing config or recipes, relabels with
`restorecon` under SELinux, and runs `relrotate setup` on a terminal. The RPM
needs `bash >= 5.1`. Use one install kind or the other: an `install.sh` copy
wins over the RPM.

### systemd units

| Unit | What it does |
|---|---|
| `relrotate@.service` | `relrotate update %i`, one-shot, `Nice=10`, idle I/O, 30 min timeout. |
| `relrotate@.timer` | Every 4 hours on the clock, plus a fixed per-app delay of up to 3 h (`FixedRandomDelay=true`), `Persistent=true`. Per app: `relrotate enable <app>`. |
| `relrotate-digest.service` | `relrotate digest`, 10 min timeout. |
| `relrotate-digest.timer` | Daily at 08:00, `Persistent=true`. Enable it when the policy is not `each`. |

One timer per app spreads API calls and lets each app have its own schedule
through `systemctl edit`. `relrotate timers spread` replaces the hashed delay
with one drop-in per app (`50-spread.conf`, an exact minute, evenly spaced,
offset per host by `/etc/machine-id`); `enable` and `disable` then redo it, and
a user's `override.conf` sorts after it and wins (#260).

### Commands an admin uses

| Command | Use |
|---|---|
| `status [app]`, `status --json` | One line per app with flags: `INCOMPLETE`, `UNHEALTHY`, `UNHEALTHY-TRIED`, `MAINTENANCE`, `HELD`, `CHECK-FAILED`, `SKIP`, `WAITING`, and "release checks paused until". |
| `doctor [app]` | Checks recipes, the newest release's assets, paths, keyrings, notifications, file owners and modes. Changes nothing. Exit 1 on any FAIL. |
| `check <app>`, `update -n <app>` | See what would happen; the dry run downloads and verifies only. |
| `update <app> --policy LEVEL`, `check <app> --policy LEVEL` | Use `patch`, `minor` or `major` instead of the recipe's `POLICY` for this one run; nothing is written. Logs `event=policy-override`. Any other command, `update-all` included, exits 2. |
| `hold <app> [reason]`, `unhold <app>` | Freeze an app on its version. Rollback and adopt still work. |
| `rollback [--no-skip] <app>` | Back to `previous`, skipping the version left; retries an incomplete rollback; leaves the maintenance page. |
| `unskip <app>` | Allow a skipped version again. |
| `adopt <app> <ver>` | Record the installed version after a fix by hand; clears the blocks. |
| `adopt [--source kind:spec] <app>` | Take over an existing install; writes a recipe, never touches the app, lists old updaters. |
| `enable`, `disable`, `setup`, `list`, `update-all`, `digest` | Timers, first-time questions, the app list, a run over all apps, the summary. |
| `timers [spread]` | When each enabled app's timer runs; `spread` (root) gives each its own evenly spaced minute. |

### Exit code contract

| Code | Meaning |
|---|---|
| 0 | Success. `help` also exits 0. |
| 1 | Runtime failure: a failed check, update, rollback, lock, summary, or a `doctor` FAIL. |
| 2 | Usage or recipe error: unknown option or command, bad arguments, a recipe that does not load or validate, an unknown installed version for `update`, an `adopt` that cannot proceed. |
| 143, 130 | Stopped by TERM or INT during `update` or `rollback`. |

### RELROTATE_* overrides

For tests and non-standard installs: `RELROTATE_LIB_DIR`,
`RELROTATE_CONF_DIR`, `RELROTATE_EXAMPLES_DIR`, `RELROTATE_STATE_DIR`,
`RELROTATE_SYSTEMCTL`, `RELROTATE_PODMAN`, `RELROTATE_SENDMAIL`,
`RELROTATE_CURL`, `RELROTATE_QUADLET_DIRS` and `RELROTATE_UPDATER_DIRS`
(where `adopt` looks), `RELROTATE_UNIT_DIR` and `RELROTATE_MACHINE_ID` (the
app timers), and `RELROTATE_DEBUG`. They are how the tests swap in
stubs. Because they name programs run as root, sudo must not pass them through
(section 8).

## 10. Quality

### Test strategy

`tests/run.sh` runs the whole suite with no root and no network. The suite is
one shared harness, `tests/harness.sh`, and one file per area in
`tests/areas/`. `run.sh` starts each area in its own process, adds up their
passes and failures, and counts an area that dies before its summary as a
failure. `tests/run.sh NAME...` runs only the named areas (`tests/run.sh state
doctor`), and `bash tests/areas/NAME.sh` runs one alone (#236).

- **Scrubbed sandbox.** The harness re-executes each area under `env -i` with
  a fake `HOME`, `TZ=UTC`, and a `PATH` of stubs plus links to an allowlist of
  host tools. A random token known only to the outer run marks the inner run,
  so a leftover variable cannot skip the scrub.
- **Preflight.** It refuses to start when `sudo`, `dnf`, `npm`, `wget`, `ssh`,
  `systemctl`, `podman`, `runuser`, `curl` and a few more resolve outside the
  stubs.
- **Stubs** for `systemctl`, `podman`, `runuser` and `curl` log what they were
  asked; flag files (`fail-restart`, `fail-pull`, `fail-notify`, ...) make
  them fail on demand. The curl stub answers release API requests from a JSON
  file, passes only `file://` URLs to the real curl, and redacts
  `Authorization` in its log.
- **End-to-end areas** (`update`, `rollback`, `security`, `container`,
  `verify`, `doctor`, `summary`, ...) run the real `relrotate` against fake
  releases (tarballs and binaries served as `file://` URLs).
- **Unit areas** source single `lib/` files in fresh directories. `units`
  holds the layout seam with a fourth fake adapter, the revert outcome table,
  the state-write policy by phase, the marks table, the notify adapters and
  the spool; `state` and `recipe` cover `lib/state.sh` and `lib/recipe.sh`.

### Lint and checks

`tests/check.sh` is the one check, so a local run matches CI: `bash -n` and
`shellcheck -x` on the scripts, shellcheck on the shell-sourced configs and
recipes, the signing-key check, then `tests/run.sh`. `tests/check.sh lint`
runs only the fast part. CI checks that the spec version equals
`RELROTATE_VERSION`.

### CI

- **GitHub** (`.github/workflows/checks.yml`): the full `tests/check.sh` on
  every pull request and push to `main`. `release.yml` builds the tarball and
  the signed RPM on a `v*` tag and opens a draft release.
- **Forgejo** (`.forgejo/workflows/checks.yml`): the tests take minutes on
  the runner, so only `tests/check.sh lint` runs on pull requests and pushes,
  and the whole of it on a release tag or on request.

## 11. Key design decisions

1. **Bash with a RHEL 9 floor (bash 5.1), `curl` and `jq`.**
   Why: the person reading it at 3 a.m. needs no new language, and RHEL 9
   ships these. Rejected: a compiled tool or Python, which adds a runtime and
   a build. The cost is defensive code around `set -e` (see `run_hook`).

2. **One recipe per app, as sourced shell, and one timer per app.**
   Why: hooks are plain shell functions, and each app gets its own schedule
   and journal unit. Rejected: a declarative config format, which would need
   its own hook language. The cost is that recipes are root code.

3. **Flip by rename.** Symlink and binary flips build the new link or file
   next to `TARGET` and `mv` it over. Why: a rename is atomic, so there is no
   moment with nothing at `TARGET`. Rejected: copying over the live tree,
   which leaves a mixed tree when interrupted.

4. **Before the flip nothing changes; after it, every failure reverts.**
   Why: the admin only has to think about two kinds of failure. Rejected:
   per-step recovery rules, which grow with every step. One recipe-level
   exception, `ROLLBACK=no`, for apps whose data cannot go back (#274): the
   failed version stays, marked unhealthy.

5. **A maintenance page instead of a rollback for a failed security release**
   (opt-in, symlink layout). Why: rolling back puts the vulnerable version in
   front of users, and the next run tries the same release again. Rejected:
   always rolling back, which is still the default for apps that are not
   client-facing.

6. **One state-write policy, chosen by transaction phase.** Why: whether a
   lost write matters depends on whether files have changed, not on which
   function wrote. Before, many call sites each got this wrong in a new way
   (#172 to #181). Rejected: per-call-site handling.

7. **Writing `last-result` is the commit point.** Why: a signal after the
   outcome is recorded (during the mail, say) must not rewrite it. Rejected:
   recording at the end of the run, which loses outcomes to late signals.

8. **Block updates on an incomplete revert, rather than guess.** Why: the
   timer would otherwise back up half-reverted quadlets over the good
   backups. Rejected: retrying the update automatically.

9. **State is written only after a successful update.** Why: a failed
   version is retried next run instead of being skipped forever. Rejected:
   recording attempts as installed.

10. **The summary is a spool with an atomic batch file.** Why: under
    `failures` or `digest` the events must survive a failed send, and each
    destination's progress must match the batch lines (#205, #208). Rejected:
    two files for batch and progress, which could disagree after a crash.

11. **An empty `MAIL_TO` means root.** Why: a silent default hides failures,
    and the MTA already knows where root's mail goes (#213). Rejected: no mail
    by default, which was the behaviour before 0.4.4.

12. **Layouts and notify kinds are adapters behind one dispatcher.** Why: a
    new layout or kind is one file or one function, and the transaction does
    not change. Rejected: `case "$LAYOUT"` branches throughout the code.

## 12. Risks and open questions

### Risks

- **Recipes are root code.** A writable `apps.d` is root on the host. `doctor`
  checks modes, but nothing enforces them at run time.
- **Container images are not verified by relrotate.** Without a podman
  signature policy, a compromised registry tag is installed.
- **Untested hardening.** `ProtectControlGroups=yes` may stop `podman exec`
  for `backup_pg`, and `examples/strict.conf` lacks `/run/libpod` and
  `BACKUP_DIR`. Neither is confirmed on a real host.
- **Rootless containers need lingering** (`loginctl enable-linger`), or the
  user's systemd is not there when the timer runs.
- **No download size cap**, so a huge asset can fill the state directory.
- **Shared globals.** Modules share one shell. A wrong global is easy to set
  and hard to see; the tables in section 3 are the defence.
- **Forgejo CI runs the tests only on release tags**, so a pull request can
  pass Forgejo CI with failing tests. GitHub CI runs them all.

### Planned changes

No open issue changes the structure described here. The refactors planned
when this document was first written are done and are part of the design
above: the test split (#236, section 10), `lib/recipe.sh` (#237, section 3),
the outcome functions and the local `STATE_ON_DISK` (#238, sections 4 and 6),
`alert_once` (#239, section 7) and `notify_digest_due` (#240, section 7). None
changes exit codes, logfmt lines, alert text or recipe variables without
raising it first.

### Open questions

Places where neither the code nor the README settles a point.

1. **Symlink layout crash after the switch.** The admin has to run `adopt` by
   hand (Known limits). Could the symlink adapter tell a finished run from a
   killed one, as the container layout's version guard does?
2. **`ProtectControlGroups` and `examples/strict.conf`** need a real-host
   test before they can be recommended.
3. **Debian and Ubuntu support** is stated as unverified. Is it a goal?
