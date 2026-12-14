#!/usr/bin/env bash
# The state module and a state directory that cannot be written.
# Run alone: bash tests/areas/NAME.sh; all areas: tests/run.sh [AREA...]
# shellcheck source=tests/harness.sh
. "$(dirname "$0")/../harness.sh"

section "state module"
st() { bash -c "set -Eeuo pipefail; STATE_DIR='$T/st'; . '$here/../lib/state.sh'; $1"; }
rm -rf "$T/st"; mkdir -p "$T/st"
# shellcheck disable=SC2016  # expands in the child shell
check "state: nothing set -> not blocked, no held, empty get" st '{ ! state_blocked || exit 1; }; { ! state_has held || exit 1; }; [[ -z "$(state_get held)" ]]'
# shellcheck disable=SC2016  # expands in the child shell
check "state: state_set writes the value, leaves no .tmp" st 'state_set skip 1.2.3; [[ "$(state_get skip)" == 1.2.3 ]]; [[ -z "$(ls "$STATE_DIR"/*.tmp 2>/dev/null)" ]]'
# shellcheck disable=SC2016  # expands in the child shell
check "state: incomplete blocks and names the version; held and unhealthy answer too" st 'state_set incomplete 1.0.0; state_set held why; state_set unhealthy 1.1.0; [[ "$(state_blocked)" == 1.0.0 ]]; state_has held; [[ "$(state_get unhealthy)" == 1.1.0 ]]'
# shellcheck disable=SC2016  # expands in the child shell
check "state: state_clear removes markers, absent ones are fine" st 'state_clear incomplete held nothing-here; { ! state_blocked || exit 1; }; { ! state_has held || exit 1; }; state_has unhealthy'
# shellcheck disable=SC2016  # expands in the child shell
check "state: a failed write returns 1 and leaves no .tmp (#214)" st 'trap "" XFSZ; { ! ( ulimit -f 0; state_set skip x ) || exit 1; }; [[ -z "$(ls "$STATE_DIR"/*.tmp 2>/dev/null)" ]]'
# shellcheck disable=SC2016  # expands in the child shell
check "state: a directory at NAME fails the write (#214)" st 'mkdir "$STATE_DIR/previous"; { ! state_set previous x || exit 1; }; [[ -z "$(ls -A "$STATE_DIR/previous")" && ! -e "$STATE_DIR/previous.tmp" ]]'
# shellcheck disable=SC2016  # expands in the child shell
check "state: a directory at NAME is not set, get prints nothing and returns 0 (#228)" st 'mkdir "$STATE_DIR/held"; { ! state_has held || exit 1; }; [[ -z "$(state_get held)" ]]; state_get held'
web_install_old; web_recipe minor api-digest; mkdir -p "$T/state/web/installed" "$T/state/web/held"
rc=0; out="$("$RR" status web 2>&1)" || rc=$?
check "status with a directory in place of installed and held: exit 0, no cat error, not held (#228)" bash -c "[[ $rc == 0 ]] && ! grep -qE 'Is a directory|^held' <<<\"\$1\"" _ "$out"
rm -rf "$T/st" "$T/state/web"

