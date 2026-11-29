#!/usr/bin/env bash
# A failed security release: the maintenance page instead of a rollback.
# Run alone: bash tests/areas/NAME.sh; all areas: tests/run.sh [AREA...]
# shellcheck source=tests/harness.sh
. "$(dirname "$0")/../harness.sh"

section "a failed security release: maintenance page, not a rollback"
jq 'map(if .tag_name == "v1.3.0" then .body = "This is a security update. Fixes CVE-2026-0001." else . end)' \
    "$T/releases.json" > "$T/releases-sec.json"
sec_recipe() { reset_logs; web_install_old; web_recipe minor api-digest; echo 'ON_SECURITY_FAILURE=maintenance' >> "$T/etc/apps.d/web.conf"; }
sec_update() { STUB_RELEASES="$T/releases-sec.json" "$RR" update web 2>/dev/null; }
sec_recipe; touch "$T/unhealthy"
check "a security release that fails its health check: update exits 1" bash -c "$(declare -f sec_update); T='$T' RR='$RR'; ! sec_update"
check "  TARGET is the maintenance page" \
    test "$(readlink "$T/www/demo")" = "$T/www/demo-releases/.maintenance" -a -s "$T/www/demo-releases/.maintenance/index.html"
check "  state: maintenance=1.3.0, installed still 1.2.3, nothing skipped" \
    bash -c "[[ \$(cat '$T/state/web/maintenance') == 1.3.0 && \$(cat '$T/state/web/installed') == 1.2.3 && ! -e '$T/state/web/skip' ]]"
check "  status shows MAINTENANCE(1.3.0)" bash -c "'$RR' status web | grep -q 'MAINTENANCE(1.3.0)'"
check "  status --json has it" test "$("$RR" status --json web | jq -r '.[0].maintenance')" = 1.3.0
check "  alert sent" grep -q 'MAINTENANCE: security release 1.3.0 failed' "$T/log/mail"
check "  the service was restarted on the page" grep -q 'restart demo.service' "$T/log/systemctl"
: > "$T/log/mail"
check "a retry that fails again: still the page, no second alert" \
    bash -c "$(declare -f sec_update); T='$T' RR='$RR'; ! sec_update && test \"\$(readlink '$T/www/demo')\" = '$T/www/demo-releases/.maintenance' && test ! -s '$T/log/mail'"
rm -f "$T/unhealthy"
check "a retry that passes installs 1.3.0 and clears maintenance" \
    bash -c "$(declare -f sec_update); T='$T' RR='$RR'; sec_update && test \"\$(readlink '$T/www/demo')\" = '$T/www/demo-releases/1.3.0' && test ! -e '$T/state/web/maintenance' && test \"\$(cat '$T/state/web/installed')\" = 1.3.0"
sec_recipe; touch "$T/unhealthy"; sec_update || true; rm -f "$T/unhealthy"
check "rollback from maintenance: back on 1.2.3, 1.3.0 skipped, marker gone" \
    bash -c "'$RR' rollback web >/dev/null 2>&1 && test \"\$(readlink '$T/www/demo')\" = '$T/www/demo-releases/1.2.3' && test \"\$(cat '$T/state/web/skip')\" = 1.3.0 && test \"\$(cat '$T/state/web/installed')\" = 1.2.3 && test ! -e '$T/state/web/maintenance'"
# The page could not be put up, so a current_version() hook reads the release.
sec_recipe; touch "$T/unhealthy"
# shellcheck disable=SC2016  # written into the recipe literally
echo 'layout_symlink_maintenance() { return 1; }; current_version() { cut -d" " -f2 "$TARGET/VERSION"; }' >> "$T/etc/apps.d/web.conf"
sec_update || true; rm -f "$T/unhealthy"
check "rollback with the failed release still live goes to 1.2.3 and skips 1.3.0 (#149)" \
    bash -c "'$RR' rollback web >/dev/null 2>&1 && test \"\$(readlink '$T/www/demo')\" = '$T/www/demo-releases/1.2.3' && test \"\$(cat '$T/state/web/skip')\" = 1.3.0 && test \"\$(cat '$T/state/web/installed')\" = 1.2.3"
sec_recipe; touch "$T/unhealthy"; sec_update || true; rm -f "$T/unhealthy"
# shellcheck disable=SC2016  # written into the recipe literally
echo 'on_rollback() { kill -TERM $$; sleep 0.1; }' >> "$T/etc/apps.d/web.conf"
"$RR" rollback web >/dev/null 2>&1 || true
sed -i '/^on_rollback/d' "$T/etc/apps.d/web.conf"
check "an interrupted rollback from maintenance, run again, skips 1.3.0 (#150)" \
    bash -c "test -s '$T/state/web/incomplete' && '$RR' rollback web >/dev/null 2>&1 && test \"\$(cat '$T/state/web/skip')\" = 1.3.0 && test ! -e '$T/state/web/incomplete' && test ! -e '$T/state/web/maintenance'"
