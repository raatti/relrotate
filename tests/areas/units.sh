#!/usr/bin/env bash
# Unit sections: modules sourced into a hand-made shell, no $RR run.
# Run alone: bash tests/areas/NAME.sh; all areas: tests/run.sh [AREA...]
# shellcheck source=tests/harness.sh
. "$(dirname "$0")/../harness.sh"

section "layout seam: a fourth adapter drives the transaction"
# lt 'adapter overrides' 'asserts': layout.sh dispatches by LAYOUT=fake; the
# steps around the layout are stubbed, notify lands in $STATE_DIR/alert.
lt() {
    bash -c "set -Eeuo pipefail; LIB_DIR='$here/../lib'; STATE_DIR='$T/lt'; rm -rf \"\$STATE_DIR\"; mkdir -p \"\$STATE_DIR\"
        . '$here/../lib/state.sh'; . '$here/../lib/marks.sh'; . '$here/../lib/outcome.sh'; . '$here/../lib/layout.sh'; . '$here/../lib/transaction.sh'
        log() { :; }; notify() { printf '%s\n' \"\$1\" > \"\$STATE_DIR/alert\"; }
        run_hook() { HOOK_RC=0; }; restart_service() { :; }; run_healthcheck() { HEALTHY=1; }
        doctor_ok() { echo \"ok \$1\"; }; doctor_note() { :; }; doctor_bad() { echo \"bad \$1\"; }
        layout_fake_validate() { :; }; layout_fake_needs_download() { return 1; }
        layout_fake_stage() { :; }; layout_fake_flip() { :; }; layout_fake_prune() { :; }; layout_fake_sweep() { :; }
        layout_fake_revert() { echo \"\$1\" > \"\$STATE_DIR/reverted\"; }
        layout_fake_doctor() { doctor_ok fake-paths; }
        LAYOUT=fake APP=a VERSION=2.0 OLD_VERSION=1.0 DRY_RUN=0 TARGET=/t RELEASE_DIR=/t/2.0 POLICY=minor ON_SECURITY_FAILURE=rollback
        $1; $2"
}
# shellcheck disable=SC2016  # expands in the child shell
{
check "seam: layout_known and doctor dispatch to the adapter" lt ':' 'layout_known; [[ "$(layout doctor)" == "ok fake-paths" ]]'
check "seam: stage 3 records already live, exits 1, flips nothing" lt 'layout_fake_stage() { return 3; }; layout_fake_flip() { touch "$STATE_DIR/flipped"; }; state_set installed 1.0' '{ ! ( transaction_apply ) >/dev/null 2>&1 || exit 1; }; [[ "$(state_get last-result)" == "refused: 2.0 already live, state says 1.0" ]]; [[ "$(state_get alert)" == "2.0 is already live, state says 1.0" ]]; [[ ! -e "$STATE_DIR/flipped" && ! -e "$STATE_DIR/reverted" ]]; [[ "$(state_get installed)" == 1.0 ]]'
check "seam: stage 1 is a plain failure, nothing changed" lt 'layout_fake_stage() { return 1; }' '{ ! ( transaction_apply ) >/dev/null 2>&1 || exit 1; }; [[ "$(state_get last-result)" == "failed 2.0 (staging failed), nothing changed" ]]'
check "seam: flip 2 reverts through the adapter" lt 'layout_fake_flip() { return 2; }' '{ ! ( transaction_apply ) >/dev/null 2>&1 || exit 1; }; [[ "$(cat "$STATE_DIR/reverted")" == 1.0 ]]; [[ "$(state_get last-result)" == "failed 2.0 (flip failed half-way), rolled back to 1.0" ]]'
check "seam: a good flip installs" lt 'state_set installed 1.0' '( transaction_apply ) >/dev/null 2>&1; [[ "$(state_get installed)" == 2.0 ]]; [[ "$(state_get last-result)" == "updated 1.0 -> 2.0" ]]'
check "seam: only an adapter with a maintenance op supports it (not binary, container or fake)" lt ':' 'for LAYOUT in binary container fake; do { ! layout_supports maintenance || exit 1; }; done; LAYOUT=symlink; layout_supports maintenance'
check "seam: a failed security release calls the adapter's maintenance op, no revert" lt 'ON_SECURITY_FAILURE=maintenance; release_is_security() { :; }; run_healthcheck() { HEALTHY=0; }; layout_fake_maintenance() { touch "$STATE_DIR/page"; }' '{ ! ( transaction_apply ) >/dev/null 2>&1 || exit 1; }; [[ -e "$STATE_DIR/page" && ! -e "$STATE_DIR/reverted" && "$(state_get maintenance)" == 2.0 ]]'
# ROLLBACK=no (#274): a failure after a completed flip keeps VERSION, marked unhealthy; nothing is reverted.
kept='[[ ! -e "$STATE_DIR/reverted" && "$(state_get installed)" == 2.0 && "$(state_get previous)" == 1.0 && "$(state_get unhealthy)" == 2.0 ]]; [[ "$(state_get alert)" == "2.0 needs attention (ROLLBACK=no)" ]]'
check "seam: ROLLBACK=no, health check failed: kept, unhealthy, no revert" lt 'ROLLBACK=no; run_healthcheck() { HEALTHY=0; }; state_set installed 1.0' '{ ! ( transaction_apply ) >/dev/null 2>&1 || exit 1; }; '"$kept"'; [[ "$(state_get last-result)" == "UNHEALTHY: 2.0 selected, health check failed; no automatic rollback (ROLLBACK=no)" ]]'
check "seam: ROLLBACK=no, restart failed: kept" lt 'ROLLBACK=no; restart_service() { return 1; }; state_set installed 1.0' '{ ! ( transaction_apply ) >/dev/null 2>&1 || exit 1; }; '"$kept"'; [[ "$(state_get last-result)" == "UNHEALTHY: 2.0 selected, restart failed; no automatic rollback (ROLLBACK=no)" ]]'
check "seam: ROLLBACK=no, post_flip failed: kept" lt 'ROLLBACK=no; run_hook() { HOOK_RC=0; [[ "$1" != post_flip ]] || HOOK_RC=1; }; state_set installed 1.0' '{ ! ( transaction_apply ) >/dev/null 2>&1 || exit 1; }; '"$kept"'; [[ "$(state_get last-result)" == "UNHEALTHY: 2.0 selected, post_flip hook failed; no automatic rollback (ROLLBACK=no)" ]]'
check "seam: ROLLBACK=no, flip half-way: reverted as always (blocked when the revert fails)" lt 'ROLLBACK=no; layout_fake_flip() { return 2; }; layout_fake_revert() { return 2; }' '{ ! ( transaction_apply ) >/dev/null 2>&1 || exit 1; }; [[ "$(state_blocked)" == 1.0 && ! -e "$STATE_DIR/unhealthy" ]]'
check "seam: ROLLBACK=no wins over ON_SECURITY_FAILURE=maintenance" lt 'ROLLBACK=no; ON_SECURITY_FAILURE=maintenance; release_is_security() { :; }; run_healthcheck() { HEALTHY=0; }; layout_fake_maintenance() { touch "$STATE_DIR/page"; }; state_set installed 1.0' '{ ! ( transaction_apply ) >/dev/null 2>&1 || exit 1; }; [[ ! -e "$STATE_DIR/page" && ! -e "$STATE_DIR/maintenance" ]]; '"$kept"
check "seam: ROLLBACK=no clears the marks of an earlier failure" lt 'ROLLBACK=no; run_healthcheck() { HEALTHY=0; }; state_set installed 1.0; state_set unhealthy-tried 3.0; state_set failed-notified x' '{ ! ( transaction_apply ) >/dev/null 2>&1 || exit 1; }; [[ ! -e "$STATE_DIR/unhealthy-tried" && ! -e "$STATE_DIR/failed-notified" ]]'
check "seam: ROLLBACK unset (libraries sourced alone) reverts, as before" lt 'unset ROLLBACK; run_healthcheck() { HEALTHY=0; }; state_set installed 1.0' '{ ! ( transaction_apply ) >/dev/null 2>&1 || exit 1; }; [[ "$(cat "$STATE_DIR/reverted")" == 1.0 && "$(state_get installed)" == 1.0 ]]'
check "seam: layout maintenance on symlink points TARGET at the page" lt 'LAYOUT=symlink TARGET="$STATE_DIR/live" RELEASES_DIR="$STATE_DIR/releases" OWNER=; selinux_on() { return 1; }' 'layout maintenance; [[ "$(readlink "$TARGET")" == "$RELEASES_DIR/.maintenance" && -s "$TARGET/index.html" ]]'
# One line per revert: layout rc, hook rc, restart rc, healthy; then CASE|PROBLEMS.
check "seam: revert_to hands over one case and the problem text" lt 'layout_fake_revert() { return $r; }; run_hook() { HOOK_RC=$h; }; restart_service() { return $s; }; run_healthcheck() { HEALTHY=$ok; }' 'while read -r r h s ok want; do revert_to 1.0; [[ "$REVERT_CASE|$REVERT_PROBLEMS" == "$want" ]] || { echo "$r $h $s $ok: $REVERT_CASE|$REVERT_PROBLEMS"; exit 1; }; done <<END
0 0 0 1 clean|
0 1 0 1 problems|on_rollback hook failed
0 0 1 1 problems|restart failed
0 1 1 0 unhealthy|on_rollback hook failed; restart failed; health check failed
2 0 0 1 incomplete|switching back to 1.0 incomplete
2 0 0 0 incomplete|switching back to 1.0 incomplete; health check failed
1 1 1 0 unswitched|switching back to 1.0 failed
END'
# A container flip that fails on its first quadlet; the tags file: moved tags put back.
ctr='LAYOUT=container; CONTAINERS=("$STATE_DIR/a.container|img"); expand() { echo img; }; rewrite_image() { return 1; }; quadlet_put() { :; }; systemctl_for_app() { :; }; unmove_tags() { touch "$STATE_DIR/tags"; }'
check "seam: container flip failed, quadlets restored: 1 (nothing changed), tags put back" lt "$ctr" 'rc=0; layout flip || rc=$?; [[ $rc == 1 && -e "$STATE_DIR/tags" ]]'
check "seam: container flip failed, restore failed: 2, tags left alone" lt "$ctr; quadlet_put() { return 1; }" 'rc=0; layout flip || rc=$?; [[ $rc == 2 && ! -e "$STATE_DIR/tags" ]]'
check "seam: container flip failed, reload after restore failed: 2" lt "$ctr; systemctl_for_app() { return 1; }" 'rc=0; layout flip || rc=$?; [[ $rc == 2 && ! -e "$STATE_DIR/tags" ]]'
}
rm -rf "$T/lt"

section "outcome module: the table of revert results"
# oc 'REVERT_CASE=... state...' 'function' 'asserts': fresh STATE_DIR, notify and
# log stubbed; the alert title lands in $STATE_DIR/alert, the record in last-result.
oc() {
    bash -c "set -Eeuo pipefail; STATE_DIR='$T/oc'; rm -rf \"\$STATE_DIR\"; mkdir -p \"\$STATE_DIR\"
        . '$here/../lib/state.sh'; . '$here/../lib/marks.sh'; . '$here/../lib/outcome.sh'
        log() { :; }; commit_result() { state_set last-result \"\$1\"; }
        notify() { printf '%s\n' \"\$1\" > \"\$STATE_DIR/alert\"; }
        APP=a VERSION=2.0 OLD_VERSION=1.0
        $1; $2; $3"
}
# shellcheck disable=SC2016  # expands in the child shell
{
check "update revert, clean: rolled back, no markers, healthy" oc "REVERT_CASE=clean REVERT_PROBLEMS=; state_set unhealthy 9" 'outcome_update_reverted why' '[[ "$(state_get last-result)" == "failed 2.0 (why), rolled back to 1.0" ]]; [[ "$(state_get alert)" == "FAILED 2.0, rolled back to 1.0" ]]; { ! state_has unhealthy || exit 1; }; { ! state_blocked || exit 1; }'
check "update revert, hook problem only: not unhealthy, not blocked" oc "REVERT_CASE=problems REVERT_PROBLEMS='on_rollback hook failed'" 'outcome_update_reverted why' '[[ "$(state_get last-result)" == "failed 2.0 (why), rolled back to 1.0; on_rollback hook failed" ]]; [[ "$(state_get alert)" == "FAILED 2.0, rolled back to 1.0 with problems" ]]; { ! state_has unhealthy || exit 1; }; { ! state_blocked || exit 1; }'
check "update revert, health check failed: ROLLBACK ALSO FAILED, unhealthy marked" oc "REVERT_CASE=unhealthy REVERT_PROBLEMS='restart failed; health check failed'" 'outcome_update_reverted why' '[[ "$(state_get last-result)" == "failed 2.0 (why), ROLLBACK ALSO FAILED: restart failed; health check failed" ]]; [[ "$(state_get alert)" == "FAILED 2.0 and ROLLBACK FAILED" ]]; [[ "$(state_get unhealthy)" == 1.0 ]]; { ! state_blocked || exit 1; }'
check "update revert, incomplete: blocks updates (flip failed half-way)" oc "REVERT_CASE=incomplete REVERT_PROBLEMS='switching back to 1.0 incomplete'" 'outcome_update_reverted "flip failed half-way"' '[[ "$(state_blocked)" == 1.0 ]]; [[ "$(state_get last-result)" == "failed 2.0 (flip failed half-way), ROLLBACK INCOMPLETE: switching back to 1.0 incomplete; updates blocked until: relrotate rollback a" ]]; [[ "$(state_get alert)" == "FAILED 2.0 and ROLLBACK INCOMPLETE" ]]'
check "update revert, health check failed from an unhealthy baseline: not verified, candidate recorded (#266)" oc "REVERT_CASE=unhealthy REVERT_PROBLEMS='health check failed' BASELINE_UNHEALTHY=1" 'outcome_update_reverted why' '[[ "$(state_get last-result)" == "not verified: 2.0 (why; 1.0 already unhealthy)" ]]; [[ "$(state_get alert)" == "2.0 not verified: 1.0 already unhealthy" ]]; [[ "$(state_get unhealthy)" == 1.0 && "$(state_get unhealthy-tried)" == 2.0 ]]'
check "update revert, clean: unhealthy-tried goes with unhealthy (#266)" oc "REVERT_CASE=clean REVERT_PROBLEMS=''; state_set unhealthy 1.0; state_set unhealthy-tried 2.0" 'outcome_update_reverted why' '{ ! state_has unhealthy || exit 1; }; { ! state_has unhealthy-tried || exit 1; }'
check "update revert, nothing switched: blocks updates, files still on new version" oc "REVERT_CASE=unswitched REVERT_PROBLEMS='switching back to 1.0 failed'" 'outcome_update_reverted why' '[[ "$(state_blocked)" == 1.0 ]]; [[ "$(state_get last-result)" == "failed 2.0 (why), ROLLBACK FAILED, files still (partly) on 2.0: switching back to 1.0 failed; updates blocked until: relrotate rollback a" ]]; [[ "$(state_get alert)" == "FAILED 2.0 and ROLLBACK FAILED" ]]'
check "update revert: maintenance goes only when the old version is live again (#160)" oc ':' 'for c in "clean " "problems hook" "unhealthy health" "incomplete partly" "unswitched failed"; do read -r REVERT_CASE REVERT_PROBLEMS <<<"$c"; state_set maintenance 2.0; outcome_update_reverted why; if [[ $REVERT_CASE != incomplete && $REVERT_CASE != unswitched ]]; then ! state_has maintenance || exit 1; else state_has maintenance || exit 1; fi; done' ':'
check "the case alone decides the unhealthy mark, not the problem text" oc 'REVERT_PROBLEMS="health check failed"' 'for REVERT_CASE in clean problems unhealthy; do state_set unhealthy 9; outcome_update_reverted why; if [[ $REVERT_CASE == unhealthy ]]; then [[ "$(state_get unhealthy)" == 1.0 ]]; else ! state_has unhealthy || exit 1; fi; done' ':'
check "update revert that blocks: incomplete, then maintenance, then the result; a failed first write stops there" oc 'REVERT_PROBLEMS=x; state_set maintenance 3.0; state_set() { echo "$1" >> "$STATE_DIR/order"; [[ "$1" != "${full:-}" ]] || return 1; printf "%s\n" "$2" > "$STATE_DIR/$1"; }' 'for REVERT_CASE in incomplete unswitched; do rm -f "$STATE_DIR/order"; outcome_update_reverted why; [[ "$(tr "\n" " " < "$STATE_DIR/order")" == "incomplete maintenance last-result " ]]; done; full=incomplete; rm "$STATE_DIR/order" "$STATE_DIR/last-result"; outcome_update_reverted why; [[ "$(< "$STATE_DIR/order")" == incomplete && ! -e "$STATE_DIR/last-result" ]]' ':'
check "before the flip: nothing changed, no markers" oc "VERSION=3.0" 'outcome_nothing_changed "staging failed"' '[[ "$(state_get last-result)" == "failed 3.0 (staging failed), nothing changed" ]]; [[ "$(state_get alert)" == "update to 3.0 failed before install" ]]; { ! state_blocked || exit 1; }'
check "rollback, clean: installed/previous/skip move, incomplete cleared, no alert" oc "REVERT_CASE=clean REVERT_PROBLEMS=; state_set incomplete 1.0; state_set installed 2.0" 'outcome_rollback >/dev/null' '[[ "$(state_get installed)" == 1.0 ]]; [[ "$(state_get previous)" == 2.0 ]]; [[ "$(state_get skip)" == 2.0 ]]; { ! state_blocked || exit 1; }; [[ "$(state_get last-result)" == "manual rollback 2.0 -> 1.0" ]]; [[ ! -e "$STATE_DIR/alert" ]]'
check "rollback, finishing an incomplete one (same version): no skip" oc "REVERT_CASE=clean REVERT_PROBLEMS=; VERSION=1.0; state_set incomplete 1.0" 'outcome_rollback >/dev/null' '[[ "$(state_get last-result)" == "finished rollback to 1.0" ]]; { ! state_has skip || exit 1; }; { ! state_blocked || exit 1; }'
check "rollback killed after its first state write: skip already names the version rolled away from" oc "REVERT_CASE=clean REVERT_PROBLEMS=; state_set incomplete 1.0; state_set installed 2.0; n=0; state_set() { n=\$((n+1)); (( n < 2 )) || exit 137; printf '%s\n' \"\$2\" > \"\$STATE_DIR/\$1\"; }" '( outcome_rollback >/dev/null ) || true' '[[ "$(state_get skip)" == 2.0 ]]'
check "rollback, hook problem: switched, healthy, exit 1" oc "REVERT_CASE=problems REVERT_PROBLEMS='restart failed'" '{ ! outcome_rollback 2>/dev/null || exit 1; }' '[[ "$(state_get installed)" == 1.0 ]]; [[ "$(state_get last-result)" == "manual rollback 2.0 -> 1.0, with problems: restart failed" ]]; [[ "$(state_get alert)" == "manual rollback to 1.0: with problems" ]]; { ! state_has unhealthy || exit 1; }'
check "rollback, health check failed: switched and unhealthy marked" oc "REVERT_CASE=unhealthy REVERT_PROBLEMS='health check failed'" '{ ! outcome_rollback 2>/dev/null || exit 1; }' '[[ "$(state_get installed)" == 1.0 ]]; [[ "$(state_get unhealthy)" == 1.0 ]]; [[ "$(state_get last-result)" == "manual rollback 2.0 -> 1.0, UNHEALTHY: health check failed" ]]; [[ "$(state_get alert)" == "manual rollback to 1.0: UNHEALTHY" ]]'
check "rollback, problems and unhealthy: the same stderr line, exit 1" oc 'REVERT_PROBLEMS=x' 'for REVERT_CASE in problems unhealthy; do rc=0; err="$(outcome_rollback 2>&1 >/dev/null)" || rc=$?; [[ $rc == 1 && "$err" == "a: rolled back to 1.0, but x." ]]; done' ':'
check "rollback, incomplete: installed untouched, updates blocked" oc "REVERT_CASE=incomplete REVERT_PROBLEMS='switching back to 1.0 incomplete'; state_set installed 2.0" '{ ! outcome_rollback 2>/dev/null || exit 1; }' '[[ "$(state_get installed)" == 2.0 ]]; [[ "$(state_blocked)" == 1.0 ]]; [[ "$(state_get alert)" == "manual rollback to 1.0 INCOMPLETE" ]]'
check "rollback, nothing switched: installed untouched, not blocked" oc "REVERT_CASE=unswitched REVERT_PROBLEMS='no such version'; state_set installed 2.0" '{ ! outcome_rollback 2>/dev/null || exit 1; }' '[[ "$(state_get installed)" == 2.0 ]]; { ! state_blocked || exit 1; }; [[ "$(state_get last-result)" == "manual rollback to 1.0 FAILED (no such version); 2.0 still live" ]]; [[ "$(state_get alert)" == "manual rollback to 1.0 FAILED" ]]'
check "rollback, retry that changed nothing: stays blocked" oc "REVERT_CASE=unswitched REVERT_PROBLEMS='no such version'; state_set incomplete 1.0" '{ ! outcome_rollback 2>/dev/null || exit 1; }' '[[ "$(state_blocked)" == 1.0 ]]; [[ "$(state_get alert)" == "manual rollback to 1.0 still INCOMPLETE" ]]'
check "recheck: passes again clears unhealthy, still failing keeps it" oc "state_set unhealthy 1.0; HEALTHY=1" 'outcome_recheck 1.0' '{ ! state_has unhealthy || exit 1; }; [[ "$(state_get alert)" == "1.0 healthy again" ]]; HEALTHY=0; state_set unhealthy 1.0; outcome_recheck 1.0; state_has unhealthy; [[ "$(state_get last-result)" == "still UNHEALTHY: 1.0 fails"* ]]'
}
rm -rf "$T/oc"

section "state write policy: the transaction phase decides what a failed write does"
# wp PHASE CALL: CALL with a write (skip) and a removal (held) that fail, a
# directory in the way, also as root; prints log lines, alerts, then rc and
# phase. PHASE "-" leaves TXN_PHASE unset.
wp() {
    bash -c "set -Eeuo pipefail; STATE_DIR='$T/wp'; rm -rf \"\$STATE_DIR\"; mkdir -p \"\$STATE_DIR/skip.tmp\" \"\$STATE_DIR/held\" \"\$STATE_DIR/last-result.tmp\"
        . '$here/../lib/state.sh'; . '$here/../lib/outcome.sh'; . '$here/../lib/transaction.sh'
        log() { echo \"log \$*\"; }; notify() { echo \"alert \$1|\$2\"; }
        APP=a; unset TXN_PHASE; [[ $1 == - ]] || TXN_PHASE=$1
        STATE_ON_DISK='the new files'
        rc=0; $2 || rc=\$?; echo \"rc \$rc \${TXN_PHASE:-unset}\""
}
# alerted VERB NAME [LOST]: what an alerted failure prints, up to the rc line.
alerted() {
    printf '%s\n' "log err event=state-write-failed marker=$2 live=the new files recorded=none" \
        "alert state write FAILED for a, the new files is on disk|relrotate could not $1 $2 in $T/wp (full or read-only filesystem?). On disk: the new files. The state says nothing.${3:-} Fix the filesystem, check what runs, then run: relrotate adopt a <version> (the version that is live)." \
        "rc 1 done"
}
for p in - pre; do
    ph="$p"; [[ "$p" != - ]] || ph="unset"
    check "phase $ph: a failed write and removal are logged, rc 1, no alert" test \
        "$(wp "$p" 'state_write skip 1.0'; wp "$p" 'state_remove held')" = \
        "$(printf 'log err event=state-write-failed marker=%s\nrc 1 %s\n' skip "$ph" held "$ph")"
done
for p in switched "done"; do
    check "phase $p: logged and alerted with what is on disk, rc 1" test \
        "$(wp "$p" 'state_write skip 1.0'; wp "$p" 'state_remove held')" = "$(alerted write skip; alerted remove held)"
done
check "commit_result alerts in pre too, with the result that was not recorded" test \
    "$(wp pre 'commit_result lost')" = "$(alerted write last-result ' Not recorded: lost.')"
rm -rf "$T/wp"

section "marks module: which event clears which mark, the rollback target"
# mk 'setup' 'asserts': fresh STATE_DIR; $all sets every failure mark, left
# prints the ones still set; die prints its message and exits 1. The rollback
# checks feed rollback_target into outcome_rollback (a clean revert), as
# cmd_rollback does.
mk() {
    bash -c "set -Eeuo pipefail; STATE_DIR='$T/mk'; rm -rf \"\$STATE_DIR\"; mkdir -p \"\$STATE_DIR\"
        . '$here/../lib/state.sh'; . '$here/../lib/marks.sh'; . '$here/../lib/outcome.sh'
        log() { :; }; commit_result() { state_set last-result \"\$1\"; }; notify() { :; }
        die() { shift; echo \"\$*\"; exit 1; }
        left() { local m o=''; for m in incomplete maintenance unhealthy failed-notified skip; do if state_has \$m; then o+=\"\$m \"; fi; done; echo \"\${o% }\"; }
        APP=a REVERT_CASE=clean REVERT_PROBLEMS=
        $1; $2"
}
# shellcheck disable=SC2016  # expands in the child shell
all='for m in incomplete maintenance unhealthy failed-notified skip; do state_set $m 9; done'
# shellcheck disable=SC2016  # expands in the child shell
{
check "marks: updated leaves incomplete and skip" mk "$all" 'marks_clear updated; [[ "$(left)" == "incomplete skip" ]]'
check "marks: rolled-back leaves unhealthy (set_health owns it) and skip" mk "$all" 'marks_clear rolled-back; [[ "$(left)" == "unhealthy skip" ]]'
check "marks: adopted leaves only skip" mk "$all" 'marks_clear adopted; [[ "$(left)" == skip ]]'
check "marks: history clears only failed-notified" mk "$all" 'marks_clear history; [[ "$(left)" == "incomplete maintenance unhealthy skip" ]]'
check "marks: unskip clears only skip" mk "$all" 'marks_clear unskip; [[ "$(left)" == "incomplete maintenance unhealthy failed-notified" ]]'
check "marks: reverted clears maintenance and its alert key (#160)" mk "$all" 'marks_clear reverted; [[ "$(left)" == "incomplete unhealthy skip" ]]'
check "marks: an unknown event returns 2 and clears nothing" mk "$all" 'rc=0; marks_clear bogus 2>/dev/null || rc=$?; [[ $rc == 2 && "$(left)" == "incomplete maintenance unhealthy failed-notified skip" ]]'
check "target: incomplete wins over previous" mk 'state_set incomplete 1.0; state_set previous 2.0' 'rollback_target 2.5; [[ "$VERSION $OLD_VERSION" == "2.5 1.0" ]]'
check "target: incomplete with maintenance leaves the failed release (#150)" mk 'state_set incomplete 1.0; state_set maintenance 3.0; state_set previous 2.0' 'rollback_target 1.0; [[ "$VERSION $OLD_VERSION" == "3.0 1.0" ]]'
check "target: incomplete naming the failed release goes to installed instead (#149)" mk 'state_set incomplete 3.0; state_set maintenance 3.0; state_set installed 2.0' 'rollback_target 3.0; [[ "$VERSION $OLD_VERSION" == "3.0 2.0" ]]'
check "target: incomplete with the live version unknown still retries" mk 'state_set incomplete 1.0' 'rollback_target ""; [[ "$VERSION|$OLD_VERSION" == "|1.0" ]]'
check "target: maintenance goes from the release back to the recorded version" mk 'state_set maintenance 3.0; state_set installed 2.0; state_set previous 1.0' 'rollback_target ""; [[ "$VERSION $OLD_VERSION" == "3.0 2.0" ]]'
check "target: maintenance with the release still live goes to the recorded version (#149)" mk 'state_set maintenance 3.0; state_set installed 2.0; state_set previous 1.0' 'rollback_target 3.0; [[ "$VERSION $OLD_VERSION" == "3.0 2.0" ]]'
check "target: maintenance with no recorded version dies, even with a live one" mk 'state_set maintenance 3.0' '[[ "$(rollback_target 3.0)" == "a: no installed version recorded" ]]'
check "target: otherwise previous" mk 'state_set previous 1.0' 'rollback_target 2.0; [[ "$VERSION $OLD_VERSION" == "2.0 1.0" ]]'
check "target: nothing recorded dies" mk ':' '[[ "$(rollback_target 2.0)" == "a: no previous version recorded" ]]'
check "rollback to previous: the version left is skipped, failure marks cleared" mk "$all; state_clear incomplete maintenance skip; state_set installed 2.0; state_set previous 1.0" 'rollback_target 2.0; outcome_rollback >/dev/null; [[ "$(state_get installed) $(state_get previous) $(left) $(state_get skip)" == "1.0 2.0 skip 2.0" ]]'
check "rollback to previous, NO_SKIP=1: nothing skipped" mk 'state_set installed 2.0; state_set previous 1.0; NO_SKIP=1' 'rollback_target 2.0; outcome_rollback >/dev/null; [[ "$(state_get installed) $(state_get previous) [$(left)]" == "1.0 2.0 []" ]]'
check "rollback from maintenance: the release is skipped, maintenance cleared, previous kept (#147)" mk 'state_set maintenance 3.0; state_set installed 2.0; state_set previous 1.0' 'rollback_target 2.0; outcome_rollback >/dev/null; [[ "$(state_get installed) $(state_get previous) $(left) $(state_get skip)" == "2.0 1.0 skip 3.0" ]]'
check "a second rollback after leaving maintenance goes to previous, not the failed release (#147)" mk 'state_set maintenance 3.0; state_set installed 2.0; state_set previous 1.0' 'rollback_target 2.0; outcome_rollback >/dev/null; rollback_target 2.0; [[ "$VERSION $OLD_VERSION" == "2.0 1.0" ]]'
check "rollback from maintenance, NO_SKIP=1: nothing skipped" mk 'state_set maintenance 3.0; state_set installed 2.0; NO_SKIP=1' 'rollback_target 2.0; outcome_rollback >/dev/null; [[ "$(state_get installed) [$(left)]" == "2.0 []" ]]'
check "rollback finishing an incomplete one: no skip, unblocked" mk 'state_set incomplete 1.0; state_set installed 1.0; state_set previous 0.9' 'rollback_target 1.0; outcome_rollback >/dev/null; [[ "$(state_get installed) $(state_get previous) [$(left)]" == "1.0 0.9 []" && "$(state_get last-result)" == "finished rollback to 1.0" ]]'
check "retry of an interrupted rollback from maintenance skips the release, previous kept (#150)" mk 'state_set incomplete 2.0; state_set maintenance 3.0; state_set installed 2.0; state_set previous 1.0' 'rollback_target 2.0; outcome_rollback >/dev/null; [[ "$(state_get installed) $(state_get previous) $(left) $(state_get skip)" == "2.0 1.0 skip 3.0" ]]'
check "  with NO_SKIP=1: nothing skipped" mk 'state_set incomplete 2.0; state_set maintenance 3.0; state_set installed 2.0; NO_SKIP=1' 'rollback_target 2.0; outcome_rollback >/dev/null; [[ "$(state_get installed) [$(left)]" == "2.0 []" ]]'
# A newer release (3.1) tried under maintenance for 3.0, then rolled back.
newer='state_set maintenance 3.0; state_set installed 2.0; VERSION=3.1 OLD_VERSION=2.0'
back='REVERT_CASE=clean REVERT_PROBLEMS=; rollback_target 2.0; outcome_rollback >/dev/null; [[ "$(state_get installed) $(state_get skip)" == "2.0 3.1" ]]'
check "rollback after a newer release's incomplete revert skips that release (#163)" mk "$newer; REVERT_CASE=incomplete REVERT_PROBLEMS=partly" "outcome_update_reverted why; $back"
check "  after a revert that switched nothing, too (#163)" mk "$newer; REVERT_CASE=unswitched REVERT_PROBLEMS=failed" "outcome_update_reverted why; $back"
check "  without maintenance, neither sets it (#163)" mk 'VERSION=3.1 OLD_VERSION=2.0; REVERT_PROBLEMS=x' 'for REVERT_CASE in incomplete unswitched; do outcome_update_reverted why; ! state_has maintenance || exit 1; done'
# The maintenance questions, state by state. Columns: the maintenance mark,
# installed, ON_SECURITY_FAILURE, whether the version asked about is a security
# release (- is unset); then what each answers: maint_active and maint_recorded
# print or "no", the rest are y/n for version 3.0. 3.1 is never "the release".
while read -ra row; do
    mark="${row[0]}" installed="${row[1]}" onfail="${row[2]}" security="${row[3]}" want="${row[*]:4}"
    set='release_is_security() { [[ $security == y ]]; }'
    set+="; security=$security ON_SECURITY_FAILURE=$onfail"
    [[ "$mark" == - ]] || set+="; state_set maintenance $mark"
    [[ "$installed" == - ]] || set+="; state_set installed $installed"
    check "maint: mark=$mark installed=$installed $onfail security=$security -> $want" mk "$set" \
        'p() { local o; if o="$("$@")"; then echo "${o:-y}"; else echo "${o:-no}"; fi; }
         got="$(echo $(p maint_active) $(p maint_recorded) $(p maint_is_retry 3.0) $(p maint_wants_page 3.0) $(p maint_keeps_previous 3.0) $(p maint_blocks_ok))"
         [[ "$got" == "'"$want"'" ]] || { echo "got $got"; exit 1; }
         ! maint_is_retry 3.1 && ! maint_keeps_previous 3.1'
done <<'TABLE'
-   2.0 maintenance n no  no  no no no no
-   2.0 maintenance y no  no  no y  no no
-   2.0 rollback    y no  no  no no no no
3.0 2.0 maintenance n 3.0 2.0 y  y  y  y
3.0 2.0 rollback    y 3.0 2.0 y  no y  y
3.0 -   maintenance n 3.0 no  y  y  y  y
TABLE
}
rm -rf "$T/mk"

section "notify adapters and policy"
# Each adapter builds its payload; the secret never leaves via the arguments.
printf 'https://d.example/SECRETD\n' > "$T/etc/n-d"; printf 'TOKT\n42\n' > "$T/etc/n-t"
printf 'https://n.example/SECRETN\n' > "$T/etc/n-n"; printf 'http://10.0.0.1/SECRETW\n' > "$T/etc/n-w"
check "discord payload" test "$(nt "notify_discord '$T/etc/n-d' ti bo; printf '%s %s' \"\$NOTIFY_URL\" \"\$NOTIFY_DATA\"")" = \
    'https://d.example/SECRETD {"content":"[relrotate] ti\nbo","allowed_mentions":{"parse":[]}}'
check "telegram payload" test "$(nt "notify_telegram '$T/etc/n-t' ti bo; printf '%s %s' \"\$NOTIFY_URL\" \"\$NOTIFY_DATA\"")" = \
    'https://api.telegram.org/botTOKT/sendMessage {"chat_id":"42","text":"[relrotate] ti\nbo","disable_web_page_preview":true}'
check "ntfy payload: plain body, Title header" test "$(nt "notify_ntfy '$T/etc/n-n' ti bo; printf '%s|%s|%s|%s' \"\$NOTIFY_URL\" \"\$NOTIFY_DATA\" \"\$NOTIFY_CTYPE\" \"\${NOTIFY_HDR[*]}\"")" = \
    'https://n.example/SECRETN|bo|text/plain; charset=utf-8|-H Title: [relrotate] ti'
check "webhook payload" test "$(nt "notify_webhook '$T/etc/n-w' ti bo; printf '%s %s' \"\$NOTIFY_URL\" \"\$NOTIFY_DATA\"")" = \
    'http://10.0.0.1/SECRETW {"source":"relrotate","host":"h","app":"a","title":"ti","body":"bo"}'
# the cut marker adds 28 characters ("\n[cut; see relrotate status]")
check "discord text: 1900 stays, 1901 is cut to 1898" test "$(nt "notify_discord '$T/etc/n-d' ti \"\$(x 1885)\"; jq -r .content <<<\"\$NOTIFY_DATA\" | wc -c")" = 1901 \
    -a "$(nt "notify_discord '$T/etc/n-d' ti \"\$(x 1886)\"; jq -r .content <<<\"\$NOTIFY_DATA\" | wc -c")" = 1899
check "telegram text is cut like discord" test "$(nt "notify_telegram '$T/etc/n-t' ti \"\$(x 3000)\"; jq -r .text <<<\"\$NOTIFY_DATA\" | wc -c")" = 1899
check "ntfy body: 3500 stays, 3501 is cut to 3470 plus marker" test "$(nt "notify_ntfy '$T/etc/n-n' ti \"\$(x 3500)\"; echo \${#NOTIFY_DATA}")" = 3500 \
    -a "$(nt "notify_ntfy '$T/etc/n-n' ti \"\$(x 3501)\"; echo \${#NOTIFY_DATA}")" = 3498
check "webhook body: 60000 stays, 60001 is cut to 59970 plus marker" test "$(nt "notify_webhook '$T/etc/n-w' ti \"\$(x 60000)\"; jq -r '.body|length' <<<\"\$NOTIFY_DATA\"")" = 60000 \
    -a "$(nt "notify_webhook '$T/etc/n-w' ti \"\$(x 60001)\"; jq -r '.body|length' <<<\"\$NOTIFY_DATA\"")" = 59998
reset_logs
nt "send_chat discord '$T/etc/n-d' ti bo; send_chat telegram '$T/etc/n-t' ti bo; send_chat ntfy '$T/etc/n-n' ti bo; send_chat webhook '$T/etc/n-w' ti bo" >/dev/null
check "send_chat: all four kinds reach curl, webhook over http too" test "$(grep -c -- '--config -' "$T/log/curl")" = 4 -a "$(grep -c 'url = ' "$T/log/curl-config")" = 4
check "send_chat: no secret in the curl arguments" bash -c "! grep -qE 'SECRET|TOKT' '$T/log/curl'"
check "send_chat: --proto =http,https for the http webhook only" test "$(grep -c -- '--proto =http,https' "$T/log/curl")" = 1
reset_logs
check "webhook: http:// is accepted" test "$(nt "send_chat webhook '$T/etc/n-w' ti bo && echo ok" 2>/dev/null)" = ok
check "send_chat leaves no URL, token or text behind in the shell" test "$(nt "send_chat webhook '$T/etc/n-w' ti bo; send_chat telegram '$T/etc/n-t' ti bo; echo \"[\${NOTIFY_URL:-}\${NOTIFY_DATA:-}\${NOTIFY_TEXT:-}]\"" 2>/dev/null)" = '[]'
printf 'http://d.example/SECRETD\n' > "$T/etc/n-dh"; printf 'http://n.example/SECRETN\n' > "$T/etc/n-nh"
for k in discord ntfy; do
    reset_logs
    out="$(nt "send_chat $k '$T/etc/n-${k::1}h' ti bo || echo refused")"
    check "$k: http:// is refused, nothing sent, no secret in the message" bash -c "grep -q 'notify URL must be https' <<<\"\$1\" && grep -q refused <<<\"\$1\" && ! grep -q SECRET <<<\"\$1\" && test ! -e '$T/log/curl'" _ "$out"
