#!/usr/bin/env bash
# The container layout: one quadlet, a set of them, their backups and reverts.
# Run alone: bash tests/areas/NAME.sh; all areas: tests/run.sh [AREA...]
# shellcheck source=tests/harness.sh
. "$(dirname "$0")/../harness.sh"

section "container layout"
reset_logs; rm -rf "$T/state/ctr"
mkdir -p "$T/quadlet"
printf '[Container]\nImage=ghcr.io/example/demo:v1.2.3\nPublishPort=8080:8080\n' > "$T/quadlet/demo.container"
ctr_recipe
mkdir -p "$T/state/ctr"; touch "$T/state/ctr/quadlet.1.0.0.demo.container.bak"
check "version read from Image= tag" bash -c "'$RR' check ctr 2>/dev/null | grep -q 'installed *1.2.3'"
check "update exits 0" "$RR" update ctr
check "Image= bumped to v1.3.0" grep -q '^Image=ghcr.io/example/demo:v1.3.0$' "$T/quadlet/demo.container"
check "other quadlet lines untouched" grep -q '^PublishPort=8080:8080$' "$T/quadlet/demo.container"
check "image pulled first" grep -q 'pull --quiet ghcr.io/example/demo:v1.3.0' "$T/log/podman"
check "daemon-reload + restart" bash -c "grep -q daemon-reload '$T/log/systemctl' && grep -q 'restart demo.service' '$T/log/systemctl'"
check "old quadlet backups pruned, previous kept" bash -c "ls '$T/state/ctr'/quadlet.*.bak | grep -q 'quadlet.1.2.3.' && ! ls '$T/state/ctr'/quadlet.1.0.0.* 2>/dev/null"
rm -f "$T/state/ctr"/quadlet.*.bak
check "rollback without a backup" "$RR" rollback ctr
check "Image= rebuilt as TAG_PREFIX + version" grep -q '^Image=ghcr.io/example/demo:v1.2.3$' "$T/quadlet/demo.container"

reset_logs; rm -rf "$T/state/ctr"
printf '[Container]\nImage=ghcr.io/example/demo:v1.2.3\n' > "$T/quadlet/demo.container"
touch "$T/unhealthy"
check "unhealthy container update fails" bash -c "! '$RR' update ctr 2>/dev/null"
check "quadlet restored to v1.2.3" grep -q '^Image=ghcr.io/example/demo:v1.2.3$' "$T/quadlet/demo.container"

section "container flip failure is caught"
reset_logs; rm -rf "$T/state/ctr"
printf '[Container]\nImage=ghcr.io/example/demo:v1.2.3\n' > "$T/quadlet/demo.container"
touch "$T/fail-reload-once"
check "update fails when daemon-reload fails" bash -c "! '$RR' update ctr 2>/dev/null"
check "quadlet back on v1.2.3" grep -q '^Image=ghcr.io/example/demo:v1.2.3$' "$T/quadlet/demo.container"
check "installed state not advanced" test ! -e "$T/state/ctr/installed"
check "no temp quadlet left" test ! -e "$T/quadlet/demo.container.relrotate-new"
check "mail: failed before install" grep -q 'failed before install' "$T/log/mail"
check "service not restarted" bash -c "! grep -q restart '$T/log/systemctl'"

reset_logs; rm -rf "$T/state/ctr"
printf '[Container]\nImage=ghcr.io/example/demo:v1.2.3\n' > "$T/quadlet/demo.container"
touch "$T/fail-reload"
check "update fails when daemon-reload keeps failing" bash -c "! '$RR' update ctr 2>/dev/null"
check "mail does not claim nothing changed" bash -c "! grep -q 'failed before install' '$T/log/mail'"
check "mail: rollback incomplete" grep -q 'ROLLBACK INCOMPLETE' "$T/log/mail"

section "multi-container set (Immich style)"
multi_recipe
multi_reset
check "version read from first quadlet" bash -c "'$RR' check multi 2>/dev/null | grep -q 'installed *1.2.3'"
check "update exits 0" "$RR" update multi
check "server bumped to v1.3.0" grep -q '^Image=ghcr.io/example/server:v1.3.0$' "$T/quadlet/server.container"
check "ml bumped to v1.3.0" grep -q '^Image=ghcr.io/example/ml:v1.3.0$' "$T/quadlet/ml.container"
check "both services restarted, in order" \
    bash -c "grep restart '$T/log/systemctl' | tr '\n' ' ' | grep -q 'restart ml.service.*restart server.service'"