sec_recipe; touch "$T/unhealthy"; sec_update || true
cp "$T/assets/demo-1.3.0.tar.gz" "$T/assets/demo-1.3.1.tar.gz"
jq 'map(if .tag_name == "v1.3.0" then .body = "This is a security update." else . end) + [.[] | select(.tag_name == "v1.3.0") | .tag_name = "v1.3.1" | .body = "Bug fixes" | .assets |= map(.name |= sub("1.3.0"; "1.3.1") | .browser_download_url |= sub("1.3.0"; "1.3.1"))]' \
    "$T/releases.json" > "$T/releases-sec2.json"
check "on the page, a newer non-security release that fails goes back to the page" \
    bash -c "! STUB_RELEASES='$T/releases-sec2.json' '$RR' update web 2>/dev/null; test \"\$(readlink '$T/www/demo')\" = '$T/www/demo-releases/.maintenance' && test \"\$(cat '$T/state/web/installed')\" = 1.2.3"
sec_recipe; touch "$T/unhealthy"; sec_update || true; rm -f "$T/unhealthy"
# shellcheck disable=SC2016  # written into the recipe literally
echo 'post_flip() { kill -TERM $$; sleep 0.1; }' >> "$T/etc/apps.d/web.conf"
STUB_RELEASES="$T/releases-sec2.json" "$RR" update web >/dev/null 2>&1 || true
sed -i '/^post_flip/d' "$T/etc/apps.d/web.conf"
check "maintenance for 1.3.0, the 1.3.1 retry interrupted, then rollback: 1.3.1 is skipped (#163)" \
    bash -c "test -s '$T/state/web/incomplete' && '$RR' rollback web >/dev/null 2>&1 && test \"\$(cat '$T/state/web/skip')\" = 1.3.1 && test \"\$(cat '$T/state/web/installed')\" = 1.2.3 && test ! -e '$T/state/web/maintenance'"
# The page cannot be put up and current_version() reads the live files (#153).
# post_extract works only once per tree, like adminer's rename.
live_failed() {
    sec_recipe; touch "$T/unhealthy"
    # shellcheck disable=SC2016  # written into the recipe literally
    echo 'layout_symlink_maintenance() { return 1; }; current_version() { cut -d" " -f2 "$TARGET/VERSION"; }; post_extract() { mkdir "$RELEASE_DIR/once"; }' >> "$T/etc/apps.d/web.conf"
    sec_update || true
    : > "$T/log/systemctl"; touch "$T/www/demo-releases/1.3.0/hand-fix"
}
live_failed
check "failed release still live: update retries it, exit 1, no ok (#153)" \
    bash -c "$(declare -f sec_update); T='$T' RR='$RR'; ! sec_update && grep -q 'restart demo.service' '$T/log/systemctl' && grep -q '^failed 1.3.0 .*MAINTENANCE' '$T/state/web/last-result' && test \"\$(cat '$T/state/web/installed')\" = 1.2.3"
rm -f "$T/unhealthy"
check "  a retry that passes records 1.3.0, the live tree not restaged (#153)" \
    bash -c "$(declare -f sec_update); T='$T' RR='$RR'; sec_update && test \"\$(cat '$T/state/web/installed')\" = 1.3.0 && test ! -e '$T/state/web/maintenance' && test -e '$T/www/demo-releases/1.3.0/hand-fix'"
live_failed
check "  with no release to retry, no ok while maintenance is set (#153)" \
    bash -c "jq 'map(select(.tag_name != \"v1.3.0\" and .tag_name != \"v2.0.0\"))' '$T/releases.json' > '$T/releases-gone.json'; echo '1.2.4' > '$T/state/web/skip'; ! STUB_RELEASES='$T/releases-gone.json' '$RR' update web 2>/dev/null && ! grep -qx ok '$T/state/web/last-result'"
sec_recipe; mkdir -p "$T/state/web"; echo 1.2.3 > "$T/state/web/unhealthy"; touch "$T/unhealthy"; sec_update || true; rm -f "$T/unhealthy"
: > "$T/log/mail"; echo '1.2.4' > "$T/state/web/skip"
check "an unhealthy mark under maintenance: the page's health is not credited to 1.2.3 (#157)" \
    bash -c "! STUB_RELEASES='$T/releases-gone.json' '$RR' update web 2>/dev/null && test \"\$(cat '$T/state/web/unhealthy')\" = 1.2.3 && grep -q MAINTENANCE '$T/state/web/last-result' && ! grep -q 'healthy again' '$T/log/mail'"