section "state dir unwritable after the flip"
mkdir -p "$T/quadlet"; ctr_recipe
if [[ "$(id -u)" == 0 ]]; then echo "  (skipping: root ignores directory modes)"; else
reset_logs; web_install_old; web_recipe minor api-digest
{ cat "$T/etc/apps.d/web.conf"; echo "post_flip() { chmod 555 '$T/state/ws'; }"; } > "$T/etc/apps.d/ws.conf"
rm -rf "$T/state/ws"; "$RR" adopt ws 1.2.3 >/dev/null
rc=0; out="$("$RR" update ws 2>&1)" || rc=$?
chmod 755 "$T/state/ws"
check "commit-time state write fails: update exits 1" test "$rc" = 1
check "  logs event=state-write-failed with the versions" grep -q 'event=state-write-failed.*live=1.3.0.*recorded=1.2.3' <<<"$out"
check "  alerts: which version is live, what the state says, adopt" bash -c "grep -q 'state write FAILED' '$T/log/mail' && grep -q 'relrotate adopt ws' '$T/log/mail' && grep -q 'state says 1.2.3' '$T/log/mail'"
check "  the new version is what is live" test "$(readlink "$T/www/demo")" = "$T/www/demo-releases/1.3.0"
check "  the state still names 1.2.3" test "$(cat "$T/state/ws/installed")" = 1.2.3
reset_logs; ctr_fresh
{ cat "$T/etc/apps.d/ctr.conf"; echo "post_flip() { touch '$T/fail-reload'; chmod 555 '$T/state/ctrw'; return 1; }"; } > "$T/etc/apps.d/ctrw.conf"
rm -rf "$T/state/ctrw"; "$RR" adopt ctrw 1.2.3 >/dev/null
rc=0; out="$("$RR" update ctrw 2>&1)" || rc=$?
chmod 755 "$T/state/ctrw"
check "revert: the incomplete marker cannot be written: exit 1" test "$rc" = 1
check "  logged and alerted" bash -c "grep -q 'event=state-write-failed' <<<\"\$1\" && grep -q 'state write FAILED' '$T/log/mail'" _ "$out"
rm -rf "$T/state/ws" "$T/state/ctrw" "$T/etc/apps.d/ws.conf" "$T/etc/apps.d/ctrw.conf"
reset_logs; ctr_fresh; "$RR" update ctr >/dev/null 2>&1; : > "$T/log/mail"
echo "on_rollback() { chmod 555 '$T/state/ctr'; }" >> "$T/etc/apps.d/ctr.conf"
touch "$T/fail-reload"
rc=0; out="$("$RR" rollback ctr 2>&1)" || rc=$?
chmod 755 "$T/state/ctr"; rm -f "$T/fail-reload"
check "incomplete rollback, the incomplete marker cannot be written: exit 1" test "$rc" = 1
check "  logs event=state-write-failed for it" grep -q 'event=state-write-failed.*marker=incomplete.*recorded=1.3.0' <<<"$out"
check "  alerts: state write failed, adopt" bash -c "grep -q 'state write FAILED' '$T/log/mail' && grep -q 'relrotate adopt ctr' '$T/log/mail'"
reset_logs; web_install_old; web_recipe minor api-digest
echo "post_flip() { chmod 555 '$T/state/web'; kill -TERM \$\$; sleep 0.1; }" >> "$T/etc/apps.d/web.conf"
rc=0; out="$("$RR" update web 2>&1)" || rc=$?
chmod 755 "$T/state/web"
check "TERM after the flip, state dir unwritable: still exits 143 (#173)" test "$rc" = 143
check "  logs event=state-write-failed once, for incomplete" test "$(grep -c 'event=state-write-failed' <<<"$out"):$(grep -c 'event=state-write-failed.*marker=incomplete.*recorded=none' <<<"$out")" = 1:1
check "  one alert, saying what may be on disk; no INTERRUPTED mail" bash -c "[[ \$(grep -c '^Subject:.*state write FAILED for web, 1.3.0 or a mix of it with 1.2.3 is on disk' '$T/log/mail') == 1 ]] && ! grep -q INTERRUPTED '$T/log/mail'"
# The signal above arrives in a hook, where errexit is off; between two health
# attempts it is on, and a failing cleanup must not turn 143 into 1.
reset_logs; web_install_old; web_recipe minor api-digest; touch "$T/unhealthy"
echo "sleep() { chmod 555 '$T/state/web'; kill -TERM \$\$; command sleep 0.1; }" >> "$T/etc/apps.d/web.conf"
rc=0; "$RR" update web >/dev/null 2>&1 || rc=$?
chmod 755 "$T/state/web"; rm -f "$T/unhealthy"
check "  the same with errexit on: still 143" test "$rc" = 143
fi
# A directory in place of NAME.tmp fails that one state write, also as root.
# The earlier writes succeed, so each of rollback's writes gets its turn.
for m in skip installed previous unhealthy last-result; do
    web_on_new
    echo "on_rollback() { mkdir '$T/state/web/$m.tmp'; }" >> "$T/etc/apps.d/web.conf"
    [[ "$m" != unhealthy ]] || touch "$T/unhealthy"
    rc=0; out="$("$RR" rollback web 2>&1)" || rc=$?
    rm -f "$T/unhealthy"
    check "rollback, the $m write fails: exit 1, logged" bash -c "[[ $rc == 1 ]] && grep -q 'event=state-write-failed.*marker=$m.*live=1.2.3' <<<\"\$1\"" _ "$out"
    check "  alerted: 1.2.3 is on disk, adopt" bash -c "grep -q 'state write FAILED for web, 1.2.3 is on disk' '$T/log/mail' && grep -q 'relrotate adopt web' '$T/log/mail'"
