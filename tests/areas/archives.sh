#!/usr/bin/env bash
# Unsafe, hostile and special archives and asset names.
# Run alone: bash tests/areas/NAME.sh; all areas: tests/run.sh [AREA...]
# shellcheck source=tests/harness.sh
. "$(dirname "$0")/../harness.sh"

section "unsafe archive"
reset_logs; web_install_old; web_recipe minor none
mkdir -p "$T/evil"; echo x > "$T/evil/x"
tar -czf "$T/assets/demo-1.3.0.tar.gz" -C "$T/evil" --transform 's|^|../../|' x 2>/dev/null
check "update refuses ../ paths" bash -c "! '$RR' update web 2>/dev/null"
check "nothing written outside" test ! -e "$T/www/x"
# serve $T/assets/demo-1.3.0.$1 as the 1.3.0 asset; recipe gets EXTRACT=$2 ("" = auto)
unsafe_asset() {
    web_recipe minor none
    printf "ASSET='demo-\${VERSION}.%s'\n" "$1" >> "$T/etc/apps.d/web.conf"
    [[ -z "$2" ]] || echo "EXTRACT=$2" >> "$T/etc/apps.d/web.conf"
    releases_json | jq --arg a "demo-1.3.0.$1" --arg u "file://$T/assets/demo-1.3.0.$1" \
        'map(.assets |= map(if .name == "demo-1.3.0.tar.gz" then .name = $a | .browser_download_url = $u else . end))' \
        > "$T/releases.json"
}
unsafe_untouched() { test "$(readlink "$T/www/demo")" = "$T/www/demo-releases/1.2.3" && test ! -e "$T/www/x"; }
tar -czf "$T/assets/demo-1.3.0.bin" -C "$T/evil" --transform 's|^|../../|' x 2>/dev/null
web_install_old; unsafe_asset bin tgz
# GNU tar and unzip already skip ../ members; the log line proves our check refused it first
check "extensionless asset with EXTRACT=tgz refuses ../" bash -c "! '$RR' update web 2>'$T/log/err' && grep -q 'unsafe path' '$T/log/err'"
check "  nothing changed" unsafe_untouched
printf 'not a tarball' > "$T/assets/demo-1.3.0.tar.gz"
web_install_old; unsafe_asset tar.gz ""
check "corrupt .tar.gz is refused" bash -c "! '$RR' update web 2>'$T/log/err' && grep -q 'cannot list archive' '$T/log/err'"
check "  nothing changed" unsafe_untouched
mkdir -p "$T/evil2"; ln -s /etc "$T/evil2/link"; echo y > "$T/evil2/ok"
tar -czf "$T/assets/demo-1.3.0.tar.gz" -C "$T" evil2
web_install_old; unsafe_asset tar.gz ""
check "symlink member to absolute target is refused" bash -c "! '$RR' update web 2>'$T/log/err' && grep -q 'unsafe symlink' '$T/log/err'"
check "  nothing changed" unsafe_untouched
check "  refused tree removed" test ! -e "$T/www/demo-releases/1.3.0.relrotate-new"
mkdir -p "$T/evil3/sub"; ln -s ../../../outside "$T/evil3/sub/up"; echo y > "$T/evil3/ok"
tar -czf "$T/assets/demo-1.3.0.tar.gz" -C "$T" evil3
web_install_old; unsafe_asset tar.gz ""
check "symlink member escaping with .. is refused" bash -c "! '$RR' update web 2>'$T/log/err' && grep -q 'unsafe symlink' '$T/log/err'"
check "  nothing changed" unsafe_untouched
mkdir -p "$T/good/demo/a" "$T/good/demo/c"; echo c > "$T/good/demo/c/f"; ln -s ../c "$T/good/demo/a/b"
printf 'odd\n' > "$T/good/demo/x -> ..y"
tar -czf "$T/assets/demo-1.3.0.tar.gz" -C "$T/good" demo
web_install_old; unsafe_asset tar.gz ""
check "internal relative symlink and a ' -> ' file name are accepted" bash -c "'$RR' update web >/dev/null 2>&1 && test \"\$(cat '$T/www/demo/a/b/f')\" = c"
# A directory name ending in a newline must not hide an escaping link.
nl=$'\n'; rm -rf "$T/evil5"; mkdir -p "$T/evil5/top/a/b/c/e" "$T/evil5/top/d$nl"
ln -s a/b/c/e "$T/evil5/top/d"; ln -s ../../.. "$T/evil5/top/d$nl/ln"; echo y > "$T/evil5/top/ok"
tar -czf "$T/assets/demo-1.3.0.tar.gz" -C "$T/evil5" top
web_install_old; unsafe_asset tar.gz ""
check "escaping link under a newline-ended dir name is refused" bash -c "! '$RR' update web 2>'$T/log/err' && grep -q 'unsafe symlink' '$T/log/err'"
check "  nothing changed" unsafe_untouched
# A member written through a symlink extracted just before it must not land outside.
rm -rf "$T/evil6" "$T/outside-dir"; mkdir -p "$T/evil6/s1/top" "$T/evil6/s2/top/link" "$T/outside-dir"
ln -s "$T/outside-dir" "$T/evil6/s1/top/link"; echo pwn > "$T/evil6/s2/top/link/pwn"
tar -cf "$T/evil6/a.tar" -C "$T/evil6/s1" top && tar -rf "$T/evil6/a.tar" -C "$T/evil6/s2" top/link/pwn
gzip -c "$T/evil6/a.tar" > "$T/assets/demo-1.3.0.tar.gz"
web_install_old; unsafe_asset tar.gz ""
check "member written through an earlier symlink is refused" bash -c "! '$RR' update web 2>/dev/null"
check "  nothing landed outside" test ! -e "$T/outside-dir/pwn"
check "  nothing changed" unsafe_untouched
# Hardlink members whose stored target is absolute or ../: GNU tar strips
# both on extraction, so the link cannot reach a file outside the release.
echo secret > "$T/outside"; mkdir -p "$T/evil4"; rm -f "$T/evil4/h"; ln "$T/outside" "$T/evil4/h"
tar -czPf "$T/assets/demo-1.3.0.tar.gz" --transform "s|^$T/outside\$|top/zz|rSH;s|^$T/evil4/h\$|top/h|rSH" "$T/outside" "$T/evil4/h" 2>/dev/null
web_install_old; unsafe_asset tar.gz ""
"$RR" update web >/dev/null 2>&1 || true
check "hardlink member to an absolute target stays inside" test "$(find "$T/www" -samefile "$T/outside" | wc -l)" = 0
( cd "$T/evil4" && tar -czPf "$T/assets/demo-1.3.0.tar.gz" --transform 's|^\.\./outside$|top/zz|rSH;s|^h$|top/h|rSH' ../outside h 2>/dev/null )
web_install_old; unsafe_asset tar.gz ""
"$RR" update web >/dev/null 2>&1 || true
check "hardlink member to a ../ target stays inside" test "$(find "$T/www" -samefile "$T/outside" | wc -l)" = 0
if command -v zip >/dev/null 2>&1 && command -v unzip >/dev/null 2>&1; then
    mkdir -p "$T/zips"; ln -s /etc "$T/zips/link"; echo z > "$T/zips/ok"
    rm -f "$T/assets/demo-1.3.0.zip"; ( cd "$T/zips" && zip -qy "$T/assets/demo-1.3.0.zip" link ok )
    web_install_old; unsafe_asset zip ""; echo STRIP_COMPONENTS=0 >> "$T/etc/apps.d/web.conf"
    check "zip symlink to an absolute target is refused" bash -c "! '$RR' update web 2>'$T/log/err' && grep -q 'unsafe symlink' '$T/log/err'"
    check "  nothing changed" unsafe_untouched
    rm -rf "$T/zipw" "$T/outside-dir"; mkdir -p "$T/zipw/s1" "$T/zipw/s2/link" "$T/outside-dir"
    ln -s "$T/outside-dir" "$T/zipw/s1/link"; echo pwn > "$T/zipw/s2/link/pwn"
    rm -f "$T/assets/demo-1.3.0.zip"
    ( cd "$T/zipw/s1" && zip -qy "$T/assets/demo-1.3.0.zip" link ) && ( cd "$T/zipw/s2" && zip -q "$T/assets/demo-1.3.0.zip" link/pwn )
    web_install_old; unsafe_asset zip ""; echo STRIP_COMPONENTS=0 >> "$T/etc/apps.d/web.conf"
    check "zip member written through an earlier symlink is refused" bash -c "! '$RR' update web 2>/dev/null"
    check "  nothing landed outside" test ! -e "$T/outside-dir/pwn"
    rm -f "$T/assets/demo-1.3.0.zip"