done
# The payload goes to curl on stdin, not in its arguments, byte for byte.
printf 'a "q" \\ back\nline2\ttab \303\251 \342\202\254 PAYLOADWORD\n' > "$T/nasty"
rm -f "$T/body-expect"
for k in discord telegram ntfy webhook; do
    reset_logs
    nt "B=\"\$(cat '$T/nasty'; printf x)\"; B=\"\${B%x}\"; notify_$k '$T/etc/n-${k::1}' ti \"\$B\"; printf '%s' \"\$NOTIFY_DATA\" > '$T/body-expect'; send_chat $k '$T/etc/n-${k::1}' ti \"\$B\"" >/dev/null
    check "$k: the bytes curl is given as the body are the payload's" cmp -s "$T/body-expect" "$T/log/body-last"
    [[ "$k" != ntfy ]] || check "ntfy: the Title header is in the config, not in the arguments" bash -c "grep -qxF 'header = \"Title: [relrotate] ti\"' '$T/log/curl-config' && ! grep -q Title '$T/log/curl'"
    [[ "$k" != ntfy ]] || check "ntfy: the plain body is the message as it was, quote, backslash, newlines, tab, non-ASCII" cmp -s "$T/nasty" "$T/log/body-last"
    check "$k: no payload text and no chat id in the curl arguments" bash -c "! grep -qE 'PAYLOADWORD|chat_id|content|\"42\"|data-raw' '$T/log/curl'"
