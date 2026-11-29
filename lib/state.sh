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
# notified, check-failed, held, and the failure marks incomplete, maintenance,
# unhealthy, failed-notified and skip. "held" skips updates. What the failure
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

# state_blocked: when an incomplete rollback blocks updates, print the version
# it was going to and return 0; otherwise return 1.
state_blocked() { state_has incomplete && state_get incomplete; }
