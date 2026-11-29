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

harness_report
