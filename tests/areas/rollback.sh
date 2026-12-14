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

section "an update from an already-unhealthy version (#266)"
# The health stub fails everywhere while $T/unhealthy exists, the baseline check included.
reset_logs; web_install_old; web_recipe minor api-digest; touch "$T/unhealthy"
check "no mark yet, baseline fails and so does 1.3.0: exit 1" test "$(rc_of "$RR" update web)" = 1
check "  baseline marked unhealthy, 1.3.0 recorded as tried" test "$(cat "$T/state/web/unhealthy"):$(cat "$T/state/web/unhealthy-tried")" = 1.2.3:1.3.0
check "  last-result: not verified, baseline already unhealthy" test "$(cat "$T/state/web/last-result")" = "not verified: 1.3.0 (health check failed; 1.2.3 already unhealthy)"
check "  alert says the baseline was already unhealthy" grep -q '1.3.0 not verified: 1.2.3 already unhealthy' "$T/log/mail"
check "  alert body: probably outside the release" grep -q 'was already failing its health check before this attempt, so the cause is probably outside the release' "$T/log/mail"
check "  not the ROLLBACK FAILED alert" bash -c "! grep -q 'ROLLBACK FAILED' '$T/log/mail'"
check "  status shows UNHEALTHY-TRIED" bash -c "'$RR' status web | sed 's/ last=.*//' | grep -q 'UNHEALTHY(1.2.3) UNHEALTHY-TRIED(1.3.0)'"
check "  status --json has unhealthy_tried" test "$("$RR" status --json web | jq -r '.[0].unhealthy_tried')" = 1.3.0

rm -f "$T/log/mail" "$T/log/systemctl"
out="$(INVOCATION_ID=t "$RR" update web 2>&1)" && rc=0 || rc=$?
check "a timer run, same conditions: exit 1" test "$rc" = 1
check "  logs why, no update started" bash -c "grep -q 'event=unhealthy-baseline-skip.*version=1.3.0' <<<\"\$1\" && ! grep -q 'event=update-start' <<<\"\$1\"" _ "$out"
check "  nothing flipped or restarted" bash -c "! grep -q restart '$T/log/systemctl' && test \"\$(readlink '$T/www/demo')\" = '$T/www/demo-releases/1.2.3'"
check "  no new mail" test ! -s "$T/log/mail"

out="$("$RR" update web 2>&1)" && rc=0 || rc=$?
check "by hand it tries again (fails again, exit 1)" bash -c "[[ $rc == 1 ]] && grep -q 'event=update-start.*to=1.3.0' <<<\"\$1\"" _ "$out"

jq '. + [(.[] | select(.tag_name == "v1.3.0") | .tag_name = "v1.3.1" | .assets[0].name = "demo-1.3.1.tar.gz")]' "$T/releases.json" > "$T/rel-newer.json"
out="$(INVOCATION_ID=t STUB_RELEASES="$T/rel-newer.json" "$RR" update web 2>&1)" || true
check "a newer candidate: a timer run tries it" grep -q 'event=update-start.*to=1.3.1' <<<"$out"

rm -f "$T/unhealthy" "$T/log/mail"
check "the recheck passes: a timer run updates, unhealthy-tried gone" bash -c "INVOCATION_ID=t '$RR' update web >/dev/null 2>&1 && test \"\$(cat '$T/state/web/installed')\" = 1.3.0 && test ! -e '$T/state/web/unhealthy' && test ! -e '$T/state/web/unhealthy-tried'"

# A healthy baseline: the same alert as before.
reset_logs; web_install_old; web_recipe minor api-digest
cat >> "$T/etc/apps.d/web.conf" <<EOF
healthcheck() { local n; n=\$(cat "$T/hc" 2>/dev/null || echo 0); echo \$((n + 1)) > "$T/hc"; (( n == 0 )); }
EOF
rm -f "$T/hc"
check "healthy baseline, 1.3.0 and the rollback fail: exit 1" test "$(rc_of "$RR" update web)" = 1
check "  the alert is FAILED and ROLLBACK FAILED, as before" grep -q 'FAILED 1.3.0 and ROLLBACK FAILED' "$T/log/mail"
check "  last-result as before" grep -q '^failed 1.3.0 (.*), ROLLBACK ALSO FAILED' "$T/state/web/last-result"
check "  no unhealthy-tried" test ! -e "$T/state/web/unhealthy-tried"
rm -f "$T/hc"

# A dry run does not check the baseline.
reset_logs; web_install_old; web_recipe minor api-digest; touch "$T/unhealthy"
"$RR" update --dry-run web >/dev/null 2>&1 || true
check "a dry run writes no unhealthy mark" test ! -e "$T/state/web/unhealthy"
rm -f "$T/unhealthy"

