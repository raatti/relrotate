#!/usr/bin/env bash
# Mail and chat notifications, alerts before install, update-all.
# Run alone: bash tests/areas/NAME.sh; all areas: tests/run.sh [AREA...]
# shellcheck source=tests/harness.sh
. "$(dirname "$0")/../harness.sh"

section "failures before install: one alert per version and reason"
reset_logs; web_install_old; web_recipe minor api-digest
echo 'pre_update() { false; }' >> "$T/etc/apps.d/web.conf"
for _ in 1 2 3; do "$RR" update web >/dev/null 2>&1 || true; done
check "the same failure three times: one alert" test "$(grep -c 'failed before install' "$T/log/mail")" = 1
check "  last-result is still written" grep -q '^failed 1.3.0 (pre_update hook failed), nothing changed' "$T/state/web/last-result"
check "  failed-notified holds version and reason" test "$(cat "$T/state/web/failed-notified")" = "1.3.0 pre_update hook failed"
web_recipe minor api-digest; echo 'post_extract() { false; }' >> "$T/etc/apps.d/web.conf"
"$RR" update web >/dev/null 2>&1 || true
check "a different reason: a second alert" test "$(grep -c 'failed before install' "$T/log/mail")" = 2
web_recipe minor api-digest
check "a successful update" "$RR" update web
check "  clears failed-notified" test ! -e "$T/state/web/failed-notified"
rm -rf "$T/www/demo-releases/1.3.0"; ln -sfn "$T/www/demo-releases/1.2.3" "$T/www/demo"; echo 1.2.3 > "$T/state/web/installed"
echo 'pre_update() { false; }' >> "$T/etc/apps.d/web.conf"
"$RR" update web >/dev/null 2>&1 || true
check "  so the same failure later alerts again" test "$(grep -c 'failed before install' "$T/log/mail")" = 3
reset_logs; web_install_old; web_recipe minor api-digest
echo 'pre_update() { kill -TERM $$; sleep 0.1; }' >> "$T/etc/apps.d/web.conf"
check "TERM before the flip exits 143" test "$(rc_of "$RR" update web)" = 143
check "  symlink unchanged" test "$(readlink "$T/www/demo")" = "$T/www/demo-releases/1.2.3"
check "  last-result says nothing changed" grep -q 'interrupted before install of 1.3.0, nothing changed' "$T/state/web/last-result"
check "  no incomplete marker" test ! -e "$T/state/web/incomplete"
check "  work dir cleaned up" bash -c "[[ -z \$(ls -d '$T'/state/web/work.* 2>/dev/null) ]]"
check "  one alert" test "$(grep -c 'INTERRUPTED before install' "$T/log/mail")" = 1
"$RR" update web >/dev/null 2>&1 || true
check "  none for the same interruption again" test "$(grep -c 'INTERRUPTED before install' "$T/log/mail")" = 1
check "  last-result is written each time" grep -q 'interrupted before install of 1.3.0, nothing changed' "$T/state/web/last-result"
reset_logs; web_install_old; web_recipe minor api-digest
jq '(.[] | select(.tag_name=="v1.3.0") | .assets[0].browser_download_url) = "file:///nonexistent/demo.tar.gz"' "$T/releases.json" > "$T/releases-gone.json"
STUB_RELEASES="$T/releases-gone.json" "$RR" update web >/dev/null 2>&1 || true
check "download fails: one alert" test "$(grep -c 'failed before install' "$T/log/mail")" = 1
STUB_RELEASES="$T/releases-bad.json" "$RR" update web >/dev/null 2>&1 || true
check "  the same version failing its checksum instead: a second alert" test "$(grep -c 'failed before install' "$T/log/mail")" = 2
STUB_RELEASES="$T/releases-bad.json" "$RR" update web >/dev/null 2>&1 || true
check "  the same mismatch again: none" test "$(grep -c 'failed before install' "$T/log/mail")" = 2
check "  last-result keeps its text" grep -q '^failed 1.3.0 (download/verification failed), nothing changed' "$T/state/web/last-result"

