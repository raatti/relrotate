#!/usr/bin/env bash
# Command line, configuration errors, app names, setup, hold/enable, status --json.
# Run alone: bash tests/areas/NAME.sh; all areas: tests/run.sh [AREA...]
# shellcheck source=tests/harness.sh
. "$(dirname "$0")/../harness.sh"

section "config errors"
web_install_old; web_recipe minor api-digest
printf 'SOURCE=github:a/b\nASSET=x\nLAYOUT=binary\nTARGET=/tmp/x\n' > "$T/etc/apps.d/noverify.conf"
"$RR" check noverify >/dev/null 2>&1 && rc=0 || rc=$?
check "missing VERIFY is exit 2 (got $rc)" test "$rc" = 2
printf 'SOURCE=github:a/b\nLAYOUT=rpm\n' > "$T/etc/apps.d/badlayout.conf"
"$RR" check badlayout >/dev/null 2>&1 && rc=0 || rc=$?
check "unknown LAYOUT is exit 2 (got $rc)" test "$rc" = 2
rm -f "$T/etc/apps.d/badlayout.conf"
"$RR" update ../etc >/dev/null 2>&1 && rc=0 || rc=$?
check "path-like app name rejected (got $rc)" test "$rc" = 2
check "status lists apps" bash -c "'$RR' status | grep -q '^web '"

# Fails without the fix only where neither /usr/sbin/sendmail nor
# /usr/lib/sendmail exists (CI runners; not a host with an MTA).
check "relrotate runs when it has to look for sendmail itself (no MTA: still exit 0)" \
    bash -c "env -u RELROTATE_SENDMAIL '$RR' list >/dev/null"

