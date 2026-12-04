#!/usr/bin/env bash
# Release sources (GitHub, Gitea), their failures and filters, version comparison, date tags.
# Run alone: bash tests/areas/NAME.sh; all areas: tests/run.sh [AREA...]
# shellcheck source=tests/harness.sh
. "$(dirname "$0")/../harness.sh"

section "release sources"
web_install_old; web_recipe minor api-digest
reset_logs
echo dummy-token > "$T/etc/gitea.token"
echo "GITEA_TOKEN_FILE=$T/etc/gitea.token" >> "$T/etc/relrotate.conf"
printf 'SOURCE=gitea:https://git.example/owner/repo\nPOLICY=minor\nLAYOUT=container\nQUADLET=%s\nIMAGE=x\n' \
    "$T/quadlet/demo.container" > "$T/etc/apps.d/gt.conf"
check "gitea check runs" bash -c "'$RR' check gt 2>/dev/null | grep -q 'newest *2.0.0'"
check "gitea API URL" grep -q 'https://git.example/api/v1/repos/owner/repo/releases?limit=50' "$T/log/curl"
check "gitea token header sent on stdin" grep -q 'Authorization: token REDACTED' "$T/log/curl-config"
check "token not on the curl command line" bash -c "! grep -q dummy-token '$T/log/curl'"
reset_logs
"$RR" check web >/dev/null 2>&1
check "github API URL" grep -q 'https://api.github.com/repos/example/demo/releases?per_page=100' "$T/log/curl"
check "plain relrotate User-Agent sent" grep -q -- '-A relrotate/' "$T/log/curl"
check "no github token header without a token file" bash -c "! grep -q Authorization '$T/log/curl' '$T/log/curl-config'"
printf 'SOURCE=gitea:git.example/owner/repo\nLAYOUT=container\nQUADLET=x\nIMAGE=x\n' > "$T/etc/apps.d/badsrc.conf"
"$RR" check badsrc >/dev/null 2>&1 && rc=0 || rc=$?
check "malformed gitea SOURCE is exit 2 (got $rc)" test "$rc" = 2
rm -f "$T/etc/apps.d/gt.conf" "$T/etc/apps.d/badsrc.conf"

section "release sources: failures are recorded and mailed once"
echo '' > "$T/rel-empty.json"
echo 'not json' > "$T/rel-garbage.json"
jq -n '[ {tag_name:"nightly-2",assets:[]}, {tag_name:"nightly-1",assets:[]} ]' > "$T/rel-notags.json"
echo '[]' > "$T/rel-none.json"
reset_logs; web_install_old; web_recipe minor api-digest
STUB_RELEASES="$T/rel-empty.json" "$RR" update web >/dev/null 2>&1 && rc=0 || rc=$?
check "empty response: update exits 1 (got $rc)" test "$rc" = 1
check "empty response: last-result says check failed" grep -q '^check failed: .*empty' "$T/state/web/last-result"
check "empty response: mailed" test "$(grep -c 'release check failed' "$T/log/mail")" = 1
backoff_over
STUB_RELEASES="$T/rel-empty.json" "$RR" update web >/dev/null 2>&1 || true
check "second failing run: not mailed again" test "$(grep -c 'release check failed' "$T/log/mail")" = 1
backoff_over
STUB_RELEASES="$T/rel-garbage.json" "$RR" update web >/dev/null 2>&1 || true
check "failure of another kind while failing: still one mail" test "$(grep -c 'release check failed' "$T/log/mail")" = 1
backoff_over
check "update after recovery succeeds" "$RR" update web
check "success overwrites last-result" grep -q '^updated' "$T/state/web/last-result"
STUB_RELEASES="$T/rel-empty.json" "$RR" update web >/dev/null 2>&1 || true
check "a new failure after a success mails again" test "$(grep -c 'release check failed' "$T/log/mail")" = 2
# A directory in place of NAME.tmp fails that one state write (#179): NAME MAILS-IN-TWO-RUNS CORRECTIONS-IN-THE-MAIL
while read -r m mails want; do
    reset_logs; web_install_old; mkdir -p "$T/state/web/$m.tmp"
    rc=0; out="$(STUB_RELEASES="$T/rel-empty.json" "$RR" update web 2>&1)" || rc=$?
    check "the $m write fails: exit 1, logged (#179)" bash -c "[[ $rc == 1 ]] && grep -q 'event=state-write-failed marker=$m' <<<\"\$1\"" _ "$out"
    check "  mailed; only a lost check-failed is told in the mail ($want)" bash -c "grep -q '^Subject:.*release check failed' '$T/log/mail' && [[ \$(grep -c 'Correction: relrotate could not record that it sent this alert, so it repeats on every run until $T/state/web/check-failed can be written\\.' '$T/log/mail') == $want ]]"
    backoff_over
    STUB_RELEASES="$T/rel-empty.json" "$RR" update web >/dev/null 2>&1 || true
    check "  mails after two failing runs: $mails" test "$(grep -c '^Subject:.*release check failed' "$T/log/mail")" = "$mails"
    rm -r "$T/state/web/$m.tmp"; : > "$T/log/mail"
    backoff_over
    STUB_RELEASES="$T/rel-empty.json" "$RR" update web >/dev/null 2>&1 || true
    backoff_over
    STUB_RELEASES="$T/rel-empty.json" "$RR" update web >/dev/null 2>&1 || true
    check "  writable again: $(( mails - 1 )) more mail(s) in two runs, then deduplicated" \
        test "$(grep -c '^Subject:.*release check failed' "$T/log/mail")" = "$(( mails - 1 ))"
