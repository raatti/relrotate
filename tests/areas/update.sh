#!/usr/bin/env bash
# Updates through the symlink layout: policy, dry run, health check, failing steps, hooks, pruning.
# Run alone: bash tests/areas/NAME.sh; all areas: tests/run.sh [AREA...]
# shellcheck source=tests/harness.sh
. "$(dirname "$0")/../harness.sh"

section "policy selection"
web_install_old
for p in patch:1.2.4 minor:1.3.0 major:2.0.0; do
    web_recipe "${p%%:*}" api-digest
    out="$("$RR" check web 2>/dev/null)" || true
    got="$(awk '$1=="candidate"{print $2}' <<<"$out")"
    check "POLICY=${p%%:*} picks ${p#*:} (got $got)" test "$got" = "${p#*:}"
done
# $out is the major run's: the installed and newest lines do not depend on POLICY.
check "installed version read from symlink" grep -q 'installed *1.2.3' <<<"$out"
check "draft v9.9.9 ignored (newest is 2.0.0)" grep -q 'newest *2.0.0' <<<"$out"
web_recipe minor api-digest

section "check changes nothing"
web_install_old; web_recipe minor api-digest
mkdir -p "$T/state/web"; echo 1.2.4 > "$T/state/web/skip"
"$RR" check web >/dev/null 2>&1
check "check keeps the skip marker" test -s "$T/state/web/skip"
check "update past a skipped version" "$RR" update web
check "update clears the skip marker" test ! -e "$T/state/web/skip"

section "symlink update, two verify methods"
reset_logs; web_install_old; web_recipe minor "api-digest sha256-sidecar"
check "update exits 0" "$RR" update web
check "symlink points at 1.3.0" test "$(readlink "$T/www/demo")" = "$T/www/demo-releases/1.3.0"
check "state installed=1.3.0" test "$(cat "$T/state/web/installed")" = 1.3.0
check "state previous=1.2.3" test "$(cat "$T/state/web/previous")" = 1.2.3
check "LINKS replaced data/ with symlink" test -L "$T/www/demo-releases/1.3.0/data"
check "service restarted" grep -q 'restart demo.service' "$T/log/systemctl"
check "mail: updated" grep -q 'updated 1.2.3 -> 1.3.0' "$T/log/mail"
check "mail: 2.0.0 out of policy" grep -q '2.0.0 available' "$T/log/mail"
check "second run is a no-op" "$RR" update web
check "out-of-policy mail sent only once" test "$(grep -c '2.0.0 available' "$T/log/mail")" = 1

section "--policy: one run, recipe untouched (#267)"
reset_logs; web_install_old; web_recipe minor api-digest
cp "$T/etc/apps.d/web.conf" "$T/web.conf.orig"
got="$("$RR" check web --policy major 2>/dev/null | awk '$1=="candidate"{print $2}')"
check "check --policy major reports 2.0.0 (got $got)" test "$got" = 2.0.0
got="$("$RR" check web 2>/dev/null | awk '$1=="candidate"{print $2}')"
check "check without it keeps the recipe POLICY (got $got)" test "$got" = 1.3.0
check "dry run with --policy major: nothing installed" bash -c "'$RR' update -n web --policy major 2>/dev/null && test \"\$(readlink '$T/www/demo')\" = '$T/www/demo-releases/1.2.3'"
out="$("$RR" update web --policy major 2>&1)"; rc=$?
check "update --policy major exits 0 (got $rc)" test "$rc" = 0
check "  installs 2.0.0, outside POLICY=minor" test "$(readlink "$T/www/demo")" = "$T/www/demo-releases/2.0.0"
check "  logs the override once" test "$(grep -c 'event=policy-override policy=major recipe_policy=minor' <<<"$out")" = 1
check "  last-result says where the policy came from" grep -q 'updated 1.2.3 -> 2.0.0 (policy=major, given on the command line)' "$T/state/web/last-result"
check "  mail says where the policy came from" grep -q '(policy=major, given on the command line, layout=' "$T/log/mail"
check "  the recipe is unchanged" cmp -s "$T/etc/apps.d/web.conf" "$T/web.conf.orig"
out="$("$RR" update web 2>&1)"
check "next run without it: recipe POLICY again, no override" bash -c "! grep -q policy-override <<<\"\$1\" && grep -q 'policy=minor' <<<\"\$1\"" _ "$out"
reset_logs; web_install_old; web_recipe major api-digest
out="$("$RR" update -n web --policy patch 2>&1)"
check "--policy wins over the recipe's own POLICY" grep -q 'event=policy-override policy=patch recipe_policy=major' <<<"$out"
reset_logs; web_install_old; web_recipe minor api-digest
"$RR" update web >/dev/null 2>&1
check "out-of-policy mail names the one-off command" grep -q 'relrotate update web --policy major' "$T/log/mail"

