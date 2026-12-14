#!/usr/bin/env bash
# relrotate doctor: what it checks and reports.
# Run alone: bash tests/areas/NAME.sh; all areas: tests/run.sh [AREA...]
# shellcheck source=tests/harness.sh
. "$(dirname "$0")/../harness.sh"

section "doctor says whether backups are taken"
web_recipe minor api-digest
check "no backup hook: doctor says so" bash -c "'$RR' doctor web 2>&1 | grep -q 'note  no backup hook: updates take no backup'"
echo "pre_update() { backup_sqlite '$T/none.db' db; }" >> "$T/etc/apps.d/web.conf"
check "backup hook: doctor says a backup runs and how to turn it off" \
    bash -c "'$RR' doctor web 2>&1 | grep -q 'note  a hook takes a backup before every update, to .*remove the hook'"
web_recipe minor api-digest

section "doctor notes ROLLBACK=no with ON_SECURITY_FAILURE=maintenance (#274)"
web_recipe minor api-digest; echo 'ROLLBACK=no' >> "$T/etc/apps.d/web.conf"
check "ROLLBACK=no alone: no note" bash -c "! '$RR' doctor web 2>&1 | grep -q 'ROLLBACK=no with'"
echo 'ON_SECURITY_FAILURE=maintenance' >> "$T/etc/apps.d/web.conf"
check "with maintenance: the note says ROLLBACK=no wins" bash -c "'$RR' doctor web 2>&1 | grep -q 'note  ROLLBACK=no with ON_SECURITY_FAILURE=maintenance: ROLLBACK=no wins'"
web_recipe minor api-digest; echo 'ON_SECURITY_FAILURE=maintenance' >> "$T/etc/apps.d/web.conf"
check "maintenance alone: no note" bash -c "! '$RR' doctor web 2>&1 | grep -q 'ROLLBACK=no with'"

section "doctor"
rm -rf "$T/etc3"; mkdir -p "$T/etc3/apps.d"; cp "$T/etc/relrotate.conf" "$T/etc3/"
reset_logs; web_install_old; web_recipe minor sha256-sidecar
cp "$T/etc/apps.d/web.conf" "$T/etc3/apps.d/web.conf"
sed "s/^ASSET=.*/ASSET='demo-\${VERSION}-renamed.tar.gz'/" "$T/etc/apps.d/web.conf" > "$T/etc3/apps.d/renamed.conf"
printf 'SOURCE=github:a/b\nLAYOUT=symlink\nHEALTH_RETRIES=0\n' > "$T/etc3/apps.d/broken.conf"
rc=0; out="$(RELROTATE_CONF_DIR="$T/etc3" "$RR" doctor 2>&1)" || rc=$?
check "doctor exits 1 when an app has a problem" test "$rc" = 1
check "  a good recipe: asset found" grep -q 'ok    asset demo-2.0.0.tar.gz in 2.0.0' <<<"$out"
check "  its checksum sidecar too" grep -q 'ok    demo-2.0.0.tar.gz.sha256 in 2.0.0' <<<"$out"
check "  a renamed asset is reported" grep -q 'FAIL  asset demo-2.0.0-renamed.tar.gz not in release 2.0.0' <<<"$out"
check "  a recipe that does not load is reported" grep -q 'FAIL  recipe does not load: .*HEALTH_RETRIES' <<<"$out"
check "  the next update is named" grep -q 'note  next update installs 1.3.0' <<<"$out"
check "  mail is checked" grep -q 'ok    mail to root@example.net' <<<"$out"
check "doctor on a good app exits 0" bash -c "RELROTATE_CONF_DIR='$T/etc3' '$RR' doctor web >/dev/null 2>&1"
cp "$T/etc3/relrotate.conf" "$T/etc3.conf"; echo 'MAIL_TO=""' > "$T/etc3/relrotate.conf"
out="$(RELROTATE_CONF_DIR="$T/etc3" "$RR" doctor web 2>&1)" || true
check "doctor names the root default (#213)" grep -qF "ok    mail to root (default) via $T/bin/sendmail" <<<"$out"
rc=0; out="$(RELROTATE_CONF_DIR="$T/etc3" RELROTATE_SENDMAIL=/nonexistent/sendmail "$RR" doctor web 2>&1)" || rc=$?
check "  without a sendmail it is a problem" bash -c "[[ $rc == 1 ]] && grep -qF 'FAIL  mail to root (default): no sendmail found' <<<\"\$1\"" _ "$out"
echo 'MAIL_TO=none' > "$T/etc3/relrotate.conf"
rc=0; out="$(RELROTATE_CONF_DIR="$T/etc3" RELROTATE_SENDMAIL=/nonexistent/sendmail "$RR" doctor web 2>&1)" || rc=$?
check "  MAIL_TO=none: journal only, no mail check" bash -c "[[ $rc == 0 ]] && grep -qF 'note  MAIL_TO=none and no NOTIFY: results go to the journal only' <<<\"\$1\" && ! grep -q 'mail to' <<<\"\$1\"" _ "$out"
mv "$T/etc3.conf" "$T/etc3/relrotate.conf"
: > "$T/empty.json"
out="$(STUB_RELEASES="$T/empty.json" RELROTATE_CONF_DIR="$T/etc3" "$RR" doctor web 2>&1)" || true
check "a failing release check is reported" grep -q 'FAIL  release check fails: .*empty response' <<<"$out"
check "doctor changes no state" bash -c "test ! -e '$T/state/web/check-failed' && test ! -e '$T/state/web/last-result' && test ! -e '$T/state/web/last-check'"
# A recipe whose last command fails (#225): a recipe error, exit 2, logged; doctor says so.
web_recipe minor api-digest; cp "$T/etc/apps.d/web.conf" "$T/etc/apps.d/last.conf"
echo '[[ -e /nonexistent ]] && HEALTH_URL=http://localhost/' >> "$T/etc/apps.d/last.conf"
for c in update check rollback; do
    rc=0; out="$("$RR" $c last 2>&1)" || rc=$?
    check "$c: a recipe ending in a failing command is a recipe error: exit 2, err line naming the file and status (#225)" bash -c "[[ $rc == 2 ]] && grep -qF \"level=err app=last msg=\\\"last: the recipe $T/etc/apps.d/last.conf ended with a failing command (status 1)\\\"\" <<<\"\$1\"" _ "$out"
