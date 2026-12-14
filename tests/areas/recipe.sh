#!/usr/bin/env bash
# The recipe module (lib/recipe.sh): what update and doctor say when an app cannot update.
# Run alone: bash tests/areas/NAME.sh; all areas: tests/run.sh [AREA...]
# shellcheck source=tests/harness.sh
. "$(dirname "$0")/../harness.sh"

section "update and doctor word why an app cannot update (#237)"
# Pins today's text, in both places; the two are worded differently on purpose.
web_on_new; echo 'current_version() { :; }' >> "$T/etc/apps.d/web.conf"
rc=0; "$RR" update web >/dev/null 2>"$T/log/err" || rc=$?
check "unknown installed version: update exits 2" test "$rc" = 2
check "  and says to adopt" grep -qF 'msg="web: installed version unknown; run: relrotate adopt web <version>"' "$T/log/err"
out="$("$RR" doctor web 2>&1)" || true
check "  doctor says the same" grep -qF 'FAIL  installed version unknown; run: relrotate adopt web <version>' <<<"$out"
web_on_new; echo 1.2.3 > "$T/state/web/incomplete"
rc=0; "$RR" update web >/dev/null 2>"$T/log/err" || rc=$?
check "incomplete rollback: update exits 1" test "$rc" = 1
check "  and says how to finish it" grep -qF 'msg="web: a rollback to 1.2.3 is incomplete; updates are blocked. Fix the cause and run: relrotate rollback web"' "$T/log/err"
out="$("$RR" doctor web 2>&1)" || true
check "  doctor words it its own way" grep -qF 'FAIL  updates blocked: rollback to 1.2.3 incomplete' <<<"$out"
web_on_new; echo 'current_version() { false; }' >> "$T/etc/apps.d/web.conf"
rc=0; "$RR" update web >/dev/null 2>"$T/log/err" || rc=$?
out="$("$RR" doctor web 2>&1)" || true
check "current_version fails: update exits 1 with the log line" bash -c "test '$rc' = 1 && grep -qF 'current_version failed; cannot tell what is installed' '$T/log/err'"
check "  doctor's FAIL line" grep -qF 'FAIL  current_version failed; cannot tell what is installed' <<<"$out"
web_on_new; echo 'current_version() { echo "app 1.0.0"; }' >> "$T/etc/apps.d/web.conf"
rc=0; "$RR" update web >/dev/null 2>"$T/log/err" || rc=$?
out="$("$RR" doctor web 2>&1)" || true
check "not a version: update exits 2 with the log line" bash -c "test '$rc' = 2 && grep -qF 'installed version is not a version: app 1.0.0' '$T/log/err'"
check "  doctor points at the log" grep -qF 'FAIL  installed version is not a version (see the log line above)' <<<"$out"
web_on_new; echo 'current_version() { :; }' >> "$T/etc/apps.d/web.conf"; echo 1.2.3 > "$T/state/web/incomplete"
out="$("$RR" doctor web 2>&1)" || true
check "unknown and blocked together: doctor reports both" bash -c "grep -qF 'FAIL  installed version unknown; run: relrotate adopt web <version>' <<<\"\$1\" && grep -qF 'FAIL  updates blocked: rollback to 1.2.3 incomplete' <<<\"\$1\"" _ "$out"
web_recipe minor api-digest

section "ROLLBACK is yes or no (#274)"
web_recipe minor api-digest
check "the default is yes: the recipe loads without it" test "$(rc_of "$RR" check web)" != 2
for v in yes no; do
    web_recipe minor api-digest; echo "ROLLBACK=$v" >> "$T/etc/apps.d/web.conf"
    check "ROLLBACK=$v loads" test "$(rc_of "$RR" check web)" != 2
done
web_recipe minor api-digest; echo 'ROLLBACK=maybe' >> "$T/etc/apps.d/web.conf"
check "ROLLBACK=maybe: exit 2" test "$(rc_of "$RR" check web)" = 2
check "  with that message" bash -c "'$RR' check web 2>&1 | grep -q 'web: ROLLBACK must be yes or no'"
check "  doctor says the recipe does not load" bash -c "'$RR' doctor web 2>&1 | grep -q 'FAIL  recipe does not load: .*ROLLBACK must be yes or no'"

section "POLICY: recipe, then relrotate.conf, then minor (#277)"
cp "$T/etc/relrotate.conf" "$T/etc/relrotate.conf.bak"
pol_cand() { "$RR" check web "$@" 2>/dev/null | awk '$1=="candidate"{print $2}'; }
pol_doctor() { "$RR" doctor web 2>&1 | grep -o 'policy=[a-z]* ([a-z.]*)' || true; }
web_recipe minor api-digest; sed -i '/^POLICY=/d' "$T/etc/apps.d/web.conf"; web_install_old
sed -i '/^POLICY=/d' "$T/etc/relrotate.conf"
check "no POLICY in recipe or conf: minor (1.3.0, not 2.0.0)" test "$(pol_cand)" = 1.3.0
check "  doctor says policy=minor (default)" test "$(pol_doctor)" = "policy=minor (default)"
echo 'POLICY=major' >> "$T/etc/relrotate.conf"
check "conf major, no recipe POLICY: major (2.0.0)" test "$(pol_cand)" = 2.0.0
check "  doctor says policy=major (relrotate.conf)" test "$(pol_doctor)" = "policy=major (relrotate.conf)"
web_recipe patch api-digest
check "recipe patch wins over conf major" test "$(pol_cand)" = 1.2.4
check "  doctor says policy=patch (recipe)" test "$(pol_doctor)" = "policy=patch (recipe)"
web_recipe minor api-digest; echo 'POLICY=patch' >> "$T/etc/relrotate.conf"
check "recipe minor wins over conf patch (1.3.0)" test "$(pol_cand)" = 1.3.0
sed -i '/^POLICY=/d' "$T/etc/relrotate.conf"; echo 'POLICY=patch' >> "$T/etc/relrotate.conf"
check "--policy major wins over the recipe and the conf" test "$(pol_cand --policy major)" = 2.0.0
web_recipe minor api-digest; sed -i '/^POLICY=/d' "$T/etc/apps.d/web.conf"
check "--policy major wins over the conf, no recipe POLICY" test "$(pol_cand --policy major)" = 2.0.0
sed -i '/^POLICY=/d' "$T/etc/relrotate.conf"; echo 'POLICY=sometimes' >> "$T/etc/relrotate.conf"
check "invalid POLICY in relrotate.conf: exit 2" test "$(rc_of "$RR" check web)" = 2
check "  with that message" bash -c "'$RR' check web 2>&1 | grep -q 'POLICY in relrotate.conf must be patch|minor|major'"
web_recipe minor api-digest; sed -i 's/^POLICY=.*/POLICY=sometimes/' "$T/etc/apps.d/web.conf"; cp "$T/etc/relrotate.conf.bak" "$T/etc/relrotate.conf"
check "invalid recipe POLICY still exit 2" test "$(rc_of "$RR" check web)" = 2
web_recipe minor api-digest; sed -i 's/^POLICY=.*/POLICY=/' "$T/etc/apps.d/web.conf"
check "  an empty recipe POLICY too" test "$(rc_of "$RR" check web)" = 2
cp "$T/etc/relrotate.conf.bak" "$T/etc/relrotate.conf"

harness_report