section "dry run changes nothing"
reset_logs; web_install_old; web_recipe minor api-digest
check "dry run exits 0" "$RR" update -n web
check "dry run: symlink unchanged" test "$(readlink "$T/www/demo")" = "$T/www/demo-releases/1.2.3"
check "dry run: no state written" bash -c "[[ -z \$(ls '$T/state/web' | grep -v lock) ]]"
check "dry run: no mail (not even out-of-policy)" test ! -e "$T/log/mail"
check "dry run with a bad download fails" bash -c "! STUB_RELEASES='$T/releases-bad.json' '$RR' update -n web 2>/dev/null"
check "dry run failure: no state, no mail" bash -c "[[ -z \$(ls '$T/state/web' | grep -v lock) && ! -e '$T/log/mail' ]]"

section "HEALTH_URL"
reset_logs; web_install_old; web_recipe minor api-digest
echo "HEALTH_URL=file://$T/healthz" >> "$T/etc/apps.d/web.conf"
check "HEALTH_URL missing: update rolls back" bash -c "! '$RR' update web 2>/dev/null"
check "HEALTH_URL missing: symlink on 1.2.3" test "$(readlink "$T/www/demo")" = "$T/www/demo-releases/1.2.3"
reset_logs; web_install_old; touch "$T/healthz"
check "HEALTH_URL answers: update exits 0" "$RR" update web
check "HEALTH_URL was asked" grep -q "file://$T/healthz" "$T/log/curl"
rm -f "$T/healthz"

section "digest mismatch"
reset_logs; web_install_old; web_recipe minor api-digest
check "update fails" bash -c "! STUB_RELEASES='$T/releases-bad.json' '$RR' update web 2>/dev/null"
check "symlink unchanged" test "$(readlink "$T/www/demo")" = "$T/www/demo-releases/1.2.3"
check "no installed state written" test ! -e "$T/state/web/installed"
check "no release dir staged" test ! -e "$T/www/demo-releases/1.3.0"
check "mail: failed before install" grep -q 'failed before install' "$T/log/mail"

section "every update step that fails is caught"
for hook in post_extract pre_update; do
    reset_logs; web_install_old; web_recipe minor api-digest
    echo "$hook() { return 1; }" >> "$T/etc/apps.d/web.conf"
    check "$hook failure: update fails" bash -c "! '$RR' update web 2>/dev/null"
    check "$hook failure: symlink unchanged" test "$(readlink "$T/www/demo")" = "$T/www/demo-releases/1.2.3"
    check "$hook failure: no restart" bash -c "! grep -q restart '$T/log/systemctl' 2>/dev/null"
    check "$hook failure: mail says nothing changed" grep -q 'failed before install' "$T/log/mail"
done
for step in post_flip restart; do
    reset_logs; web_install_old; web_recipe minor api-digest
    if [[ "$step" == post_flip ]]; then
        echo "post_flip() { return 1; }" >> "$T/etc/apps.d/web.conf"
    else
        touch "$T/fail-restart"
        # restart works again once relrotate rolls back
        echo "on_rollback() { rm -f '$T/fail-restart'; }" >> "$T/etc/apps.d/web.conf"
    fi
    check "$step failure: update fails" bash -c "! '$RR' update web 2>/dev/null"
    check "$step failure: symlink rolled back" test "$(readlink "$T/www/demo")" = "$T/www/demo-releases/1.2.3"
    check "$step failure: installed state not advanced" test ! -e "$T/state/web/installed"
    check "$step failure: mail rolled back" grep -q 'rolled back to 1.2.3' "$T/log/mail"
