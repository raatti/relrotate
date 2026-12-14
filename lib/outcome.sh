# shellcheck shell=bash
# shellcheck disable=SC2153  # recipe variables are set in load_recipe()
# relrotate: what a finished transaction records, and who is told.
#
#   outcome_nothing_changed REASON   a failure before the flip
#   pre_install_serving REASON       what serves then (OLD_VERSION or the maintenance page)
#   outcome_already_live             stage found VERSION live, state behind
#   outcome_update_reverted REASON   after revert_to, for a failed update
#   outcome_update_kept REASON       ROLLBACK=no: a failed update stays live, marked unhealthy
#   outcome_rollback                 after revert_to, for relrotate rollback
#   outcome_recheck                  the unhealthy-version recheck in update
#   outcome_updated                  success: the update is live and healthy
#   outcome_interrupted_switched     TERM/INT after files started to change
#   outcome_interrupted_pre          TERM/INT before anything changed
#   outcome_check_failed REASON [RESET]  the release check failed (fetch_fail)
#   outcome_major_available CUR NEW  a release outside POLICY exists (mail once)
#   alert_once MARKER MODE KEY SUBJECT BODY [level]   the one "mail once" rule, below
#   outcome_up_to_date               nothing to install: record "ok"
#   outcome_adopted VER              adopt: the admin vouches for VER
#   outcome_adopt_history VER        adopt: the host agrees, a failed result is history
#   outcome_lock_failed              the lock file cannot be opened
#   set_health VER                   mark VER unhealthy, or clear the mark
#
# A transaction only runs its steps; the markers (state.sh, marks.sh), the last-result
# text (commit_result) and the alert (notify) are decided here, from what
# revert_to hands over: REVERT_CASE and REVERT_PROBLEMS (lib/transaction.sh).
# Every record or alert about a run is a function here, called from where the
# run ends: on_signal only switches on the phase and exits.
# Needs commit_result, notify and log; the caller sets VERSION, OLD_VERSION, APP.
# A new kind of outcome (say "already live") is one more function here.
#
# Every state write goes through one seam (state.sh stays the raw writes):
#
#   state_write NAME VALUE   state_set under the policy below
#   state_remove NAME...     state_clear under the same policy
#
# What is on disk, for the alert of a failed write, is STATE_ON_DISK: a local of
# the outcome function, set wherever the files change and before the writes it
# describes. state_failed reads it from the calling outcome; there is no global.
#
# Two writes call state_set directly, on purpose: commit_result (last-result,
# lib/transaction.sh), which moves TXN_PHASE to "done" before the policy runs,
# and alert_once (the dedupe marker), which says a lost write in the alert it was
# about to send instead of sending a second one.
#
# "Alert once" is alert_once, for every marker that stops a repeat mail. The
# marker is written first, then the alert goes out; a lost write is logged and
# the alert says it will repeat. The marker file names are state interface:
#   failed-notified  key "VERSION REASON [STEP]"    notify_once; shared with MAINTENANCE (#226)
#   check-failed     episode: any value will do     outcome_check_failed; a good check removes it
#   notified         key: the newest version        outcome_major_available
# A new marker copies one of these two modes: "key" mails when the marker differs
# from KEY, "episode" mails when the marker is absent and refreshes it to KEY.
#
# The policy for a failed write comes from TXN_PHASE (lib/transaction.sh), not
# from the call site. "pre" or unset, nothing changed yet: log it. "switched" or
# "done", files changed: log and alert with STATE_ON_DISK. Both return 1; the
# caller decides whether to go on. A command that records what is already live
# without a transaction (adopt, the recheck) sets a local TXN_PHASE=done.

# set_health VER: after a revert, record whether VER (now live) failed its
# health check. Only the health check decides; a failed hook does not.
# Returns 1 when the mark could not be written or removed (alerted).
set_health() {
    if [[ "$REVERT_CASE" == unhealthy ]]; then
        state_write unhealthy "$1"
    else
        state_remove unhealthy unhealthy-tried
    fi
}


state_write() { state_set "$1" "$2" || state_failed write "$1" "$2"; }