done
reset_logs
nt "timeout() { echo \"\$1\" >> '$T/log/timeout'; shift; \"\$@\"; }; MAIL_TO=a@b SENDMAIL='$T/bin/sendmail'; send_chat discord '$T/etc/n-d' ti bo; send_mail ti bo f" >/dev/null
check "a chat send and a mail send each get 20 s" test "$(tr '\n' ' ' < "$T/log/timeout")" = "20 20 "
check "curl's own limits stay inside it" bash -c "grep -q -- '--connect-timeout 10 --max-time 18' '$T/log/curl'"
# The policy is decided in one place: notify and update-all both ask it.
pol() { nt "NOTIFY_POLICY=$1; deliver() { echo \"deliver:\$2\"; }; spool_append() { echo \"queue:\$2\"; }; notify s1 b info; notify s2 b alert" 2>/dev/null | grep -E '^(deliver|queue)' | tr '\n' ' '; }
check "policy each: both sent" test "$(pol each)" = "deliver:b deliver:b "
check "policy failures: info queued, alert sent" test "$(pol failures)" = "queue:s1 deliver:b "
check "policy digest: both queued" test "$(pol digest)" = "queue:s1 queue:s2 "
check "update-all runs a digest unless policy is each" test "$(nt "NOTIFY_POLICY=each; notify_digest_wanted && echo y; NOTIFY_POLICY=failures; notify_digest_wanted && echo y")" = y
# notify_digest_due: the policy keeps a summary, or events are queued (queue or batch) under any policy.
due() { nt "STATE_ROOT='$T/due'; rm -rf \"\$STATE_ROOT\"; mkdir -p \"\$STATE_ROOT\"; $2; NOTIFY_POLICY=$1; notify_digest_due && echo due || echo idle"; }
# shellcheck disable=SC2016  # the snippets expand in the nt shell
for p in each failures digest; do
    want=due; [[ "$p" != each ]] || want=idle
    check "notify_digest_due, $p, nothing queued: $want" test "$(due "$p" :)" = "$want"
    check "notify_digest_due, $p, a queue: due" test "$(due "$p" 'echo x > "$STATE_ROOT/.outbox"')" = due
    check "notify_digest_due, $p, a batch: due" test "$(due "$p" 'printf "%s\n" -- x > "$STATE_ROOT/.outbox.batch"')" = due
