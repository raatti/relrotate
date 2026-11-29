# shellcheck shell=bash
# shellcheck disable=SC2153  # recipe variables are set in load_recipe()
# relrotate: what a finished transaction records, and who is told.
#
#   outcome_nothing_changed REASON   a failure before the flip
#   outcome_already_live             stage found VERSION live, state behind
#   outcome_update_reverted REASON   after revert_to, for a failed update
#   outcome_rollback                 after revert_to, for relrotate rollback
#   outcome_recheck                  the unhealthy-version recheck in update
#   set_health VER                   mark VER unhealthy, or clear the mark
#
# A transaction only runs its steps; the markers (state.sh, marks.sh), the last-result
# text (commit_result) and the alert (notify) are decided here, from what
# revert_to hands over: REVERT_CASE and REVERT_PROBLEMS (lib/transaction.sh).
# Needs commit_result, notify and log; the caller sets VERSION, OLD_VERSION, APP.
# A new kind of outcome (say "already live") is one more function here.
#
# Every state write goes through one seam (state.sh stays the raw writes):
#
#   state_write NAME VALUE   state_set under the policy below
#   state_remove NAME...     state_clear under the same policy
#   state_on_disk TEXT       what is on disk now, for the alert
#
# Two writes call state_set directly, on purpose: commit_result (last-result,
# lib/transaction.sh), which moves TXN_PHASE to "done" before the policy runs,
# and notify_once (failed-notified), which says a lost write in the alert it was
# about to send instead of sending a second one.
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
        state_remove unhealthy
    fi
}

# Set it wherever what is on disk changes, before the writes it describes.
state_on_disk() { STATE_ON_DISK="$1"; }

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

# notify_once REASON SUBJECT BODY: a failure before the flip alerts once per
# version and reason (REASON is the same on every run: no time, no temporary
# path), like fetch_fail with check-failed. The "failed-notified" marker holds
# "VERSION REASON [STEP]" (STEP: what download_and_verify was doing, so a
# checksum mismatch is not hidden by an earlier download failure); a success clears it. Always returns 0.
# Written before the alert: a failed write must be said in it (#211). Raw
# state_set: it runs after the outcome is recorded (phase done), but a lost
# dedupe key is only logged and said in this alert, never a second one.
notify_once() {
    local key="${VERSION:-?} $1${FAIL_STEP:+ $FAIL_STEP}" repeats=""
    [[ "$(state_get failed-notified)" != "$key" ]] || return 0
    if ! state_set failed-notified "$key"; then
        log err event=state-write-failed marker=failed-notified
        repeats=" Correction: relrotate could not record that it sent this alert, so it repeats on every run until $STATE_DIR/failed-notified can be written."
    fi
    notify "$2" "$3$repeats"
}

# Failure before the flip: nothing changed. The caller exits.
outcome_nothing_changed() {
    local reason="$1"
    state_on_disk "$OLD_VERSION"
    commit_result "failed ${VERSION:-?} ($reason), nothing changed" || return 0
    notify_once "$reason" "update to ${VERSION:-?} failed before install" \
        "relrotate could not update $APP to ${VERSION:-?}: $reason. Nothing was changed; $OLD_VERSION is still running. It will retry on the next timer run and does not alert again for the same failure."
}

# layout stage returned 3: VERSION is live but state names OLD_VERSION, and
# RELEASE_DIR is where it lives. Nothing was changed. The caller exits.
outcome_already_live() {
    log err event=state-behind live="$VERSION" recorded="$OLD_VERSION"
    state_on_disk "$VERSION"
    commit_result "refused: $VERSION already live, state says $OLD_VERSION" || return 0
    notify "$VERSION is already live, state says $OLD_VERSION" \
        "relrotate update $APP: $TARGET already points at $RELEASE_DIR, but the recorded version is $OLD_VERSION (an earlier rollback probably failed). Nothing was changed. Check that $VERSION works, then run: relrotate adopt $APP $VERSION"
}