check "one daemon-reload for the whole set" test "$(grep -c daemon-reload "$T/log/systemctl")" = 1

multi_reset
echo "ghcr.io/example/ml:v1.3.0" > "$T/fail-pull"
check "failed pull of 2nd image fails the update" bash -c "! '$RR' update multi 2>/dev/null"
check "server quadlet untouched after failed pull" grep -q '^Image=ghcr.io/example/server:v1.2.3$' "$T/quadlet/server.container"
check "no daemon-reload after failed pull" bash -c "! grep -q daemon-reload '$T/log/systemctl' 2>/dev/null"

multi_reset
touch "$T/unhealthy"
check "unhealthy set fails" bash -c "! '$RR' update multi 2>/dev/null"
check "server rolled back" grep -q '^Image=ghcr.io/example/server:v1.2.3$' "$T/quadlet/server.container"
check "ml rolled back" grep -q '^Image=ghcr.io/example/ml:v1.2.3$' "$T/quadlet/ml.container"

multi_reset
touch "$T/fail-reload-once"
check "set: failed daemon-reload fails the update" bash -c "! '$RR' update multi 2>/dev/null"
check "set: server quadlet restored" grep -q '^Image=ghcr.io/example/server:v1.2.3$' "$T/quadlet/server.container"
check "set: ml quadlet restored" grep -q '^Image=ghcr.io/example/ml:v1.2.3$' "$T/quadlet/ml.container"
check "set: mail says nothing changed" grep -q 'failed before install' "$T/log/mail"

section "automatic rollback that cannot switch back"
reset_logs; rm -rf "$T/state/ctr3"
printf '[Container]\nImage=ghcr.io/example/demo:v1.2.3\n' > "$T/quadlet/demo.container"
{ cat "$T/etc/apps.d/ctr.conf"; echo "post_flip() { rm -f '$T/quadlet/demo.container'; ln -s '$T/nonexistent/q' '$T/quadlet/demo.container'; return 1; }"; } > "$T/etc/apps.d/ctr3.conf"
check "update fails" test "$(rc_of "$RR" update ctr3)" = 1
check "  files still on the new version: incomplete marker names 1.2.3" test "$(cat "$T/state/ctr3/incomplete" 2>/dev/null)" = 1.2.3
check "  last-result says files still on 1.3.0" grep -q 'ROLLBACK FAILED, files still (partly) on 1.3.0' "$T/state/ctr3/last-result"
rm -f "$T/quadlet/demo.container"; printf '[Container]\nImage=ghcr.io/example/demo:v1.3.0\n' > "$T/quadlet/demo.container"
sed -i '/^post_flip/d' "$T/etc/apps.d/ctr3.conf"
check "  rollback then finishes it" bash -c "'$RR' rollback ctr3 >/dev/null 2>&1 && grep -q '^Image=ghcr.io/example/demo:v1.2.3$' '$T/quadlet/demo.container' && test ! -e '$T/state/ctr3/incomplete'"
rm -f "$T/etc/apps.d/ctr3.conf"

section "container backups: same basename, revert outcome"
reset_logs; rm -rf "$T/state/dup" "$T/quadlet/a" "$T/quadlet/b"; mkdir -p "$T/quadlet/a" "$T/quadlet/b"
printf '[Container]\nImage=ghcr.io/example/one:v1.2.3\n' > "$T/quadlet/a/app.container"
printf '[Container]\nImage=ghcr.io/example/two:v1.2.3\n' > "$T/quadlet/b/app.container"
cat > "$T/etc/apps.d/dup.conf" <<EOF
SOURCE=github:example/demo
POLICY=minor
LAYOUT=container
CONTAINERS=(
    '$T/quadlet/a/app.container|ghcr.io/example/one:\${TAG}'
    '$T/quadlet/b/app.container|ghcr.io/example/two:\${TAG}'
)
SERVICE=demo.service
HEALTH_RETRIES=1
HEALTH_DELAY=0
EOF
check "dup basenames: update exits 0" "$RR" update dup
check "dup basenames: one backup per quadlet" test "$(find "$T/state/dup" -name "quadlet.1.2.3.*.bak" | wc -l)" = 2
check "dup basenames: rollback exits 0" "$RR" rollback dup
check "dup basenames: first quadlet back on its own image" grep -q '^Image=ghcr.io/example/one:v1.2.3$' "$T/quadlet/a/app.container"
check "dup basenames: second quadlet back on its own image" grep -q '^Image=ghcr.io/example/two:v1.2.3$' "$T/quadlet/b/app.container"

