#!/usr/bin/env bash
# Automatic and manual rollback, and a TERM during an update.
# Run alone: bash tests/areas/NAME.sh; all areas: tests/run.sh [AREA...]
# shellcheck source=tests/harness.sh
. "$(dirname "$0")/../harness.sh"

section "health check fails -> rollback"
reset_logs; web_install_old; web_recipe minor api-digest
touch "$T/unhealthy"
# healthy again once we are back on the old version
cat >> "$T/etc/apps.d/web.conf" <<EOF
healthcheck() { [[ "\$(cat "\$TARGET/VERSION")" == "demo 1.2.3" ]]; }
EOF
check "update fails" bash -c "! '$RR' update web 2>/dev/null"
check "symlink rolled back to 1.2.3" test "$(readlink "$T/www/demo")" = "$T/www/demo-releases/1.2.3"
check "installed state not advanced" test ! -e "$T/state/web/installed"
check "mail: rolled back" grep -q 'rolled back to 1.2.3' "$T/log/mail"
check "no wait after the last failed attempt (#141)" test "$(bash -c ". '$here/../lib/common.sh'; log() { :; }; health_once() { HEALTH_OK=0; }; sleep() { echo slept; }
    HEALTH_RETRIES=3 HEALTH_DELAY=5; run_healthcheck" | wc -l)" = 2

section "failing on_rollback hook during an automatic rollback"
reset_logs; web_install_old; web_recipe minor api-digest
echo "post_flip() { return 1; }; on_rollback() { return 1; }" >> "$T/etc/apps.d/web.conf"
check "update fails" bash -c "! '$RR' update web 2>/dev/null"
check "still restarted and back on 1.2.3" bash -c "grep -q 'restart demo.service' '$T/log/systemctl' && [[ \$(readlink '$T/www/demo') == '$T/www/demo-releases/1.2.3' ]]"
check "last-result names the hook" grep -q 'on_rollback hook failed' "$T/state/web/last-result"
check "mail names the hook" grep -q 'on_rollback hook failed' "$T/log/mail"

section "candidate already live, state behind (after a failed rollback)"
# The new release is live while state still names the old one, so the next
# run picks the live version again. Staging it would rm -rf the directory
# the symlink serves.
reset_logs; web_install_old; web_recipe minor api-digest
mkdir -p "$T/www/demo-releases/1.3.0/logs" "$T/state/web"
echo "demo 1.3.0" > "$T/www/demo-releases/1.3.0/VERSION"
echo "live" > "$T/www/demo-releases/1.3.0/logs/live.log"
ln -sfn "$T/www/demo-releases/1.3.0" "$T/www/demo"
echo 1.2.3 > "$T/state/web/installed"
check "update refuses" bash -c "! '$RR' update web 2>/dev/null"
check "symlink still on 1.3.0" test "$(readlink "$T/www/demo")" = "$T/www/demo-releases/1.3.0"
check "live release dir untouched" test -s "$T/www/demo-releases/1.3.0/logs/live.log"
check "no restart" bash -c "! grep -q restart '$T/log/systemctl' 2>/dev/null"
check "state still 1.2.3" test "$(cat "$T/state/web/installed")" = 1.2.3
check "last-result says refused" grep -q 'refused: 1.3.0 already live, state says 1.2.3' "$T/state/web/last-result"
check "mail says adopt" grep -q 'relrotate adopt web 1.3.0' "$T/log/mail"

section "manual rollback"
web_on_new
check "rollback exits 0" "$RR" rollback web
check "symlink on 1.2.3" test "$(readlink "$T/www/demo")" = "$T/www/demo-releases/1.2.3"
check "state installed=1.2.3 previous=1.3.0 skip=1.3.0" bash -c "[[ \$(cat '$T/state/web/installed') == 1.2.3 && \$(cat '$T/state/web/previous') == 1.3.0 && \$(cat '$T/state/web/skip') == 1.3.0 ]]"
check "no mail on success" test ! -s "$T/log/mail"
check "unskip clears the skip and logs it" \
    bash -c "'$RR' unskip web 2>&1 | grep -q 'event=unskipped version=1.3.0' && test ! -e '$T/state/web/skip'"
check "  then update installs the version again" \
    bash -c "'$RR' update web >/dev/null 2>&1 && test \"\$(readlink '$T/www/demo')\" = '$T/www/demo-releases/1.3.0'"
check "unskip with nothing skipped says so (exit 0)" bash -c "'$RR' unskip web 2>/dev/null | grep -q 'nothing skipped'"
web_on_new
"$RR" rollback web > "$T/rb.out" 2>/dev/null || true
check "the rollback message names unskip" grep -q 'relrotate unskip web clears that' "$T/rb.out"
web_on_new
check "rollback --no-skip goes back without a skip" \
    bash -c "'$RR' rollback --no-skip web > '$T/rb.out' 2>/dev/null && test ! -e '$T/state/web/skip' && test \"\$(cat '$T/state/web/installed')\" = 1.2.3 && ! grep -q skipped '$T/rb.out'"