done
rc=0; out="$("$RR" adopt last 2>&1)" || rc=$?   # an unloadable recipe is a finding for adopt: exit 1, as for a missing SOURCE
check "adopt: names the file and the status (#225)" bash -c "[[ $rc == 1 ]] && grep -qF 'the recipe $T/etc/apps.d/last.conf ended with a failing command (status 1)' <<<\"\$1\"" _ "$out"
rc=0; out="$("$RR" doctor last 2>&1)" || rc=$?
check "doctor reports that recipe as failing, not as loading (#225)" bash -c "[[ $rc == 1 ]] && grep -qF 'FAIL  recipe does not load: \"last: the recipe' <<<\"\$1\" && ! grep -q 'ok    recipe loads' <<<\"\$1\"" _ "$out"
rm -f "$T/etc/apps.d/last.conf"; rm -rf "$T/state/last"

section "doctor: permissions of config, recipes, keys and secret files"
# Owned by root, or by the invoking user when the tests run unprivileged; not
# writable by group or others; secret files not readable by them either.
dp_fresh() {
    rm -rf "$T/etc4"; mkdir -p "$T/etc4/apps.d"; chmod 755 "$T/etc4" "$T/etc4/apps.d"
    cp "$T/etc3/relrotate.conf" "$T/etc4/"; cp "$T/etc3/apps.d/web.conf" "$T/etc4/apps.d/"
    chmod 644 "$T/etc4/relrotate.conf" "$T/etc4/apps.d/web.conf"
    printf 'tok\n' > "$T/etc4/tok"; chmod 600 "$T/etc4/tok"
    printf 'ring\n' > "$T/etc4/ring"; chmod 644 "$T/etc4/ring"
}
dp() { rc=0; out="$(RELROTATE_CONF_DIR="$T/etc4" "$RR" doctor web 2>&1)" || rc=$?; }
reset_logs; web_install_old
dp_fresh
printf 'GITHUB_TOKEN_FILE=%s\nNOTIFY=(ntfy:%s)\n' "$T/etc4/tok" "$T/etc4/tok" >> "$T/etc4/relrotate.conf"
printf 'VERIFY="sha256-sidecar gpg"\nGPG_KEYRING=%s\n' "$T/etc4/ring" >> "$T/etc4/apps.d/web.conf"
dp
check "tight modes: no permission finding" bash -c "! grep -E 'FAIL.*(owned by|can write|can read)' <<<\"\$1\"" _ "$out"
check "  the checks are listed" grep -q "ok    recipe $T/etc4/apps.d/web.conf" <<<"$out"
loose() {   # name, command that loosens one thing, the FAIL text expected
    dp_fresh
    printf 'GITHUB_TOKEN_FILE=%s\nNOTIFY=(ntfy:%s)\n' "$T/etc4/tok" "$T/etc4/tok" >> "$T/etc4/relrotate.conf"
    printf 'VERIFY="sha256-sidecar gpg"\nGPG_KEYRING=%s\n' "$T/etc4/ring" >> "$T/etc4/apps.d/web.conf"
    eval "$2"; dp
    check "$1: doctor fails and names the file" bash -c "test $rc = 1 && grep -qF 'FAIL  $3' <<<\"\$1\"" _ "$out"
}
# shellcheck disable=SC2016  # the commands are eval-ed later
{
loose "recipe mode 666" 'chmod 666 "$T/etc4/apps.d/web.conf"' "recipe $T/etc4/apps.d/web.conf: group or others can write"
loose "recipe group-writable" 'chmod 664 "$T/etc4/apps.d/web.conf"' "recipe $T/etc4/apps.d/web.conf: group or others can write"
loose "apps.d mode 777" 'chmod 777 "$T/etc4/apps.d"' "apps.d $T/etc4/apps.d: group or others can write"
loose "config dir mode 777" 'chmod 777 "$T/etc4"' "config dir $T/etc4: group or others can write"
loose "relrotate.conf mode 666" 'chmod 666 "$T/etc4/relrotate.conf"' "relrotate.conf $T/etc4/relrotate.conf: group or others can write"
loose "world-readable token file" 'chmod 644 "$T/etc4/tok"' "token file $T/etc4/tok: group or others can read"
loose "group-readable notify file" 'chmod 640 "$T/etc4/tok"' "notify file $T/etc4/tok: group or others can read"
loose "group-writable keyring" 'chmod 664 "$T/etc4/ring"' "keyring $T/etc4/ring: group or others can write"
# No root-owned file is visible to every sandbox, so the owner is faked: a stat
# shim reports the uid (and mode 644) for every path.
stat_as() { mkdir -p "$T/shim"; printf '#!/bin/sh\necho "%s 644"\n' "$1" > "$T/shim/stat"; chmod +x "$T/shim/stat"; }
dp_fresh
printf 'VERIFY="sha256-sidecar gpg"\nGPG_KEYRING=%s\n' "$T/etc4/ring" >> "$T/etc4/apps.d/web.conf"
stat_as 0
rc=0; out="$(PATH="$T/shim:$PATH" RELROTATE_CONF_DIR="$T/etc4" "$RR" doctor web 2>&1)" || rc=$?
check "root-owned files pass for an unprivileged doctor" bash -c "! grep -q 'owned by' <<<\"\$1\" && grep -q 'ok    keyring $T/etc4/ring' <<<\"\$1\"" _ "$out"
stat_as 4242
rc=0; out="$(PATH="$T/shim:$PATH" RELROTATE_CONF_DIR="$T/etc4" "$RR" doctor web 2>&1)" || rc=$?
check "a file owned by another non-root uid still fails" bash -c "test $rc = 1 && grep -qF 'FAIL  keyring $T/etc4/ring: owned by uid 4242, expected' <<<\"\$1\"" _ "$out"
rm -rf "$T/shim"
loose "recipe that is a symlink to a loose file" 'mv "$T/etc4/apps.d/web.conf" "$T/etc4/real.conf"; chmod 666 "$T/etc4/real.conf"; ln -s "$T/etc4/real.conf" "$T/etc4/apps.d/web.conf"' "recipe $T/etc4/real.conf: group or others can write"
}
check "  and says it is a symlink" grep -q "note  recipe $T/etc4/apps.d/web.conf is a symlink to $T/etc4/real.conf" <<<"$out"
dp_fresh; rm -f "$T/etc4/apps.d/web.conf"; cp "$T/etc3/apps.d/web.conf" "$T/etc4/apps.d/web.conf"; chmod 644 "$T/etc4/apps.d/web.conf"
dp
check "no token, keyring or notify file configured: nothing to complain about" bash -c "test $rc = 0 && ! grep -qE 'token file|keyring|notify file' <<<\"\$1\"" _ "$out"
rm -rf "$T/etc4"