reset_logs; rm -rf "$T/state/ctr"
printf '[Container]\nImage=ghcr.io/example/demo:v1.2.3\n' > "$T/quadlet/demo.container"
"$RR" update ctr >/dev/null 2>&1
for f in "$T/state/ctr"/quadlet.1.2.3.*.bak; do echo '# from-0.2.0-backup' >> "$f"; mv "$f" "$T/state/ctr/quadlet.1.2.3.demo.container.bak"; done
check "0.2.0-style backup name is found on rollback" bash -c "'$RR' rollback ctr && grep -q from-0.2.0-backup '$T/quadlet/demo.container'"

reset_logs; rm -rf "$T/state/dup"
printf '[Container]\nImage=ghcr.io/example/one:v1.2.3\n' > "$T/quadlet/a/app.container"
printf '[Container]\nImage=ghcr.io/example/two:v1.2.3\n' > "$T/quadlet/b/app.container"
"$RR" update dup >/dev/null 2>&1
rm -f "$T/state/dup"/quadlet.1.2.3.*.bak
printf '[Container]\nImage=ghcr.io/example/one:v1.2.3\n# shared-0.2.0-backup\n' > "$T/state/dup/quadlet.1.2.3.app.container.bak"
check "shared 0.2.0 backup: rollback exits 0" "$RR" rollback dup
check "shared 0.2.0 backup not used for same-named quadlets" bash -c "! grep -q shared-0.2.0-backup '$T/quadlet/a/app.container' '$T/quadlet/b/app.container'"
check "shared 0.2.0 backup: each image rebuilt from its own template" bash -c "grep -q '^Image=ghcr.io/example/one:v1.2.3$' '$T/quadlet/a/app.container' && grep -q '^Image=ghcr.io/example/two:v1.2.3$' '$T/quadlet/b/app.container'"

reset_logs; rm -rf "$T/state/ctr"
printf '[Container]\nImage=ghcr.io/example/demo:v1.2.3\n' > "$T/quadlet/demo.container"
"$RR" update ctr >/dev/null 2>&1
new="$(cat "$T/state/ctr/installed")"
touch "$T/fail-reload"
check "manual rollback: daemon-reload failure exits non-zero" bash -c "! '$RR' rollback ctr 2>/dev/null"
check "manual rollback: quadlet is on v1.2.3" grep -q '^Image=ghcr.io/example/demo:v1.2.3$' "$T/quadlet/demo.container"
check "manual rollback: installed/previous/skip untouched" bash -c "grep -qx '$new' '$T/state/ctr/installed' && grep -qx 1.2.3 '$T/state/ctr/previous' && test ! -e '$T/state/ctr/skip'"
check "manual rollback: incomplete marker names 1.2.3" grep -qx 1.2.3 "$T/state/ctr/incomplete"
check "manual rollback: last-result says INCOMPLETE" grep -q 'INCOMPLETE' "$T/state/ctr/last-result"
check "manual rollback: not reported as nothing switched" bash -c "! grep -q 'still live' '$T/state/ctr/last-result' '$T/log/mail'"
check "manual rollback: mail says INCOMPLETE" grep -q 'rollback to 1.2.3 INCOMPLETE' "$T/log/mail"
rm -f "$T/log/podman"; cp "$T/state/ctr/last-result" "$T/last-result.before"
check "update is blocked while a rollback is incomplete" bash -c "! '$RR' update ctr 2>/dev/null"
check "  blocked update pulled nothing and kept last-result" bash -c "test ! -e '$T/log/podman' && [[ \"\$(cat '$T/last-result.before')\" == \"\$(cat '$T/state/ctr/last-result')\" ]]"
mv "$T/quadlet/demo.container" "$T/quadlet/demo.container.keep"
ln -s "$T/nonexistent/demo.container" "$T/quadlet/demo.container"   # the retry's copy fails
check "retry that changes nothing exits non-zero" bash -c "! '$RR' rollback ctr 2>/dev/null"
check "  says the retry changed nothing, marker kept" bash -c "grep -q 'retry changed nothing' '$T/state/ctr/last-result' && grep -qx 1.2.3 '$T/state/ctr/incomplete'"
check "  mail: still INCOMPLETE, not 'still live'" bash -c "grep -q 'still INCOMPLETE' '$T/log/mail' && ! grep -q 'still live' '$T/log/mail'"
rm -f "$T/quadlet/demo.container"; mv "$T/quadlet/demo.container.keep" "$T/quadlet/demo.container"
rm -f "$T/fail-reload"
check "rollback again after the fix exits 0" "$RR" rollback ctr
check "  now recorded: installed 1.2.3, previous and skip $new" bash -c "grep -qx 1.2.3 '$T/state/ctr/installed' && grep -qx '$new' '$T/state/ctr/previous' && grep -qx '$new' '$T/state/ctr/skip'"
check "  incomplete marker cleared" test ! -e "$T/state/ctr/incomplete"
echo 1.2.3 > "$T/state/ctr/incomplete"
check "adopt clears the incomplete marker" bash -c "'$RR' adopt ctr 1.2.3 >/dev/null && test ! -e '$T/state/ctr/incomplete'"