web_on_new
echo "on_rollback() { return 1; }" >> "$T/etc/apps.d/web.conf"
check "hook failure: rollback exits non-zero" bash -c "! '$RR' rollback web 2>/dev/null"
check "hook failure: still restarted" grep -q 'restart demo.service' "$T/log/systemctl"
check "hook failure: state records 1.2.3 as installed" test "$(cat "$T/state/web/installed")" = 1.2.3
check "hook failure: last-result names the hook" grep -q 'on_rollback hook failed' "$T/state/web/last-result"
check "hook failure: 'with problems', not UNHEALTHY" bash -c "grep -q 'with problems' '$T/state/web/last-result' && ! grep -q UNHEALTHY '$T/state/web/last-result' && test ! -e '$T/state/web/unhealthy'"
check "hook failure: mail sent" grep -q 'manual rollback' "$T/log/mail"

web_on_new
rm -rf "$T/www/demo-releases/1.2.3"
check "switch fails: rollback exits non-zero" bash -c "! '$RR' rollback web 2>/dev/null"
check "switch fails: symlink still on 1.3.0" test "$(readlink "$T/www/demo")" = "$T/www/demo-releases/1.3.0"
check "switch fails: state still 1.3.0" test "$(cat "$T/state/web/installed")" = 1.3.0
check "switch fails: no skip written" test ! -e "$T/state/web/skip"
check "switch fails: no restart" bash -c "! grep -q restart '$T/log/systemctl' 2>/dev/null"
check "switch fails: mail sent" grep -q 'manual rollback' "$T/log/mail"
rm -rf "$T/state/web"

section "TERM after the flip"
reset_logs; web_install_old; web_recipe minor api-digest
echo 'post_flip() { kill -TERM $$; sleep 0.1; }' >> "$T/etc/apps.d/web.conf"
check "TERM after the flip exits 143" test "$(rc_of "$RR" update web)" = 143
check "TERM after the flip: incomplete names the old version" test "$(cat "$T/state/web/incomplete" 2>/dev/null)" = 1.2.3
check "TERM after the flip: last-result says so" grep -q 'interrupted while switching between 1.2.3 and 1.3.0; updates blocked until: relrotate rollback web' "$T/state/web/last-result"
check "TERM after the flip: mail sent" grep -q 'INTERRUPTED' "$T/log/mail"
check "TERM after the flip: installed still names the old version" test "$(cat "$T/state/web/installed" 2>/dev/null || echo 1.2.3)" = 1.2.3
web_recipe minor api-digest
check "update is blocked after the interrupt" test "$(rc_of "$RR" update web)" = 1
check "update stays blocked: symlink untouched" test "$(readlink "$T/www/demo")" = "$T/www/demo-releases/1.3.0"
check "rollback after the interrupt succeeds" test "$(rc_of "$RR" rollback web)" = 0
check "rollback restores the old version" test "$(readlink "$T/www/demo")" = "$T/www/demo-releases/1.2.3"
check "rollback clears the incomplete marker" test ! -e "$T/state/web/incomplete"

section "TERM during the flip, after the commit, during a rollback"
reset_logs; web_install_old; web_recipe minor api-digest
echo 'layout_symlink_flip() { kill -TERM $$; sleep 0.1; }' >> "$T/etc/apps.d/web.conf"   # simulates a signal inside the flip
"$RR" update web >/dev/null 2>&1 || true
check "TERM inside the flip leaves the incomplete marker" test "$(cat "$T/state/web/incomplete" 2>/dev/null)" = 1.2.3
reset_logs; web_install_old; web_recipe minor api-digest
# shellcheck disable=SC2016  # written into the recipe literally
echo 'notify() { [[ "$1" == updated* ]] || return 0; kill -TERM $$; sleep 0.1; }' >> "$T/etc/apps.d/web.conf"   # a signal during the success mail
check "TERM during the success mail exits 143" test "$(rc_of "$RR" update web)" = 143
check "  the recorded success is not overwritten" grep -q '^updated 1.2.3 -> 1.3.0$' "$T/state/web/last-result"
check "  no incomplete marker" test ! -e "$T/state/web/incomplete"
reset_logs; web_install_old; web_recipe minor api-digest; "$RR" update web >/dev/null 2>&1
echo 'on_rollback() { kill -TERM $$; sleep 0.1; }' >> "$T/etc/apps.d/web.conf"
check "TERM during a manual rollback exits 143" test "$(rc_of "$RR" rollback web)" = 143
check "  leaves the incomplete marker naming the target" test "$(cat "$T/state/web/incomplete" 2>/dev/null)" = 1.2.3
web_recipe minor api-digest
check "  rollback again finishes it" bash -c "'$RR' rollback web >/dev/null 2>&1 && test ! -e '$T/state/web/incomplete' && test \"\$(readlink '$T/www/demo')\" = '$T/www/demo-releases/1.2.3'"