# One name at a time: with errexit off, state_clear returns only the last
# removal's status.
state_remove() {
    local name
    for name in "$@"; do
        state_clear "$name" || state_failed remove "$name" || return 1
    done
}

# state_failed write|remove NAME [VALUE]: the policy. Returns 1. After files
# changed, a run would otherwise die under errexit with no log line and no mail
# while the state disagrees with the files.
state_failed() {
    local verb="$1" name="$2" lost="" recorded on_disk
    if [[ "${TXN_PHASE:-pre}" == pre ]]; then
        log err event=state-write-failed marker="$name"
        return 1
    fi
    # The outcome's own alert is not sent after this: carry its text here.
    [[ "$verb $name" != "write last-result" ]] || lost=" Not recorded: $3."
    # The run is over: a signal during this alert must not record or alert again.
    TXN_PHASE="done"
    on_disk="${STATE_ON_DISK:-unknown}"
    recorded="$(state_get installed)"
    log err event=state-write-failed marker="$name" live="$on_disk" recorded="${recorded:-none}"
    notify "state write FAILED for $APP, $on_disk is on disk" \
        "relrotate could not $verb $name in $STATE_DIR (full or read-only filesystem?). On disk: $on_disk. The state says ${recorded:-nothing}.$lost Fix the filesystem, check what runs, then run: relrotate adopt $APP <version> (the version that is live)."
    return 1
}

# alert_once MARKER MODE KEY SUBJECT BODY [LEVEL]: mail once. MODE "key": only when
# MARKER differs from KEY (a changed key is a new episode). MODE "episode": only
# when MARKER is absent; it is rewritten with KEY on every call (status shows the
# latest KEY). The marker is written before the alert, so that a failed write is
# said in the alert (#211): raw state_set, since a lost dedupe marker is only
# logged and told here, never a second alert. Always returns 0.
alert_once() {
    local marker="$1" mode="$2" key="$3" fresh=1 repeats=""
    if [[ "$mode" == episode ]]; then
        ! state_has "$marker" || fresh=0
    else
        [[ "$(state_get "$marker")" != "$key" ]] || return 0
    fi
    if ! state_set "$marker" "$key"; then
        log err event=state-write-failed marker="$marker"
        repeats=" Correction: relrotate could not record that it sent this alert, so it repeats on every run until $STATE_DIR/$marker can be written."
    fi
    (( fresh )) || return 0
    notify "$4" "$5$repeats" "${6:-alert}"
}

# notify_once REASON SUBJECT BODY: a failure before the flip alerts once per
# version and reason (REASON is the same on every run: no time, no temporary
# path). The "failed-notified" marker holds "VERSION REASON [STEP]" (STEP: what
# download_and_verify was doing, so a checksum mismatch is not hidden by an
# earlier download failure); a success clears it.
notify_once() {
    alert_once failed-notified key "${VERSION:-?} $1${FAIL_STEP:+ $FAIL_STEP}" "$2" "$3"
}

# pre_install_serving REASON: before the flip nothing changed, so what serves is
# OLD_VERSION, or the maintenance page while it is up (OLD_VERSION is then only
# the recorded version, #226). Sets STATE_ON_DISK, SERVING and NOTE (locals of
# the caller) for the outcome's text, and NOTIFY_KEY, the reason for notify_once. Under the page that
# is "maintenance" with no step: the key "VERSION maintenance" is the one the
# MAINTENANCE alert wrote, so it is not sent again and the two alerts never alternate.
pre_install_serving() {
    NOTE="" NOTIFY_KEY="$1" SERVING="${OLD_VERSION:-?} is still running"
    if maint_active >/dev/null; then
        NOTE="; the MAINTENANCE page is still up" NOTIFY_KEY=maintenance FAIL_STEP=""
        SERVING="the maintenance page is still what is serving"
        STATE_ON_DISK="the maintenance page"
    else
        STATE_ON_DISK="${OLD_VERSION:-?}"
    fi
}

