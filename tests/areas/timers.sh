#!/usr/bin/env bash
# relrotate timers: the listing, timers spread, the re-spread on enable and
# disable, and what doctor says about timers close together.
# Run alone: bash tests/areas/NAME.sh; all areas: tests/run.sh [AREA...]
# shellcheck source=tests/harness.sh
. "$(dirname "$0")/../harness.sh"

U="$T/unitdir"
# offset of the test machine id below STEP, computed as the README states it
host_offset() { local h; h="$(sha256sum < "$T/machine-id")"; echo $(( 16#${h:0:8} % $1 )); }
conf() { echo "$U/relrotate@$1.timer.d/50-spread.conf"; }
slot_of() { local h m; IFS=: read -r h m < <(sed -n 's/^OnCalendar=\*-\*-\* \([0-3]\)\/4:\([0-5][0-9]\):00$/\1:\2/p' "$(conf "$1")"); echo $(( h * 60 + 10#$m )); }
hmm() { printf '+%d:%02d' $(($1 / 60)) $(($1 % 60)); }
row() { "$RR" timers | grep "^$1 "; }
fresh() {   # app...: those recipes, no timers
    reset_logs; rm -rf "$U" "$T/next" "$T/etc/apps.d"; mkdir -p "$U" "$T/next" "$T/etc/apps.d"
    web_recipe minor api-digest; mv "$T/etc/apps.d/web.conf" "$T/recipe"
    local a; for a in "$@"; do cp "$T/recipe" "$T/etc/apps.d/$a.conf"; done
}
on() { local a; for a in "$@"; do "$T/bin/systemctl" enable --now "relrotate@$a.timer"; done; }
next() { echo "Fri 2026-12-04 $2 UTC" > "$T/next/relrotate@$1.timer"; }

section "timers: usage"
fresh web
check "timers with no enabled timer says so, exit 0" bash -c "'$RR' timers | grep -q 'no enabled app timers'"
check "timers bogus: exit 2" test "$(rc_of "$RR" timers bogus)" = 2
check "timers spread extra: exit 2" test "$(rc_of "$RR" timers spread extra)" = 2
check "timers -n: exit 2" test "$(rc_of "$RR" timers spread -n)" = 2
check "timers --json: exit 2" test "$(rc_of "$RR" timers --json)" = 2
check "help names the command" bash -c "'$RR' help | grep -q '^  timers  \[spread\]'"

section "spread: one app"
fresh web; on web; reset_logs
check "spread exits 0" "$RR" timers spread
off="$(host_offset 240)"
check "  the drop-in, exactly" test "$(cat "$(conf web)")" = "$(printf '[Timer]\nOnCalendar=\nOnCalendar=*-*-* %d/4:%02d:00\nRandomizedDelaySec=0' $((off / 60)) $((off % 60)))"
check "  mode 644 under a strict umask" bash -c "umask 077; '$RR' timers spread >/dev/null && test \"\$(stat -c %a '$(conf web)')\" = 644"
reset_logs; "$RR" timers spread >/dev/null
check "  one daemon-reload" test "$(grep -cx 'systemctl daemon-reload' "$T/log/systemctl")" = 1
check "  listed as spread, no near mark" bash -c "'$RR' timers | grep -qE '^web +\\$(hmm "$off") +- +spread\$'"

section "spread: several apps"
fresh c a b d e; on c a b d e
out="$("$RR" timers spread)"
off="$(host_offset 48)"
check "the offset stays inside one step" test "$off" -lt 48
i=0
for a in a b c d e; do
    check "slot of $a is offset + $i steps, by name" test "$(slot_of "$a")" = $((off + i * 48))
    check "  and the table shows it" grep -qE "^$a +\\$(hmm $((off + i * 48))) .*spread\$" <<<"$out"
    i=$((i + 1))
done
check "slots above 60 min are written H/MM" grep -qx "OnCalendar=\*-\*-\* $(( (off + 192) / 60 ))/4:$(printf '%02d' $(( (off + 192) % 60 ))):00" "$(conf e)"
check "  and listed +H:MM" grep -qE "^e +\+3:[0-5][0-9] " <<<"$out"
check "evenly spread apps carry no near mark" bash -c "! grep -q '!near' <<<\"\$1\"" _ "$out"
echo fedcba9876543210fedcba9876543210 > "$T/other-id"
h="$(sha256sum < "$T/other-id")"
RELROTATE_MACHINE_ID="$T/other-id" "$RR" timers spread >/dev/null
check "another machine id gives its own offset" test "$(slot_of a)" = $(( 16#${h:0:8} % 48 ))
check "no machine id: exit 1" test "$(RELROTATE_MACHINE_ID="$T/none" rc_of "$RR" timers spread)" = 1

section "spread: stale drop-ins, failures"
"$T/bin/systemctl" disable --now relrotate@b.timer
"$T/bin/systemctl" disable --now relrotate@c.timer
echo '[Timer]' > "$U/relrotate@c.timer.d/override.conf"
check "spread after two disables" "$RR" timers spread
check "  the stale drop-in and its empty directory are gone" test ! -e "$U/relrotate@b.timer.d"
check "  a directory with the user's drop-in stays" bash -c "test ! -e '$(conf c)' && test -e '$U/relrotate@c.timer.d/override.conf'"
check "  the rest share the cycle" test "$(slot_of d)" = $(( $(slot_of a) + 80 ))
touch "$T/fail-reload"
check "a failing daemon-reload: exit 1" test "$(rc_of "$RR" timers spread)" = 1
rm -f "$T/fail-reload"; touch "$T/fail-show"
check "a failing systemctl show: timers exits 1" test "$(rc_of "$RR" timers)" = 1
rm -f "$T/fail-show" "$(conf a)"; mkdir "$(conf a)"
check "a drop-in that cannot be written: exit 1" test "$(rc_of "$RR" timers spread)" = 1

section "listing: random, override, near"
fresh a b c d; on a b c d
next a 17:23:00; next b 05:30:00; next c 03:55:00; next d 00:04:00
check "a random timer's slot is its next run in the 4-hour cycle" bash -c "'$RR' timers | grep -qE '^a +\+1:23 +Fri 2026-12-04 17:23:00 UTC .*random\$'"
check "  within 10 min: both marked" bash -c "'$RR' timers | grep -qE '^a .*!near b +random' && '$RR' timers | grep -qE '^b .*!near a +random'"
check "  also across the end of the cycle (+3:55 and +0:04)" bash -c "'$RR' timers | grep -qE '^c .*!near d ' && '$RR' timers | grep -qE '^d .*!near c '"
next b 05:34:00
check "  11 min apart is not near" bash -c "! '$RR' timers | grep -E '^(a|b) ' | grep -q '!near'"
next b 05:33:00
check "  10 min apart is" bash -c "'$RR' timers | grep -q '^a .*!near b'"
rm "$T/next/relrotate@a.timer"
check "no next run: slot ?, no mark" bash -c "'$RR' timers | grep -qE '^a +\? +- +random\$'"
mkdir -p "$U/relrotate@a.timer.d"; printf '[Unit]\nDescription=x\n' > "$U/relrotate@a.timer.d/override.conf"
check "a drop-in that leaves the schedule alone is no override" bash -c "'$RR' timers | grep -qE '^a .*random\$'"
printf '[Timer]\nOnCalendar=\nOnCalendar=Mon 03:00\n' > "$U/relrotate@a.timer.d/override.conf"
check "an override of the schedule shows as override" bash -c "'$RR' timers | grep -qE '^a .*override\$'"
"$RR" timers spread >/dev/null; next a 03:00:00
check "  it still wins after spread, with systemd's slot" bash -c "'$RR' timers | grep -qE '^a +\+3:00 .*override\$'"
printf '[Timer]\nOnCalendar=weekly\n' > "$U/relrotate@b.timer.d/10-early.conf"
check "  a drop-in that sorts before 50-spread.conf does not" bash -c "'$RR' timers | grep -qE '^b .*spread\$'"

section "doctor: timers close together"
fresh web two; web_install_old; on web two; next web 01:00:00; next two 05:05:00
out="$("$RR" doctor web 2>&1)" || true
check "doctor warns about the pair once and names the command" test "$(grep -c 'note  the timers of two and web run within 10 minutes of each other; spread them: relrotate timers spread' <<<"$out")" = 1
check "  one line only" test "$(grep -c 'within 10 minutes' <<<"$out")" = 1
check "  it is no FAIL" bash -c "'$RR' doctor web >/dev/null 2>&1"
"$RR" timers spread >/dev/null
check "  gone after spread" bash -c "! '$RR' doctor web 2>&1 | grep -q 'within 10 minutes'"
touch "$T/fail-show"
check "doctor survives a failing systemctl show" bash -c "'$RR' doctor web 2>&1 | grep -q 'note  cannot read the app timers'"
rm -f "$T/fail-show"

section "enable / disable spread again"
fresh a b
"$RR" enable a >/dev/null; "$RR" enable b >/dev/null
check "before spread, enable writes no drop-in" test ! -e "$(conf a)"
check "  and reloads nothing" bash -c "! grep -q daemon-reload '$T/log/systemctl'"
"$RR" timers spread >/dev/null
"$RR" disable b >/dev/null
check "disable removes the app's drop-in" test ! -e "$(conf b)"
check "  and spreads the rest" test "$(slot_of a)" = "$(host_offset 240)"
reset_logs
check "enable says it spread again" bash -c "'$RR' enable b | grep -q 'timers spread again'"
check "  the new app has its slot" test "$(slot_of b)" = $(( $(host_offset 120) + 120 ))
check "  after its own systemctl step" test "$(grep -E 'enable|daemon-reload' "$T/log/systemctl" | tr '\n' ' ')" = "systemctl enable --now relrotate@b.timer systemctl daemon-reload "
touch "$T/fail-reload"
rc=0; out="$("$RR" enable b 2>&1)" || rc=$?
check "a failed re-spread does not fail enable, and is logged" bash -c "[[ $rc == 0 ]] && grep -q 'level=err app=b event=respread-failed' <<<\"\$1\"" _ "$out"
check "  nor disable" "$RR" disable b
rm -f "$T/fail-reload"; touch "$T/fail-enable"; reset_logs
check "a failed systemctl enable spreads nothing" bash -c "! '$RR' enable b >/dev/null 2>&1 && ! grep -q daemon-reload '$T/log/systemctl'"
rm -f "$T/fail-enable"

harness_report