check "  a retry that passes clears it, with no 'healthy again' mail (#157)" \
    bash -c "$(declare -f sec_update); T='$T' RR='$RR'; sec_update && test ! -e '$T/state/web/unhealthy' && ! grep -q 'healthy again' '$T/log/mail'"
live_failed
jq 'map(if .tag_name == "v1.3.1" then .body = "This is a security update." else . end)' \
    "$T/releases-sec2.json" > "$T/releases-sec3.json"
check "  a newer security release that fails keeps installed=1.2.3 (#153)" \
    bash -c "! STUB_RELEASES='$T/releases-sec3.json' '$RR' update web 2>/dev/null; test \"\$(cat '$T/state/web/maintenance')\" = 1.3.1 && test \"\$(cat '$T/state/web/installed')\" = 1.2.3"
sec_recipe; touch "$T/unhealthy"
# shellcheck disable=SC2016  # written into the recipe literally
echo 'current_version() { cut -d" " -f2 "$TARGET/VERSION"; }' >> "$T/etc/apps.d/web.conf"
sec_update || true; rm -f "$T/unhealthy"
check "page up, current_version() cannot read it: the retry still runs (#153)" \
    bash -c "$(declare -f sec_update); T='$T' RR='$RR'; sec_update && test \"\$(cat '$T/state/web/installed')\" = 1.3.0"
sec_recipe; touch "$T/unhealthy"
check "a release without security notes still rolls back" \
    bash -c "! '$RR' update web 2>/dev/null && test \"\$(readlink '$T/www/demo')\" = '$T/www/demo-releases/1.2.3' && test ! -e '$T/state/web/maintenance'"
sec_recipe; echo 'ON_SECURITY_FAILURE=rollback' >> "$T/etc/apps.d/web.conf"; touch "$T/unhealthy"
check "ON_SECURITY_FAILURE=rollback: a security release rolls back as before" \
    bash -c "$(declare -f sec_update); T='$T' RR='$RR'; ! sec_update && test \"\$(readlink '$T/www/demo')\" = '$T/www/demo-releases/1.2.3' && test ! -e '$T/state/web/maintenance'"
# The recipe is changed back to rollback while the page is up (#160).
sec_recipe; touch "$T/unhealthy"; sec_update || true
echo 'ON_SECURITY_FAILURE=rollback' >> "$T/etc/apps.d/web.conf"
check "page up, then ON_SECURITY_FAILURE=rollback: a failed retry reverts and clears maintenance (#160)" \
    bash -c "$(declare -f sec_update); T='$T' RR='$RR'; ! sec_update && test \"\$(readlink '$T/www/demo')\" = '$T/www/demo-releases/1.2.3' && test ! -e '$T/state/web/maintenance' && test \"\$(cat '$T/state/web/unhealthy')\" = 1.2.3"
rm -f "$T/unhealthy"; echo '1.3.0' > "$T/state/web/skip"; : > "$T/log/mail"
check "  so the unhealthy 1.2.3 is checked again (#160)" \
    bash -c "jq 'map(select(.tag_name == \"v1.3.0\" or .tag_name == \"v1.2.3\"))' '$T/releases.json' > '$T/releases-skip.json'; STUB_RELEASES='$T/releases-skip.json' '$RR' update web 2>/dev/null && test ! -e '$T/state/web/unhealthy' && grep -q 'healthy again' '$T/log/mail'"
sec_recipe; touch "$T/unhealthy"; sec_update || true; rm -f "$T/unhealthy"
# post_flip fails the new release only: the revert is clean.
echo 'ON_SECURITY_FAILURE=rollback; post_flip() { false; }' >> "$T/etc/apps.d/web.conf"
sec_update || true
sed -i '/^ON_SECURITY_FAILURE=rollback/s/=rollback/=maintenance/' "$T/etc/apps.d/web.conf"; : > "$T/log/mail"
check "  set to maintenance again, the next failure mails MAINTENANCE again (#160)" \
    bash -c "$(declare -f sec_update); T='$T' RR='$RR'; ! sec_update && grep -q 'MAINTENANCE: security release 1.3.0 failed' '$T/log/mail'"
# A flip that changes TARGET and then reports "half-way" (2) (#166).
half_flip() {
    sec_recipe
    # shellcheck disable=SC2016  # written into the recipe literally
    echo 'layout_symlink_flip() { flip_symlink "$RELEASES_DIR/$VERSION"; return 2; }' >> "$T/etc/apps.d/web.conf"
}
half_flip
check "a security release whose flip fails half-way: the page, not a revert (#166)" \
    bash -c "$(declare -f sec_update); T='$T' RR='$RR'; ! sec_update && test \"\$(readlink '$T/www/demo')\" = '$T/www/demo-releases/.maintenance' && test \"\$(cat '$T/state/web/maintenance')\" = 1.3.0 && test \"\$(cat '$T/state/web/installed')\" = 1.2.3 && grep -q '^failed 1.3.0 (flip failed half-way): .*MAINTENANCE' '$T/state/web/last-result'"