multi_reset
"$RR" update multi >/dev/null 2>&1
new="$(cat "$T/state/multi/installed")"
rm -f "$T/quadlet/ml.container"; ln -s "$T/nonexistent/ml.container" "$T/quadlet/ml.container"   # copy back fails
check "manual rollback: copy failure part-way exits non-zero" bash -c "! '$RR' rollback multi 2>/dev/null"
check "manual rollback: first quadlet was restored" grep -q '^Image=ghcr.io/example/server:v1.2.3$' "$T/quadlet/server.container"
check "manual rollback: partial revert keeps installed" grep -qx "$new" "$T/state/multi/installed"
check "manual rollback: partial revert last-result" grep -q 'INCOMPLETE' "$T/state/multi/last-result"
rm -f "$T/quadlet/ml.container"
check "partial revert retried after the fix" bash -c "'$RR' rollback multi >/dev/null && grep -q '^Image=ghcr.io/example/ml:v1.2.3$' '$T/quadlet/ml.container' && grep -qx 1.2.3 '$T/state/multi/installed'"

reset_logs; rm -rf "$T/state/ctr2"
printf '[Container]\nImage=ghcr.io/example/demo:v1.2.3\n' > "$T/quadlet/demo.container"
{ cat "$T/etc/apps.d/ctr.conf"; echo "post_flip() { touch '$T/fail-reload'; return 1; }"; } > "$T/etc/apps.d/ctr2.conf"
check "automatic rollback: daemon-reload failure exits non-zero" bash -c "! '$RR' update ctr2 2>/dev/null"
check "automatic rollback: quadlet is on v1.2.3" grep -q '^Image=ghcr.io/example/demo:v1.2.3$' "$T/quadlet/demo.container"
check "automatic rollback: last-result says ROLLBACK INCOMPLETE" grep -q "ROLLBACK INCOMPLETE" "$T/state/ctr2/last-result"
check "automatic rollback: last-result not 'nothing changed'" bash -c "! grep -q 'nothing changed' '$T/state/ctr2/last-result'"
check "automatic rollback: installed not advanced, marker names 1.2.3" bash -c "test ! -e '$T/state/ctr2/installed' && grep -qx 1.2.3 '$T/state/ctr2/incomplete'"
check "automatic rollback: next update is blocked" bash -c "! '$RR' update ctr2 2>/dev/null"
check "  good 1.2.3 backup not overwritten" bash -c "grep -q '^Image=ghcr.io/example/demo:v1.2.3$' '$T/state/ctr2'/quadlet.1.2.3.*.bak"
rm -f "$T/fail-reload"
check "rollback finishes the automatic rollback" "$RR" rollback ctr2
check "  finished: marker cleared, installed 1.2.3, nothing skipped" bash -c "test ! -e '$T/state/ctr2/incomplete' && grep -qx 1.2.3 '$T/state/ctr2/installed' && test ! -e '$T/state/ctr2/skip' && grep -q 'finished rollback to 1.2.3' '$T/state/ctr2/last-result'"
rm -f "$T/etc/apps.d/ctr2.conf"

harness_report