done <<'END'
check-failed 2 1
last-result 1 0
END
reset_logs; web_install_old
STUB_RELEASES="$T/rel-notags.json" "$RR" update web >/dev/null 2>&1 && rc=0 || rc=$?
check "2 releases, 0 usable: update exits 1 (got $rc)" test "$rc" = 1
check "message names the count and TAG_PREFIX" grep -q "2 releases.*TAG_PREFIX='v'" "$T/state/web/last-result"
check "0 usable: mailed" grep -q 'release check failed' "$T/log/mail"
reset_logs; web_install_old
STUB_RELEASES="$T/rel-none.json" "$RR" update web >/dev/null 2>&1 && rc=0 || rc=$?
check "an empty release list fails loudly (got $rc)" bash -c "test '$rc' = 1 && grep -q '^check failed: .*empty' '$T/state/web/last-result'"
reset_logs; web_install_old
STUB_RELEASES="$T/rel-empty.json" "$RR" check web >/dev/null 2>&1 && rc=0 || rc=$?
check "check on an empty response fails (got $rc)" test "$rc" = 1
check "check records nothing" bash -c "[[ ! -e '$T/state/web/last-result' && ! -e '$T/log/mail' ]]"
STUB_RELEASES="$T/rel-empty.json" "$RR" update -n web >/dev/null 2>&1 || true
check "dry run records nothing" bash -c "[[ ! -e '$T/state/web/last-result' && ! -e '$T/log/mail' ]]"

section "release sources: the backoff after a failed check (#259)"
until_of() { awk '{print $1}' "$T/state/web/check-backoff"; }
fails_of() { awk '{print $2}' "$T/state/web/check-backoff"; }
# near EPOCH SECONDS: EPOCH is SECONDS from now, give or take a slow run.
near() { local d=$(( $1 - $(date +%s) - $2 )); (( d >= -60 && d <= 5 )); }
api_calls() { local n; n="$(grep -c 'api\.github\.com' "$T/log/curl" 2>/dev/null || true)"; echo "${n:-0}"; }
# INVOCATION_ID: systemd sets it; the pause holds only for timer runs.
fail_run() { rc=0; out="$(INVOCATION_ID=t STUB_RELEASES="$T/rel-empty.json" "$RR" update web 2>&1)" || rc=$?; }
reset_logs; web_install_old; web_recipe minor api-digest
step=0
for hours in 4 8 16 24 24; do
    step=$((step + 1)); backoff_over; fail_run
    check "failure $step: the next check in $hours h" near "$(until_of)" $((hours * 3600))
    check "  counted" test "$(fails_of)" = "$step"