done
# A directory in place of a marker fails that one removal, also as root (#175).
# After an update (HOOK-END true) or its revert (false): HOOK-END MARKER LIVE
while read -r end m live; do
    reset_logs; web_install_old; web_recipe minor api-digest
    echo "post_flip() { mkdir '$T/state/web/$m'; $end; }" >> "$T/etc/apps.d/web.conf"
    rc=0; out="$("$RR" update web 2>&1)" || rc=$?
    check "update ($end), removing $m fails: exit 1, logged (#175)" bash -c "[[ $rc == 1 ]] && grep -q 'event=state-write-failed.*marker=$m.*live=$live ' <<<\"\$1\"" _ "$out"
    check "  alerted: $live is on disk, adopt" bash -c "grep -q 'state write FAILED for web, $live is on disk' '$T/log/mail' && grep -q 'could not remove $m ' '$T/log/mail' && grep -q 'relrotate adopt web' '$T/log/mail'"
done <<'END'
true unhealthy 1.3.0
true failed-notified 1.3.0
false unhealthy 1.2.3
false failed-notified 1.2.3
END
for m in incomplete unhealthy failed-notified; do
    web_on_new
    echo "on_rollback() { mkdir '$T/state/web/$m'; }" >> "$T/etc/apps.d/web.conf"
    rc=0; out="$("$RR" rollback web 2>&1)" || rc=$?
    check "rollback, removing $m fails: exit 1, logged (#175)" bash -c "[[ $rc == 1 ]] && grep -q 'event=state-write-failed.*marker=$m.*live=1.2.3 ' <<<\"\$1\"" _ "$out"
    check "  alerted: 1.2.3 is on disk, adopt" bash -c "grep -q 'state write FAILED for web, 1.2.3 is on disk' '$T/log/mail' && grep -q 'relrotate adopt web' '$T/log/mail'"
done
reset_logs; web_install_old; web_recipe minor api-digest; mkdir -p "$T/state/web"
echo 1.2.3 > "$T/state/web/unhealthy"
echo "healthcheck() { rm '$T/state/web/unhealthy'; mkdir '$T/state/web/unhealthy'; }" >> "$T/etc/apps.d/web.conf"
rc=0; out="$("$RR" update web 2>&1)" || rc=$?
check "recheck passes, removing unhealthy fails: exit 1, logged (#175)" bash -c "[[ $rc == 1 ]] && grep -q 'event=state-write-failed.*marker=unhealthy.*live=1.2.3 ' <<<\"\$1\"" _ "$out"
check "  alerted; nothing installed" bash -c "grep -q 'state write FAILED for web, 1.2.3 is on disk' '$T/log/mail' && [[ \$(readlink '$T/www/demo') == '$T/www/demo-releases/1.2.3' ]]"
# The recheck's last-result write, healthy again and still unhealthy (#177): HEALTHY RECORD
while read -r healthy record; do
    reset_logs; web_install_old; web_recipe minor api-digest; mkdir -p "$T/state/web/last-result.tmp"
    echo 1.2.3 > "$T/state/web/unhealthy"
    (( healthy )) || touch "$T/unhealthy"
    rc=0; out="$("$RR" update web 2>&1)" || rc=$?
    rm -f "$T/unhealthy"
    check "recheck (healthy=$healthy), the last-result write fails: exit 1, logged (#177)" bash -c "[[ $rc == 1 ]] && grep -q 'event=state-write-failed.*marker=last-result.*live=1.2.3 ' <<<\"\$1\"" _ "$out"
    check "  alerted, with the result that was not recorded; nothing installed" bash -c "grep -q 'state write FAILED for web, 1.2.3 is on disk' '$T/log/mail' && grep -qF 'Not recorded: $record' '$T/log/mail' && [[ \$(readlink '$T/www/demo') == '$T/www/demo-releases/1.2.3' ]]"