fi
if command -v zip >/dev/null 2>&1 && command -v unzip >/dev/null 2>&1; then
    mkdir -p "$T/zipb/a/b"; echo z > "$T/zipb/a/x"
    ( cd "$T/zipb/a/b" && zip -q "$T/assets/demo-1.3.0.zip" ../x )
    web_install_old; unsafe_asset zip ""
    check "zip with ../ is refused" bash -c "! '$RR' update web 2>'$T/log/err' && grep -q 'unsafe path' '$T/log/err'"
    check "  nothing changed" unsafe_untouched
else echo "  (skipping zip test: zip/unzip missing)"; fi
rm -f "$T"/assets/demo-1.3.0.{bin,zip}
make_tarball 1.3.0; releases_json > "$T/releases.json"

section "hostile asset and tag names stay in the work dir"
evil_recipe() {   # extra recipe lines
    web_install_old; web_recipe major "${EVIL_VERIFY:-none}"
    printf '%s\n' "VERSION_REGEX='(?<v>[0-9]+\\.[0-9]+\\.[0-9]+)'" "ASSET='\${TAG}.tar.gz'" "$@" >> "$T/etc/apps.d/web.conf"
}
evil_release() {   # tag asset-name...: every asset points at a real tarball
    local u="file://$T/assets/demo-1.2.4.tar.gz" a
    local -a as=()
    for a in "${@:2}"; do as+=("$(jq -n --arg n "$a" --arg u "$u" '{name:$n,browser_download_url:$u}')"); done
    jq -n --arg t "$1" --argjson a "[$(IFS=,; echo "${as[*]}")]" '[{tag_name:$t,prerelease:false,draft:false,assets:$a}]' > "$T/rel-evil.json"
}
rm -f "$T/state/escape-1.9.0.tar.gz" "$T/state/web/escape-1.9.0.tar.gz"
reset_logs; evil_recipe; evil_release "../../escape-1.9.0" "../../escape-1.9.0.tar.gz"
rc=0; STUB_RELEASES="$T/rel-evil.json" "$RR" update web >/dev/null 2>"$T/log/err" || rc=$?
check "tag and asset name with ../..: update exits 1 and logs it" bash -c "test '$rc' = 1 && grep -q 'level=err.*unsafe' '$T/log/err'"
check "  nothing was written outside the work dir" test -z "$(find "$T/state" -name 'escape-*' -type f)"
reset_logs; EVIL_VERIFY=sha256-sidecar evil_recipe "CHECKSUM_ASSET='../side.sha256'"
evil_release "v1.9.0" "v1.9.0.tar.gz" "../side.sha256"
rc=0; STUB_RELEASES="$T/rel-evil.json" "$RR" update web >/dev/null 2>"$T/log/err" || rc=$?
check "checksum asset name with a slash: update exits 1 and logs it" bash -c "test '$rc' = 1 && grep -q 'level=err.*unsafe' '$T/log/err'"
check "  nothing was written outside the work dir" test ! -e "$T/state/web/side.sha256"
reset_logs; web_install_old; web_recipe major none; echo "TAG_PREFIX='app/v'" >> "$T/etc/apps.d/web.conf"
evil_release "app/v1.9.0" "demo-1.9.0.tar.gz"
rc=0; STUB_RELEASES="$T/rel-evil.json" "$RR" update web >/dev/null 2>&1 || rc=$?
check "a monorepo tag app/v1.9.0 (TAG_PREFIX='app/v') still updates (exit $rc)" test "$rc" = 0 -a "$(cat "$T/state/web/installed")" = 1.9.0
reset_logs; web_install_old; web_recipe major none
STUB_RELEASES="$T/releases.json" "$RR" update web >/dev/null 2>&1 || true
check "downloads switch curl URL globbing off" grep -q -- '--globoff.* -o .*demo-2.0.0.tar.gz' "$T/log/curl"
web_recipe minor api-digest