# Failure before the flip: nothing changed. The caller exits.
outcome_nothing_changed() {
    local reason="$1" NOTE NOTIFY_KEY SERVING STATE_ON_DISK
    pre_install_serving "$reason"
    commit_result "failed ${VERSION:-?} ($reason), nothing changed$NOTE" || return 0
    notify_once "$NOTIFY_KEY" "update to ${VERSION:-?} failed before install" \
        "relrotate could not update $APP to ${VERSION:-?}: $reason. Nothing was changed; $SERVING. It will retry on the next timer run and does not alert again for the same failure."
}

# layout stage returned 3: VERSION is live but state names OLD_VERSION, and
# RELEASE_DIR is where it lives. Nothing was changed. The caller exits.
outcome_already_live() {
    local STATE_ON_DISK
    log err event=state-behind live="$VERSION" recorded="$OLD_VERSION"
    STATE_ON_DISK="$VERSION"
    commit_result "refused: $VERSION already live, state says $OLD_VERSION" || return 0
    notify "$VERSION is already live, state says $OLD_VERSION" \
        "relrotate update $APP: $TARGET already points at $RELEASE_DIR, but the recorded version is $OLD_VERSION (an earlier rollback probably failed). Nothing was changed. Check that $VERSION works, then run: relrotate adopt $APP $VERSION"
}

# A revert left something other than OLD_VERSION live (STATE_ON_DISK). Block
# the timer: another update would back up those files as $OLD_VERSION and lose
# the good backups. Returns 1 when a mark could not be written.
block_updates() {
    state_write incomplete "$OLD_VERSION" || return 1
    # rollback skips the release "maintenance" names: the one last tried (#163).
    ! maint_active >/dev/null || state_write maintenance "$VERSION"
}

# Failure after the flip, after revert_to OLD_VERSION: OLD_VERSION is still
# recorded as installed. When it is live again, "maintenance" is over (#160).
outcome_update_reverted() {
    local reason="$1" STATE_ON_DISK
    # The marks first, then the record and the alert, each by case.
    case "$REVERT_CASE" in
    clean|problems|unhealthy)
        STATE_ON_DISK="$OLD_VERSION"
        set_health "$OLD_VERSION" || return 0
        marks_clear reverted || return 0 ;;
    incomplete) STATE_ON_DISK="$VERSION or a mix of it with $OLD_VERSION"; block_updates || return 0 ;;
    unswitched) STATE_ON_DISK="$VERSION (partly)"; block_updates || return 0 ;;
    esac
    case "$REVERT_CASE" in
    clean)
        commit_result "failed $VERSION ($reason), rolled back to $OLD_VERSION" || return 0
        notify "FAILED $VERSION, rolled back to $OLD_VERSION" \
            "relrotate tried to update $APP to $VERSION and it failed: $reason. Rolled back to $OLD_VERSION and the health check passes. Nothing else to do unless it keeps happening." ;;
    incomplete)
        commit_result "failed $VERSION ($reason), ROLLBACK INCOMPLETE: $REVERT_PROBLEMS; updates blocked until: relrotate rollback $APP" || return 0
        notify "FAILED $VERSION and ROLLBACK INCOMPLETE" \
            "relrotate tried to update $APP to $VERSION and it failed: $reason. Rolling back to $OLD_VERSION was only partly done: $REVERT_PROBLEMS. Some files may still be on $VERSION, or systemd did not reload them. Updates are blocked; fix the cause and run: relrotate rollback $APP" ;;
    problems)
        commit_result "failed $VERSION ($reason), rolled back to $OLD_VERSION; $REVERT_PROBLEMS" || return 0
        notify "FAILED $VERSION, rolled back to $OLD_VERSION with problems" \
            "relrotate tried to update $APP to $VERSION and it failed: $reason. Rolled back to $OLD_VERSION and the health check passes, but: $REVERT_PROBLEMS. Check what the hook was meant to do." ;;
    unswitched)
        commit_result "failed $VERSION ($reason), ROLLBACK FAILED, files still (partly) on $VERSION: $REVERT_PROBLEMS; updates blocked until: relrotate rollback $APP" || return 0
        notify "FAILED $VERSION and ROLLBACK FAILED" \
            "relrotate tried to update $APP to $VERSION and it failed: $reason. Switching back to $OLD_VERSION failed too: $REVERT_PROBLEMS. The files are still on $VERSION, or partly so after a half-way flip. Updates are blocked; fix the cause and run: relrotate rollback $APP" ;;
    unhealthy)
        if (( ${BASELINE_UNHEALTHY:-0} )); then
            # OLD_VERSION failed before this attempt: the release is not to blame
            # for that, and a timer run does not try it again (#266).
            state_write unhealthy-tried "$VERSION" || return 0
            commit_result "not verified: $VERSION ($reason; $OLD_VERSION already unhealthy)" || return 0
            notify "$VERSION not verified: $OLD_VERSION already unhealthy" \
                "relrotate tried to update $APP to $VERSION and it failed: $reason. $OLD_VERSION was already failing its health check before this attempt, so the cause is probably outside the release (host, config, dependencies). $VERSION is not necessarily broken. Rolling back to $OLD_VERSION did not bring it back healthy either: $REVERT_PROBLEMS. Timer runs do not try $VERSION again while $OLD_VERSION stays unhealthy; every timer run checks its health again. Fix the cause, or run: relrotate update $APP"
        else
            commit_result "failed $VERSION ($reason), ROLLBACK ALSO FAILED: $REVERT_PROBLEMS" || return 0
            notify "FAILED $VERSION and ROLLBACK FAILED" \
                "relrotate tried to update $APP to $VERSION and it failed: $reason. Rolling back to $OLD_VERSION did not bring it back healthy: $REVERT_PROBLEMS. Manual attention needed; every timer run checks its health again."
        fi ;;
    esac
}

