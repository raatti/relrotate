#!/usr/bin/env bash
# relrotate updating itself from its own release.
# Run alone: bash tests/areas/NAME.sh; all areas: tests/run.sh [AREA...]
# shellcheck source=tests/harness.sh
. "$(dirname "$0")/../harness.sh"

section "relrotate updates itself"
# install.sh runs for real into scratch directories, and the installed copy
# then updates itself from fake releases. gpgv is a stub here; the signature
# check itself is covered by "signed checksum file" above and, with the real
# key, by .github/release-rpm.sh at release time.
P="$T/self"; mkdir -p "$P/units" "$P/assets"
self_env=(PREFIX="$P/pfx" ETC="$P/etc" UNITDIR="$P/units" STATEDIR="$P/state" ALLOW_NONROOT=yes
          RELROTATE_CONF_DIR="$P/etc" RELROTATE_STATE_DIR="$P/state")
selfinst() { env "${self_env[@]}" "$1/install.sh" </dev/null >/dev/null 2>&1; }
selfrr() { env -u RELROTATE_LIB_DIR -u RELROTATE_EXAMPLES_DIR "${self_env[@]}" "$P/pfx/sbin/relrotate" "$@"; }
selfver() { selfrr --version | awk '{print $2}'; }
cur="$("$RR" --version | awk '{print $2}')"; new="${cur%.*}.99"; broken="${cur%.*}.100"
printf '#!/usr/bin/env bash\necho "gpgv $*" >> "%s/log/gpgv"\n[[ ! -e "%s/gpg-bad" ]]\n' "$T" "$T" > "$T/bin/gpgv"; chmod +x "$T/bin/gpgv"
# mkrel VERSION [broken]: a release of this tree under another version number;
# broken: its install.sh stops after it has replaced the relrotate script.
mkrel() {
    local v="$1" d="$P/build/relrotate-$1"
    mkdir -p "$d"
    cp -r "$here/../relrotate" "$here/../install.sh" "$here/../lib" "$here/../etc" "$here/../systemd" \
        "$here/../examples" "$here/../relrotate-keyring.gpg" "$d/"
    sed -i "s/^RELROTATE_VERSION=.*/RELROTATE_VERSION=\"$v\"/" "$d/relrotate"
    # shellcheck disable=SC2016  # a literal $src in the sed pattern
    [[ -z "${2:-}" ]] || sed -i '/^install -m 0755 "\$src\/relrotate"/a exit 1' "$d/install.sh"
    tar -czf "$P/assets/relrotate-$v.tar.gz" -C "$P/build" "relrotate-$v"
    ( cd "$P/assets" && sha256sum "relrotate-$v.tar.gz" > "SHA256SUMS-$v" )
    echo sig > "$P/assets/SHA256SUMS.asc"
    jq -n --arg d "file://$P/assets" --arg v "$v" '[{tag_name: ("v" + $v), draft: false, prerelease: false,
        published_at: "2020-01-01T00:00:00Z", assets: [
          {name: ("relrotate-" + $v + ".tar.gz"), browser_download_url: ($d + "/relrotate-" + $v + ".tar.gz")},
          {name: "SHA256SUMS", browser_download_url: ($d + "/SHA256SUMS-" + $v)},
          {name: "SHA256SUMS.asc", browser_download_url: ($d + "/SHA256SUMS.asc")}]}]' > "$P/rel-$v.json"
}
mkrel "$new"; mkrel "$broken" broken
check "the broken test release really has a failing install.sh" grep -qx 'exit 1' "$P/build/relrotate-$broken/install.sh"

check "install.sh installs into a PREFIX" selfinst "$here/.."
check "  the installed copy runs" test "$(selfver)" = "$cur"
check "  the installed tree is kept as a release, the symlink points at it" \
    test "$(readlink "$P/pfx/lib/relrotate-current")" = "$P/pfx/lib/relrotate-releases/$cur" -a -x "$P/pfx/lib/relrotate-current/install.sh"
check "  the signing keyring is installed" cmp -s "$here/../relrotate-keyring.gpg" "$P/pfx/share/relrotate/relrotate-keyring.gpg"
touch "$P/pfx/lib/relrotate-releases/$cur/marker"   # a re-copy of the tree would lose it
check "install.sh run again from that release directory leaves it in place" \
    bash -c "$(declare -f selfinst); $(declare -p self_env); selfinst '$P/pfx/lib/relrotate-current' && test -e '$P/pfx/lib/relrotate-releases/$cur/marker'"

reset_logs
check "setup from a checkout does not offer self-update" bash -c "'$RR' setup </dev/null | grep 'self-update is not offered' >/dev/null"
check "setup answered no writes no recipe" bash -c "$(declare -f selfrr); $(declare -p self_env); P='$P'; printf 'n\nn\nn\n' | selfrr setup >/dev/null && test ! -e '$P/etc/apps.d/relrotate.conf'"
check "setup answered yes writes the recipe" bash -c "$(declare -f selfrr); $(declare -p self_env); P='$P'; printf 'n\nn\ny\n' | selfrr setup >/dev/null 2>&1"
check "  with this PREFIX in place of /usr/local" bash -c "grep -qx 'TARGET=$P/pfx/lib/relrotate-current' '$P/etc/apps.d/relrotate.conf' && ! grep -q /usr/local '$P/etc/apps.d/relrotate.conf'"
check "  not readable by others" test "$(stat -c %a "$P/etc/apps.d/relrotate.conf")" = 640
check "  and enables the timer" grep -q 'enable --now relrotate@relrotate.timer' "$T/log/systemctl"
check "setup again says self-update is on and asks nothing" bash -c "$(declare -f selfrr); $(declare -p self_env); P='$P'; selfrr setup </dev/null | grep 'relrotate updates itself' >/dev/null"
check "check reads the installed version from the symlink" bash -c "$(declare -f selfrr); $(declare -p self_env); P='$P'; STUB_RELEASES='$P/rel-$new.json' selfrr check relrotate 2>/dev/null | grep -q '^installed *$cur\$'"