section "ROLLBACK=no: a failed update stays live, marked unhealthy (#274)"
# rn_recipe EXTRA: ROLLBACK=no; healthy only on 1.2.3, so the baseline check passes and 1.3.0 fails.
rn_recipe() {
    reset_logs; rm -f "$T/on_rollback"; web_install_old; web_recipe minor api-digest
    cat >> "$T/etc/apps.d/web.conf" <<EOF
ROLLBACK=no
healthcheck() { [[ "\$(cat "\$TARGET/VERSION")" == "demo 1.2.3" ]]; }
$1
EOF
}
# rn_stays REASON: 1.3.0 is live and recorded, marked unhealthy, one alert, no revert.
rn_stays() {
    check "$1: update exits 1" test "$(rc_of "$RR" update web)" = 1
    check "  stays on 1.3.0, no revert hook" bash -c "test \"\$(readlink '$T/www/demo')\" = '$T/www/demo-releases/1.3.0' && test ! -e '$T/on_rollback'"
    check "  installed=1.3.0 previous=1.2.3 unhealthy=1.3.0, nothing skipped" bash -c "test \"\$(cat '$T/state/web/installed'):\$(cat '$T/state/web/previous'):\$(cat '$T/state/web/unhealthy')\" = 1.3.0:1.2.3:1.3.0 && test ! -e '$T/state/web/skip'"
    check "  last-result" test "$(cat "$T/state/web/last-result")" = "UNHEALTHY: 1.3.0 selected, $1; no automatic rollback (ROLLBACK=no)"
    check "  one alert" test "$(grep -c '1.3.0 needs attention (ROLLBACK=no)' "$T/log/mail")" = 1
}
rn_recipe "on_rollback() { touch '$T/on_rollback'; }"
rn_stays "health check failed"
check "  status shows UNHEALTHY(1.3.0)" bash -c "'$RR' status web | grep -q 'UNHEALTHY(1.3.0)'"
rm -f "$T/log/mail"
out="$(INVOCATION_ID=t "$RR" update web 2>&1)" && rc=0 || rc=$?
check "a timer run rechecks: still unhealthy, exit 1, no new alert, no new install" bash -c "[[ $rc == 1 ]] && grep -q 'event=still-unhealthy version=1.3.0' <<<\"\$1\" && ! grep -q 'event=update-start' <<<\"\$1\" && grep -q '^still UNHEALTHY: 1.3.0' '$T/state/web/last-result' && test ! -s '$T/log/mail'" _ "$out"
check "manual rollback still works" bash -c "'$RR' rollback web >/dev/null 2>&1 && test \"\$(readlink '$T/www/demo')\" = '$T/www/demo-releases/1.2.3' && test ! -e '$T/state/web/unhealthy'"
rn_recipe 'post_flip() { return 1; }'; rn_stays "post_flip hook failed"
rn_recipe ''; : > "$T/fail-restart"; rn_stays "restart failed"
rn_recipe ''; rm -f "$T/state/web/unhealthy"; "$RR" update web >/dev/null 2>&1 || true
sed -i '/^healthcheck/d' "$T/etc/apps.d/web.conf"
check "a recheck that passes clears the mark" bash -c "'$RR' update web >/dev/null 2>&1; test ! -e '$T/state/web/unhealthy' && grep -q 'healthy again' '$T/state/web/last-result'"
rn_recipe ''; mkdir -p "$T/state/web"; echo 9.9 > "$T/state/web/unhealthy-tried"; "$RR" update web >/dev/null 2>&1 || true
check "an earlier baseline's unhealthy-tried does not stay" test ! -e "$T/state/web/unhealthy-tried"
rn_recipe ''; sed -i '/^healthcheck/d' "$T/etc/apps.d/web.conf"
check "a healthy update with ROLLBACK=no is as always" bash -c "'$RR' update web >/dev/null 2>&1 && grep -qx 'updated 1.2.3 -> 1.3.0' '$T/state/web/last-result' && test ! -e '$T/state/web/unhealthy'"

section "ROLLBACK=no: a flip that stops half-way still blocks (#274)"
rn_recipe ''
# shellcheck disable=SC2016  # written into the recipe literally
echo 'layout_symlink_flip() { flip_symlink "$RELEASES_DIR/$VERSION"; return 2; }; layout_symlink_revert() { return 2; }' >> "$T/etc/apps.d/web.conf"
check "update exits 1" test "$(rc_of "$RR" update web)" = 1
check "  updates blocked until a rollback" test "$(cat "$T/state/web/incomplete")" = 1.2.3
check "  ROLLBACK INCOMPLETE, no ROLLBACK=no alert, no unhealthy mark" bash -c "grep -q 'ROLLBACK INCOMPLETE' '$T/state/web/last-result' && ! grep -q 'ROLLBACK=no' '$T/log/mail' && test ! -e '$T/state/web/unhealthy'"
check "  the next update refuses" test "$(rc_of "$RR" update web)" = 1

harness_report