done

section "flip failure is caught"
reset_logs; web_install_old; web_recipe minor api-digest
# a directory where the temporary symlink must go makes ln -sfn fail
mkdir -p "$T/www/demo.relrotate-new/blocker"
check "update fails when the flip fails" bash -c "! '$RR' update web 2>/dev/null"
check "installed state not advanced" test ! -e "$T/state/web/installed"
check "symlink still on 1.2.3" test "$(readlink "$T/www/demo")" = "$T/www/demo-releases/1.2.3"
rm -rf "$T/www/demo.relrotate-new"

section "pruning keeps KEEP versions, prereleases included"
reset_logs; web_install_old; web_recipe minor none; echo KEEP=1 >> "$T/etc/apps.d/web.conf"
mkdir -p "$T/www/demo-releases/1.1.0" "$T/www/demo-releases/1.2.3-bak"
check "update with KEEP=1 exits 0" "$RR" update web
check "without ALLOW_PRERELEASE a hand-made 1.2.3-bak dir is left alone" bash -c "test -d '$T/www/demo-releases/1.2.3-bak' && test ! -e '$T/www/demo-releases/1.1.0'"
reset_logs; web_install_old; web_recipe minor none; printf 'KEEP=1\nALLOW_PRERELEASE=yes\n' >> "$T/etc/apps.d/web.conf"
mkdir -p "$T/www/demo-releases/1.1.0" "$T/www/demo-releases/1.1.0-rc1" "$T/www/demo-releases/1.0.0-rc2"
check "update with KEEP=1 and prereleases exits 0" "$RR" update web
check "old prerelease dirs are pruned too" bash -c "test ! -e '$T/www/demo-releases/1.1.0-rc1' && test ! -e '$T/www/demo-releases/1.0.0-rc2' && test ! -e '$T/www/demo-releases/1.1.0'"
check "current and previous are kept" bash -c "test -d '$T/www/demo-releases/1.3.0' && test -d '$T/www/demo-releases/1.2.3'"

section "0.x versions: minor policy means patches only"
mkdir -p "$T/quadlet"
jq -n '[ {tag_name:"v0.6.0",assets:[]}, {tag_name:"v0.5.2",assets:[]}, {tag_name:"v0.5.1",assets:[]} ]' > "$T/releases-zero.json"
printf '[Container]\nImage=docker.io/example/zero:v0.5.1\n' > "$T/quadlet/zero.container"
cat > "$T/etc/apps.d/zero.conf" <<EOF
SOURCE=github:example/zero
POLICY=minor
LAYOUT=container
QUADLET=$T/quadlet/zero.container
IMAGE='docker.io/example/zero:\${TAG}'
EOF
got="$(STUB_RELEASES="$T/releases-zero.json" "$RR" check zero 2>/dev/null | awk '$1=="candidate"{print $2}')"
check "0.5.1 + POLICY=minor picks 0.5.2, not 0.6.0 (got $got)" test "$got" = 0.5.2
sed -i 's/^POLICY=minor/POLICY=major/' "$T/etc/apps.d/zero.conf"
got="$(STUB_RELEASES="$T/releases-zero.json" "$RR" check zero 2>/dev/null | awk '$1=="candidate"{print $2}')"
check "0.5.1 + POLICY=major picks 0.6.0 (got $got)" test "$got" = 0.6.0
rm -f "$T/etc/apps.d/zero.conf"

section "MIN_AGE_DAYS"
jq --arg n "$(date -u +%Y-%m-%dT%H:%M:%SZ)" --arg o "$(date -u -d '-10 days' +%Y-%m-%dT%H:%M:%SZ)" \
   --arg oo "$(date -u -d '-100 days' +%Y-%m-%dT%H:%M:%SZ)" \
   'map(.published_at = (if .tag_name == "v1.3.0" then $n elif .tag_name == "v1.2.4" then $o else $oo end))' \
   "$T/releases.json" > "$T/rel-dated.json"
reset_logs; web_install_old; web_recipe minor api-digest; echo MIN_AGE_DAYS=3 >> "$T/etc/apps.d/web.conf"
check "a young release waits, the older eligible one installs" \
    bash -c "STUB_RELEASES='$T/rel-dated.json' '$RR' update web 2>/dev/null && test \"\$(readlink '$T/www/demo')\" = '$T/www/demo-releases/1.2.4'"
