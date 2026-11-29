#!/usr/bin/env bash
# NOTIFY_POLICY and the summary: queue, batch and digest delivery.
# Run alone: bash tests/areas/NAME.sh; all areas: tests/run.sh [AREA...]
# shellcheck source=tests/harness.sh
. "$(dirname "$0")/../harness.sh"

section "NOTIFY_POLICY and the summary"
echo 'MAIL_TO=root@example.net' > "$T/etc/relrotate.conf"
# The batch: "COUNT DEST" progress lines, "--", the event lines (lib/spool.sh).
# batch_seed [PROGRESS...]: write one, the events from stdin.
batch_seed() { { (( ! $# )) || printf '%s\n' "$@"; echo --; cat; } > "$T/state/.outbox.batch"; }
batch_events() { sed '0,/^--$/d' "$T/state/.outbox.batch"; }
rm -f "$T/state/.outbox" "$T/state/.outbox.batch"
printf 'MAIL_TO=root@example.net\nNOTIFY_POLICY=failures\n' > "$T/etc/relrotate.conf"
reset_logs; web_install_old; web_recipe minor api-digest
check "failures: update succeeds" "$RR" update web
check "  no mail for the update" bash -c "! grep -q 'updated 1.2.3' '$T/log/mail' 2>/dev/null"
check "  queued for the summary" grep -q '"subject":"updated 1.2.3 -> 1.3.0"' "$T/state/.outbox"
reset_logs; web_install_old; web_recipe minor api-digest
echo 'pre_update() { false; }' >> "$T/etc/apps.d/web.conf"
"$RR" update web >/dev/null 2>&1 || true
check "failures: a failure is mailed at once" grep -q 'failed before install' "$T/log/mail"
check "  and not queued" bash -c "! grep -q 'failed before install' '$T/state/.outbox'"
reset_logs
check "digest sends the queue" "$RR" digest
check "  as one mail" test "$(grep -c '^Subject:' "$T/log/mail")" = 1
check "  listing the update" grep -q 'web: updated 1.2.3 -> 1.3.0' "$T/log/mail"
# updated + "2.0.0 available" twice (the failed run's fresh state saw it again)
check "  the subject counts the events" grep -qE '^Subject: \[relrotate\] [^ ]+: 3 events$' "$T/log/mail"
check "  the queue is empty afterwards" bash -c "test ! -s '$T/state/.outbox' && test ! -e '$T/state/.outbox.batch'"
reset_logs
check "an empty queue sends nothing" bash -c "'$RR' digest 2>/dev/null && test ! -e '$T/log/mail'"
printf 'MAIL_TO=root@example.net\nNOTIFY_POLICY=digest\n' > "$T/etc/relrotate.conf"
reset_logs; web_install_old; web_recipe minor api-digest
echo 'pre_update() { false; }' >> "$T/etc/apps.d/web.conf"
"$RR" update web >/dev/null 2>&1 || true
check "digest: a failure waits for the summary too" bash -c "test ! -e '$T/log/mail' && grep -q 'failed before install' '$T/state/.outbox'"
printf '#!/usr/bin/env bash\ncat >/dev/null; exit 1\n' > "$T/sendmail-fail"; chmod +x "$T/sendmail-fail"
check "a summary that cannot be sent fails and is kept" \
    bash -c "RELROTATE_SENDMAIL='$T/sendmail-fail' '$RR' digest 2>/dev/null; test \$? = 1 && test -s '$T/state/.outbox.batch'"
check "  and goes out with the next digest" \
    bash -c "'$RR' digest 2>/dev/null && grep -q 'failed before install' '$T/log/mail' && test ! -e '$T/state/.outbox.batch'"
check "  alerts are counted in the subject" grep -qE '^Subject: .*, 1 need attention$' "$T/log/mail"
check "  an alert carries its full text" grep -q '^    relrotate could not update web' "$T/log/mail"
printf '{"t":"x","app":"web","level":"info","subject":"good line","body":""}\n{"t":"torn\n' > "$T/state/.outbox"
reset_logs; rc=0; out="$("$RR" digest 2>&1)" || rc=$?
check "an unreadable queue line is dropped, the rest is sent" bash -c "test $rc = 0 && grep -q 'web: good line' '$T/log/mail'"
check "  with a warning" grep -q 'dropped unreadable summary lines.*lines=1' <<<"$out"
printf '{"t":"x","app":"web","level":"info","subject":"before half","body":""}\n{"t":"torn' > "$T/state/.outbox"
reset_logs; rc=0; out="$("$RR" digest 2>&1)" || rc=$?
check "a queue ending in a half line with no newline: the rest is sent" bash -c "test $rc = 0 && grep -q 'web: before half' '$T/log/mail'"
check "  and the half line is reported as dropped" grep -q 'dropped unreadable summary lines.*lines=1' <<<"$out"
printf 'https://discord.example/api/webhooks/1/DSECRET\n' > "$T/etc/discord.url"
printf 'MAIL_TO=root@example.net\nNOTIFY_POLICY=digest\nNOTIFY=(discord:%s)\n' "$T/etc/discord.url" > "$T/etc/relrotate.conf"
printf '{"t":"x","app":"web","level":"info","subject":"partial","body":""}\n' > "$T/state/.outbox"
reset_logs; touch "$T/fail-notify"
check "mail sent but discord down: the digest fails" test "$(rc_of "$RR" digest)" = 1
rm -f "$T/fail-notify"
check "  the retry reaches discord" bash -c "'$RR' digest 2>/dev/null && test \$(grep -c '\"content\":.*partial' '$T/log/bodies') = 2"
check "  and does not mail again" test "$(grep -c '^Subject:' "$T/log/mail")" = 1
check "  then the batch is gone" test ! -e "$T/state/.outbox.batch"
printf '{"t":"x","app":"web","level":"info","subject":"fd","body":""}\n' > "$T/state/.outbox"
printf 'MAIL_TO=root@example.net\nNOTIFY_POLICY=digest\n' > "$T/etc/relrotate.conf"
cat > "$T/sendmail-fd7" <<STUB
#!/usr/bin/env bash
if ( : >&7 ) 2>/dev/null; then echo open > "$T/fd7-mail"; else echo closed > "$T/fd7-mail"; fi
cat >/dev/null
STUB
chmod +x "$T/sendmail-fd7"
RELROTATE_SENDMAIL="$T/sendmail-fd7" "$RR" digest >/dev/null 2>&1 || true
check "sendmail does not inherit the digest lock fd" test "$(cat "$T/fd7-mail" 2>/dev/null)" = closed
rm -f "$T/sendmail-fd7" "$T/fd7-mail"
# A destination that always fails must not hold up the others, nor lose its own events.
printf 'https://ntfy.example/NSECRET\n' > "$T/etc/ntfy.url"
printf 'MAIL_TO=none\nNOTIFY_POLICY=digest\nNOTIFY=(discord:%s ntfy:%s)\n' "$T/etc/discord.url" "$T/etc/ntfy.url" > "$T/etc/relrotate.conf"
ev_line() { printf '{"t":"x","app":"web","level":"info","subject":"%s","body":""}\n' "$1"; }
sent_to() { grep -F "$1" "$T/log/sent" 2>/dev/null | grep -oE 'web: [a-z]+[0-9]+' | grep -oE '[a-z]+[0-9]+$' | tr '\n' ' ' || true; }
rm -f "$T/state/.outbox" "$T/state/.outbox.batch"
reset_logs; printf NSECRET > "$T/fail-notify-url"
{ ev_line ev1; ev_line ev2; } > "$T/state/.outbox"
check "dead destination: the digest fails" test "$(rc_of "$RR" digest)" = 1
{ ev_line ev3; } >> "$T/state/.outbox"
check "  next digest still fails, the queue is folded in" test "$(rc_of "$RR" digest)" = 1
check "  the working destination got each event once, in order" test "$(sent_to DSECRET)" = "ev1 ev2 ev3 "
check "  the queue did not pile up" test ! -s "$T/state/.outbox"
rm -f "$T/fail-notify-url"
check "  the destination back up: the digest succeeds" test "$(rc_of "$RR" digest)" = 0
check "  it got everything it missed, once, in order" test "$(sent_to NSECRET)" = "ev1 ev2 ev3 "
check "  the working one got nothing twice" test "$(sent_to DSECRET)" = "ev1 ev2 ev3 "
check "  all batch files are gone" test -z "$(compgen -G "$T/state/.outbox.batch*" || true)"
reset_logs
{ echo '{}'; echo '{"a":1}'; echo '{"t":"x","app":"web","level":"alert","body":"b"}'; ev_line ev4; } > "$T/state/.outbox"
rc=0; out="$("$RR" digest 2>&1)" || rc=$?
check "lines that are JSON but no event are dropped like torn ones" bash -c "test $rc = 0 && grep -qF '1 event\\n' '$T/log/sent' && ! grep -q 'null null\|need attention' '$T/log/sent' && grep -q 'dropped unreadable summary lines.*lines=3' <<<\"\$1\"" _ "$out"
reset_logs; printf NSECRET > "$T/fail-notify-url"
for i in {1..1005}; do ev_line "c$i"; done > "$T/state/.outbox"
rc=0; out="$("$RR" digest 2>&1)" || rc=$?
check "the cap keeps the newest 1000 events of a failing destination" test "$(batch_events | wc -l):$(batch_events | sed -n '1p;$p' | jq -r .subject | tr '\n' ' ')" = "1000:c6 c1005 "
check "  and warns that it dropped the oldest" grep -q 'level=warning.*dropped.*events.*dropped=5' <<<"$out"
{ ev_line c1006; } > "$T/state/.outbox"; rm -f "$T/log/sent"; "$RR" digest >/dev/null 2>&1 || true
check "  the destination that works still gets the new event only" test "$(sent_to DSECRET)" = "c1006 "
rm -f "$T/fail-notify-url" "$T/state/.outbox" "$T/state/.outbox.batch"
# A .sent left behind without its batch (killed between the two removals) must not swallow new events.
reset_logs
printf '5 discord:%s\n5 ntfy:%s\n' "$T/etc/discord.url" "$T/etc/ntfy.url" > "$T/state/.outbox.sending.sent"
{ ev_line ev1; ev_line ev2; } > "$T/state/.outbox"
check "a stale .sent without a batch: the digest still succeeds" test "$(rc_of "$RR" digest)" = 0
check "  and both destinations got both new events" test "$(sent_to DSECRET)" = "ev1 ev2 " -a "$(sent_to NSECRET)" = "ev1 ev2 "
check "  and the leftover is removed" test ! -e "$T/state/.outbox.sending.sent"
reset_logs
ev_line ev3 | batch_seed "9 discord:$T/etc/discord.url"
rc=0; out="$("$RR" digest 2>&1)" || rc=$?
check "a count beyond the batch is stale: sent from the start (a duplicate beats a loss), with a warning" bash -c "test $rc = 0 && grep -q 'level=warning.*stale' <<<\"\$1\" && test \"\$(grep -F DSECRET '$T/log/sent' | grep -c ev3)\" = 1" _ "$out"
rm -f "$T/state/.outbox" "$T/state/.outbox.batch"
rm -rf "$T/etc2" "$T/state/a1" "$T/state/a2" "$T/state/.outbox"; mkdir -p "$T/etc2/apps.d"
printf 'MAIL_TO=root@example.net\nNOTIFY_POLICY=digest\n' > "$T/etc2/relrotate.conf"
reset_logs; web_install_old; web_recipe minor api-digest
cp "$T/etc/apps.d/web.conf" "$T/etc2/apps.d/a1.conf"; cp "$T/etc/apps.d/web.conf" "$T/etc2/apps.d/a2.conf"
RELROTATE_CONF_DIR="$T/etc2" "$RR" update-all >/dev/null 2>&1 || true
check "update-all with a summary policy: one mail" test "$(grep -c '^Subject:' "$T/log/mail")" = 1
check "  naming both apps" bash -c "grep -q ' a1: ' '$T/log/mail' && grep -q ' a2: ' '$T/log/mail'"
# A healthy app and a summary that cannot be sent: update-all fails (#200).
rm -rf "$T/etc2/apps.d/a2.conf" "$T/state/a1"
reset_logs; web_install_old; web_recipe minor api-digest
rc=0; RELROTATE_CONF_DIR="$T/etc2" RELROTATE_SENDMAIL="$T/sendmail-fail" "$RR" update-all >/dev/null 2>&1 || rc=$?
check "update-all, the app updates, the summary cannot be sent: exit 1, the batch is kept (#200)" bash -c "[[ $rc == 1 && \$(readlink '$T/www/demo') == '$T/www/demo-releases/1.3.0' ]] && grep -q 'updated 1.2.3 -> 1.3.0' '$T/state/.outbox.batch'"
check "  the next run sends it and exits 0" bash -c "RELROTATE_CONF_DIR='$T/etc2' '$RR' update-all >/dev/null 2>&1 && grep -q 'a1: updated 1.2.3 -> 1.3.0' '$T/log/mail' && test ! -e '$T/state/.outbox.batch'"
printf '{"t":"x","app":"web","level":"info","subject":"held","body":""}\n' > "$T/state/.outbox"; mkdir "$T/state/.outbox.batch.tmp"
check "  queued events that are held back: exit 1" test "$(RELROTATE_CONF_DIR="$T/etc2" rc_of "$RR" update-all)" = 1
rm -r "$T/state/.outbox.batch.tmp"; rm -f "$T/state/.outbox"
rm -rf "$T/etc2" "$T/state/a1" "$T/state/a2"
# A directory in the queue's place: unwritable even for root.
printf 'MAIL_TO=root@example.net\nNOTIFY_POLICY=digest\nNOTIFY=(discord:%s)\n' "$T/etc/discord.url" > "$T/etc/relrotate.conf"
rm -f "$T/state/.outbox"; mkdir "$T/state/.outbox"
reset_logs; web_install_old; web_recipe minor api-digest
echo 'pre_update() { false; }' >> "$T/etc/apps.d/web.conf"
out="$("$RR" update web 2>&1)" || true
check "digest, unwritable queue: the alert is mailed at once" grep -q 'failed before install' "$T/log/mail"
check "  and reaches the chat destination" grep -q 'failed before install' "$T/log/sent"
check "  the queueing failure is logged" grep -q 'level=warning.*could not queue the notification' <<<"$out"
# The summary cannot open that queue either (#196).
reset_logs; rc=0; out="$("$RR" digest 2>&1)" || rc=$?
check "digest, queue unopenable: exit 1, the err line names the file, not 'empty' (#196)" bash -c "[[ $rc == 1 ]] && grep -q 'level=err.*cannot open the queue file $T/state/.outbox ' <<<\"\$1\" && ! grep -q digest-empty <<<\"\$1\"" _ "$out"
check "  one alert is mailed at once, and reaches the chat destination" bash -c "test \$(grep -c '^Subject:.*cannot open the summary queue file' '$T/log/mail') = 1 && grep -q 'cannot open the summary queue file' '$T/log/sent'"
# A healthy app, so that only the summary step can fail update-all.
rm -rf "$T/etc2" "$T/state/a1"; mkdir -p "$T/etc2/apps.d"; cp "$T/etc/relrotate.conf" "$T/etc2/"
reset_logs; web_install_old; web_recipe minor api-digest; cp "$T/etc/apps.d/web.conf" "$T/etc2/apps.d/a1.conf"
rc=0; out="$(RELROTATE_CONF_DIR="$T/etc2" "$RR" update-all 2>&1)" || rc=$?
check "update-all, queue unopenable, the app updates: the summary step fails it (#196)" bash -c "[[ $rc == 1 && \$(readlink '$T/www/demo') == '$T/www/demo-releases/1.3.0' ]] && grep -q 'level=err.*cannot open the queue file' <<<\"\$1\" && ! grep -q digest-empty <<<\"\$1\" && grep -q '^Subject:.*cannot open the summary queue file' '$T/log/mail'" _ "$out"
reset_logs; ev_line waiting1 | batch_seed; touch "$T/fail-notify"
rc=0; out="$(RELROTATE_CONF_DIR="$T/etc2" "$RR" update-all 2>&1)" || rc=$?
check "  a batch that cannot be sent either: still exit 1, the batch is kept" bash -c "[[ $rc == 1 ]] && grep -q 'summary not sent everywhere' <<<\"\$1\" && grep -q waiting1 '$T/state/.outbox.batch'" _ "$out"
reset_logs; ev_line waiting2 | batch_seed
rc=0; out="$(RELROTATE_CONF_DIR="$T/etc2" "$RR" update-all 2>&1)" || rc=$?
check "  a waiting batch is still delivered, and the run still fails" bash -c "[[ $rc == 1 ]] && grep -q 'web: waiting2' '$T/log/mail' && grep -q 'web: waiting2' '$T/log/sent' && test ! -e '$T/state/.outbox.batch' && grep -q 'event=digest-sent events=1' <<<\"\$1\"" _ "$out"
rm -rf "$T/etc2" "$T/state/a1" "$T/state/.outbox"
# A half line left by a failed append must not take the next event with it.
printf 'MAIL_TO=root@example.net\nNOTIFY_POLICY=digest\n' > "$T/etc/relrotate.conf"
printf '{"t":"x","app":"web","lev' > "$T/state/.outbox"
reset_logs; nt "STATE_ROOT='$T/state'; spool_append alert later-alert body" >/dev/null
check "an event queued after a half line is delivered" bash -c "'$RR' digest >/dev/null 2>&1 && grep -q 'later-alert' '$T/log/mail'"
# The queue cannot be copied into the batch. errexit off, as under update-all's "cmd_digest || rc=1".
flush() { nt "STATE_ROOT='$T/state' MAIL_TO=root@example.net SENDMAIL='$T/bin/sendmail' NOTIFY=(); digest_flush || echo rc=\$?"; }
reset_logs; ev_line kept1 > "$T/state/.outbox"; mkdir "$T/state/.outbox.batch.tmp"
out="$(flush)"
check "the batch cannot be written: the queue keeps its events" grep -q '"kept1"' "$T/state/.outbox"
check "  the flush fails and says why, not 'empty'" bash -c "grep -qx rc=1 <<<\"\$1\" && grep -q 'level=warning.*could not copy the queued events' <<<\"\$1\" && ! grep -q digest-empty <<<\"\$1\"" _ "$out"
rm -rf "$T/state/.outbox.batch.tmp"
check "  they go out with the next flush" bash -c "'$RR' digest >/dev/null 2>&1 && grep -q 'web: kept1' '$T/log/mail'"
reset_logs; ev_line old1 | batch_seed; ev_line kept2 > "$T/state/.outbox"; mkdir "$T/state/.outbox.batch.tmp"
out="$(flush)"
check "an older batch still goes out when the copy fails, without the queued event" bash -c "grep -q 'web: old1' '$T/log/mail' && ! grep -q kept2 '$T/log/mail'"
check "  the flush fails and the queue keeps its events" bash -c "grep -qx rc=1 <<<\"\$1\" && grep -q '\"kept2\"' '$T/state/.outbox'" _ "$out"
rm -rf "$T/state/.outbox.batch.tmp"; reset_logs
check "  the next flush sends only what was held back" bash -c "'$RR' digest >/dev/null 2>&1 && grep -q 'web: kept2' '$T/log/mail' && ! grep -q old1 '$T/log/mail'"
# A batch with lines jq cannot read, as an older version could leave it.
reset_logs; { ev_line good1; printf '{"t":"torn\n'; ev_line good2; } | batch_seed; : > "$T/state/.outbox"
out="$(flush)"
check "a torn batch line: the other events are delivered" bash -c "grep -q 'web: good1' '$T/log/mail' && grep -q 'web: good2' '$T/log/mail' && grep -qE '^Subject: .*: 2 events$' '$T/log/mail' && test ! -e '$T/state/.outbox.batch'"
check "  and the torn line is reported as dropped" grep -q 'level=warning.*dropped unreadable summary lines.*lines=1' <<<"$out"
reset_logs; printf '{}\n{"t":"torn' | batch_seed
out="$(flush)"
check "a batch of only garbage: no message is sent, the batch is kept" bash -c "test ! -e '$T/log/mail' && test \"\$(wc -c < '$T/state/.outbox.batch')\" = 16"
check "  the flush fails and says why, not 'sent' or 'empty'" bash -c "grep -qx rc=1 <<<\"\$1\" && grep -q 'level=warning.*no readable summary' <<<\"\$1\" && ! grep -qE 'event=digest-(sent|empty)' <<<\"\$1\"" _ "$out"
reset_logs; printf '{"t":"torn' | batch_seed; ev_line after1 > "$T/state/.outbox"; out="$(flush)"
check "an event copied after a half batch line does not join it, and is delivered" bash -c "grep -q 'web: after1' '$T/log/mail' && test ! -e '$T/state/.outbox.batch'"
reset_logs; ev_line render1 | batch_seed
out="$(nt "STATE_ROOT='$T/state' MAIL_TO=root@example.net SENDMAIL='$T/bin/sendmail' NOTIFY=(); jq() { [[ \$1 != -rs ]] && command jq \"\$@\"; }; digest_flush || echo rc=\$?")"
check "a summary that cannot be rendered is not sent, the batch is kept" bash -c "grep -qx rc=1 <<<\"\$1\" && test ! -e '$T/log/mail' && grep -q '\"render1\"' '$T/state/.outbox.batch'" _ "$out"
rm -f "$T/state/.outbox.batch"
# Nothing to send, and the empty batch cannot be removed.
reset_logs; rm -f "$T/state/.outbox"; : > "$T/state/.outbox.batch"
out="$(nt "STATE_ROOT='$T/state' NOTIFY=(); rm() { local a; for a; do [[ \$a != '$T/state/.outbox.batch' ]] || return 1; done; command rm \"\$@\"; }; digest_flush || echo rc=\$?")"
check "an empty batch that cannot be removed: rc 1, a warning names it, not 'empty' (#212)" bash -c "grep -qx rc=1 <<<\"\$1\" && grep -q 'level=warning.*could not remove $T/state/.outbox.batch\"' <<<\"\$1\" && ! grep -q digest-empty <<<\"\$1\"" _ "$out"
rm -f "$T/state/.outbox.batch"
# A waiting batch that cannot be read is not an empty one (#198). Mode 000 does not
# stop root: the batch is a link to /proc/self/mem, whose read fails for everyone.
reset_logs; rm -f "$T/state/.outbox"
ln -s /proc/self/mem "$T/state/.outbox.batch"
rc=0; out="$("$RR" digest 2>&1)" || rc=$?
check "an unreadable batch, empty queue: it is kept, with the progress in it (#198)" test -L "$T/state/.outbox.batch"
check "  exit 1, the err line names it, not 'empty' or 'sent'" bash -c "[[ $rc == 1 ]] && grep -q 'level=err.*cannot read the waiting batch $T/state/.outbox.batch ' <<<\"\$1\" && ! grep -qE 'event=digest-(sent|empty)' <<<\"\$1\"" _ "$out"
check "  one alert is mailed at once" test "$(grep -c '^Subject:.*cannot read the waiting summary batch' "$T/log/mail")" = 1
reset_logs; ev_line queued1 > "$T/state/.outbox"
check "  with queued events: exit 1" test "$(rc_of "$RR" digest)" = 1
check "  and they stay queued, the batch untouched" bash -c "grep -q queued1 '$T/state/.outbox' && test -L '$T/state/.outbox.batch'"
# Readable again: the first line was already sent to mail, the second was not.
reset_logs; rm -f "$T/state/.outbox.batch"; { ev_line had1; ev_line missed1; } | batch_seed "1 mail"
check "  readable again: the digest succeeds" test "$(rc_of "$RR" digest)" = 0
check "  its unsent events and the queued one are delivered, the sent one not again" bash -c "grep -q 'web: missed1' '$T/log/mail' && grep -q 'web: queued1' '$T/log/mail' && ! grep -q 'web: had1' '$T/log/mail' && test ! -e '$T/state/.outbox.batch'"
rm -f "$T/state/.outbox"
# A sent batch or an old .sent that cannot be removed, and a queue that cannot be emptied (#203).
# rm refuses one path (a stub; works for root too). For the queue, a directory takes
# its place right after it was read. sendmail-block puts one at $BLOCK during the send.
rm_refuses() {
    cat > "$T/bin/rm" <<STUB
#!/usr/bin/env bash
for a; do [[ "\$a" != "$T/state/$1" ]] || { echo "rm: cannot remove '\$a'" >&2; exit 1; }; done
exec "$T/sysbin/rm" "\$@"
STUB
    chmod +x "$T/bin/rm"
}
cat > "$T/sendmail-block" <<STUB
#!/usr/bin/env bash
"$T/bin/sendmail" || exit
f="$T/state/\${BLOCK:-}"
[[ -n "\${BLOCK:-}" && ! -d "\$f" ]] || exit 0
[[ ! -e "\$f" ]] || mv "\$f" "\$f.aside"
mkdir "\$f"
STUB
chmod +x "$T/sendmail-block"
block_queue() {
    cat > "$T/bin/jq" <<STUB
#!/usr/bin/env bash
"$T/sysbin/jq" "\$@" || exit
if [[ "\$1" == -cR && -f "$T/state/.outbox" ]]; then rm "$T/bin/jq"; mv "$T/state/.outbox" "$T/state/.outbox.aside"; mkdir "$T/state/.outbox"; fi
STUB
    chmod +x "$T/bin/jq"
}
unblock() { rm -r "${T:?}/state/$1"; [[ ! -e "$T/state/$1.aside" ]] || mv "$T/state/$1.aside" "$T/state/$1"; }
run203() { rc=0; out="$(RELROTATE_CONF_DIR="$T/etc2" RELROTATE_SENDMAIL="$T/sendmail-block" "$RR" "$cmd" 2>&1)" || rc=$?; }
fresh203() {   # one queued event, and for update-all a healthy app, so that only the summary step can fail it
    reset_logs; rm -rf "$T/etc2" "$T/state/a1" "$T"/state/.outbox*; mkdir -p "$T/etc2/apps.d"
    printf 'MAIL_TO=root@example.net\nNOTIFY_POLICY=digest\n' > "$T/etc2/relrotate.conf"
    if [[ "$cmd" == update-all ]]; then web_install_old; web_recipe minor api-digest; cp "$T/etc/apps.d/web.conf" "$T/etc2/apps.d/a1.conf"; fi
    ev_line first1 > "$T/state/.outbox"
}
mailed() { grep -c "web: $1\$" "$T/log/mail" 2>/dev/null || true; }
for cmd in digest update-all; do
    fresh203; rm_refuses .outbox.batch; run203
    check "$cmd, the sent batch cannot be removed: exit 1, a warning names it (#203)" bash -c "[[ $rc == 1 && $(mailed first1) == 1 ]] && grep -q 'level=warning.*could not remove $T/state/.outbox.batch;' <<<\"\$1\"" _ "$out"
    command rm "$T/bin/rm"; ev_line later1 >> "$T/state/.outbox"; : > "$T/log/mail"; run203
    check "  the next run sends the new event, not the sent one again, and cleans up" test "$rc:$(mailed later1):$(mailed first1):$(compgen -G "$T/state/.outbox.batch*" || true)" = 0:1:0:
    # The only .sent left is an old one, carried over (mail had first1).
    fresh203; mv "$T/state/.outbox" "$T/state/.outbox.sending"; echo '1 mail' > "$T/state/.outbox.sending.sent"
    rm_refuses .outbox.sending.sent; run203
    check "$cmd, .sent cannot be removed: exit 1, a warning names it (#203)" bash -c "[[ $rc == 1 && ! -s '$T/log/mail' ]] && grep -q 'level=warning.*cannot remove the leftover send progress $T/state/.outbox.sending.sent;' <<<\"\$1\"" _ "$out"
    ev_line later2 >> "$T/state/.outbox"; run203
    check "  while it stays: exit 1, a warning names it, the new event stays queued" bash -c "[[ $rc == 1 && ! -s '$T/log/mail' ]] && grep -q 'level=warning.*cannot remove the leftover send progress $T/state/.outbox.sending.sent;' <<<\"\$1\" && grep -q later2 '$T/state/.outbox'" _ "$out"
    command rm "$T/bin/rm"; run203
    check "  the next run delivers it, not the old sent one" test "$rc:$(mailed later2):$(mailed first1)" = 0:1:0
    fresh203; block_queue; run203
    check "$cmd, the queue cannot be emptied: exit 1, a warning names it, not 'empty' (#203)" bash -c "[[ $rc == 1 ]] && grep -q 'level=warning.*could not empty the queue file $T/state/.outbox;' <<<\"\$1\" && ! grep -qE 'digest-empty|sent twice' <<<\"\$1\"" _ "$out"
    check "  the events stay queued, and the batch has no copy" test "$(grep -c first1 "$T/state/.outbox.aside"):$(batch_events | wc -l)" = 1:0
    unblock .outbox; ev_line later3 >> "$T/state/.outbox"; run203
    check "  the next run delivers them, each once" test "$rc:$(mailed first1):$(mailed later3)" = 0:1:1
    fresh203; ev_line older1 | batch_seed; block_queue; run203
    check "$cmd, the queue cannot be emptied with a batch waiting: only the batch is sent, exit 1" test "$rc:$(mailed older1):$(mailed first1)" = 1:1:0
    unblock .outbox; : > "$T/log/mail"; run203
    check "  the next run delivers the queued event once, the batch not again" test "$rc:$(mailed first1):$(mailed older1)" = 0:1:0
done
rm -rf "$T/etc2" "$T/state/a1" "$T"/state/.outbox* "$T/bin/jq"
# The send progress cannot be saved (#205): a directory where the batch's temporary
# file goes, put there during the send (the copy from the queue needs that file too).
unsaved="level=warning.*could not save the send progress $T/state/.outbox.batch;"
printf 'MAIL_TO=root@example.net\nNOTIFY_POLICY=digest\n' > "$T/etc/relrotate.conf"
reset_logs; ev_line saved1 > "$T/state/.outbox"
rc=0; out="$(BLOCK=.outbox.batch.tmp RELROTATE_SENDMAIL="$T/sendmail-block" "$RR" digest 2>&1)" || rc=$?
check "sent, the progress cannot be saved: exit 1, a warning names it (#205)" bash -c "[[ $rc == 1 ]] && grep -q '$unsaved' <<<\"\$1\" && grep -q 'web: saved1' '$T/log/mail'" _ "$out"
rm -r "$T/state/.outbox.batch.tmp"; ev_line saved2 > "$T/state/.outbox"
out="$(BLOCK=.outbox.batch.tmp nt "STATE_ROOT='$T/state' MAIL_TO=root@example.net SENDMAIL='$T/sendmail-block' NOTIFY=(); digest_flush || echo rc=\$?")"
check "  with errexit off, as under update-all: the same" bash -c "grep -qx rc=1 <<<\"\$1\" && grep -q '$unsaved' <<<\"\$1\" && grep -q 'web: saved2' '$T/log/mail'" _ "$out"
rm -r "$T/state/.outbox.batch.tmp"; rm -f "$T/sendmail-block"
# A trim whose lowered counts cannot be saved. Both destinations had c1-c3 and fail now,
# so the trim's save is the only one after the copy. curl_block CMD: run before each send.
curl_block() {
    cat > "$T/curl-block" <<STUB
#!/usr/bin/env bash
$1
exec "$T/bin/curl" "\$@"
STUB
    chmod +x "$T/curl-block"
}
printf 'https://hook.example/ONE\n' > "$T/etc/one.url"; printf 'https://hook.example/TWO\n' > "$T/etc/two.url"
printf 'MAIL_TO=none\nNOTIFY_POLICY=digest\nNOTIFY=(webhook:%s webhook:%s)\n' "$T/etc/one.url" "$T/etc/two.url" > "$T/etc/relrotate.conf"
reset_logs; touch "$T/fail-notify"; rm -f "$T"/state/.outbox*
for i in {1..3}; do ev_line "c$i"; done | batch_seed "3 webhook:$T/etc/one.url" "3 webhook:$T/etc/two.url"
for i in {4..1005}; do ev_line "c$i"; done > "$T/state/.outbox"
curl_block "mkdir -p '$T/state/.outbox.batch.tmp'"
rc=0; out="$(RELROTATE_CURL="$T/curl-block" "$RR" digest 2>&1)" || rc=$?
check "trim, the lowered counts cannot be saved: exit 1, a warning names the file (#205)" bash -c "[[ $rc == 1 ]] && grep -q '$unsaved' <<<\"\$1\"" _ "$out"
check "  the batch is not trimmed, the counts are the old ones" test "$(batch_events | wc -l):$(grep -c '^3 webhook:' "$T/state/.outbox.batch")" = 1005:2
rm -r "$T/state/.outbox.batch.tmp"; rm -f "$T/fail-notify"
check "  the next digest succeeds" test "$(rc_of "$RR" digest)" = 0
for u in ONE TWO; do
    check "  $u got every event it lacked" test "$(sent_to "/$u")" = "$(printf 'c%s ' {4..1005})"
done
# A write that fails before the last destination, which has no count yet: the loop ends with success.
reset_logs; printf TWO > "$T/fail-notify-url"; ev_line full1 > "$T/state/.outbox"
curl_block "ln -sfn /dev/full '$T/state/.outbox.batch.tmp'"
rc=0; out="$(RELROTATE_CURL="$T/curl-block" "$RR" digest 2>&1)" || rc=$?
check "a full filesystem under the progress save is a failed save too (#205)" bash -c "[[ $rc == 1 && ! -L '$T/state/.outbox.batch' ]] && grep -q '$unsaved' <<<\"\$1\" && grep -q full1 '$T/state/.outbox.batch'" _ "$out"
rm -f "$T/fail-notify-url" "$T/curl-block" "$T"/state/.outbox*
# No destination at all: the summary keeps its events instead of calling them sent (#213).
printf 'MAIL_TO=none\nNOTIFY_POLICY=digest\n' > "$T/etc/relrotate.conf"
reset_logs; ev_line nodest1 > "$T/state/.outbox"
rc=0; out="$("$RR" digest 2>&1)" || rc=$?
check "digest with nowhere to send: exit 1, a warning, not 'sent' or 'empty' (#213)" bash -c "[[ $rc == 1 && ! -e '$T/log/mail' ]] && grep -q 'level=warning.*no notification destination (MAIL_TO=none, no NOTIFY); 1 events kept' <<<\"\$1\" && ! grep -qE 'event=digest-(sent|empty)|not sent everywhere' <<<\"\$1\"" _ "$out"
check "  the batch is kept" grep -q nodest1 "$T/state/.outbox.batch"
for i in {1..1004}; do ev_line "n$i"; done > "$T/state/.outbox"
rc=0; out="$("$RR" digest 2>&1)" || rc=$?
check "  the cap applies, and the warning counts what is kept" bash -c "[[ $rc == 1 && $(batch_events | wc -l) == 1000 ]] && grep -q 'NOTIFY); 1000 events kept' <<<\"\$1\" && grep -q 'no notification destination; dropped the oldest.*dropped=5' <<<\"\$1\"" _ "$out"
# The root default without a sendmail is a failed delivery like any other.
echo 'NOTIFY_POLICY=digest' > "$T/etc/relrotate.conf"
rc=0; out="$(RELROTATE_SENDMAIL=/nonexistent/sendmail "$RR" digest 2>&1)" || rc=$?
check "  mail to root by default, no sendmail: exit 1, the batch is kept" bash -c "[[ $rc == 1 && $(batch_events | wc -l) == 1000 ]] && grep -q 'level=warning.*no sendmail' <<<\"\$1\"" _ "$out"
check "  with a destination again, the kept events go out" bash -c "'$RR' digest 2>/dev/null && grep -qx 'To: root' '$T/log/mail' && grep -q 'web: n1004' '$T/log/mail' && test ! -e '$T/state/.outbox.batch'"
rm -f "$T"/state/.outbox*
printf 'NOTIFY_POLICY=sometimes\n' > "$T/etc/relrotate.conf"
check "an unknown NOTIFY_POLICY is a config error" test "$(rc_of "$RR" status)" = 2
echo 'MAIL_TO=root@example.net' > "$T/etc/relrotate.conf"
rm -f "$T/state/.outbox" "$T/state/.outbox.batch"
# Events queued under digest are still sent once NOTIFY_POLICY is back to each (#227).
ev='{"t":"x","app":"web","level":"info","subject":"stranded227","body":""}'
for f in .outbox .outbox.batch; do
    reset_logs; web_install_old; web_recipe minor api-digest
    if [[ $f == .outbox ]]; then printf '%s\n' "$ev" > "$T/state/$f"; else printf -- '--\n%s\n' "$ev" > "$T/state/$f"; fi
    rc=0; out="$("$RR" doctor 2>&1)" || true; outu="$("$RR" update-all 2>&1)" || rc=$?
    check "NOTIFY_POLICY=each, events waiting in $f: doctor says so (#227)" grep -q 'note  events are waiting for a summary' <<<"$out"
    check "  update-all exits 0 and sends them" bash -c "[[ $rc == 0 ]] && grep -q 'web: stranded227' '$T/log/mail' && test ! -s '$T/state/.outbox' && test ! -e '$T/state/.outbox.batch'"
done
reset_logs; web_install_old; web_recipe minor api-digest; printf '%s\n' "$ev" > "$T/state/.outbox"
"$RR" update-all --dry-run >/dev/null 2>&1 || true
check "  update-all --dry-run sends nothing and keeps them" bash -c "! grep -q stranded227 '$T/log/mail' 2>/dev/null && test -s '$T/state/.outbox'"
rm -f "$T/state/.outbox"; reset_logs; web_install_old; web_recipe minor api-digest
out="$("$RR" doctor 2>&1)" || true; outu="$("$RR" update-all 2>&1)" || true
check "  nothing waiting: no doctor note, no summary run" bash -c "! grep -q 'events are waiting' <<<\"\$1\" && ! grep -q 'event=digest' <<<\"\$2\"" _ "$out" "$outu"

section "the summary: carrying over an old batch"
# Before 0.4.4 a batch was .outbox.sending plus .outbox.sending.sent (#208).
printf 'https://hook.example/ONE\n' > "$T/etc/one.url"; printf 'https://hook.example/TWO\n' > "$T/etc/two.url"
printf 'MAIL_TO=root@example.net\nNOTIFY_POLICY=digest\nNOTIFY=(webhook:%s webhook:%s)\n' "$T/etc/one.url" "$T/etc/two.url" > "$T/etc/relrotate.conf"
printf '#!/usr/bin/env bash\ncat >/dev/null; exit 1\n' > "$T/sendmail-fail"; chmod +x "$T/sendmail-fail"
# old1-old3 waiting: mail had all (a bare name, the oldest form), ONE had one, TWO none.
old_pair() {
    reset_logs; rm -f "$T"/state/.outbox*
    for i in 1 2 3; do ev_line "old$i"; done > "$T/state/.outbox.sending"
    printf 'mail\n1 webhook:%s\n' "$T/etc/one.url" > "$T/state/.outbox.sending.sent"
    ev_line new1 > "$T/state/.outbox"
}
# mail got new1; ONE old2 old3 new1; TWO everything: nothing lost, nothing twice.
got_each_once() {
    local m; m="$(grep -oE 'web: [a-z]+[0-9]+$' "$T/log/mail" | cut -c6- | tr '\n' ' ')"
    test "$m|$(sent_to /ONE)|$(sent_to /TWO)" = "new1 |old2 old3 new1 |old1 old2 old3 new1 "
}
old_pair
check "old pair and a queued event: the digest succeeds" test "$(rc_of "$RR" digest)" = 0
check "  each destination got exactly what it had not had" got_each_once
check "  nothing is left of the old or the new batch" test -z "$(compgen -G "$T/state/.outbox.[bs]*" || true)"
old_pair; rm "$T/state/.outbox"; touch "$T/fail-notify"
RELROTATE_SENDMAIL="$T/sendmail-fail" "$RR" digest >/dev/null 2>&1 || true
check "carried over while every send fails: events and counts are in the new batch" test "$(batch_events | jq -r .subject | tr '\n' ' ')|$(sed '/^--$/,$d' "$T/state/.outbox.batch" | sort | tr '\n' ' ')" = "old1 old2 old3 |1 webhook:$T/etc/one.url 3 mail "
check "  and the old files are gone" test -z "$(compgen -G "$T/state/.outbox.sending*" || true)"
rm -f "$T/fail-notify"; ev_line new1 > "$T/state/.outbox"; "$RR" digest >/dev/null 2>&1 || true
check "  the next run: each destination gets exactly what it had not had" got_each_once
old_pair; rm_refuses .outbox.sending
rc=0; out="$("$RR" digest 2>&1)" || rc=$?
command rm "$T/bin/rm"
check "the old batch cannot be removed: exit 1, warned, nothing sent, one copy, the queue untouched" bash -c "[[ $rc == 1 && ! -e '$T/log/mail' && ! -e '$T/state/.outbox.batch' ]] && grep -q 'level=warning.*cannot remove the old batch $T/state/.outbox.sending;' <<<\"\$1\" && grep -q new1 '$T/state/.outbox' && test -s '$T/state/.outbox.sending.sent'" _ "$out"
"$RR" digest >/dev/null 2>&1 || true
check "  once it can: each destination gets exactly what it had not had" got_each_once
old_pair; mkdir "$T/state/.outbox.batch.tmp"
rc=0; out="$("$RR" digest 2>&1)" || rc=$?
check "the new batch cannot be written: exit 1, warned, the old pair and the queue kept" bash -c "[[ $rc == 1 && ! -e '$T/log/mail' ]] && grep -q 'level=warning.*could not carry the waiting batch $T/state/.outbox.sending over' <<<\"\$1\" && test \$(wc -l < '$T/state/.outbox.sending') = 3 && test -s '$T/state/.outbox.sending.sent' && grep -q new1 '$T/state/.outbox'" _ "$out"
rm -r "$T/state/.outbox.batch.tmp"; "$RR" digest >/dev/null 2>&1 || true
check "  once it can: each destination gets exactly what it had not had" got_each_once
old_pair; rm "$T/state/.outbox.sending"; ln -s /proc/self/mem "$T/state/.outbox.sending"
rc=0; out="$("$RR" digest 2>&1)" || rc=$?
check "an unreadable old batch is kept with its progress, alerted, exit 1" bash -c "[[ $rc == 1 && -L '$T/state/.outbox.sending' && -s '$T/state/.outbox.sending.sent' ]] && grep -q 'level=err.*cannot read the waiting batch $T/state/.outbox.sending ' <<<\"\$1\" && grep -q '^Subject:.*cannot read the waiting summary batch' '$T/log/mail'" _ "$out"
old_pair; rm "$T/state/.outbox"; ev_line newer1 | batch_seed
check "an old pair beside a waiting new batch: the new one goes first" test "$(rc_of "$RR" digest):$(sent_to /TWO)" = "0:newer1 "
reset_logs
check "  and the old one the next time, nothing lost" test "$(rc_of "$RR" digest):$(sent_to /TWO)" = "0:old1 old2 old3 "
rm -f "$T"/state/.outbox* "$T/sendmail-fail"
echo 'MAIL_TO=root@example.net' > "$T/etc/relrotate.conf"

harness_report