section "install layout: PREFIX/sbin and PREFIX/lib/relrotate"
rm -rf "$T/pfx"; mkdir -p "$T/pfx/sbin" "$T/pfx/lib/relrotate"
cp "$RR" "$T/pfx/sbin/relrotate"; cp "$here"/../lib/*.sh "$T/pfx/lib/relrotate/"
check "relrotate finds PREFIX/lib/relrotate next to PREFIX/sbin (RELROTATE_LIB_DIR unset)" \
    bash -c "unset RELROTATE_LIB_DIR; '$T/pfx/sbin/relrotate' --version | grep -q '^relrotate [0-9]'"
ln -s "$T/pfx/sbin/relrotate" "$T/pfx-link"
check "  also through a symlink" bash -c "unset RELROTATE_LIB_DIR; '$T/pfx-link' --version | grep -q '^relrotate [0-9]'"
check "  RELROTATE_LIB_DIR still wins" bash -c "RELROTATE_LIB_DIR='$T/nowhere' '$T/pfx/sbin/relrotate' --version 2>/dev/null; test \$? != 0"
rm -rf "$T/pfx" "$T/pfx-link"

section "CLI parsing"
reset_logs; web_install_old; web_recipe minor api-digest
check "unknown option rejected, exit 2" test "$(rc_of "$RR" update web --dryrun)" = 2
check "unknown option: nothing installed" test "$(readlink "$T/www/demo")" = "$T/www/demo-releases/1.2.3"
check "unknown option before the command rejected" test "$(rc_of "$RR" --bogus list)" = 2
check "--no-skip on another command: exit 2" test "$(rc_of "$RR" update --no-skip web)" = 2
check "unskip -n: exit 2" test "$(rc_of "$RR" unskip -n web)" = 2
check "--policy with a bad level: exit 2" test "$(rc_of "$RR" update web --policy huge)" = 2
check "--policy without a level: exit 2" test "$(rc_of "$RR" update web --policy)" = 2
check "--policy on another command: exit 2" test "$(rc_of "$RR" status web --policy major)" = 2
check "--policy on update-all: exit 2" test "$(rc_of "$RR" update-all --policy major)" = 2
check "--policy rejected: nothing installed" test "$(readlink "$T/www/demo")" = "$T/www/demo-releases/1.2.3"
check "extra argument to update rejected" test "$(rc_of "$RR" update web extra)" = 2
check "extra argument to list rejected" test "$(rc_of "$RR" list extra)" = 2
check "extra argument to status rejected" test "$(rc_of "$RR" status web extra)" = 2
check "adopt -n rejected, exit 2" test "$(rc_of "$RR" adopt web 1.0 -n)" = 2
check "adopt -n wrote no state" test ! -e "$T/state/web/installed"
check "rollback -n rejected" test "$(rc_of "$RR" rollback web -n)" = 2
check "bare relrotate exits 2" test "$(rc_of "$RR")" = 2
check "bare relrotate prints usage on stderr" bash -c "'$RR' 2>&1 >/dev/null | grep -q 'Usage: relrotate'"
check "relrotate help exits 0" test "$(rc_of "$RR" help)" = 0
check "relrotate help ignores extra arguments, exit 0 (README, #229)" test "$(rc_of "$RR" help extra)" = 0
check "options after the app still work (update web -n)" test "$(rc_of "$RR" update web -n)" = 0

section "app names"
cp "$T/etc/apps.d/web.conf" "$T/etc/apps.d/..conf"
cp "$T/etc/apps.d/web.conf" "$T/etc/apps.d/...conf"
check "app name . rejected" test "$(rc_of "$RR" update .)" = 2
check "app name .. rejected" test "$(rc_of "$RR" update ..)" = 2
check "app name .. did not chmod the parent of the state dir" bash -c "find '$T' -maxdepth 0 -perm 700 | grep -q ."
check "status .. rejected" test "$(rc_of "$RR" status ..)" = 2
check "status of a name with a slash rejected" test "$(rc_of "$RR" status ../etc)" = 2
rm -f "$T/etc/apps.d/..conf" "$T/etc/apps.d/...conf"

section "numeric settings"
for kv in HEALTH_RETRIES=0 HEALTH_RETRIES=x HEALTH_DELAY=abc HEALTH_DELAY= KEEP=0 KEEP=a1; do
    web_install_old; web_recipe minor api-digest; echo "${kv%%=*}='${kv#*=}'" >> "$T/etc/apps.d/web.conf"
    check "$kv rejected before anything runs, exit 2" test "$(rc_of "$RR" update web)" = 2
    check "$kv: nothing installed" test "$(readlink "$T/www/demo")" = "$T/www/demo-releases/1.2.3"
done

web_install_old; web_recipe minor api-digest; echo "HEALTH_DELAY=1s" >> "$T/etc/apps.d/web.conf"
check "HEALTH_DELAY=1s (a sleep duration) is accepted" test "$(rc_of "$RR" check web)" = 0
cp "$T/etc/apps.d/web.conf" "$T/etc/apps.d/_web.conf"; cp "$T/etc/apps.d/web.conf" "$T/etc/apps.d/.web.conf"
check "app name starting with _ is accepted" test "$(rc_of "$RR" check _web)" = 0
check "app name starting with . is rejected" test "$(rc_of "$RR" check .web)" = 2
rm -f "$T/etc/apps.d/_web.conf" "$T/etc/apps.d/.web.conf"; web_recipe minor api-digest

section "log escaping"
out="$(bash -c ". '$here/../lib/common.sh'; APP=web; log err msg=\$'x\nrelrotate level=err app=evil'" 2>&1)"
check "a newline in a value cannot forge a log line" test "$(wc -l <<<"$out")" = 1
check "newline is escaped as \\n" grep -q 'x\\nrelrotate' <<<"$out"
out="$(bash -c ". '$here/../lib/common.sh'; APP=web; log err msg='a\\nb'" 2>&1)"
check "a literal backslash-n is escaped, so it differs from a newline" grep -qF 'msg=a\\nb' <<<"$out"
out="$(bash -c ". '$here/../lib/common.sh'; APP=web; log err msg=\$'a\rb'" 2>&1)"
check "a carriage return is escaped too" bash -c "[[ '$out' != *$'\r'* ]]"
check "  as \\r" grep -qF 'msg=a\rb' <<<"$out"

section "hold / unhold"
reset_logs; web_install_old; web_recipe minor api-digest
check "hold" "$RR" hold web "db migration"
check "a held update changes nothing and exits 0" \
    bash -c "'$RR' update web 2>/dev/null && test \"\$(readlink '$T/www/demo')\" = '$T/www/demo-releases/1.2.3'"
check "  no release check while held" bash -c "! grep -q api.github.com '$T/log/curl' 2>/dev/null"
check "  status shows HELD with the reason" bash -c "'$RR' status web | grep -q 'HELD(db migration (since '"
check "  check says held" bash -c "'$RR' check web 2>/dev/null | grep -q '^held *db migration'"
check "hold has no --dry-run" test "$(rc_of "$RR" hold web -n)" = 2
check "unhold" "$RR" unhold web
check "  updates run again" bash -c "'$RR' update web 2>/dev/null && test \"\$(readlink '$T/www/demo')\" = '$T/www/demo-releases/1.3.0'"
check "unhold when not held says so" bash -c "'$RR' unhold web | grep -q 'not held'"
check "hold an unknown app fails" test "$(rc_of "$RR" hold nosuch)" = 2

section "enable / disable"
reset_logs
check "enable turns the app's timer on" bash -c "'$RR' enable web >/dev/null && grep -qx 'systemctl enable --now relrotate@web.timer' '$T/log/systemctl'"
check "disable turns it off" bash -c "'$RR' disable web >/dev/null && grep -qx 'systemctl disable --now relrotate@web.timer' '$T/log/systemctl'"
touch "$T/fail-enable"
check "a failing systemctl exits 1" test "$(rc_of "$RR" enable web)" = 1
rm -f "$T/fail-enable"
reset_logs
check "enable an unknown app exits 2" test "$(rc_of "$RR" enable nosuch)" = 2
check "  and systemctl is not called" test ! -e "$T/log/systemctl"
check "enable has no --dry-run" test "$(rc_of "$RR" enable web -n)" = 2
check "enable without an app exits 2" test "$(rc_of "$RR" enable)" = 2
check "enable says nothing about notifications when MAIL_TO is set" bash -c "! '$RR' enable web | grep -q 'journal only'"
cp "$T/etc/relrotate.conf" "$T/etc/relrotate.conf.bak"; : > "$T/etc/relrotate.conf"
check "  nor with the root default (#213)" bash -c "! '$RR' enable web | grep -q 'journal only'"
echo 'MAIL_TO=none' > "$T/etc/relrotate.conf"
check "enable with MAIL_TO=none and no NOTIFY points at relrotate.conf" bash -c "'$RR' enable web | grep -q 'journal only.*MAIL_TO or NOTIFY in $T/etc/relrotate.conf'"
check "  disable does not" bash -c "! '$RR' disable web | grep -q 'journal only'"
mv "$T/etc/relrotate.conf.bak" "$T/etc/relrotate.conf"

section "setup"
rm -f "$T/etc/discord.url"
cp "$T/etc/relrotate.conf" "$T/etc/relrotate.conf.bak"
check "setup with notifications already set says so" bash -c "'$RR' setup </dev/null | grep 'already set' >/dev/null"
check "  and changes nothing" cmp -s "$T/etc/relrotate.conf" "$T/etc/relrotate.conf.bak"
printf '# top\nMAIL_TO=""\nNOTIFY=()\n# end\n' > "$T/etc/relrotate.conf"; cp "$T/etc/relrotate.conf" "$T/etc/empty.conf"
check "setup asks when mail goes to root only by default, and says so (#213)" bash -c "out=\$('$RR' setup </dev/null) && grep -q 'root account by default' <<<\"\$out\" && ! grep -q 'already set' <<<\"\$out\""
check "setup at end of input changes nothing" bash -c "'$RR' setup </dev/null >/dev/null && cmp -s '$T/etc/relrotate.conf' '$T/etc/empty.conf'"
check "setup answered no twice changes nothing" bash -c "printf 'n\n\n' | '$RR' setup >/dev/null && cmp -s '$T/etc/relrotate.conf' '$T/etc/empty.conf'"
check "setup refuses a URL that is not https (exit 2)" test "$(printf 'n\ny\ndiscord\nhttp://x.example/hook\n' | rc_of "$RR" setup)" = 2
check "  and writes no URL file" test ! -e "$T/etc/discord.url"
check "setup refuses an unknown kind (exit 2)" test "$(printf 'n\ny\nslack\n' | rc_of "$RR" setup)" = 2
check "setup refuses a bad mail address (exit 2)" test "$(printf 'y\nroot example\n' | rc_of "$RR" setup)" = 2
check "  the config is still untouched" cmp -s "$T/etc/relrotate.conf" "$T/etc/empty.conf"
check "setup does not print the URL" bash -c "! printf 'n\ny\nwebhook\nhttps://hook.example/s3cret\n' | '$RR' setup 2>&1 | grep -q s3cret"
cp "$T/etc/empty.conf" "$T/etc/relrotate.conf"; rm -f "$T/etc/webhook.url"
echo old > "$T/etc/discord.url"; chmod 644 "$T/etc/discord.url"   # a leftover, loose file
check "setup with mail and discord" bash -c "printf 'y\nops@example.net\ny\n\nhttps://discord.example/api/webhooks/1/tok\n' | '$RR' setup >/dev/null"
check "  MAIL_TO written in place" bash -c "sed -n 2p '$T/etc/relrotate.conf' | grep -qx 'MAIL_TO=\"ops@example.net\"'"
check "  NOTIFY written in place" bash -c "sed -n 3p '$T/etc/relrotate.conf' | grep -qx 'NOTIFY=(discord:$T/etc/discord.url)'"
check "  other lines kept" bash -c "test \"\$(sed -n '1p;4p' '$T/etc/relrotate.conf' | tr '\n' ' ')\" = '# top # end '"
check "  URL file holds the URL, mode 600" bash -c "test \"\$(cat '$T/etc/discord.url')\" = https://discord.example/api/webhooks/1/tok && test \"\$(stat -c %a '$T/etc/discord.url')\" = 600"
check "  doctor accepts the result" bash -c "'$RR' doctor web 2>&1 | grep -q 'ok    discord destination file readable'"
check "setup has no --dry-run" test "$(rc_of "$RR" setup -n)" = 2
rm -f "$T/etc/discord.url" "$T/etc/webhook.url" "$T/etc/empty.conf"; mv "$T/etc/relrotate.conf.bak" "$T/etc/relrotate.conf"

section "status --json"
reset_logs; web_install_old; web_recipe minor api-digest; "$RR" update web >/dev/null 2>&1
out="$("$RR" status --json)"
check "status --json is one JSON array" jq -e 'type == "array" and length >= 1' <<<"$out"
check "  with the fields of each app" jq -e '.[] | select(.app == "web") | .installed == "1.3.0" and .previous == "1.2.3" and .held == null and (.last_result | startswith("updated"))' <<<"$out"
check "  for one app" bash -c "'$RR' status web --json | jq -e 'length == 1 and .[0].app == \"web\"' >/dev/null"
check "--json is refused for other commands" test "$(rc_of "$RR" list --json)" = 2
check "text status keeps its columns" bash -c "'$RR' status web | grep -qE '^web {14}installed=1\.3\.0 {8}previous=1\.2\.3 {8}last-check=[^ ]+ +last=updated 1\.2\.3 -> 1\.3\.0$'"

harness_report