check "  the wait is recorded" grep -q '^1.3.0 ' "$T/state/web/waiting"
check "  status shows WAITING" bash -c "'$RR' status web | grep -q 'WAITING(1.3.0 until '"
check "  check shows it" bash -c "STUB_RELEASES='$T/rel-dated.json' '$RR' check web 2>/dev/null | grep -q '^waiting *1.3.0 until '"
reset_logs; web_install_old; web_recipe minor api-digest
check "MIN_AGE_DAYS=0 installs at once (control)" \
    bash -c "STUB_RELEASES='$T/rel-dated.json' '$RR' update web 2>/dev/null && test \"\$(readlink '$T/www/demo')\" = '$T/www/demo-releases/1.3.0' && test ! -e '$T/state/web/waiting'"
reset_logs; web_install_old; web_recipe minor api-digest; echo MIN_AGE_DAYS=3 >> "$T/etc/apps.d/web.conf"
out="$("$RR" update web 2>&1)" || true
check "a release without a publish date waits (fails closed)" test "$(readlink "$T/www/demo")" = "$T/www/demo-releases/1.2.3"
check "  and says why" grep -q 'no usable publish date' <<<"$out"
printf 'MAIL_TO=root@example.net\nMIN_AGE_DAYS=3\n' > "$T/etc/relrotate.conf"
reset_logs; web_install_old; web_recipe minor api-digest
check "a global MIN_AGE_DAYS applies" \
    bash -c "STUB_RELEASES='$T/rel-dated.json' '$RR' update web 2>/dev/null && test \"\$(readlink '$T/www/demo')\" = '$T/www/demo-releases/1.2.4'"
reset_logs; web_install_old; web_recipe minor api-digest; echo MIN_AGE_DAYS=0 >> "$T/etc/apps.d/web.conf"
check "  a recipe overrides it" \
    bash -c "STUB_RELEASES='$T/rel-dated.json' '$RR' update web 2>/dev/null && test \"\$(readlink '$T/www/demo')\" = '$T/www/demo-releases/1.3.0'"
echo 'MAIL_TO=root@example.net' > "$T/etc/relrotate.conf"
web_recipe minor api-digest; echo MIN_AGE_DAYS=3d >> "$T/etc/apps.d/web.conf"
check "MIN_AGE_DAYS must be whole days" test "$(rc_of "$RR" check web)" = 2
web_recipe minor api-digest; echo MIN_AGE_DAYS=08 >> "$T/etc/apps.d/web.conf"
check "MIN_AGE_DAYS with a leading zero is refused, not read as octal" test "$(rc_of "$RR" check web)" = 2
check "a Gitea date with an offset is read" test "$(bash -c ". '$here/../lib/common.sh'; . '$here/../lib/source.sh'; MIN_AGE_DAYS=1
    RELEASES='[{\"version\":\"1.0.0\",\"published\":\"2020-01-01T12:00:00+02:00\"}]'; release_ripe_at 1.0.0")" = 2020-01-02T10:00:00Z

section "large release list"
web_install_old; web_recipe minor api-digest
# headscale's list is 2.5 MB; a per-character bash rewrite of it took minutes.
jq '.[0].body = ("release notes line with words\n" * 85000)' "$T/releases.json" > "$T/releases-big.json"
check "check finishes on a 2.5 MB release list" \
    bash -c "STUB_RELEASES='$T/releases-big.json' timeout 30 '$RR' check web 2>/dev/null | grep -q '^newest'"

section "lock fd is closed for hooks and sendmail"
reset_logs; web_install_old; web_recipe minor api-digest
cat >> "$T/etc/apps.d/web.conf" <<HOOK
post_extract() { if ( : >&9 ) 2>/dev/null; then echo open > "$T/fd9-hook"; else echo closed > "$T/fd9-hook"; fi; }
HOOK
cat > "$T/sendmail-fd" <<STUB
#!/usr/bin/env bash
if ( : >&9 ) 2>/dev/null; then echo open > "$T/fd9-mail"; else echo closed > "$T/fd9-mail"; fi
cat >/dev/null
STUB
chmod +x "$T/sendmail-fd"
RELROTATE_SENDMAIL="$T/sendmail-fd" "$RR" update web >/dev/null 2>&1 || true
check "hook ran" test -e "$T/fd9-hook"
check "hook does not inherit the lock fd" test "$(cat "$T/fd9-hook")" = closed
check "sendmail does not inherit the lock fd" test "$(cat "$T/fd9-mail")" = closed
rm -f "$T/fd9-hook" "$T/fd9-mail" "$T/sendmail-fd"