done <<'END'
1 healthy again: 1.2.3 passes its health check.
0 still UNHEALTHY: 1.2.3 fails its health check (checked
END
# The update outcomes' last-result write (#173): HOOK-END LIVE RECORD
while read -r end live record; do
    reset_logs; web_install_old; web_recipe minor api-digest
    echo "post_flip() { mkdir '$T/state/web/last-result.tmp'; $end; }" >> "$T/etc/apps.d/web.conf"
    rc=0; out="$("$RR" update web 2>&1)" || rc=$?
    check "update ($end), the last-result write fails: exit 1, logged" bash -c "[[ $rc == 1 ]] && grep -q 'event=state-write-failed.*marker=last-result.*live=$live' <<<\"\$1\"" _ "$out"
    check "  alerted, with the result that was not recorded" bash -c "grep -q 'state write FAILED for web, $live is on disk' '$T/log/mail' && grep -qF 'Not recorded: $record' '$T/log/mail'"
done <<'END'
true 1.3.0 updated 1.2.3 -> 1.3.0.
false 1.2.3 failed 1.3.0 (post_flip hook failed), rolled back to 1.2.3.
END
# TERM/INT (#173): each of the handler's writes alone. HOOK MARKER
while read -r hook m; do
    reset_logs; web_install_old; web_recipe minor api-digest; mkdir -p "$T/state/web"
    [[ "$m" != maintenance ]] || echo 1.3.0 > "$T/state/web/maintenance"
    echo "$hook() { mkdir '$T/state/web/$m.tmp'; kill -TERM \$\$; sleep 0.1; }" >> "$T/etc/apps.d/web.conf"
    rc=0; out="$("$RR" update web 2>&1)" || rc=$?
    check "TERM in $hook, the $m write fails: exit 143, logged once" test "$rc:$(grep -c 'event=state-write-failed' <<<"$out"):$(grep -c "event=state-write-failed.*marker=$m " <<<"$out")" = 143:1:1
    check "  one alert, no INTERRUPTED mail" bash -c "[[ \$(grep -c '^Subject:.*state write FAILED' '$T/log/mail') == 1 ]] && ! grep -q INTERRUPTED '$T/log/mail'"
done <<'END'
post_flip incomplete
post_flip maintenance
post_flip last-result
pre_update last-result
END
reset_logs; web_install_old; web_recipe minor api-digest
# shellcheck disable=SC2016  # $$ is written into the recipe literally
echo 'post_flip() { mkdir "$STATE_DIR/last-result.tmp"; }; notify() { [[ "$1" == "state write"* ]] || return 0; kill -TERM $$; sleep 0.1; }' >> "$T/etc/apps.d/web.conf"
rc=0; out="$("$RR" update web 2>&1)" || rc=$?
check "TERM during the state-write-failed alert: 143, logged once, nothing more recorded (#173)" \
    test "$rc:$(grep -c 'event=state-write-failed' <<<"$out"):$([[ -e "$T/state/web/incomplete" ]] && echo blocked || echo free)" = 143:1:free
rm -rf "$T/state/web"

# The release check's bookkeeping writes only log (#181). A directory at NAME.tmp fails the write.
jq --arg n "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
    'map(.published_at = (if .tag_name == "v1.3.0" then $n else "2020-01-01T00:00:00Z" end))' \
    "$T/releases.json" > "$T/rel-young.json"
for m in last-check waiting notified; do
    reset_logs; web_install_old; web_recipe minor api-digest; mkdir -p "$T/state/web/$m.tmp"
    [[ "$m" != waiting ]] || echo MIN_AGE_DAYS=3 >> "$T/etc/apps.d/web.conf"
    rel="$T/releases.json"; new=1.3.0
    [[ "$m" != waiting ]] || { rel="$T/rel-young.json"; new=1.2.4; }
    rc=0; out="$(STUB_RELEASES="$rel" "$RR" update web 2>&1)" || rc=$?
    check "the $m write fails: logged, exit 0 (#181)" bash -c "[[ $rc == 0 ]] && grep -q 'event=state-write-failed marker=$m\$' <<<\"\$1\"" _ "$out"
    check "  $new is installed and recorded" test "$(readlink "$T/www/demo"):$(cat "$T/state/web/installed")" = "$T/www/demo-releases/$new:$new"
    [[ "$m" != notified ]] || check "  the major-release mail says it repeats until notified can be written (#239)" \
        grep -q "Correction: relrotate could not record that it sent this alert, so it repeats on every run until $T/state/web/notified can be written\\." "$T/log/mail"
done
# The removals; a recipe rm() fails that one: MARKER CONTENT
while read -r m content; do
    reset_logs; web_install_old; web_recipe minor api-digest; mkdir -p "$T/state/web"
    echo "$content" > "$T/state/web/$m"
    echo "rm() { [[ \"\${*: -1}\" != */state/web/$m ]] || return 1; command rm \"\$@\"; }" >> "$T/etc/apps.d/web.conf"
    rc=0; out="$("$RR" update web 2>&1)" || rc=$?
    check "removing $m fails after the check: logged, exit 0 (#181)" bash -c "[[ $rc == 0 ]] && grep -q 'event=state-write-failed marker=$m\$' <<<\"\$1\"" _ "$out"
    check "  1.3.0 is installed" test "$(readlink "$T/www/demo")" = "$T/www/demo-releases/1.3.0"
done <<'END'
check-failed earlier failure
check-backoff 0 1
waiting 1.3.0 unknown
skip 1.2.4
END
reset_logs; web_install_old; web_recipe minor api-digest; "$RR" update web >/dev/null 2>&1
mkdir "$T/state/web/last-result.tmp"
rc=0; out="$("$RR" update web 2>&1)" || rc=$?
check "up to date, the 'last-result ok' write fails: logged, exit 0 (#181)" bash -c "[[ $rc == 0 ]] && grep -q 'event=state-write-failed marker=last-result\$' <<<\"\$1\"" _ "$out"
rm -rf "$T/state/web"

section "unwritable state dir: every command fails loudly"
# No chmod 555 (root ignores it). Three ways in: every state write, removal and
# the work dir fail (ro_state); a directory sits where the lock file goes; the
# chmod in load_recipe fails (read-only filesystem, or not the directory's owner).
STATE_MARKERS="installed previous last-check last-result waiting notified check-failed check-backoff held skip incomplete maintenance unhealthy unhealthy-tried failed-notified"
# shellcheck disable=SC2016  # written into the recipe literally
no_workdir() { echo 'mktemp() { [[ "$*" != *"$STATE_DIR/work."* ]] || return 1; command mktemp "$@"; }' >> "$T/etc/apps.d/web.conf"; }
ro_state() {
    local m; for m in $STATE_MARKERS; do mkdir -p "$T/state/web/$m.tmp"; done
    no_workdir
    # shellcheck disable=SC2016
    echo 'rm() { local a; for a in "$@"; do [[ "$a" != "$STATE_DIR/"* || ! -e "$a" ]] || return 1; done; command rm "$@"; }' >> "$T/etc/apps.d/web.conf"
}
sweep_case() {   # CASE: app web ready for that command; sets CMD
    reset_logs; web_install_old; web_recipe minor api-digest; mkdir -p "$T/state/web"; echo 1.2.3 > "$T/state/web/installed"
    CMD=(update web)
    case "$1" in
        up-to-date) "$RR" update web >/dev/null 2>&1; reset_logs ;;
        rollback) web_on_new; CMD=(rollback web) ;;
        adopt) CMD=(adopt web 1.3.0) ;;
        takeover) CMD=(adopt web); echo "failed 1.3.0" > "$T/state/web/last-result"; echo "1.3.0 x" > "$T/state/web/failed-notified" ;;
        hold) CMD=(hold web) ;;
        unhold) CMD=(unhold web); echo x > "$T/state/web/held" ;;
        unskip) CMD=(unskip web); echo 1.3.0 > "$T/state/web/skip" ;;
    esac
}
sweep_run() { rc=0; out="$("$RR" "${CMD[@]}" </dev/null 2>&1)" || rc=$?; }
mails() { local n; n="$(grep -c "^Subject:.*$1" "$T/log/mail" 2>/dev/null)" || true; echo "${n:-0}"; }
snap() { grep -r . "$T/state/web" 2>/dev/null | sort; readlink "$T/www/demo"; }
# State writes fail: CASE RC MARKER ALERTS (up-to-date: exit 0 is the documented result, #181)
while read -r c want m alerts; do
    sweep_case "$c"
    if [[ "$c" == after-flip ]]; then
        echo "post_flip() { local m; for m in $STATE_MARKERS; do mkdir -p '$T/state/web/'\$m.tmp; done; return 1; }" >> "$T/etc/apps.d/web.conf"
    else ro_state; fi
    sweep_run
    check "writes fail, $c: exit $want, state-write-failed for $m" bash -c "[[ $rc == $want ]] && grep -Eq 'level=err.*event=state-write-failed marker=$m( |\$)' <<<\"\$1\"" _ "$out"
    check "  state write alerts: $alerts" test "$(mails 'state write FAILED')" = "$alerts"
    [[ "$c" != update ]] || check "  work dir: logged, the one alert carries the reason, nothing installed (#187)" bash -c "grep -q 'event=update-failed version=1.3.0 reason=\"could not create the work directory in $T/state/web\"' <<<\"\$1\" && grep -qF 'Not recorded: failed 1.3.0 (could not create the work directory in $T/state/web), nothing changed.' '$T/log/mail' && [[ \$(readlink '$T/www/demo') == '$T/www/demo-releases/1.2.3' ]]" _ "$out"