# ROLLBACK=no, failure after a completed flip: VERSION stays live and is
# recorded as installed, with OLD_VERSION as previous (so relrotate rollback
# works), and marked unhealthy: the next runs recheck it (outcome_recheck).
# One alert, now; a later recheck only rewrites last-result.
outcome_update_kept() {
    local reason="$1" STATE_ON_DISK="$VERSION"
    state_write previous "$OLD_VERSION" || return 0
    state_write installed "$VERSION" || return 0
    marks_clear kept || return 0
    state_write unhealthy "$VERSION" || return 0
    commit_result "UNHEALTHY: $VERSION selected, $reason; no automatic rollback (ROLLBACK=no)" || return 0
    notify "$VERSION needs attention (ROLLBACK=no)" \
        "relrotate updated $APP to $VERSION and it failed: $reason. The recipe says ROLLBACK=no, so it was not rolled back to $OLD_VERSION: $VERSION stays live, recorded as installed and as unhealthy. Every timer run checks its health again and mails when it passes. Fix the cause, or go back by hand: relrotate rollback $APP"
}

# outcome_maintenance REASON PAGE_RC: a security release failed after the
# flip and was not reverted (#131). installed stays OLD_VERSION and nothing
# is skipped: every timer run tries VERSION again; a pass clears the marker.
outcome_maintenance() {
    local reason="$1" page="the maintenance page is up" STATE_ON_DISK
    (( $2 == 0 )) || page="the maintenance page could NOT be put up, so $VERSION is still live"
    STATE_ON_DISK="$VERSION or the maintenance page"
    state_write maintenance "$VERSION" || return 0
    # A symlink app may have no recorded version (it is read from the link,
    # which now names the page): record it, for the retry and for rollback.
    STATE_ON_DISK="the maintenance page"
    state_write installed "$OLD_VERSION" || return 0
    STATE_ON_DISK="$VERSION or the maintenance page"
    commit_result "failed $VERSION ($reason): security release, MAINTENANCE instead of $OLD_VERSION; $page; retried on every timer run" || return 0
    notify_once maintenance "MAINTENANCE: security release $VERSION failed" \
        "relrotate updated $APP to $VERSION, a security release, and it failed: $reason. It was not rolled back to $OLD_VERSION, which that release fixes: $page. Every timer run tries $VERSION again, and the app is back once it passes. Fix the cause, or wait for a newer release. To serve $OLD_VERSION anyway: relrotate rollback $APP (it skips $VERSION)."
}