touch "$T/gpg-bad"
check "a release with a bad signature is not installed" bash -c "$(declare -f selfrr selfver); $(declare -p self_env); P='$P'; ! STUB_RELEASES='$P/rel-$new.json' selfrr update relrotate 2>'$P/bad.err' && test \"\$(selfver)\" = '$cur'"
check "  and the reason is the signature" grep -q 'gpg signature check failed' "$P/bad.err"
rm -f "$T/gpg-bad"; reset_logs
check "relrotate updates itself (exit 0)" bash -c "$(declare -f selfrr); $(declare -p self_env); P='$P'; STUB_RELEASES='$P/rel-$new.json' selfrr update relrotate 2>/dev/null"
check "  SHA256SUMS was checked against the shipped keyring" grep -qE "^gpgv --keyring $P/pfx/share/relrotate/relrotate-keyring.gpg [^ ]+/SHA256SUMS.asc [^ ]+/SHA256SUMS$" "$T/log/gpgv"
check "  the installed copy is the new version" test "$(selfver)" = "$new"
check "  symlink and state say so" test "$(readlink "$P/pfx/lib/relrotate-current")" = "$P/pfx/lib/relrotate-releases/$new" -a "$(cat "$P/state/relrotate/installed")" = "$new"
check "  the old release is kept for a rollback" test -x "$P/pfx/lib/relrotate-releases/$cur/install.sh"
check "rollback reinstalls the old version" bash -c "$(declare -f selfrr selfver); $(declare -p self_env); P='$P'; selfrr rollback relrotate 2>/dev/null && test \"\$(selfver)\" = '$cur'"
check "  symlink is back" test "$(readlink "$P/pfx/lib/relrotate-current")" = "$P/pfx/lib/relrotate-releases/$cur"
check "a release whose install.sh fails half-way fails the update" bash -c "$(declare -f selfrr); $(declare -p self_env); P='$P'; ! STUB_RELEASES='$P/rel-$broken.json' selfrr update relrotate 2>/dev/null"
check "  and the old version is installed again" test "$(selfver)" = "$cur" -a "$(cat "$P/state/relrotate/installed")" = "$cur"
# Old releases, as hand runs of install.sh leave them: the next update prunes
# them down to KEEP (3), never the live or previous one.
newer="${cur%.*}.101"; mkrel "$newer"
mkdir -p "$P/pfx/lib/relrotate-releases/"{0.0.1,0.0.2,0.0.3}
check "an update prunes old releases" bash -c "$(declare -f selfrr); $(declare -p self_env); P='$P'; STUB_RELEASES='$P/rel-$newer.json' selfrr update relrotate 2>/dev/null"
check "  the three oldest are gone" bash -c "! ls -d '$P/pfx/lib/relrotate-releases/'0.0.[123] 2>/dev/null"
check "  the live and the previous one stay" test -x "$P/pfx/lib/relrotate-releases/$newer/install.sh" -a -x "$P/pfx/lib/relrotate-releases/$cur/install.sh"

rm "$P/etc/apps.d/relrotate.conf"
check "adopt relrotate on an install.sh install writes that recipe, with its PREFIX" \
    bash -c "$(declare -f selfrr); $(declare -p self_env); P='$P'; selfrr adopt relrotate >/dev/null 2>&1; grep -qx 'TARGET=$P/pfx/lib/relrotate-current' '$P/etc/apps.d/relrotate.conf'"

check "adopt relrotate from a checkout writes no recipe (exit 2)" \
    bash -c "test \"\$(env -u RELROTATE_EXAMPLES_DIR '$RR' adopt relrotate >/dev/null 2>&1; echo \$?)\" = 2 && test ! -e '$T/etc/apps.d/relrotate.conf'"
# An RPM install: rpm says it owns the script, so setup and adopt take the
# RPM recipe; rpm -q --qf answers 4.5.6.
printf '#!/bin/sh\ncase "$*" in *--qf*) printf 4.5.6 ;; esac\nexit 0\n' > "$T/bin/rpm"; chmod +x "$T/bin/rpm"
check "setup on an RPM install writes the RPM recipe" bash -c "printf 'y\n' | env -u RELROTATE_EXAMPLES_DIR '$RR' setup >/dev/null 2>&1 && cmp -s '$here/../examples/apps.d/relrotate-rpm.conf' '$T/etc/apps.d/relrotate.conf'"
rm -f "$T/etc/apps.d/relrotate.conf"; rm -rf "$T/state/relrotate"
check "adopt relrotate on an RPM install writes the RPM recipe" \
    bash -c "env -u RELROTATE_EXAMPLES_DIR '$RR' adopt relrotate >/dev/null 2>&1; cmp -s '$here/../examples/apps.d/relrotate-rpm.conf' '$T/etc/apps.d/relrotate.conf'"
check "  and records the version rpm reports" test "$(cat "$T/state/relrotate/installed" 2>/dev/null)" = 4.5.6
rm -f "$T/bin/rpm" "$T/bin/gpgv" "$T/etc/apps.d/relrotate.conf"; rm -rf "$P" "$T/state/relrotate"

harness_report
