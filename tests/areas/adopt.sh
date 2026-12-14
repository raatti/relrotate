#!/usr/bin/env bash
# relrotate adopt: taking over an existing install.
# Run alone: bash tests/areas/NAME.sh; all areas: tests/run.sh [AREA...]
# shellcheck source=tests/harness.sh
. "$(dirname "$0")/../harness.sh"

section "adopt takes the lock"
web_install_old; web_recipe minor api-digest; mkdir -p "$T/state/web"
# The test shell holds the lock, as a running update would: relrotate opens
# its own descriptor on the file, so its flock -n is refused.
exec 8>"$T/state/web/lock"; flock 8
check "adopt refused while update holds the lock" test "$(rc_of "$RR" adopt web 1.2.3)" = 1
exec 8>&-
check "adopt works when the lock is free" test "$(rc_of "$RR" adopt web 1.2.3)" = 0

section "adopt <app>: take over an existing install"
reset_logs
rm -rf "$T/ex" "$T/qd" "$T/upd" "$T/units" "$T/opt"
mkdir -p "$T/ex" "$T/qd" "$T/upd/systemd" "$T/upd/cron.d" "$T/units" "$T/opt/sapp/releases/1.0.0/bin"
export RELROTATE_EXAMPLES_DIR="$T/ex" RELROTATE_QUADLET_DIRS="$T/qd $T/nowhere/*" \
       RELROTATE_UPDATER_DIRS="$T/upd/systemd $T/upd/cron.d"
adopt_out() { "$RR" adopt "$@" 2>&1 || true; }
has() { grep -q -- "$1" <<<"$out"; }
not_has() { ! grep -q -- "$1" <<<"$out"; }
# a recipe exists: the version is read and recorded
web_install_old; web_recipe minor api-digest
check "with a recipe: the installed version is read and recorded" \
    bash -c "'$RR' adopt web 2>&1 | grep -q 'web: recorded installed version 1.2.3' && test \"\$(cat '$T/state/web/installed')\" = 1.2.3"
cp "$T/etc/apps.d/web.conf" "$T/web.conf.before"
check "  the recipe is not touched" bash -c "'$RR' adopt web >/dev/null 2>&1; cmp -s '$T/etc/apps.d/web.conf' '$T/web.conf.before'"
check "  --source with an existing recipe is refused (exit 2)" test "$(rc_of "$RR" adopt --source github:example/demo web)" = 2
check "--source with another command is refused (exit 2)" test "$(rc_of "$RR" check --source github:example/demo web)" = 2
check "--source must look like a source (exit 2)" test "$(rc_of "$RR" adopt --source 'github:a/b;id' capp)" = 2
# nothing to go on
check "no recipe, no example, no --source: exit 2" test "$(rc_of "$RR" adopt capp)" = 2
check "  and no recipe is left" bash -c "! ls '$T/etc/apps.d' | grep -q '^capp'"
check "--source but nothing on the host: exit 2, no recipe" \
    bash -c "test \"\$('$RR' adopt --source github:example/demo capp >/dev/null 2>&1; echo \$?)\" = 2 && ! ls '$T/etc/apps.d' | grep -q '^capp'"
# a quadlet
printf '[Container]\nImage=ghcr.io/example/demo:v1.2.3\nAutoUpdate=registry\n' > "$T/qd/capp.container"
touch "$T/upd/systemd/capp-update.timer" "$T/upd/systemd/capp-update.service" "$T/upd/systemd/other.timer"
echo "15 4 * * * root /usr/local/sbin/update-capp" > "$T/upd/cron.d/nightly"
out="$(adopt_out --source github:example/demo capp)"
check "quadlet: recipe written" test -s "$T/etc/apps.d/capp.conf"
check "  no active POLICY line; the commented one points at relrotate.conf (#277)" bash -c "! grep -q '^POLICY' '$T/etc/apps.d/capp.conf' && grep -qx '#POLICY=\"minor\"   # default from relrotate.conf' '$T/etc/apps.d/capp.conf'"
check "  container layout, quadlet path, image template, service" bash -c "
    grep -qx 'LAYOUT=container' '$T/etc/apps.d/capp.conf' &&
    grep -qx \"QUADLET='$T/qd/capp.container'\" '$T/etc/apps.d/capp.conf' &&
    grep -qx \"IMAGE='ghcr.io/example/demo:\\\${TAG}'\" '$T/etc/apps.d/capp.conf' &&
    grep -qx \"SERVICE='capp.service'\" '$T/etc/apps.d/capp.conf' &&
    grep -qx 'SOURCE=github:example/demo' '$T/etc/apps.d/capp.conf'"