# doctor and the update path share lib/verify.sh's method list: a release
# missing what a method needs is flagged by one and refused by the other.

section "doctor and update agree on VERIFY"
check "verify_known takes one method, never a list or an empty value" bash -c ". '$here/../lib/verify.sh'; verify_known gpg && { ! verify_known 'api-digest sha256-sidecar' || exit 1; } && { ! verify_known '' || exit 1; }"
jq -n --arg u "file://$T/assets/demo-1.3.0.tar.gz" '[{tag_name:"v2.0.0",prerelease:false,draft:false,assets:[{name:"demo-2.0.0.tar.gz",browser_download_url:$u}]}]' > "$T/rel-bare.json"
agree() {   # method [extra recipe line]: doctor output in $out, update rc in $urc, its log in $T/log/err
    web_install_old; web_recipe major "$1"; [[ -z "${2:-}" ]] || echo "$2" >> "$T/etc/apps.d/web.conf"
    cp "$T/etc/apps.d/web.conf" "$T/etc3/apps.d/web.conf"; rm -f "$T/etc3/apps.d/"{renamed,broken}.conf
    out="$(STUB_RELEASES="$T/rel-bare.json" RELROTATE_CONF_DIR="$T/etc3" "$RR" doctor web 2>&1)" || true
    urc=0; STUB_RELEASES="$T/rel-bare.json" "$RR" update web >/dev/null 2>"$T/log/err" || urc=$?
}
for m in $(bash -c ". '$here/../lib/verify.sh'; echo \$VERIFY_METHODS"); do
    case "$m" in   # method:extra recipe line:asset it needs ("" = none)
        api-digest)     extra=""; need="" ;;
        sha256-sidecar) extra=""; need="demo-2.0.0.tar.gz.sha256" ;;
        checksums-file) extra="CHECKSUM_ASSET=SUMS"; need="SUMS" ;;
        gpg)            extra="GPG_SIG_ASSET=demo.sig GPG_KEYRING=$T/etc/ring"; need="demo.sig" ;;
        none)           extra=""; need="" ;;
        *) check "VERIFY=$m has a doctor/update agreement test" false; continue ;;
    esac
    agree "$m" "$extra"
    check "verify_${m//-/_} exists" bash -c ". '$here/../lib/common.sh'; . '$here/../lib/verify.sh'; declare -F verify_${m//-/_} >/dev/null"
    if [[ "$m" == none ]]; then
        check "VERIFY=none: doctor ok and update passes" bash -c "test '$urc' = 0 && ! grep -q 'FAIL  ' <<<'$out'"
    elif [[ -n "$need" ]]; then
        check "VERIFY=$m: doctor flags missing $need" grep -q "FAIL  $need not in release 2.0.0" <<<"$out"
        check "  update refuses the same release" bash -c "test '$urc' = 1 && grep -q 'asset not found in release.*asset=$need' '$T/log/err'"
    else
        check "VERIFY=$m: doctor flags the missing digest" grep -q 'FAIL  release API gives no sha256 digest' <<<"$out"
        check "  update refuses the same release" bash -c "test '$urc' = 1 && grep -q 'no sha256 digest' '$T/log/err'"
    fi
