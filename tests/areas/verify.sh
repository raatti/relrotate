#!/usr/bin/env bash
# Verification: checksums, signatures, and reading the installed version.
# Run alone: bash tests/areas/NAME.sh; all areas: tests/run.sh [AREA...]
# shellcheck source=tests/harness.sh
. "$(dirname "$0")/../harness.sh"

section "verification details"
# lib_unit SCRIPT: run SCRIPT with the libraries sourced and a one-release list.
lib_unit() {
    ( cd "$T" && bash -c "
        . '$here/../lib/common.sh'; . '$here/../lib/source.sh'; . '$here/../lib/verify.sh'
        SOURCE=github:a/b ARCH=amd64 VERSION=1.0.0 TAG=v1.0.0 APP=u ASSET=a.tgz
        WORK=\$(mktemp -d '$T/u.XXXXXX'); DOWNLOAD=\$WORK/a.tgz; GPG_KEYRING=''
        RELEASES=\$(jq -nc --arg u 'file://$T/assets/demo-1.2.3.tar.gz' \
            '[{tag:\"v1.0.0\",version:\"1.0.0\",assets:[{name:\"a.tgz\",url:\$u},{name:\"a.tgz.asc\",url:\$u}]}]')
        $1" ) >/dev/null 2>&1
}
lib_unit_fails() { ! lib_unit "$@"; }
check "empty VERIFY fails closed" lib_unit_fails 'VERIFY=""; download_and_verify'
check "VERIFY=none still passes (control)" lib_unit 'VERIFY=none; download_and_verify'
rel="$T/keyring-rel.gpg"; : > "$rel"
gpg_stub='gpgv() { return 0; }; VERIFY=gpg;'
check "GPG_KEYRING: an absolute path is accepted (control)" lib_unit "$gpg_stub GPG_KEYRING=$rel; download_and_verify"
check "GPG_KEYRING: a bare name is refused" lib_unit_fails "$gpg_stub touch kr.gpg; GPG_KEYRING=kr.gpg; download_and_verify"
reset_logs; web_install_old; web_recipe minor sha256-sidecar
sc="$T/assets/demo-1.3.0.tar.gz.sha256"; cp "$sc" "$sc.orig"
printf '%s\r\n' "$(cat "$sc.orig")" > "$sc"
check "sidecar with CRLF line ends verifies" "$RR" update web
mv "$sc.orig" "$sc"
reset_logs; web_install_old; web_recipe minor checksums-file; echo "CHECKSUM_ASSET=checksums.txt" >> "$T/etc/apps.d/web.conf"
cp "$T/assets/checksums.txt" "$T/assets/checksums.orig"
printf '%s  ./demo-1.3.0.tar.gz\r\n' "$(sha "$T/assets/demo-1.3.0.tar.gz")" > "$T/assets/checksums.txt"
check "checksums file with CRLF and a ./name entry verifies" "$RR" update web
mv "$T/assets/checksums.orig" "$T/assets/checksums.txt"

section "signed checksum file"
printf '%s  a.tgz\n' "$(sha "$T/assets/demo-1.2.3.tar.gz")" > "$T/assets/SUMS"
echo sig > "$T/assets/SUMS.asc"; : > "$T/kr.gpg"
cat > "$T/sums-unit.sh" <<EOF
. '$here/../lib/common.sh'; . '$here/../lib/source.sh'; . '$here/../lib/verify.sh'
SOURCE=github:a/b ARCH=amd64 VERSION=1.0.0 TAG=v1.0.0 APP=u ASSET=a.tgz VERIFY=checksums-file CHECKSUM_ASSET=SUMS
CHECKSUM_SIG_ASSET="\${SIG-SUMS.asc}" GPG_KEYRING="\${KR-$T/kr.gpg}"
WORK=\$(mktemp -d '$T/u.XXXXXX'); DOWNLOAD=\$WORK/a.tgz
RELEASES=\$(jq -nc --arg d 'file://$T/assets' '[{tag:"v1.0.0",version:"1.0.0",assets:[{name:"a.tgz",url:"\(\$d)/demo-1.2.3.tar.gz"},{name:"SUMS",url:"\(\$d)/SUMS"},{name:"SUMS.asc",url:"\(\$d)/SUMS.asc"}]}]')
gpgv() { echo "gpgv \$*" >> '$T/log/gpgv'; [[ ! -e '$T/gpg-bad' ]]; }
download_and_verify
EOF
sums() { ( cd "$T" && env "$@" bash "$T/sums-unit.sh" ) >/dev/null 2>&1; }
reset_logs
check "a signed checksum file verifies" sums
check "  gpgv checked SUMS against SUMS.asc with the keyring" grep -qE "^gpgv --keyring $T/kr.gpg [^ ]+/SUMS.asc [^ ]+/SUMS$" "$T/log/gpgv"
touch "$T/gpg-bad"
check "a bad signature on the checksum file fails" bash -c "$(declare -f sums); T='$T'; ! sums"
rm -f "$T/gpg-bad"
check "a missing signature asset fails" bash -c "$(declare -f sums); T='$T'; ! sums SIG=SUMS.sig"
check "a relative keyring fails" bash -c "$(declare -f sums); T='$T'; ! sums KR=kr.gpg"
reset_logs
check "without CHECKSUM_SIG_ASSET no signature is checked (control)" bash -c "$(declare -f sums); T='$T'; sums SIG= && test ! -e '$T/log/gpgv'"

section "current_version fails (broken binary)"
web_on_new; echo 'current_version() { /nonexistent/app --version; }' >> "$T/etc/apps.d/web.conf"
rc=0; "$RR" update web >/dev/null 2>"$T/log/err" || rc=$?
check "update exits 1 and names current_version in the log" bash -c "test '$rc' = 1 && grep -q 'level=err.*current_version' '$T/log/err'"
rc=0; "$RR" check web >/dev/null 2>"$T/log/err" || rc=$?
check "check exits 1 and names current_version in the log" bash -c "test '$rc' = 1 && grep -q 'level=err.*current_version' '$T/log/err'"
out="$("$RR" doctor web 2>&1)" || true
check "doctor prints a FAIL line for it" grep -q 'FAIL  .*current_version' <<<"$out"
check "  and carries on with the release check" grep -q 'ok    release check' <<<"$out"
web_on_new; echo 'current_version() { false; }' >> "$T/etc/apps.d/web.conf"
rc=0; "$RR" rollback web >/dev/null 2>&1 || rc=$?
check "rollback works from the recorded state: exit 0, symlink on 1.2.3" bash -c "test '$rc' = 0 && test \"\$(readlink '$T/www/demo')\" = '$T/www/demo-releases/1.2.3'"
check "  and records installed=1.2.3 previous=1.3.0" bash -c "[[ \$(cat '$T/state/web/installed') == 1.2.3 && \$(cat '$T/state/web/previous') == 1.3.0 ]]"
web_on_new; rm -f "$T/state/web/installed"; echo 'current_version() { false; }' >> "$T/etc/apps.d/web.conf"
rc=0; "$RR" rollback web >/dev/null 2>&1 || rc=$?
check "no current version at all: rollback still switches to previous, exit 0" bash -c "test '$rc' = 0 && test \"\$(readlink '$T/www/demo')\" = '$T/www/demo-releases/1.2.3'"
check "  and no state file is empty or a lone newline" test -z "$(find "$T/state/web" -maxdepth 1 -type f ! -name lock -exec grep -L '[^[:space:]]' {} +)"
web_recipe minor api-digest

section "the installed version must be a version"
web_on_new
echo 'current_version() { echo "v1.2.3"; }' >> "$T/etc/apps.d/web.conf"
check "current_version printing v1.2.3 reads as 1.2.3" bash -c "'$RR' check web 2>/dev/null | grep -qE '^installed +1\.2\.3\$'"
web_on_new; printf '1.2.3 \r\n' > "$T/state/web/installed"
check "installed file with a trailing space and CR reads as 1.2.3" bash -c "'$RR' check web 2>/dev/null | grep -qE '^installed +1\.2\.3\$'"
web_on_new; echo 'current_version() { echo "app 1.0.0"; }' >> "$T/etc/apps.d/web.conf"
check "current_version printing 'app 1.0.0': check exits 2" test "$(rc_of "$RR" check web)" = 2
check "  update exits 2 and installs nothing" bash -c "'$RR' update web 2>'$T/log/err'; test \$? = 2 && grep -q 'not a version' '$T/log/err' && ! grep -q demo-.*tar.gz '$T/log/curl'"
check "  doctor says so" bash -c "'$RR' doctor web 2>&1 | grep -q 'FAIL  .*not a version'"
check "  rollback still works from the recorded state" bash -c "'$RR' rollback web >/dev/null 2>&1 && test \"\$(cat '$T/state/web/installed')\" = 1.2.3"
web_on_new; echo "1.3.0 x" > "$T/state/web/installed"
check "a hand-edited installed file that is not a version: update exits 2" test "$(rc_of "$RR" update web)" = 2
web_on_new
check "adopt v1.4.0 stores 1.4.0" bash -c "'$RR' adopt web v1.4.0 >/dev/null && test \"\$(cat '$T/state/web/installed')\" = 1.4.0"
check "adopt ' 1.5.0 ' stores 1.5.0" bash -c "'$RR' adopt web ' 1.5.0 ' >/dev/null && test \"\$(cat '$T/state/web/installed')\" = 1.5.0"
for v in 2024.8.1 1.9 1.3.0-rc1; do
    check "adopt accepts $v, as the release parser does" bash -c "'$RR' adopt web $v >/dev/null && test \"\$(cat '$T/state/web/installed')\" = $v"
done
for v in 1.2.3.4 1.2.3+b1 2026.11.0b6 1.2.3-rc_1 2; do
    check "adopt accepts $v, and check then runs without error" bash -c "'$RR' adopt web $v >/dev/null && test \"\$(cat '$T/state/web/installed')\" = $v && '$RR' check web >/dev/null 2>&1"
done
for v in latest "1.2.3 beta" "1..2" "-1.2.3" "1.2.3-"; do
    check "adopt '$v' exits 2 and keeps the state" bash -c "'$RR' adopt web '$v' >/dev/null 2>&1; test \$? = 2 && test \"\$(cat '$T/state/web/installed')\" = 2"
done
web_recipe minor api-digest

harness_report