# Manual rollback from VERSION (installed) to OLD_VERSION (previous), after
# revert_to OLD_VERSION. Once the files are on OLD_VERSION the state says so,
# even when the restart or health check then fails. Returns the exit status
# of the command: 0 only when nothing failed. Mails only on failure.
outcome_rollback() {
    # An unreadable current version (broken binary) is "unknown": never recorded.
    local cur="${VERSION:-unknown}" prev="$OLD_VERSION" STATE_ON_DISK
    case "$REVERT_CASE" in
    unswitched)
        if state_blocked >/dev/null; then
            # A retry that changed nothing: the earlier partial revert still stands.
            log err event=manual-rollback-failed reason="$REVERT_PROBLEMS" incomplete="$prev"
            STATE_ON_DISK="$prev or a mix of it with $cur"
            commit_result "manual rollback to $prev INCOMPLETE, retry changed nothing ($REVERT_PROBLEMS); updates blocked until: relrotate rollback $APP" || return 1
            notify "manual rollback to $prev still INCOMPLETE" \
                "relrotate rollback $APP: retrying the incomplete rollback to $prev changed nothing: $REVERT_PROBLEMS. Files may still be partly on $cur. Updates stay blocked; fix the cause and run: relrotate rollback $APP"
            echo "$APP: retrying the rollback to $prev changed nothing ($REVERT_PROBLEMS); files may still be mixed." >&2
        else
            log err event=manual-rollback-failed reason="$REVERT_PROBLEMS" live="$cur"
            STATE_ON_DISK="$cur"
            commit_result "manual rollback to $prev FAILED ($REVERT_PROBLEMS); $cur still live" || return 1
            notify "manual rollback to $prev FAILED" \
                "relrotate rollback $APP: $REVERT_PROBLEMS. Nothing was switched; $cur is still live. Check the stored versions under $STATE_DIR and the layout target."
            echo "$APP: rollback to $prev failed ($REVERT_PROBLEMS); $cur is still live." >&2
        fi
        return 1 ;;
    incomplete)
        # Files may be mixed: keep installed/previous/skip as they were, so
        # running rollback again retries the same revert.
        STATE_ON_DISK="$prev or a mix of it with $cur"
        state_write incomplete "$prev" || return 1
        log err event=manual-rollback-incomplete to="$prev" problems="$REVERT_PROBLEMS"
        commit_result "manual rollback to $prev INCOMPLETE: $REVERT_PROBLEMS; updates blocked until: relrotate rollback $APP" || return 1
        notify "manual rollback to $prev INCOMPLETE" \
            "relrotate rollback $APP was only partly done: $REVERT_PROBLEMS. Some files may still be on $cur, or systemd did not reload them. Updates are blocked; fix the cause and run: relrotate rollback $APP"
        echo "$APP: rollback to $prev incomplete ($REVERT_PROBLEMS). Fix the cause and run rollback again." >&2
        return 1 ;;
    esac

    local moved=0
    [[ "$cur" == unknown || "$prev" == "$cur" ]] || moved=1
    # Skip first, so a crash after "installed" never leaves the timer free to
    # reinstall the version we rolled away from; a newer release clears it.
    # --no-skip (a test rollback) leaves it free on purpose.
    STATE_ON_DISK="$prev"
    if (( moved && ! ${NO_SKIP:-0} )); then state_write skip "$cur" || return 1; fi
    state_write installed "$prev" || return 1
    if (( moved )) && ! maint_keeps_previous "$cur"; then state_write previous "$cur" || return 1; fi
    # Last: a crash before this leaves updates blocked, never unblocked
    # with installed still naming the version we rolled away from.
    marks_clear rolled-back || return 1
    # prev == cur: finishing an automatic rollback that was left incomplete.
    local what="manual rollback $cur -> $prev" skipped="; $cur will be skipped until a newer release appears (relrotate unskip $APP clears that)"
    [[ "$prev" != "$cur" ]] || { what="finished rollback to $prev"; skipped=""; }
    [[ "$cur" != unknown ]] && (( ! ${NO_SKIP:-0} )) || skipped=""
    set_health "$prev" || return 1
    case "$REVERT_CASE" in
    clean)
        commit_result "$what" || return 1
        log info event=rolled-back to="$prev" skip="${skipped:+$cur}"
        echo "$APP rolled back to $prev$skipped."
        return 0 ;;
    problems)
        # Healthy, but a hook or restart reported a problem.
        commit_result "$what, with problems: $REVERT_PROBLEMS" || return 1
        log err event=rolled-back-with-problems to="$prev" problems="$REVERT_PROBLEMS"
        notify "manual rollback to $prev: with problems" \
            "relrotate rollback $APP switched back to $prev and the health check passes, but: $REVERT_PROBLEMS." ;;
    unhealthy)
        commit_result "$what, UNHEALTHY: $REVERT_PROBLEMS" || return 1
        log err event=rolled-back-unhealthy to="$prev" skip="${skipped:+$cur}" problems="$REVERT_PROBLEMS"
        notify "manual rollback to $prev: UNHEALTHY" \
            "relrotate rollback $APP switched back to $prev, but: $REVERT_PROBLEMS. $prev is now live and recorded as installed$skipped. Every timer run checks its health again and mails when it passes. Fix $prev, or go forward by hand (relrotate adopt after a manual install)." ;;
    esac
    echo "$APP: rolled back to $prev, but $REVERT_PROBLEMS." >&2
    return 1
}