# A revert left something other than OLD_VERSION live (state_on_disk). Block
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
    local reason="$1"
    # The marks first, then the record and the alert, each by case.
    case "$REVERT_CASE" in
    clean|problems|unhealthy)
        state_on_disk "$OLD_VERSION"
        set_health "$OLD_VERSION" || return 0
        marks_clear reverted || return 0 ;;
    incomplete) state_on_disk "$VERSION or a mix of it with $OLD_VERSION"; block_updates || return 0 ;;
    unswitched) state_on_disk "$VERSION (partly)"; block_updates || return 0 ;;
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
        commit_result "failed $VERSION ($reason), ROLLBACK ALSO FAILED: $REVERT_PROBLEMS" || return 0
        notify "FAILED $VERSION and ROLLBACK FAILED" \
            "relrotate tried to update $APP to $VERSION and it failed: $reason. Rolling back to $OLD_VERSION did not bring it back healthy: $REVERT_PROBLEMS. Manual attention needed; every timer run checks its health again." ;;
    esac
}

# outcome_maintenance REASON PAGE_RC: a security release failed after the
# flip and was not reverted (#131). installed stays OLD_VERSION and nothing
# is skipped: every timer run tries VERSION again; a pass clears the marker.
outcome_maintenance() {
    local reason="$1" page="the maintenance page is up"
    (( $2 == 0 )) || page="the maintenance page could NOT be put up, so $VERSION is still live"
    state_on_disk "$VERSION or the maintenance page"
    state_write maintenance "$VERSION" || return 0
    # A symlink app may have no recorded version (it is read from the link,
    # which now names the page): record it, for the retry and for rollback.
    state_on_disk "the maintenance page"
    state_write installed "$OLD_VERSION" || return 0
    state_on_disk "$VERSION or the maintenance page"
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
    local cur="${VERSION:-unknown}" prev="$OLD_VERSION"
    case "$REVERT_CASE" in
    unswitched)
        if state_blocked >/dev/null; then
            # A retry that changed nothing: the earlier partial revert still stands.
            log err event=manual-rollback-failed reason="$REVERT_PROBLEMS" incomplete="$prev"
            state_on_disk "$prev or a mix of it with $cur"
            commit_result "manual rollback to $prev INCOMPLETE, retry changed nothing ($REVERT_PROBLEMS); updates blocked until: relrotate rollback $APP" || return 1
            notify "manual rollback to $prev still INCOMPLETE" \
                "relrotate rollback $APP: retrying the incomplete rollback to $prev changed nothing: $REVERT_PROBLEMS. Files may still be partly on $cur. Updates stay blocked; fix the cause and run: relrotate rollback $APP"
            echo "$APP: retrying the rollback to $prev changed nothing ($REVERT_PROBLEMS); files may still be mixed." >&2
        else
            log err event=manual-rollback-failed reason="$REVERT_PROBLEMS" live="$cur"
            state_on_disk "$cur"
            commit_result "manual rollback to $prev FAILED ($REVERT_PROBLEMS); $cur still live" || return 1
            notify "manual rollback to $prev FAILED" \
                "relrotate rollback $APP: $REVERT_PROBLEMS. Nothing was switched; $cur is still live. Check the stored versions under $STATE_DIR and the layout target."
            echo "$APP: rollback to $prev failed ($REVERT_PROBLEMS); $cur is still live." >&2
        fi
        return 1 ;;
    incomplete)
        # Files may be mixed: keep installed/previous/skip as they were, so
        # running rollback again retries the same revert.
        state_on_disk "$prev or a mix of it with $cur"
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
    state_on_disk "$prev"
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
    local cur="$1"
    local TXN_PHASE="done"   # about what is live now: a lost record alerts
    state_on_disk "$cur"
    if (( HEALTHY )); then
        state_remove unhealthy || return 1
        state_write last-result "healthy again: $cur passes its health check" || return 1
        log info event=healthy-again version="$cur"
        notify "$cur healthy again" "relrotate: $APP $cur, recorded as unhealthy, passes its health check again." info
    else
        state_write last-result "still UNHEALTHY: $cur fails its health check (checked $(date -Is))" || return 1
        log err event=still-unhealthy version="$cur"
    fi
}