done
check "the mail says when it tries again" bash -c "rm -rf '$T/state/web' '$T/log/mail'; STUB_RELEASES='$T/rel-empty.json' '$RR' update web >/dev/null 2>&1; at=\$(date -d @\$(awk '{print \$1}' '$T/state/web/check-backoff') +%H:%M); grep -qF \"It tries again after \$at, then less often (at most once a day) until a check succeeds, and does not mail again until then.\" '$T/log/mail'"
before="$(cat "$T/state/web/check-backoff")"; reset_logs; fail_run
check "a run inside the pause: exit 0 (got $rc)" test "$rc" = 0
check "  no API request, no mail" bash -c "[[ $(api_calls) == 0 && ! -e '$T/log/mail' ]]"
check "  logs event=check-backoff with the end" grep -qF "level=info app=web event=check-backoff until=$(date -Is -d "@$(until_of)")" <<<"$out"
check "  the state is untouched, last-result still says check failed" bash -c "[[ \$(cat '$T/state/web/check-backoff') == '$before' ]] && grep -q '^check failed' '$T/state/web/last-result'"
paused="release checks paused until $(date -d "@$(until_of)" '+%F %H:%M')"
check "status shows the pause" bash -c "'$RR' status web | sed 's/ last=.*//' | grep -qF '$paused'"
check "status --json lists check_backoff" test "$("$RR" status web --json | jq -r '.[0].check_backoff')" = "$before"
reset_logs; out="$(STUB_RELEASES="$T/rel-empty.json" "$RR" doctor web 2>&1)" || true
check "doctor shows the pause and asks anyway" bash -c "grep -qF 'note  $paused' <<<\"\$1\" && [[ $(api_calls) == 1 ]]" _ "$out"
reset_logs; "$RR" check web >/dev/null 2>&1 && rc=0 || rc=$?
check "check ignores the pause and keeps it" test "$rc:$(api_calls):$(cat "$T/state/web/check-backoff")" = "0:1:$before"
reset_logs; "$RR" update -n web >/dev/null 2>&1 && rc=0 || rc=$?
check "a dry run ignores it and keeps it" test "$rc:$(api_calls):$(cat "$T/state/web/check-backoff")" = "0:1:$before"
reset_logs; out="$(INVOCATION_ID=t "$RR" update-all 2>&1)" || true
check "update-all keeps to it too" bash -c "grep -q 'app=web event=check-backoff' <<<\"\$1\" && [[ $(api_calls) == 0 ]]" _ "$out"
reset_logs; STUB_RELEASES="$T/rel-empty.json" "$RR" update web >/dev/null 2>&1 || true
check "update by hand ignores the pause" test "$(api_calls)" = 1
echo "$before" > "$T/state/web/check-backoff"; echo 1.2.3 > "$T/state/web/maintenance"; reset_logs; fail_run
check "a timer run under the maintenance page ignores the pause" test "$(api_calls)" = 1
rm -f "$T/state/web/maintenance"; echo "$before" > "$T/state/web/check-backoff"
echo 1.2.3 > "$T/state/web/unhealthy"; touch "$T/unhealthy"; rm -f "$T/log/curl"; fail_run
check "inside the pause a still-unhealthy version is rechecked: exit 1, no API request" bash -c "[[ $rc == 1 && $(api_calls) == 0 ]] && grep -q 'event=still-unhealthy' <<<\"\$1\" && grep -q 'event=check-backoff' <<<\"\$1\"" _ "$out"
rm -f "$T/unhealthy"; fail_run
check "  and recorded healthy again: exit 0" bash -c "[[ $rc == 0 && ! -e '$T/state/web/unhealthy' ]] && grep -q '^healthy again' '$T/state/web/last-result'"
echo "$(( $(date +%s) + 900 )) 1" > "$T/state/web/check-backoff"; reset_logs; fail_run
check "15 minutes before the end: still paused" test "$(api_calls)" = 0
echo "$(( $(date +%s) + 300 )) 1" > "$T/state/web/check-backoff"; reset_logs; fail_run
check "5 minutes before the end: checks (timer jitter)" test "$(api_calls):$(fails_of)" = 1:2
echo "$(( $(date +%s) + 30 * 86400 )) 1" > "$T/state/web/check-backoff"; reset_logs; fail_run
check "an end more than a day ahead (clock set back) is not believed" test "$(api_calls)" = 1
echo 'junk' > "$T/state/web/check-backoff"; reset_logs; fail_run
check "an unreadable check-backoff counts from the start" test "$(api_calls):$(fails_of)" = 1:1
backoff_over; reset_logs
check "a good check after the pause: update runs" "$RR" update web
check "  and removes check-backoff with check-failed" bash -c "[[ ! -e '$T/state/web/check-backoff' && ! -e '$T/state/web/check-failed' ]]"
check "  status says nothing of a pause" bash -c "! '$RR' status web | grep -q paused"