done
agree "bogus"
check "unknown VERIFY method: doctor says the recipe does not load" grep -q 'FAIL  recipe does not load: .*VERIFY' <<<"$out"
check "  update refuses it as a recipe error (exit 2)" bash -c "test '$urc' = 2 && grep -q 'VERIFY.*bogus' '$T/log/err'"
reset_logs; agree "checksums-file"
check "checksums-file without CHECKSUM_ASSET: doctor says the recipe does not load (#244)" grep -q 'FAIL  recipe does not load: .*CHECKSUM_ASSET' <<<"$out"
check "  update refuses it as a recipe error (exit 2) and downloads nothing" bash -c "test '$urc' = 2 && grep -q 'level=err.*VERIFY=checksums-file needs CHECKSUM_ASSET' '$T/log/err' && ! grep -q 'demo-2.0.0.tar.gz' '$T/log/curl'"
for x in "gpg|GPG_SIG_ASSET=demo.sig" "checksums-file|CHECKSUM_ASSET=SUMS"$'\n'"CHECKSUM_SIG_ASSET=SUMS.asc"; do
    reset_logs; agree "${x%%|*}" "${x#*|}"
    check "VERIFY=${x%%|*} with a signature check and no GPG_KEYRING: doctor says the recipe does not load (#252)" grep -q 'FAIL  recipe does not load: .*GPG_KEYRING' <<<"$out"
    check "  update refuses it as a recipe error (exit 2) and downloads nothing" bash -c "test '$urc' = 2 && grep -q 'level=err.*needs GPG_KEYRING' '$T/log/err' && ! grep -q 'demo-2.0.0.tar.gz' '$T/log/curl'"
done
reset_logs; agree "gpg" "GPG_KEYRING=ring.gpg"
check "a relative GPG_KEYRING is a recipe error too (exit 2)" test "$urc" = 2
for v in " " "gpg bogus"; do
    reset_logs; agree "$v"
    check "VERIFY='$v': update exits 2 and downloads nothing" bash -c "test '$urc' = 2 && ! grep -q 'demo-2.0.0.tar.gz' '$T/log/curl'"
done
web_install_old; web_recipe minor sha256-sidecar; cp "$T/etc/apps.d/web.conf" "$T/etc3/apps.d/web.conf"
reset_logs; RELROTATE_CONF_DIR="$T/etc3" "$RR" doctor web >/dev/null 2>&1 || true
check "doctor fetches the release list once" test "$(grep -c 'api.github.com' "$T/log/curl")" = 1
reset_logs; STUB_RELEASES="$T/empty.json" RELROTATE_CONF_DIR="$T/etc3" "$RR" doctor web >/dev/null 2>&1 || true
check "  and once when the fetch fails" test "$(grep -c 'api.github.com' "$T/log/curl")" = 1
rm -rf "$T/etc3" "$T/state/renamed" "$T/state/broken"

harness_report