# The live version CUR is recorded as unhealthy: after run_healthcheck
# (HEALTHY), record that it recovered or still fails. Returns 1 when the
# unhealthy mark could not be removed or the result not written (alerted).
outcome_recheck() {
    local cur="$1" STATE_ON_DISK
    local TXN_PHASE="done"   # about what is live now: a lost record alerts
    STATE_ON_DISK="$cur"
    if (( HEALTHY )); then
        state_remove unhealthy unhealthy-tried || return 1
        state_write last-result "healthy again: $cur passes its health check" || return 1
        log info event=healthy-again version="$cur"
        notify "$cur healthy again" "relrotate: $APP $cur, recorded as unhealthy, passes its health check again." info
    else
        state_write last-result "still UNHEALTHY: $cur fails its health check (checked $(date -Is))" || return 1
        log err event=still-unhealthy version="$cur"
    fi
}

# Success: VERSION is live and healthy. The order is the contract: the state
# writes, the marks, the record, then prune and the log line, then the mail.
# Returns 1 when a write failed (alerted by the policy).
outcome_updated() {
    local STATE_ON_DISK="$VERSION"
    state_write previous "$OLD_VERSION" || return 1
    state_write installed "$VERSION" || return 1
    marks_clear updated || return 1
    local given=""   # --policy: say so where the policy is shown
    [[ -z "${POLICY_OPT:-}" ]] || given=", given on the command line"
    commit_result "updated $OLD_VERSION -> $VERSION${given:+ (policy=$POLICY$given)}" || return 1
    layout prune
    log info event=updated from="$OLD_VERSION" to="$VERSION"
    notify "updated $OLD_VERSION -> $VERSION" \
        "relrotate updated $APP on $(host_name) from $OLD_VERSION to $VERSION (policy=$POLICY$given, layout=$LAYOUT)." info
}

# TERM/INT after the flip started (TXN_PHASE switched): files may be between
# OLD_VERSION and VERSION. Chained, and ending in return 0: errexit is on or off
# in a trap, as it was where the signal hit, and a failed write (logged and
# alerted once) ends the recording but not on_signal's exit.
outcome_interrupted_switched() {
    local STATE_ON_DISK="${VERSION:-unknown} or a mix of it with $OLD_VERSION"
    block_updates \
        && commit_result "interrupted while switching between $OLD_VERSION and $VERSION; updates blocked until: relrotate rollback $APP" \
        && notify "INTERRUPTED while switching to $VERSION" \
            "relrotate was stopped while switching $APP between $OLD_VERSION and $VERSION, after files started to change. Updates are blocked. Run: relrotate rollback $APP (it reverts to $OLD_VERSION), or relrotate adopt $APP <version> if you fixed it by hand." \
        || return 0
}