section "mail"
reset_logs; web_install_old; web_recipe minor api-digest
hn="$(readlink -f "$T/sysbin/hostname" 2>/dev/null || true)"
rm -f "$T/sysbin/hostname"
rc=0; "$RR" update web >/dev/null 2>&1 || rc=$?
[[ -z "$hn" ]] || ln -s "$hn" "$T/sysbin/hostname"
check "update succeeds without a hostname command (rc $rc)" test "$rc" = 0
check "mail is sent without a hostname command" grep -q 'updated 1.2.3 -> 1.3.0' "$T/log/mail"
reset_logs; web_install_old
out="$(RELROTATE_SENDMAIL=/nonexistent/sendmail "$RR" update web 2>&1 >/dev/null || true)"
check "MAIL_TO set but no sendmail is a warning" grep -q 'level=warning.*no sendmail' <<<"$out"
# An empty or unset MAIL_TO is the local root account, none turns mail off (#213).
for c in 'MAIL_TO=""' '# MAIL_TO unset'; do
    reset_logs; web_install_old; echo "$c" > "$T/etc/relrotate.conf"; "$RR" update web >/dev/null 2>&1 || true
    check "$c: the mail goes to root (#213)" grep -qx 'To: root' "$T/log/mail"
done
reset_logs; web_install_old; echo 'MAIL_TO=none' > "$T/etc/relrotate.conf"
rc=0; "$RR" update web >/dev/null 2>&1 || rc=$?
check "MAIL_TO=none, policy each: the update succeeds, no mail (#213)" bash -c "[[ $rc == 0 && ! -e '$T/log/mail' ]]"
echo 'MAIL_TO=root@example.net' > "$T/etc/relrotate.conf"

section "update-all"
rm -rf "$T/etc2" "$T/state/a1" "$T/state/a2"; mkdir -p "$T/etc2/apps.d"
reset_logs; web_install_old; web_recipe minor api-digest
cp "$T/etc/apps.d/web.conf" "$T/etc2/apps.d/a1.conf"
cp "$T/etc/apps.d/web.conf" "$T/etc2/apps.d/a2.conf"
echo 'pre_update() { cat >/dev/null; }' >> "$T/etc2/apps.d/a1.conf"
RELROTATE_CONF_DIR="$T/etc2" "$RR" update-all >/dev/null 2>&1 || true
check "update-all: a1 updated" test "$(readlink "$T/www/demo")" = "$T/www/demo-releases/1.3.0"
check "update-all: a hook reading stdin does not eat the app list (a2 ran)" test -s "$T/state/a2/last-check"
rm -rf "$T/etc2" "$T/state/a1" "$T/state/a2"