section "release sources: the cause of a failed request (#259)"
mkdir -p "$T/tmpd"
api_run() {   # [VAR=value...]: a fresh app and one update with that API answer
    reset_logs; web_install_old; web_recipe minor api-digest
    rc=0; out="$(env TMPDIR="$T/tmpd" "$@" "$RR" update web 2>&1)" || rc=$?
}
last() { cat "$T/state/web/last-result"; }
reset_at=$(( $(date +%s) + 1800 ))
api_run STUB_HTTP=403 STUB_HEADERS=$'X-RateLimit-Remaining: 0\r\nx-ratelimit-reset: '"$reset_at"
want="GitHub API rate limit reached for example/demo (HTTP 403), resets at $(date -d "@$reset_at" +%H:%M); set GITHUB_TOKEN_FILE in relrotate.conf for a higher limit"
check "rate limit (403, remaining 0): exit 1, the reason names it, the reset and the token" test "$rc:$(last)" = "1:check failed: $want"
check "  logged and mailed" bash -c "grep -qF '$want' <<<\"\$1\" && grep -qF '$want. It tries again after $(date -d "@$reset_at" +%H:%M),' '$T/log/mail'" _ "$out"
check "  paused until the reset, not counted" test "$(cat "$T/state/web/check-backoff")" = "$reset_at 0"
echo "0 2" > "$T/state/web/check-backoff"
STUB_HTTP=429 STUB_HEADERS='retry-after: 7200' "$RR" update web >/dev/null 2>&1 || true
check "429 with Retry-After: paused that long" near "$(until_of)" 7200
check "  FAILURES unchanged" test "$(fails_of)" = 2
api_run STUB_HTTP=403 STUB_HEADERS=$'x-ratelimit-remaining: 0\r\nx-ratelimit-reset: '"$(( $(date +%s) + 10 * 86400 ))"
check "a reset ten days off is capped at a day" near "$(until_of)" 86400
api_run STUB_HTTP=403 STUB_HEADERS='x-ratelimit-remaining: 12'
check "403 with requests left is an ordinary failure" test "$(last):$(fails_of)" = "check failed: GitHub API request failed for example/demo (HTTP 403):1"
api_run STUB_HTTP=429 STUB_HEADERS='retry-after: 99999999999999999999'
check "an absurd Retry-After is not believed" test "$(last):$(fails_of)" = "check failed: GitHub API request failed for example/demo (HTTP 429):1"
api_run STUB_HTTP=502
check "another status is named" test "$(last)" = "check failed: GitHub API request failed for example/demo (HTTP 502)"
api_run STUB_HTTP=429 STUB_HEADERS=$'retry-after: 100\r\n\r\nHTTP/2 502 '
check "only the last response of a retried request counts" test "$(last)" = "check failed: GitHub API request failed for example/demo (HTTP 502)"
api_run STUB_CURL_RC=7
check "no response at all: curl's exit status" test "$(last)" = "check failed: GitHub API request failed for example/demo (curl exit 7)"
check "curl may not sleep through a long Retry-After" grep -q -- '--retry-max-time 120' "$T/log/curl"
api_run STUB_HTTP=200
check "a good request: updated" test "$rc" = 0
check "no header file is left behind" test -z "$(ls -A "$T/tmpd")"
cp "$T/etc/relrotate.conf" "$T/etc/relrotate.conf.bak"
echo dummy-token > "$T/etc/gh.token"; echo "GITHUB_TOKEN_FILE=$T/etc/gh.token" >> "$T/etc/relrotate.conf"
api_run STUB_HTTP=429 STUB_HEADERS='retry-after: 60'
check "with a token set, the rate limit does not suggest one" bash -c "grep -q 'rate limit reached' '$T/state/web/last-result' && ! grep -q GITHUB_TOKEN_FILE '$T/state/web/last-result'"
rm -f "$T/etc/gh.token"; api_run
check "an unreadable token file is named as the cause" test "$(last)" = "check failed: GitHub API request failed for example/demo (token file is not readable)"
cp "$T/etc/relrotate.conf.bak" "$T/etc/relrotate.conf"; rm -f "$T/etc/relrotate.conf.bak"
printf 'SOURCE=forgejo:https://git.example/owner/repo\nPOLICY=minor\nLAYOUT=container\nQUADLET=%s\nIMAGE=x\n' "$T/quadlet/demo.container" > "$T/etc/apps.d/gt.conf"
mkdir -p "$T/quadlet"; printf '[Container]\nImage=x:v1.2.3\n' > "$T/quadlet/demo.container"
rm -rf "$T/state/gt"; "$RR" adopt gt 1.2.3 >/dev/null 2>&1
STUB_HTTP=429 STUB_HEADERS='Retry-After: 600' "$RR" update gt >/dev/null 2>&1 || true
check "forgejo: the same rate limit handling, no GitHub hint" grep -qE '^check failed: release API rate limit reached for https://git\.example/owner/repo \(HTTP 429\), resets at [0-9]{2}:[0-9]{2}$' "$T/state/gt/last-result"
rm -rf "$T/state/gt"
STUB_HTTP=503 "$RR" update gt >/dev/null 2>&1 || true
check "forgejo: another status is named" grep -qx 'check failed: release API request failed for https://git.example/owner/repo (HTTP 503)' "$T/state/gt/last-result"
rm -rf "$T/etc/apps.d/gt.conf" "$T/state/gt" "$T/quadlet/demo.container" "$T/tmpd"