# TERM/INT before the flip (TXN_PHASE pre): nothing changed. Chained as above.
outcome_interrupted_pre() {
    local NOTE NOTIFY_KEY SERVING STATE_ON_DISK
    pre_install_serving interrupted
    commit_result "interrupted before install of ${VERSION:-?}, nothing changed$NOTE" \
        && notify_once "$NOTIFY_KEY" "INTERRUPTED before install of ${VERSION:-?}" \
            "relrotate was stopped while updating $APP to ${VERSION:-?}, before anything changed; $SERVING. It will retry on the next timer run and does not alert again for the same interruption." \
        || return 0
}

# outcome_check_failed REASON: a failed release check is recorded in last-result
# (update only: the caller checks RECORD_FETCH_FAILURE) and mailed once, not on
# every timer run. The "check-failed" marker, not last-result, says a failure
# episode is already mailed: other results (a still-unhealthy recheck) may be
# written in between without starting a new episode. A good check removes it.
# A lost last-result is logged only; a lost marker costs the dedupe, not the mail (#179).
# "check-backoff" ("UNTIL_EPOCH FAILURES") pauses update's checks (#259): 4h
# after the first failure, doubling, at most a day. A rate limit (RESET: when
# it lifts) waits for that, at most a day, and is not counted. A lost write is
# logged only: the next run checks again.
outcome_check_failed() {
    local reason="$1" reset="${2:-}" now end failures pause=86400
    state_write last-result "check failed: $reason" || true
    now="$(date +%s)"
    read -r _ failures < <(backoff_state)
    if [[ -n "$reset" ]]; then
        end="$reset"
    else
        failures=$(( failures + 1 ))
        (( failures > 3 )) || pause=$(( 14400 << (failures - 1) ))
        end=$(( now + pause ))
    fi
    (( end <= now + 86400 )) || end=$(( now + 86400 ))
    state_write check-backoff "$end $failures" || true
    alert_once check-failed episode "$reason" "release check failed" \
        "relrotate could not check $APP for new releases: $reason. It tries again after $(date -d "@$end" +%H:%M), then less often (at most once a day) until a check succeeds, and does not mail again until then."
}

# outcome_major_available CUR NEWEST: mail once per out-of-policy release
# (usually a major bump); the caller has checked the "notified" marker, so the
# log line is written once per release too. A lost marker repeats the mail (#181).
outcome_major_available() {
    local cur="$1" newest="$2"
    log info event=out-of-policy-release version="$newest" installed="$cur" policy="$POLICY"
    alert_once notified key "$newest" "$newest available (outside policy=$POLICY)" \
        "$APP $newest is out; $cur is installed. relrotate will not install it because POLICY=$POLICY. Read the release notes, then upgrade by hand: relrotate update $APP --policy major (this run only), or raise POLICY in $CONF_DIR/apps.d/$APP.conf." info
}

# Nothing to install: a lost "ok" is logged, the run succeeded (#181).
outcome_up_to_date() { state_write last-result ok || true; }

# outcome_adopted VERSION: both adopt forms. The admin vouches for the files
# now, so a past failure is history: its markers go, and the last result
# says what happened instead of the failure.
outcome_adopted() {
    local TXN_PHASE="done" STATE_ON_DISK="$1"   # the admin changed the files: a lost record alerts
    state_write installed "$1" || exit 1
    marks_clear adopted || exit 1
    state_write last-result "adopted $1 by hand ($(date -Is))" || exit 1
    log info event=adopted version="$1"
}

# outcome_adopt_history VERSION: host and state agree and nothing is marked, so a
# failed last result is history. A function, so TXN_PHASE ends with it.
outcome_adopt_history() {
    local TXN_PHASE="done" STATE_ON_DISK="$1"   # as in outcome_adopted
    marks_clear history || exit 1
    state_write last-result "adopted $1 ($(date -Is))" || exit 1
    echo "$APP: the earlier failed result is replaced"
}

# The lock file cannot be opened (acquire_lock; not a dry run). No dedupe: its
# marker could not be trusted to be written or cleared here.
outcome_lock_failed() {
    notify "cannot open the lock file, nothing done" \
        "relrotate could not open $STATE_DIR/lock for $APP (full or read-only filesystem, or no permission?). Nothing was done. Every run mails this until the lock file can be opened."
}