section "unhealthy after a rollback is checked again"
reset_logs; web_install_old; web_recipe minor api-digest; "$RR" update web >/dev/null 2>&1
touch "$T/unhealthy"
check "rollback with a failing health check exits 1" test "$(rc_of "$RR" rollback web)" = 1
check "  unhealthy marker names 1.2.3" test "$(cat "$T/state/web/unhealthy" 2>/dev/null)" = 1.2.3
check "  state records 1.2.3 as installed, 1.3.0 skipped" test "$(cat "$T/state/web/installed"):$(cat "$T/state/web/skip")" = 1.2.3:1.3.0
check "  last-result says UNHEALTHY" grep -q UNHEALTHY "$T/state/web/last-result"
check "  mail sent" grep -q 'manual rollback' "$T/log/mail"
check "  status shows UNHEALTHY before last=" bash -c "'$RR' status web | sed 's/ last=.*//' | grep -q 'UNHEALTHY(1.2.3)'"
# Only 1.2.3 and the skipped 1.3.0 exist, so these runs have nothing to install.
releases_json | jq '[.[] | select(.tag_name == "v1.2.3" or .tag_name == "v1.3.0")]' > "$T/rel-nonew.json"
export STUB_RELEASES="$T/rel-nonew.json"
rm -f "$T/log/mail"
check "next run, still failing: exit 1" test "$(rc_of "$RR" update web)" = 1
check "  last-result says still UNHEALTHY, not ok" grep -q '^still UNHEALTHY: 1.2.3' "$T/state/web/last-result"
check "  a still-unhealthy run sends no mail" test ! -s "$T/log/mail"
echo '' > "$T/rel-empty2.json"
STUB_RELEASES="$T/rel-empty2.json" "$RR" update web >/dev/null 2>&1 || true
check "  a failed check while unhealthy is mailed" test "$(grep -c 'release check failed' "$T/log/mail")" = 1
backoff_over
"$RR" update web >/dev/null 2>&1 || true
check "  then a good check while still unhealthy: still UNHEALTHY recorded" grep -q '^still UNHEALTHY' "$T/state/web/last-result"
STUB_RELEASES="$T/rel-empty2.json" "$RR" update web >/dev/null 2>&1 || true
check "  a failure after a good check is a new episode: mailed again" test "$(grep -c 'release check failed' "$T/log/mail")" = 2
backoff_over
rm -f "$T/unhealthy" "$T/log/mail"
check "next run, health passes: exit 0" test "$(rc_of "$RR" update web)" = 0
check "  marker cleared, last-result says healthy again" bash -c "test ! -e '$T/state/web/unhealthy' && grep -q '^healthy again: 1.2.3' '$T/state/web/last-result'"
check "  recovery mailed" grep -q '1.2.3 healthy again' "$T/log/mail"
check "  then a plain run records ok" bash -c "'$RR' update web >/dev/null 2>&1 && grep -qx ok '$T/state/web/last-result'"
unset STUB_RELEASES
echo 1.2.3 > "$T/state/web/unhealthy"
check "adopt clears the unhealthy marker" bash -c "'$RR' adopt web 1.2.3 >/dev/null && test ! -e '$T/state/web/unhealthy'"
echo 'failed 1.3.0 (health check failed), ROLLBACK ALSO FAILED: switching back to 1.2.2 failed' > "$T/state/web/last-result"
check "adopt <app> <version> replaces a past failure in status" \
    bash -c "'$RR' adopt web 1.2.3 >/dev/null && s=\$('$RR' status web) && grep -q 'last=adopted 1.2.3 by hand (' <<<\"\$s\" && ! grep -q FAILED <<<\"\$s\""
web_recipe minor api-digest

section "automatic rollback that leaves the old version unhealthy"
reset_logs; web_install_old; web_recipe minor api-digest; touch "$T/unhealthy"
check "update fails" test "$(rc_of "$RR" update web)" = 1
check "  rolled back, old version marked unhealthy" bash -c "test \"\$(readlink '$T/www/demo')\" = '$T/www/demo-releases/1.2.3' && test \"\$(cat '$T/state/web/unhealthy')\" = 1.2.3"
rm -f "$T/unhealthy"

harness_report