half_flip; echo 'ON_SECURITY_FAILURE=rollback' >> "$T/etc/apps.d/web.conf"
check "  with ON_SECURITY_FAILURE=rollback it reverts (#166)" \
    bash -c "$(declare -f sec_update); T='$T' RR='$RR'; ! sec_update && test \"\$(readlink '$T/www/demo')\" = '$T/www/demo-releases/1.2.3' && test ! -e '$T/state/web/maintenance' && grep -qx 'failed 1.3.0 (flip failed half-way), rolled back to 1.2.3' '$T/state/web/last-result'"
# A failure before install while the page is up: the page is what serves, and the
# dedupe key stays "VERSION maintenance" so the two alerts do not alternate (#226).
sec_recipe; touch "$T/unhealthy"; sec_update || true; rm -f "$T/unhealthy"
jq '(.[] | select(.tag_name=="v1.3.0") | .assets[0].browser_download_url) = "file:///nonexistent/demo.tar.gz"' "$T/releases-sec.json" > "$T/releases-sec-gone.json"
: > "$T/log/mail"
rc=0; STUB_RELEASES="$T/releases-sec-gone.json" "$RR" update web >/dev/null 2>&1 || rc=$?
check "page up, the retry's download fails: exit 1, no second alert, the key stays (#226)" \
    bash -c "[[ $rc == 1 && ! -s '$T/log/mail' && \$(cat '$T/state/web/failed-notified') == '1.3.0 maintenance' ]]"
check "  last-result keeps MAINTENANCE and says nothing changed (#226)" \
    grep -q '^failed 1.3.0 (download/verification failed), nothing changed; the MAINTENANCE page is still up' "$T/state/web/last-result"
rm -f "$T/state/web/failed-notified"
for _ in 1 2; do STUB_RELEASES="$T/releases-sec-gone.json" "$RR" update web >/dev/null 2>&1 || true; done
check "  with the key lost: one alert, saying the page is what serves, not 1.2.3 (#226)" \
    bash -c "[[ \$(grep -c 'failed before install' '$T/log/mail') == 1 ]] && grep -q 'the maintenance page is still what is serving' '$T/log/mail' && ! grep -q 'is still running' '$T/log/mail' && [[ \$(cat '$T/state/web/failed-notified') == '1.3.0 maintenance' ]]"
# shellcheck disable=SC2016  # written into the recipe literally
echo 'pre_update() { kill -TERM $$; sleep 0.1; }' >> "$T/etc/apps.d/web.conf"
: > "$T/log/mail"
rc=0; STUB_RELEASES="$T/releases-sec.json" "$RR" update web >/dev/null 2>&1 || rc=$?
check "page up, TERM before the flip: exit 143, no second alert, the key stays (#226)" \
    bash -c "[[ $rc == 143 && ! -s '$T/log/mail' && \$(cat '$T/state/web/failed-notified') == '1.3.0 maintenance' ]] && grep -q '^interrupted before install of 1.3.0, nothing changed; the MAINTENANCE page is still up' '$T/state/web/last-result'"
rm -f "$T/state/web/failed-notified"
STUB_RELEASES="$T/releases-sec.json" "$RR" update web >/dev/null 2>&1 || true
check "  with the key lost: the interruption alert says the page is what serves (#226)" \
    bash -c "grep -q 'INTERRUPTED before install' '$T/log/mail' && grep -q 'the maintenance page is still what is serving' '$T/log/mail' && ! grep -q 'is still running' '$T/log/mail'"
sec_recipe; sed -i 's/^LAYOUT=symlink/LAYOUT=binary/' "$T/etc/apps.d/web.conf"
check "ON_SECURITY_FAILURE=maintenance needs LAYOUT=symlink (exit 2)" test "$(rc_of "$RR" check web)" = 2
check "  with that message" bash -c "'$RR' check web 2>&1 | grep -q 'web: ON_SECURITY_FAILURE=maintenance needs LAYOUT=symlink'"
sec_recipe; echo 'ON_SECURITY_FAILURE=bogus' >> "$T/etc/apps.d/web.conf"
check "ON_SECURITY_FAILURE=bogus: exit 2" test "$(rc_of "$RR" check web)" = 2
sec_recipe; echo "SECURITY_REGEX='('" >> "$T/etc/apps.d/web.conf"
check "an invalid SECURITY_REGEX: exit 2" test "$(rc_of "$RR" check web)" = 2
reset_logs; web_install_old; web_recipe minor api-digest

harness_report
