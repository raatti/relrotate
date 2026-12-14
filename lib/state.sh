# shellcheck shell=bash
# relrotate: the per-app state markers under $STATE_DIR.
#
#   state_set NAME VALUE   atomic write of one marker
#   state_get NAME         print its value (nothing when unset or empty)
#   state_has NAME         is it set
#   state_clear NAME...    remove markers
#   state_blocked          are updates blocked by an incomplete rollback
#
# One file per marker: installed, previous, last-check, last-result, waiting,
# notified, check-failed, check-backoff, held, and the failure marks
# incomplete, maintenance, unhealthy, unhealthy-tried, failed-notified and skip. "held" skips updates. What the failure
# marks mean and which event clears them: lib/marks.sh. These are the raw
# writes; relrotate itself writes through state_write and state_remove, which
# say what a failure does (lib/outcome.sh). Two deliberate exceptions call
# state_set directly: commit_result (lib/transaction.sh) and alert_once
# (lib/outcome.sh).

# state_set NAME VALUE: atomic write of one state file; every state write
# goes through it, so a crash never leaves an empty "installed".
state_set() {
    local f="$STATE_DIR/$1"
    # -T: a directory at NAME fails the write instead of receiving the tmp file.
    # shellcheck disable=SC2015  # the cleanup is meant to run when either step fails
    printf '%s\n' "$2" > "$f.tmp" && mv -fT "$f.tmp" "$f" || { rm -f -- "$f.tmp" 2>/dev/null; return 1; }
}

# state_has NAME: set and not empty (state_set never writes an empty file). A
# directory or other non-regular file at NAME is not set: state_get's cat would fail.
state_has() { [[ -f "$STATE_DIR/$1" && -s "$STATE_DIR/$1" ]]; }

# state_get NAME: the value, or nothing; always returns 0 (safe under errexit).
state_get() { if state_has "$1"; then cat "$STATE_DIR/$1"; fi; }

# state_clear NAME...: remove markers; absent ones are fine.
state_clear() {
    local n
    for n in "$@"; do rm -f -- "$STATE_DIR/$n"; done
}

# backoff_state: "UNTIL_EPOCH FAILURES" from check-backoff (written by
# outcome_check_failed); "0 0" when unset or not that.
backoff_state() {
    local end="" n=""
    read -r end n <<<"$(state_get check-backoff)"
    [[ "$end" =~ ^[0-9]{1,10}$ && "$n" =~ ^[0-9]{1,9}$ ]] || end=0 n=0
    echo "$((10#$end)) $((10#$n))"
}

# backoff_until: while update skips the release check, print when the pause
# ends (epoch), else return 1. Ten minutes early is due (timer jitter); an end
# more than a day ahead is not believed (the clock was set back).
backoff_until() {
    local end now
    read -r end _ < <(backoff_state)
    now="$(date +%s)"
    (( now < end - 600 && end <= now + 86400 )) && echo "$end"
}

# backoff_note: what status and doctor say during that pause, else return 1.
backoff_note() {
    local end
    end="$(backoff_until)" || return 1
    echo "release checks paused until $(date -d "@$end" '+%F %H:%M')"
}

# state_blocked: when an incomplete rollback blocks updates, print the version
# it was going to and return 0; otherwise return 1.
state_blocked() { state_has incomplete && state_get incomplete; }