check "  installed version recorded from the image tag" test "$(cat "$T/state/capp/installed")" = 1.2.3
check "  the old timer is listed with how to turn it off" grep -q 'capp-update.timer   turn off: systemctl disable --now capp-update.timer' <<<"$out"
check "  the cron file that mentions the app is listed" grep -q "old updater? $T/upd/cron.d/nightly mentions capp" <<<"$out"
check "  AutoUpdate= in the quadlet is listed" grep -q 'sets AutoUpdate=' <<<"$out"
check "  an unrelated timer is not listed" not_has other.timer
check "  nothing was turned off or restarted" bash -c "! grep -Eq 'disable|restart|daemon-reload' '$T/log/systemctl' 2>/dev/null"
check "  the doctor checks ran" has 'ok    release check'
check "  the next steps are printed" has 'relrotate enable capp'
check "  the written recipe works: check finds the candidate" bash -c "'$RR' check capp 2>/dev/null | grep -q '^candidate *1.3.0'"
cp "$T/etc/apps.d/capp.conf" "$T/capp.conf.before"
check "adopt again: recipe unchanged, version already recorded" \
    bash -c "'$RR' adopt capp 2>&1 | grep -q 'already recorded' && cmp -s '$T/etc/apps.d/capp.conf' '$T/capp.conf.before'"
# An old failed result, host and state agreeing: adopt replaces it (#128).
S="$T/state/capp"; v="$(cat "$S/installed")"
printf 'failed %s (health check failed)\n' "$v" > "$S/last-result"
out="$(adopt_out capp)"
check "adopt again after an old failure: the failed result is replaced" grep -q "^adopted $v " "$S/last-result"
check "  adopt says so" has 'the earlier failed result is replaced'
printf 'failed %s (x)\n' "$v" > "$S/last-result"; echo "$v" > "$S/unhealthy"
out="$(adopt_out capp)"
check "  not while unhealthy is set: result and mark stay" bash -c "grep -q '^failed' '$S/last-result' && test -s '$S/unhealthy'"
check "    adopt names the way out" has "once it is fixed: relrotate adopt capp $v"
rm -f "$S/unhealthy"; echo "$v" > "$S/incomplete"
out="$(adopt_out capp)"
check "  not after an incomplete rollback: still blocked, result kept" bash -c "grep -q '^failed' '$S/last-result' && test -s '$S/incomplete'"
check "    adopt names both ways out" has "relrotate rollback capp, or once the files are checked: relrotate adopt capp $v"
rm -f "$S/incomplete"
# a quadlet on :latest
printf '[Container]\nImage=ghcr.io/example/demo:latest\n' > "$T/qd/lapp.container"
check "quadlet on :latest: recipe written, version unknown, exit 2" \
    bash -c "out=\$('$RR' adopt --source github:example/demo lapp 2>&1); test \$? = 2 && grep -q 'must carry a version tag' <<<\"\$out\" && test -s '$T/etc/apps.d/lapp.conf'"
# a hostile Image= value must not reach a file that root sources
# shellcheck disable=SC2016  # the $( ) must stay literal: it is the attack
printf '[Container]\nImage=ghcr.io/$(touch %s/pwned)/demo:v1.0.0\n' "$T" > "$T/qd/happ.container"
check "hostile Image= value: refused (exit 2), no recipe" \
    bash -c "'$RR' adopt --source github:example/demo happ >/dev/null 2>&1; test \$? = 2 && ! ls '$T/etc/apps.d' | grep -q '^happ'"