done <<'END'
up-to-date 0 last-result 0
update 1 last-result 1
after-flip 1 last-result 1
rollback 1 skip 1
adopt 1 installed 1
takeover 1 failed-notified 1
hold 1 held 0
unhold 1 held 0
unskip 1 skip 0
END
# adopt's later writes, one at a time
for m in incomplete last-result; do
    sweep_case adopt
    if [[ "$m" == incomplete ]]; then mkdir "$T/state/web/$m"; else mkdir "$T/state/web/$m.tmp"; fi
    sweep_run
    check "adopt, $m fails: exit 1, logged and alerted" bash -c "[[ $rc == 1 ]] && grep -q 'event=state-write-failed marker=$m ' <<<\"\$1\" && grep -q 'state write FAILED' '$T/log/mail'" _ "$out"
done
# Only the dedupe write fails: logged, and every run mails and says so (#211).
sweep_case update; echo 'pre_update() { false; }' >> "$T/etc/apps.d/web.conf"; mkdir "$T/state/web/failed-notified.tmp"
for i in 1 2; do
    sweep_run
    check "failed-notified write fails, run $i: exit 1, logged (#211)" bash -c "[[ $rc == 1 ]] && grep -q 'level=err.*event=state-write-failed marker=failed-notified\$' <<<\"\$1\"" _ "$out"