section "release sources: filters and ordering"
mkdir -p "$T/quadlet"; printf '[Container]\nImage=docker.io/example/zero:v0.5.1\n' > "$T/quadlet/zero.container"
src_recipe() {   # policy allow_prerelease
    printf 'SOURCE=github:example/zero\nPOLICY=%s\nALLOW_PRERELEASE=%s\nLAYOUT=container\nQUADLET=%s\nIMAGE=%s\n' \
        "$1" "$2" "$T/quadlet/zero.container" "'docker.io/example/zero:\${TAG}'" > "$T/etc/apps.d/zero.conf"
}
cand_of() { STUB_RELEASES="$1" "$RR" check zero 2>/dev/null | awk '$1=="candidate"{print $2}'; }
newest_of() { STUB_RELEASES="$1" "$RR" check zero 2>/dev/null | awk '$1=="newest"{print $2}'; }
rm -rf "$T/state/zero"; src_recipe minor yes
jq -n '[ {tag_name:"v0.5.2-rc1",prerelease:true,assets:[]}, {tag_name:"v0.5.1",assets:[]} ]' > "$T/rel-rc.json"
check "ALLOW_PRERELEASE=yes selects 0.5.2-rc1" test "$(cand_of "$T/rel-rc.json")" = 0.5.2-rc1
jq -n '[ {tag_name:"v0.5.2",assets:[]}, {tag_name:"v0.5.2-rc1",prerelease:true,assets:[]}, {tag_name:"v0.5.1",assets:[]} ]' > "$T/rel-rc2.json"
mkdir -p "$T/state/zero"; echo 0.5.2-rc1 > "$T/state/zero/installed"
check "installed 0.5.2-rc1 updates to the final 0.5.2" test "$(cand_of "$T/rel-rc2.json")" = 0.5.2
rm -rf "$T/state/zero"; src_recipe minor no
jq -n '[ {tag_name:"v0.5.2-rc1",assets:[]}, {tag_name:"v0.5.1",assets:[]} ]' > "$T/rel-rc3.json"
check "ALLOW_PRERELEASE=no: an rc tag is skipped even when not flagged prerelease (newest 0.5.1)" test "$(newest_of "$T/rel-rc3.json")" = 0.5.1
src_recipe patch yes
jq -n '[ {tag_name:"v0.6.0-rc1",prerelease:true,assets:[]}, {tag_name:"v0.5.2-rc1",prerelease:true,assets:[]}, {tag_name:"v0.5.1",assets:[]} ]' > "$T/rel-rc4.json"
check "POLICY=patch judges rcs by their numeric part (0.5.2-rc1, not 0.6.0-rc1)" test "$(cand_of "$T/rel-rc4.json")" = 0.5.2-rc1
check "version_gt: 1.3.0 > 1.3.0-rc1, not the reverse" bash -c ". '$here/../lib/common.sh'; version_gt 1.3.0 1.3.0-rc1 && ! version_gt 1.3.0-rc1 1.3.0 && version_gt 1.3.0-rc2 1.3.0-rc1"
check "norm_version strips the suffix: 1.3.0-rc1 -> 1.3.0" test "$(bash -c ". '$here/../lib/common.sh'; norm_version 1.3.0-rc1")" = 1.3.0
check "norm_version: 2024.08.1 -> 2024.8.1" test "$(bash -c ". '$here/../lib/common.sh'; norm_version 2024.08.1 2>&1")" = 2024.8.1
check "norm_version: 1.010.0 -> 1.10.0" test "$(bash -c ". '$here/../lib/common.sh'; norm_version 1.010.0")" = 1.10.0
src_recipe major no
jq -n '[ {tag_name:"v0.9.0\n",assets:[]}, {tag_name:null,assets:[]}, {tag_name:"v0.5.2",assets:[]}, {tag_name:"v0.5.1",assets:[]} ]' > "$T/rel-odd.json"
check "a tag with a trailing newline and a null tag_name are skipped (newest 0.5.2)" test "$(newest_of "$T/rel-odd.json")" = 0.5.2
check "expand keeps an & in a value (bash 5.2 patsub_replacement)" test "$(bash -c "shopt -s patsub_replacement 2>/dev/null; . '$here/../lib/common.sh'; VERSION=1.0.0 TAG='a&b' ARCH=x; expand '\${TAG}-\${VERSION}'")" = 'a&b-1.0.0'
rm -f "$T/etc/apps.d/zero.conf"