check "  and nothing was run" test ! -e "$T/pwned"
# a shipped example: its IMAGE and hooks stay, the host's quadlet path goes in
cat > "$T/ex/eapp.conf" <<'EOF'
SOURCE=github:example/demo
POLICY="patch"
LAYOUT=container
QUADLET=/etc/containers/systemd/eapp.container
IMAGE='ghcr.io/example/demo:${TAG}'
SERVICE=eapp.service
# BACKUP_DIR=/var/lib/eapp/backups
# pre_update() { backup_sqlite /var/lib/eapp/db.sqlite db; }
EOF
printf '[Container]\nImage=ghcr.io/example/demo:v1.2.3\n' > "$T/qd/eapp.container"
out="$(adopt_out eapp)"
check "shipped example: used without --source" grep -q 'recipe starts from the shipped example' <<<"$out"
check "  the example's policy is kept, the quadlet path is the host's" \
    bash -c "grep -qx 'POLICY=\"patch\"' '$T/etc/apps.d/eapp.conf' && grep -qx \"QUADLET='$T/qd/eapp.container'\" '$T/etc/apps.d/eapp.conf'"
check "  says that backups are off and the hook is commented out" grep -q 'no backup is taken before an update' <<<"$out"
# a unit whose program sits under a symlinked directory
ln -s "$T/opt/sapp/releases/1.0.0" "$T/opt/sapp/current"; touch "$T/opt/sapp/releases/1.0.0/bin/sapp"
printf '[Service]\nExecStart=-%s/opt/sapp/current/bin/sapp serve --port 1\n' "$T" > "$T/units/sapp.service"
jq -n '[{tag_name: "v1.3.0", draft: false, prerelease: false, assets: [
        {name: "sapp_1.3.0_linux_amd64.tar.gz", browser_download_url: "file:///x", digest: "sha256:00"},
        {name: "sapp_1.3.0_linux_arm64.tar.gz", browser_download_url: "file:///x", digest: "sha256:00"},
        {name: "sapp_1.3.0_darwin_amd64.tar.gz", browser_download_url: "file:///x", digest: "sha256:00"},
        {name: "sapp_1.3.0_darwin_arm64.tar.gz", browser_download_url: "file:///x", digest: "sha256:00"},
        {name: "checksums.txt", browser_download_url: "file:///x"}]}]' > "$T/releases-sapp.json"
out="$(STUB_RELEASES="$T/releases-sapp.json" adopt_out --source github:example/sapp sapp)"
check "unit under a symlinked dir: symlink layout with TARGET and RELEASES_DIR" bash -c "
    grep -qx 'LAYOUT=symlink' '$T/etc/apps.d/sapp.conf' &&
    grep -qx \"TARGET='$T/opt/sapp/current'\" '$T/etc/apps.d/sapp.conf' &&
    grep -qx \"RELEASES_DIR='$T/opt/sapp/releases'\" '$T/etc/apps.d/sapp.conf'"
case "$(uname -m)" in x86_64|amd64|aarch64|arm64)
check "  the one release file for this host becomes ASSET; VERIFY from the API digest" bash -c "
    grep -qx \"ASSET='sapp_\\\${VERSION}_linux_\\\${ARCH}.tar.gz'\" '$T/etc/apps.d/sapp.conf' &&
    grep -qx 'VERIFY=\"api-digest\"' '$T/etc/apps.d/sapp.conf'"
check "  version read from the link" test "$(cat "$T/state/sapp/installed" 2>/dev/null)" = 1.0.0
;; esac
# a plain binary, release files that do not single one out
touch "$T/opt/bapp"
printf '[Service]\nExecStart=%s/opt/bapp\n' "$T" > "$T/units/bapp.service"
jq -n '[{tag_name: "v1.3.0", draft: false, prerelease: false, assets: [
        {name: "bapp-1.3.0.tar.gz", browser_download_url: "file:///x"}]}]' > "$T/releases-bapp.json"
out="$(STUB_RELEASES="$T/releases-bapp.json" adopt_out --source github:example/demo bapp)"
check "plain binary, no single release file: binary layout, candidates listed, adopt stops" bash -c "
    grep -qx 'LAYOUT=binary' '$T/etc/apps.d/bapp.conf' && grep -qx \"TARGET='$T/opt/bapp'\" '$T/etc/apps.d/bapp.conf' &&
    grep -q '^# ASSET: 0 release files fit this host' '$T/etc/apps.d/bapp.conf'"