done
check "  both runs mail, each says it repeats" test "$(mails 'failed before install'):$(grep -c "so it repeats on every run until $T/state/web/failed-notified can be written\." "$T/log/mail")" = 2:2
# Only the work dir fails: the usual failure before install, mailed once (#187).
sweep_case update; no_workdir; sweep_run
check "no work dir, state writable: exit 1, recorded and mailed (#187)" bash -c "[[ $rc == 1 && \$(cat '$T/state/web/last-result') == 'failed 1.3.0 (could not create the work directory in $T/state/web), nothing changed' ]] && grep -q 'update to 1.3.0 failed before install' '$T/log/mail'"
: > "$T/log/mail"; sweep_run
check "  the next run fails again without a second mail" test "$rc:$(mails 'failed before install')" = 1:0
sweep_case update; no_workdir; CMD=(update -n web); sweep_run
check "  dry run: exit 1, logged, no mail" bash -c "[[ $rc == 1 ]] && grep -q 'event=update-failed' <<<\"\$1\" && [[ ! -s '$T/log/mail' ]]" _ "$out"
for c in up-to-date update rollback adopt takeover hold unhold unskip; do
    sweep_case "$c"; rm -f "$T/state/web/lock"; mkdir "$T/state/web/lock"
    before="$(snap)"; sweep_run
    check "lock cannot be opened, $c: exit 1, logged, one alert" bash -c "[[ $rc == 1 && $(mails 'cannot open the lock file') == 1 ]] && grep -q 'level=err.*cannot open the lock file' <<<\"\$1\"" _ "$out"
    check "  nothing changed" test "$(snap)" = "$before"