section "chat notifications"
printf 'https://discord.example/api/webhooks/1/DSECRET\n' > "$T/etc/discord.url"
printf 'TGSECRET\n-100123\n' > "$T/etc/tg"
printf 'https://ntfy.example/NSECRET\n' > "$T/etc/ntfy.url"
printf 'http://127.0.0.1:8099/hook/WSECRET\n' > "$T/etc/hook.url"
cat > "$T/etc/relrotate.conf" <<EOF
MAIL_TO=root@example.net
NOTIFY=(discord:$T/etc/discord.url telegram:$T/etc/tg ntfy:$T/etc/ntfy.url webhook:$T/etc/hook.url)
EOF
reset_logs; web_install_old; web_recipe minor api-digest
rc=0; out="$("$RR" update web 2>&1)" || rc=$?
check "update with NOTIFY destinations succeeds" test "$rc" = 0
check "discord URL handed to curl on stdin" grep -qF 'url = "https://discord.example/api/webhooks/1/DSECRET"' "$T/log/curl-config"
check "telegram bot URL built from the file" grep -qF 'url = "https://api.telegram.org/botTGSECRET/sendMessage"' "$T/log/curl-config"
check "ntfy and a local http webhook too" bash -c "grep -qF 'https://ntfy.example/NSECRET' '$T/log/curl-config' && grep -qF 'http://127.0.0.1:8099/hook/WSECRET' '$T/log/curl-config'"
check "no secret on a curl command line" bash -c "! grep -qE 'DSECRET|TGSECRET|NSECRET|WSECRET' '$T/log/curl'"
# shellcheck disable=SC2016  # $1 expands in the inner shell
check "no secret in the log" bash -c '! grep -qE "DSECRET|TGSECRET|NSECRET|WSECRET" <<<"$1"' _ "$out"
check "discord gets the message as content" grep -qE '^\{"content":"\[relrotate\] [^ ]+ web: updated 1.2.3 -> 1.3.0' "$T/log/bodies"
check "discord mentions are disabled" grep -qF '"allowed_mentions":{"parse":[]}' "$T/log/bodies"
check "telegram gets the chat id" grep -qF '"chat_id":"-100123"' "$T/log/bodies"
check "ntfy gets a Title header, from the config on stdin" grep -qE '^header = "Title: \[relrotate\] [^ ]+ web: updated 1.2.3 -> 1.3.0' "$T/log/curl-config"
check "  and no Title on the curl command line" bash -c "! grep -q Title '$T/log/curl'"
check "webhook gets JSON with host, app and title" grep -qE '"source":"relrotate","host":"[^"]+","app":"web","title":"[^"]+ web: updated 1.2.3 -> 1.3.0"' "$T/log/bodies"
check "https only for https destinations" bash -c "grep -m1 'application/json' '$T/log/curl' | grep -qF -- '--proto =https --proto-redir =https'"
check "http allowed for an http destination" grep -qF -- '--proto =http,https' "$T/log/curl"
check "mail still sent" grep -q 'updated 1.2.3 -> 1.3.0' "$T/log/mail"
reset_logs; web_install_old; touch "$T/fail-notify"
rc=0; out="$("$RR" update web 2>&1)" || rc=$?
check "a destination that fails does not fail the update" test "$rc" = 0
check "  it is a warning" grep -q 'level=warning.*sending notification failed' <<<"$out"
printf 'MAIL_TO=""\nNOTIFY=(discord:%s)\n' "$T/etc/nonexistent" > "$T/etc/relrotate.conf"
reset_logs; web_install_old
out="$("$RR" update web 2>&1)" || true
check "an unreadable destination file is a warning" grep -q 'level=warning.*not readable' <<<"$out"
printf 'ftp://x.example/\n' > "$T/etc/ftp.url"
printf 'NOTIFY=(webhook:%s)\n' "$T/etc/ftp.url" > "$T/etc/relrotate.conf"
reset_logs; web_install_old
out="$("$RR" update web 2>&1)" || true
check "a non-http(s) URL is refused" grep -q 'notify URL must be http' <<<"$out"
printf 'http://discord.example/api/webhooks/1/DSECRET\n' > "$T/etc/discord-http.url"
printf 'NOTIFY=(discord:%s)\n' "$T/etc/discord-http.url" > "$T/etc/relrotate.conf"
reset_logs; web_install_old
out="$("$RR" update web 2>&1)" || true
check "http:// is refused for discord (it carries the secret)" bash -c "grep -q 'notify URL must be https' <<<\"\$1\" && ! grep -q DSECRET '$T/log/curl-config' 2>/dev/null" _ "$out"
printf 'NOTIFY=(slack:/etc/x)\n' > "$T/etc/relrotate.conf"
check "an unknown NOTIFY kind is a config error" test "$(rc_of "$RR" status)" = 2
printf 'NOTIFY=(discord:relative.url)\n' > "$T/etc/relrotate.conf"
check "a relative NOTIFY file is a config error" test "$(rc_of "$RR" status)" = 2
long="$(printf 'x%.0s' {1..3000})"
reset_logs
bash -c ". '$here/../lib/common.sh'; . '$here/../lib/source.sh'; . '$here/../lib/notify.sh'; CURL='$T/bin/curl'; APP=u
    send_chat discord '$T/etc/discord.url' title '$long'" >/dev/null 2>&1
check "a long message is cut below Discord's 2000 characters" \
    bash -c "c=\$(grep -o '\"content\":\"[^\"]*\"' '$T/log/bodies'); (( \${#c} < 2000 )) && grep -qF 'cut; see relrotate status' <<<\"\$c\""
printf 'https://ntfy.example/t\n' > "$T/etc/ntfy2.url"; reset_logs
bash -c ". '$here/../lib/common.sh'; . '$here/../lib/source.sh'; . '$here/../lib/notify.sh'; CURL='$T/bin/curl'; APP=u
    send_chat ntfy '$T/etc/ntfy2.url' title '$long$long'" >/dev/null 2>&1
check "a long ntfy body is cut below its 4096 bytes" \
    bash -c "l=\$(tr '\n' ' ' < '$T/log/bodies'); (( \${#l} < 4000 )) && grep -qF 'cut; see relrotate status' <<<\"\$l\""

harness_report