check "  adopt says the recipe is not complete" has 'the recipe is not complete yet'
check "  exit 1" test "$(rc_of "$RR" adopt bapp)" = 1
# values that must not be taken at face value
printf "[Container]\nImage=ghcr.io/a'b/demo:v1.0.0\n" > "$T/qd/qapp.container"
check "a quote in the Image= value: refused (exit 2), no recipe" \
    bash -c "'$RR' adopt --source github:example/demo qapp >/dev/null 2>&1; test \$? = 2 && ! ls '$T/etc/apps.d' | grep -q '^qapp'"
printf '[Container]\nImage=ghcr.io/example/demo:v1.2.3@sha256:abcd\n' > "$T/qd/dapp.container"
out="$(adopt_out --source github:example/demo dapp)"
check "an image with a digest: the template has no digest, the version is read" bash -c "
    grep -qx \"IMAGE='ghcr.io/example/demo:\\\${TAG}'\" '$T/etc/apps.d/dapp.conf' && test \"\$(cat '$T/state/dapp/installed')\" = 1.2.3"
printf '[Container]\nImage=ghcr.io/example/demo:1.2.3-alpine\n' > "$T/qd/xapp.container"
out="$(adopt_out --source github:example/demo xapp)"
check "a tag with a suffix is not turned into a template silently" has "the image tag '1.2.3-alpine' is not a plain version"
printf '[Service]\nExecStart=/usr/bin/env FOO=1 %s/opt/bapp\n' "$T" > "$T/units/wapp.service"
out="$(adopt_out --source github:example/demo wapp)"
check "a unit that starts a system program (wrapper): not taken as the app" has 'a system program: not taken as the app'
check "  and no recipe names it as TARGET" bash -c "! ls '$T/etc/apps.d' | grep -q '^wapp'"
ln -s "$T/opt" "$T/lnk"
printf '[Service]\nExecStart=%s/lnk/bapp\n' "$T" > "$T/units/papp.service"
out="$(STUB_RELEASES="$T/releases-bapp.json" adopt_out --source github:example/demo papp)"
check "a symlink on the way that is no release link: binary layout, not symlink" bash -c "
    grep -qx 'LAYOUT=binary' '$T/etc/apps.d/papp.conf' && grep -qx \"TARGET='$T/lnk/bapp'\" '$T/etc/apps.d/papp.conf'"
ln -s capp.container "$T/qd/zapp.container"
check "a quadlet that is a symlink is not used" \
    bash -c "'$RR' adopt --source github:example/demo zapp >/dev/null 2>&1; test \$? = 2 && ! ls '$T/etc/apps.d' | grep -q '^zapp'"
printf '[Container]\nImage=ghcr.io/example/demo:v1.2.3\n' > "$T/qd/uapp.container"
printf '[Service]\nExecStart=%s/opt/bapp\n' "$T" > "$T/units/uapp.service"
out="$(STUB_RELEASES="$T/releases-bapp.json" adopt_out --source github:example/demo uapp)"
check "the app's own unit wins over a quadlet outside /etc" has "uapp.container ignored: uapp.service starts"
check "  binary layout is written" grep -qx 'LAYOUT=binary' "$T/etc/apps.d/uapp.conf"
rm -f "$T/lnk"
for a in qapp dapp xapp wapp papp zapp uapp; do rm -rf "$T/etc/apps.d/$a.conf" "$T/state/$a"; done
unset RELROTATE_EXAMPLES_DIR
check "the shipped examples are found next to the script" bash -c "
    rm -f '$T/etc/apps.d/npmplus.conf'; '$RR' adopt npmplus >/dev/null 2>&1
    grep -q '^SOURCE=github:ZoeyVid/NPMplus' '$T/etc/apps.d/npmplus.conf'"
check "no shipped example has a backup hook switched on" \
    bash -c "! grep -l '^pre_update() { backup_' '$here'/../examples/apps.d/*.conf"
for a in capp lapp happ eapp sapp bapp npmplus; do rm -rf "$T/etc/apps.d/$a.conf" "$T/state/$a"; done
rm -rf "$T/ex" "$T/qd" "$T/upd" "$T/units" "$T/opt" "$T"/*.conf.before "$T/releases-sapp.json" "$T/releases-bapp.json"
unset RELROTATE_QUADLET_DIRS RELROTATE_UPDATER_DIRS

harness_report