done
sweep_case update; mkdir "$T/state/web/lock"; CMD=(update -n web); sweep_run
check "lock cannot be opened, dry run: exit 1, logged, no mail" bash -c "[[ $rc == 1 ]] && grep -q 'level=err.*cannot open the lock file' <<<\"\$1\" && [[ ! -s '$T/log/mail' ]]" _ "$out"
# A failed chmod alone does not end the run, so a read-only filesystem gets to the alerts above.
for c in up-to-date update rollback adopt takeover hold unhold unskip; do
    sweep_case "$c"
    # shellcheck disable=SC2016
    echo 'chmod() { [[ "${*: -1}" != "$STATE_DIR" ]] || return 1; command chmod "$@"; }' >> "$T/etc/apps.d/web.conf"
    sweep_run
    check "chmod of the state dir fails, $c: logged, the command still works" bash -c "[[ $rc == 0 ]] && grep -q 'level=err.*cannot set the mode of the state directory' <<<\"\$1\"" _ "$out"
done
sweep_case update; rm -rf "$T/state/web"; : > "$T/state/web"; sweep_run
check "the state dir cannot be created: exit 1, logged" bash -c "[[ $rc == 1 ]] && grep -q 'level=err.*cannot create the state directory' <<<\"\$1\"" _ "$out"
rm -f "$T/state/web"
# update-all with a summary: the alert arrives in it, or at once when the queue is unwritable.
printf 'MAIL_TO=root@example.net\nNOTIFY_POLICY=digest\n' > "$T/etc/relrotate.conf"
for blocked in nothing .outbox '.outbox .digest.lock'; do
    sweep_case update; ro_state
    rm -rf "$T/etc2" "$T/state/.outbox" "$T/state/.outbox.batch" "$T/state/.digest.lock"
    mkdir -p "$T/etc2/apps.d"; cp "$T/etc/apps.d/web.conf" "$T/etc/relrotate.conf" "$T/etc2/"; mv "$T/etc2/web.conf" "$T/etc2/apps.d/"
    [[ "$blocked" == nothing ]] || for m in $blocked; do mkdir "$T/state/$m"; done
    rc=0; out="$(RELROTATE_CONF_DIR="$T/etc2" "$RR" update-all 2>&1)" || rc=$?
    check "update-all digest, blocked: $blocked: exit 1, logged, the alert is mailed" bash -c "[[ $rc == 1 ]] && grep -q 'event=state-write-failed marker=last-result ' <<<\"\$1\" && grep -q 'state write FAILED' '$T/log/mail'" _ "$out"
    [[ "$blocked" != .outbox ]] || check "  queue unopenable: the err line names it, not 'empty', one alert (#196)" bash -c "grep -q 'level=err.*cannot open the queue file $T/state/.outbox ' <<<\"\$1\" && ! grep -q digest-empty <<<\"\$1\" && [[ $(mails 'cannot open the summary queue file') == 1 ]]" _ "$out"
done
check "  digest lock unopenable: the err line names the file, not another run (#191)" bash -c "grep -q 'level=err.*cannot open the lock file $T/state/.digest.lock' <<<\"\$1\" && ! grep -q 'another relrotate digest' <<<\"\$1\"" _ "$out"
check "  and one alert is mailed at once (#191)" test "$(mails 'cannot open the digest lock file')" = 1
# The queue is writable here: the alert must not wait in the summary that cannot be sent.
reset_logs; rm -rf "$T/state/.outbox" "$T/state/.outbox.batch"
rc=0; out="$("$RR" digest 2>&1)" || rc=$?
check "digest, lock unopenable: exit 1, mailed, not queued (#191)" bash -c "[[ $rc == 1 && $(mails 'cannot open the digest lock file') == 1 && ! -s '$T/state/.outbox' ]] && grep -q 'level=err.*cannot open the lock file' <<<\"\$1\"" _ "$out"
reset_logs; rm -r "$T/state/.digest.lock"
rc=0; out="$(flock "$T/state/.digest.lock" "$RR" digest 2>&1)" || rc=$?
check "digest, lock held: exit 1, says another run, no mail" bash -c "[[ $rc == 1 && ! -e '$T/log/mail' ]] && grep -q 'level=err.*another relrotate digest is running' <<<\"\$1\"" _ "$out"
rm -rf "$T/etc2" "$T/state/web" "$T/state/.outbox" "$T/state/.outbox.batch" "$T/state/.digest.lock"
echo 'MAIL_TO=root@example.net' > "$T/etc/relrotate.conf"

harness_report