done
# A queue that cannot be written: full filesystem (the open works, the write fails), or no line to write.
unq() { nt "NOTIFY_POLICY=digest; deliver() { echo \"deliver:\$2\"; }; $1; notify s b alert"; }
out="$(unq 'spool_file() { echo /dev/full; }')"
check "digest, the queue write fails: sent at once, and logged" bash -c "grep -qx deliver:b <<<\"\$1\" && grep -q 'level=warning.*could not queue' <<<\"\$1\"" _ "$out"
check "digest, the queue line cannot be built: sent at once" grep -qx deliver:b <<<"$(unq 'jq() { return 1; }')"
echo 'MAIL_TO=root@example.net' > "$T/etc/relrotate.conf"

section "spool module"
# sp SCRIPT: only common.sh and spool.sh, errexit off (as under update-all), in a state dir of its own.
sp() { bash -c "set -uo pipefail; . '$here/../lib/common.sh'; . '$here/../lib/spool.sh'; STATE_ROOT='$T/sp'; APP=u; cd '$T/sp'; $1" 2>/dev/null; }
sp_fresh() { rm -rf "$T/sp"; mkdir -p "$T/sp"; }
sp_fresh
# shellcheck disable=SC2016  # expands in the child shell
check "append, claim: the queue moves into the batch" test "$(sp 'spool_append info s1 b1 && spool_append alert s2 b2 && spool_claim; echo "$?:$SPOOL_N:$(wc -c < .outbox):$(head -n1 .outbox.batch):$(spool_pending mail | jq -r .subject | tr "\n" " ")"')" = "0:2:0:--:s1 s2 "
# shellcheck disable=SC2016
check "ack: only that destination moves on, and the count is in the batch" test "$(sp 'spool_claim && spool_ack "discord:/a b" 1 && spool_claim; echo "$?:$SPOOL_N:$(spool_pending "discord:/a b" | jq -r .subject):$(spool_pending mail | wc -l):$(head -n1 .outbox.batch)"')" = "0:2:s2:2:1 discord:/a b"
# shellcheck disable=SC2016
check "claim again: new events join behind the counts" test "$(sp 'spool_append info s3 b && spool_claim; echo "$SPOOL_N:$(spool_pending "discord:/a b" | jq -r .subject | tr "\n" " ")"')" = "3:s2 s3 "
# shellcheck disable=SC2016
check "finish: kept, rc 1, while a destination lacks events" test "$(sp 'spool_claim && spool_ack mail 3 && { spool_finish mail "discord:/a b"; echo "$?:$(spool_events | wc -l)"; }')" = "1:3"
# shellcheck disable=SC2016
check "finish: removed once every current one has all, with nothing left over" test "$(sp 'spool_claim && spool_ack "discord:/a b" 3 && { spool_finish mail "discord:/a b"; echo "$?:$(compgen -G ".outbox*" | tr "\n" " ")"; }')" = "0:.outbox "
sp_fresh
# shellcheck disable=SC2016
check "finish: a trim lowers the counts with the lines, in one write" test "$(sp 'DIGEST_KEEP=2; for i in 1 2 3 4; do spool_append info s$i b; done; spool_claim && spool_ack a 3 && spool_ack b 1 && { spool_finish a b; spool_claim; echo "$SPOOL_N:${SPOOL_GOT[a]}:${SPOOL_GOT[b]}:$(spool_pending b | jq -r .subject | tr "\n" " ")"; }')" = "2:1:0:s3 s4 "
sp_fresh
# shellcheck disable=SC2016
check "ack that cannot be saved: rc 1, the batch as it was, no tmp file left" test "$(sp 'spool_append info s1 b && spool_claim && cp .outbox.batch before && ln -s /dev/full .outbox.batch.tmp && { spool_ack mail 1; echo "$?:$(cmp .outbox.batch before && echo same):$(compgen -G ".*.tmp")"; }')" = "1:same:"
sp_fresh
# shellcheck disable=SC2016
check "a batch without the -- line is unreadable, not empty: kept, the queue untouched" test "$(sp 'spool_append info s1 b; echo junk > .outbox.batch; spool_claim; echo "$?:$SPOOL_ERR:$(cat .outbox.batch):$(wc -l < .outbox)"')" = "2:batch:junk:1"
sp_fresh
# shellcheck disable=SC2016
check "claim while another holds the lock: busy" test "$(flock "$T/sp/.digest.lock" bash -c ". '$here/../lib/common.sh'; . '$here/../lib/spool.sh'; STATE_ROOT='$T/sp'; spool_claim; echo \"\$?:\$SPOOL_ERR\"")" = 2:busy
rm -rf "$T/sp"

harness_report