section "special archive members and modes"
rm -rf "$T/build/sp" "$T/build/ok"; mkdir -p "$T/build/sp/demo" "$T/build/ok/demo"
echo hi > "$T/build/sp/demo/VERSION"; mkfifo "$T/build/sp/demo/pipe"
tar -czf "$T/assets/fifo.tar.gz" -C "$T/build/sp" demo
echo hi > "$T/build/ok/demo/VERSION"; printf '#!/bin/sh\n' > "$T/build/ok/demo/run"; chmod 4755 "$T/build/ok/demo/run"
mkdir "$T/build/ok/demo/shared"; chmod 0775 "$T/build/ok/demo/shared"; echo x > "$T/build/ok/demo/shared/f"; chmod 0664 "$T/build/ok/demo/shared/f"
tar -czf "$T/assets/modes.tar.gz" -C "$T/build/ok" demo
web_install_old; web_recipe major none; TAGS_URL="file://$T/assets/fifo.tar.gz" tags_release v1.9.0
rc=0; STUB_RELEASES="$T/rel-tags.json" "$RR" update web >/dev/null 2>"$T/log/err" || rc=$?
check "an archive with a FIFO is refused (exit 1, logged)" bash -c "test '$rc' = 1 && grep -q 'level=err.*unsafe archive member' '$T/log/err'"
check "  and no release dir was created" test -z "$(find "$T/www/demo-releases" -maxdepth 1 -name '1.9.0*')"
web_install_old; TAGS_URL="file://$T/assets/modes.tar.gz" tags_release v1.9.0
rc=0; ( umask 077; STUB_RELEASES="$T/rel-tags.json" "$RR" update web >/dev/null 2>&1 ) || rc=$?
check "archive modes survive a hardened umask: dir 0775, file 0664 (got $(stat -c %a "$T/www/demo-releases/1.9.0/shared" "$T/www/demo-releases/1.9.0/shared/f" 2>&1 | tr '\n' ' '))" \
    test "$(stat -c %a "$T/www/demo-releases/1.9.0/shared" "$T/www/demo-releases/1.9.0/shared/f" | tr '\n' ' ')" = "775 664 "
check "a normal archive still installs, executable (exit $rc)" test "$rc" = 0 -a -x "$T/www/demo-releases/1.9.0/run"
check "  and a setuid bit in the archive does not survive" test ! -u "$T/www/demo-releases/1.9.0/run"
web_recipe minor api-digest

harness_report