section "release sources: the asset must exist"
reset_logs; web_install_old; web_recipe minor api-digest
jq '[{tag_name:"v1.4.0",prerelease:false,draft:false,assets:[]}] + .' "$T/releases.json" > "$T/rel-late.json"
STUB_RELEASES="$T/rel-late.json" "$RR" check web >"$T/out" 2>"$T/err" || true
check "newest 1.4.0 has no asset: candidate is 1.3.0" bash -c "grep -q 'candidate *1.3.0' '$T/out'"
check "warning names the version lacking the asset" grep -q 'level=warning.*version=1.4.0' "$T/err"
check "update installs 1.3.0 instead of failing" env STUB_RELEASES="$T/rel-late.json" "$RR" update web
check "  symlink on 1.3.0" test "$(readlink "$T/www/demo")" = "$T/www/demo-releases/1.3.0"

section "release sources: tokens and curl arguments"
reset_logs; web_install_old; web_recipe minor api-digest
"$RR" update web >/dev/null 2>&1 || true
check "API call: --proto =https --proto-redir =https -- URL" grep -q -- '--proto =https --proto-redir =https .* -- https://api.github.com/' "$T/log/curl"
check "download: --proto, --proto-redir and -- before the file URL" grep -q -- '--proto =https --proto-redir =https -o .* -- file://' "$T/log/curl"
cp "$T/etc/relrotate.conf" "$T/etc/relrotate.conf.bak"
gt_recipe() { printf 'SOURCE=gitea:%s\nPOLICY=minor\nLAYOUT=container\nQUADLET=%s\nIMAGE=x\n' "$1" "$T/quadlet/demo.container" > "$T/etc/apps.d/gt.conf"; }
reset_logs; gt_recipe http://git.example/owner/repo
"$RR" check gt >/dev/null 2>&1 || true
check "http SOURCE: curl may use http" grep -q -- '--proto =http,https --proto-redir =http,https' "$T/log/curl"
check "http SOURCE: no token sent" bash -c "! grep -q Authorization '$T/log/curl-config'"
reset_logs; gt_recipe https://git.example/owner/repo
echo 'GITEA_TOKEN_HOSTS="other.example"' >> "$T/etc/relrotate.conf"
"$RR" check gt >/dev/null 2>&1 || true
check "GITEA_TOKEN_HOSTS without the host: no token sent" bash -c "! grep -q Authorization '$T/log/curl-config'"
reset_logs
echo 'GITEA_TOKEN_HOSTS="other.example GIT.Example"' >> "$T/etc/relrotate.conf"
"$RR" check gt >/dev/null 2>&1 || true
check "GITEA_TOKEN_HOSTS with the host (any case): token sent" grep -q 'Authorization: token REDACTED' "$T/log/curl-config"
cp "$T/etc/relrotate.conf.bak" "$T/etc/relrotate.conf"
echo "GITEA_TOKEN_FILE=$T/etc/missing.token" >> "$T/etc/relrotate.conf"
"$RR" check gt >/dev/null 2>&1 && rc=0 || rc=$?
check "unreadable token file fails instead of going unauthenticated (got $rc)" test "$rc" = 1
cp "$T/etc/relrotate.conf.bak" "$T/etc/relrotate.conf"; rm -f "$T/etc/relrotate.conf.bak" "$T/etc/apps.d/gt.conf"