section "hooks stop at their first failing step"
reset_logs; web_install_old; web_recipe minor api-digest
echo "pre_update() { false; touch '$T/after-false'; }" >> "$T/etc/apps.d/web.conf"
check "a failing first step fails pre_update" test "$(rc_of "$RR" update web)" = 1
check "  the step after it did not run" test ! -e "$T/after-false"
check "  nothing installed" test "$(readlink "$T/www/demo")" = "$T/www/demo-releases/1.2.3"
reset_logs; web_install_old; web_recipe minor api-digest
echo 'post_flip() { false; true; }' >> "$T/etc/apps.d/web.conf"
check "a failing middle step in post_flip rolls back" bash -c "! '$RR' update web 2>/dev/null"
check "  back on 1.2.3" test "$(readlink "$T/www/demo")" = "$T/www/demo-releases/1.2.3"
check "  last-result names post_flip" grep -q 'post_flip hook failed' "$T/state/web/last-result"
reset_logs; web_install_old; web_recipe minor api-digest
echo 'healthcheck() { false; true; }' >> "$T/etc/apps.d/web.conf"
check "a failing step in healthcheck fails the health check" bash -c "! '$RR' update web 2>/dev/null"
check "  last-result: the baseline fails the same check, so not verified (#266)" grep -q "not verified: 1.3.0 (health check failed; 1.2.3 already unhealthy)" "$T/state/web/last-result"
reset_logs; web_install_old; web_recipe minor api-digest
echo 'post_flip() { false; }; on_rollback() { false; true; }' >> "$T/etc/apps.d/web.conf"
"$RR" update web >/dev/null 2>&1 || true
check "a failing step in on_rollback is reported" grep -q 'on_rollback hook failed' "$T/state/web/last-result"
reset_logs; web_install_old; web_recipe minor api-digest
echo "pre_update() { false || true; touch '$T/after-false'; }" >> "$T/etc/apps.d/web.conf"
check "'|| true' lets a step fail on purpose" "$RR" update web
check "  the next step ran" test -e "$T/after-false"
rm -f "$T/after-false"
check "a hook run inside a condition counts as failed (errexit guard)" \
    test "$(bash -c ". '$here/../lib/common.sh'; h() { :; }; if run_hook h; then echo \$HOOK_RC; fi" 2>/dev/null)" = 70
check "a hook run as a statement passes (control)" \
    test "$(bash -c "set -e; . '$here/../lib/common.sh'; h() { :; }; run_hook h; echo \$HOOK_RC" 2>/dev/null)" = 0

section "SERVICE units: the update stops at the first failing restart, the revert tries every unit"
reset_logs; web_install_old; web_recipe minor api-digest
sed 's/^SERVICE=.*/SERVICE="a.service b.service"/' "$T/etc/apps.d/web.conf" > "$T/etc/apps.d/web2.conf"
rm -rf "$T/state/web2"; "$RR" adopt web2 1.2.3 >/dev/null
echo a.service > "$T/fail-restart"
check "first unit fails to restart: the update fails and is rolled back" test "$(rc_of "$RR" update web2)" = 1
check "  forward: b is not restarted onto the new version; revert: a fails again, b is still restarted" test "$(grep restart "$T/log/systemctl" | tr '\n' ' ')" = "systemctl restart a.service systemctl restart a.service systemctl restart b.service "
check "  the failure is still reported" grep -q 'rolled back to 1.2.3; restart failed' "$T/state/web2/last-result"
check "  and the old version is live" test "$(readlink "$T/www/demo")" = "$T/www/demo-releases/1.2.3"
rm -rf "$T/state/web2" "$T/etc/apps.d/web2.conf"

harness_report
