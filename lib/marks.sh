# shellcheck shell=bash
# shellcheck disable=SC2034  # VERSION and OLD_VERSION are read by transaction_rollback
# relrotate: the failure marks, which event clears which, and what rollback
# goes back to. The files themselves are lib/state.sh.
#
#   marks_clear EVENT      clear the marks EVENT ends (table below)
#   rollback_target CUR    set VERSION (from) and OLD_VERSION (to) for rollback
#
# While the maintenance page is up (ask these, not the "maintenance" file):
#   maint_active              is it up; prints the release it is up for
#   maint_recorded            what updates start from: prints "installed"
#   maint_is_retry VER        is VER the release being retried
#   maint_wants_page VER      does a failed VER get the page, not a revert
#   maint_keeps_previous CUR  does a rollback from CUR leave "previous" alone
#   maint_blocks_ok           is "ok" and the unhealthy recheck off
#
# The marks:
#   incomplete       the version a partial revert was going to; while it
#                    exists updates refuse and rollback retries that revert
#   maintenance      a failed security release left the maintenance page up
#                    (ON_SECURITY_FAILURE=maintenance); every update retries it.
#                    It names the release last tried, also one whose retry was
#                    interrupted or not fully reverted (#163)
#   unhealthy        a live version whose health check failed; every update
#                    run checks it again (not under maintenance) and never
#                    records plain "ok"
#   unhealthy-tried  the candidate that failed from an already-unhealthy live
#                    version: timer runs do not try it again while "unhealthy"
#                    is set; cleared with it (#266)
#   failed-notified  "VERSION REASON" of the last alert for a failure before
#                    the install: one alert per version and reason
#   skip             a version a manual rollback left; updates do not install it
# They are set where the failure is found (lib/outcome.sh, lib/transaction.sh).

# marks_clear EVENT: one line per event that ends failures. A failed removal
# follows the state-write policy (state_remove, lib/outcome.sh) and returns 1.
#   updated      an update went live and passed its health check (no
#                "incomplete" then: an incomplete revert blocks updates)
#   rolled-back  a manual rollback switched; set_health records "unhealthy"
#   reverted     an automatic revert made the old version live again (not when
#                incomplete or nothing switched); the next maintenance alerts
#   kept         ROLLBACK=no: a failed update stays live; the caller then
#                writes "unhealthy" for it (outcome_update_kept)
#   adopted      the admin vouches for the files: every failure is history
#   history      adopt read the host, which agrees with the state and nothing
#                is marked: only the alert key of a past failure goes
#   unskip       relrotate unskip, or a newer release than the skipped one
marks_clear() {
    case "$1" in
        updated)     state_remove unhealthy unhealthy-tried failed-notified maintenance ;;
        rolled-back) state_remove incomplete failed-notified maintenance ;;
        reverted)    state_remove failed-notified maintenance ;;
        kept)        state_remove unhealthy-tried failed-notified maintenance ;;
        adopted)     state_remove incomplete unhealthy unhealthy-tried failed-notified maintenance ;;
        history)     state_remove failed-notified ;;
        unskip)      state_remove skip ;;
        *) echo "marks_clear: unknown event: $1" >&2; return 2 ;;
    esac
}

maint_active() {
    state_has maintenance || return 1
    state_get maintenance || true   # the status is whether the page is up
}

# What is live is the page or the failed release, never what to update from
# (#153). Returns 1 with the page down or no recorded version.
maint_recorded() {
    maint_active >/dev/null && state_has installed || return 1
    state_get installed || true
}

maint_is_retry() { [[ "$(maint_active)" == "$1" ]]; }

# Only with ON_SECURITY_FAILURE=maintenance: for a security release, and for any
# release while the page is up, since a revert would serve the fixed version (#131).
maint_wants_page() {
    [[ "$ON_SECURITY_FAILURE" == maintenance ]] && { maint_active >/dev/null || release_is_security "$1"; }
}

# From the page, CUR never replaced "previous" (#147).
maint_keeps_previous() { [[ "$(maint_active)" == "$1" ]]; }

# What is live then is neither "installed" nor healthy (#157).
maint_blocks_ok() { maint_active >/dev/null; }

# rollback_target CUR: CUR is the live version (empty when unknown). In order:
# an incomplete revert is retried towards the version it was going to; with
# the maintenance page up, back to the recorded "installed", which the failed
# security release was to replace (#131); otherwise from CUR to "previous".
# While "maintenance" is set, the version left is that release, never CUR
# (the page, or the release itself when the page failed, #149), also on a
# retry (#150); an "incomplete" naming it is never a target. Dies when there
# is nothing to go back to.
rollback_target() {
    local cur="$1" failed to
    failed="$(maint_active)" || true
    if to="$(state_blocked)" && [[ "$to" != "$failed" ]]; then
        VERSION="${failed:-$cur}"
    elif [[ -n "$failed" ]]; then
        to="$(state_get installed)"
        [[ -n "$to" ]] || die 1 "$APP: no installed version recorded"
        VERSION="$failed"
    else
        to="$(state_get previous)"
        [[ -n "$to" ]] || die 1 "$APP: no previous version recorded"
        VERSION="$cur"
    fi
    OLD_VERSION="$to"
}