section "version comparison"
tags_cand() { STUB_RELEASES="$T/rel-tags.json" "$RR" check web 2>/dev/null | awk '$1=="candidate"{print $2}'; }
web_install_old; web_recipe patch api-digest
tags_release v1.2.3 v1.18446744073709551618.0
c="$(tags_cand)"; check "a 20-digit version component is dropped, not wrapped (candidate: $c)" test "$c" = "none"
web_recipe major api-digest
check "  also under POLICY=major" test "$(tags_cand)" = "none"
web_recipe major api-digest; echo 1.9 > "$T/state/web/installed"
tags_release v1.9.0 v1.09.0 v1.9
c="$(tags_cand)"; check "1.9.0, 1.09.0 and 1.9 are not newer than an installed 1.9 (candidate: $c)" test "$c" = "none"
tags_release v1.2.3 v01.9.0
echo 1.9.0 > "$T/state/web/skip"; echo 1.2.3 > "$T/state/web/installed"
c="$(tags_cand)"; check "skip=1.9.0 also skips the tag 01.9.0 (candidate: $c)" test "$c" = "none"
rm -f "$T/state/web/skip"
check "  without the skip, 01.9.0 is a candidate and keeps its spelling" test "$(tags_cand)" = "01.9.0"
check "adopt refuses a 20-digit component too" test "$(rc_of "$RR" adopt web 1.18446744073709551618.0)" = 2
check "adopt accepts a long date suffix (only numeric components are limited)" test "$(rc_of "$RR" adopt web 1.2.3-20240101123456)" = 0
vcmp() { bash -c ". '$here/../lib/common.sh'; $1" >/dev/null 2>&1; }
for pair in "1.2.3.4 1.2.4" "2026.11.0b6 2026.11.0" "1.2.3+b1 1.2.3" "1.2.3-rc_1 1.2.3" "2 1.2.0"; do
    read -r x y <<<"$pair"
    check "compare $x and $y: no error, and never both newer than the other" bash -c "
        . '$here/../lib/common.sh'
        a=0; b=0; version_gt '$x' '$y' || a=\$?; version_gt '$y' '$x' || b=\$?
        [[ \$a -le 1 && \$b -le 1 ]] && ! { [[ \$a = 0 && \$b = 0 ]]; }"
done
check "1.2.3.4 is older than 1.2.4" vcmp "version_gt 1.2.4 1.2.3.4"
check "same_version: 1.2.3.4 is itself, and not 2026.11.0b6 vs 2026.11.0" vcmp "same_version 1.2.3.4 1.2.3.4 && ! same_version 2026.11.0b6 2026.11.0"
web_recipe minor api-digest

section "date tags: VERSION_REGEX with groups v1..v4"
mkdir -p "$T/quadlet"
reset_logs; rm -rf "$T/state/dt"
printf '[Container]\nImage=docker.io/example/dt:2026-10-22-r1\n' > "$T/quadlet/dt.container"
jq -n '["2026-11-18-r1", "2026-10-22-r2", "2026-10-22-r1", "2026-07-24-r1", "develop"]
    | map({tag_name: ., draft: false, prerelease: false, published_at: "2026-01-01T00:00:00Z", assets: []})' \
    > "$T/releases-dt.json"
cat > "$T/etc/apps.d/dt.conf" <<EOF
SOURCE=github:example/dt
VERSION_REGEX='^(?<v1>[0-9]{4})-(?<v2>[0-9]{2})-(?<v3>[0-9]{2})-r(?<v4>[0-9]+)\$'
POLICY=major
LAYOUT=container
QUADLET=$T/quadlet/dt.container
IMAGE='docker.io/example/dt:\${TAG}'
SERVICE=dt.service
HEALTH_RETRIES=1
HEALTH_DELAY=0
EOF
export STUB_RELEASES="$T/releases-dt.json"
check "installed version read from the quadlet's date tag" bash -c "'$RR' check dt 2>/dev/null | grep -q '^installed *2026\.10\.22\.1$'"
check "newest is the latest date" bash -c "'$RR' check dt 2>/dev/null | grep -q '^newest *2026\.11\.18\.1$'"
jq 'del(.[0])' "$T/releases-dt.json" > "$T/releases-dt2.json"
check "a second release on the same day (r2) is newer than r1" \
    bash -c "STUB_RELEASES='$T/releases-dt2.json' '$RR' check dt 2>/dev/null | grep -q '^candidate *2026\.10\.22\.2$'"
check "update exits 0" "$RR" update dt
check "  Image= carries the upstream tag, not the version" grep -qx 'Image=docker.io/example/dt:2026-11-18-r1' "$T/quadlet/dt.container"
check "  state records the version" test "$(cat "$T/state/dt/installed")" = 2026.11.18.1
check "rollback puts the old date tag back" bash -c "'$RR' rollback dt 2>/dev/null && grep -qx 'Image=docker.io/example/dt:2026-10-22-r1' '$T/quadlet/dt.container'"
unset STUB_RELEASES
jq '[{tag_name: "v9.9.9.9", draft: false, prerelease: false, assets: []}] + .' "$T/releases.json" > "$T/releases-4.json"
check "without VERSION_REGEX a four-part tag is still not a version" \
    bash -c "out=\$(STUB_RELEASES='$T/releases-4.json' '$RR' check web 2>/dev/null) && grep -q '^newest' <<<\"\$out\" && ! grep -q '9\.9\.9\.9' <<<\"\$out\""
rm -f "$T/etc/apps.d/dt.conf" "$T/quadlet/dt.container" "$T"/releases-dt*.json "$T/releases-4.json"; rm -rf "$T/state/dt"

harness_report
