#!/usr/bin/env bash
# Synthetic end-to-end tests for relrotate. No root, no network:
# releases are a JSON file, assets are file:// URLs, systemctl/podman/sendmail
# are stubs that log what they were asked to do.
set -Eeuo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
RR="$here/../relrotate"

# ------------------------------------------------------- scrubbed re-exec ---
# Run under env -i with a fake HOME and a PATH of stubs plus symlinks to the
# few host tools needed, so no test reaches a real systemctl, podman, sudo,
# package manager or the network, and ~/.curlrc and XDG_* are never read.
# The inner run is recognised by a token only the outer run knows, so a
# RELROTATE_TEST_T left in the caller's environment cannot skip the scrub
# (or point the cleanup trap at someone else's directory).
if [[ -z "${RELROTATE_TEST_T:-}" || -z "${RELROTATE_TEST_TOKEN:-}" \
      || "$(cat "$RELROTATE_TEST_T/.token" 2>/dev/null)" != "$RELROTATE_TEST_TOKEN" ]]; then
    T="$(mktemp -d)"
    mkdir -p "$T/bin" "$T/sysbin" "$T/home"
    token="$(od -An -N16 -tx1 /dev/urandom | tr -d ' \n')"
    printf '%s\n' "$token" > "$T/.token"
    for t in bash env awk basename bzip2 cat chmod chown cmp cp curl cut date dirname find flock \
             grep gzip head id install jq ln ls mkdir mkfifo mktemp mv readlink rm sed sha256sum sleep \
             sort stat tail tar tee timeout touch tr uname uniq wc xargs; do
        p="$(type -P "$t" || true)"
        [[ -n "$p" ]] || { echo "tests/run.sh: required tool not found: $t" >&2; rm -rf "$T"; exit 2; }
        ln -s "$p" "$T/sysbin/$t"
    done
    # Optional: tests skip or relrotate reports when absent.
    for t in xz zstd unzip zip gpgv hostname sqlite3; do
        p="$(type -P "$t" || true)"
        [[ -z "$p" ]] || ln -s "$p" "$T/sysbin/$t"
    done
    real_curl="$(readlink -f "$T/sysbin/curl")"
    rm "$T/sysbin/curl"   # only the wrapper below may call it, by absolute path
    exec env -i KEEP_T="${KEEP_T:-}" HOME="$T/home" LANG=C.UTF-8 TZ=UTC PATH="$T/bin:$T/sysbin" \
        RELROTATE_TEST_T="$T" RELROTATE_TEST_TOKEN="$token" RELROTATE_TEST_CURL="$real_curl" \
        "$BASH" "$0" "$@"
fi
T="$RELROTATE_TEST_T"
umask 022   # the doctor tests expect ordinary file modes
# KEEP_T=1 tests/run.sh keeps the scratch directory for debugging.
if [[ -n "${KEEP_T:-}" ]]; then echo "keeping $T" >&2; else trap 'rm -rf "$T"' EXIT; fi

# Preflight: nothing that can change the host or reach out may resolve outside
# the stubs. Stubs of the same name (systemctl, podman, runuser, curl) are fine.
for t in sudo su dnf yum apt-get npm pip wget ssh nc systemctl podman runuser curl; do
    p="$(type -P "$t" || true)"
    if [[ -n "$p" && "$p" != "$T/bin/"* ]]; then
        echo "tests/run.sh: refusing to start: $t resolves to $p, outside the stubs" >&2
        exit 2
    fi
done
[[ "$HOME" == "$T/home" ]] || { echo "tests/run.sh: refusing to start: HOME is not the fake home" >&2; exit 2; }

pass=0 fail=0 failed=() timings=() SECTION="" SECTION_T0=""
ok()   { pass=$((pass+1)); printf '  ok   %s\n' "$1"; }
bad()  { fail=$((fail+1)); failed+=("${SECTION:+$SECTION: }$1"); printf '  FAIL %s\n' "$1"; }
# On FAIL the command is printed too (cut at 300 characters): many checks
# share a description, the command says which one it was.
check() {
    local d="$1" c; shift
    if "$@"; then ok "$d"; else
        bad "$d"; c="$*"; (( ${#c} <= 300 )) || c="${c:0:300}..."
        printf '       %s\n' "$c"
    fi
}
# section NAME: start a section; the previous one's time is recorded.
usec() { local t="$EPOCHREALTIME"; echo "${t/./}"; }
section_end() {
    [[ -n "$SECTION" ]] || return 0
    local ms=$(( ($(usec) - SECTION_T0) / 1000 ))
    timings+=("$(printf '%6d.%01ds  %s' $((ms / 1000)) $((ms % 1000 / 100)) "$SECTION")")
}
section() { section_end; SECTION="$1"; SECTION_T0="$(usec)"; echo "== $1"; }
# A setup command that fails ends the run (set -e); say where. Only the
# top-level shell: a failure inside $(...) does not end the run by itself.
trap '(( BASH_SUBSHELL )) || echo "tests/run.sh: a setup command failed at line $LINENO (section: ${SECTION:-none})" >&2' ERR

# ----------------------------------------------------------------- stubs ---
mkdir -p "$T/log"
cat > "$T/bin/systemctl" <<EOF
#!/usr/bin/env bash
echo "systemctl \$*" >> "$T/log/systemctl"
if [[ "\${1:-}" == cat ]]; then cat "$T/units/\$2" 2>/dev/null; exit; fi   # systemctl cat UNIT
if [[ " \$* " == *" is-active "* ]]; then [[ ! -e "$T/unhealthy" ]]; exit; fi
# fail-restart: empty fails every restart, a unit name fails only that unit
if [[ " \$* " == *" restart "* ]]; then [[ ! -e "$T/fail-restart" ]] || [[ -s "$T/fail-restart" && " \$* " != *" \$(cat "$T/fail-restart") "* ]]; exit; fi
if [[ " \$* " == *"able --now "* ]]; then [[ ! -e "$T/fail-enable" ]]; exit; fi
if [[ " \$* " == *" daemon-reload "* ]]; then
    if [[ -e "$T/fail-reload-once" ]]; then rm -f "$T/fail-reload-once"; exit 1; fi
    [[ ! -e "$T/fail-reload" ]]; exit
fi
EOF
cat > "$T/bin/podman" <<EOF
#!/usr/bin/env bash
echo "podman \$*" >> "$T/log/podman"
if [[ -e "$T/fail-tag" && " \$* " == *" tag "* ]]; then exit 1; fi
if [[ -s "$T/fail-pull" && " \$* " == *" \$(cat "$T/fail-pull") "* ]]; then exit 1; fi
# image inspect: a digest derived from the image name, and from whether this
# name was pulled since (a pull moves a tag); no-digest: none
img="\${@: -1}"; mark="$T/pulled-\$(printf '%s' "\$img" | tr '/:@' '___')"
if [[ " \$* " == *" pull "* ]]; then touch "\$mark"; fi
if [[ " \$* " == *" image inspect "* ]]; then
    [[ ! -e "$T/no-digest" ]] || exit 125
    s=""; [[ ! -e "\$mark" ]] || s=+pulled
    printf 'sha256:%s\n' "\$(printf '%s' "\$img\$s" | sha256sum | cut -c1-64)"
fi
if [[ " \$* " == *" image exists "* ]]; then [[ ! -e "$T/image-gone" ]]; exit; fi
if [[ " \$* " == *" exec "* ]]; then   # pg_dumpall in a container
    [[ ! -e "$T/fail-dump" ]] || exit 1
    [[ -e "$T/empty-dump" ]] || echo "-- PostgreSQL database cluster dump"
    exit 0
fi
if [[ " \$* " == *" pull "*"@sha256:"* ]]; then [[ ! -e "$T/image-gone" ]]; exit; fi
exit 0
EOF
# runuser -u USER -- CMD...: logged, then CMD runs (as the test user).
cat > "$T/bin/runuser" <<EOF
#!/usr/bin/env bash
echo "runuser \$*" >> "$T/log/runuser"
[[ "\$1" == -u && "\$3" == -- ]] || exit 64
shift 3; exec "\$@"
EOF
# Release API requests are answered from $STUB_RELEASES; file:// URLs go
# to the real curl by absolute path, with -q (~/.curlrc ignored) and
# --proto =file, so no URL from the arguments, a --config or a guessed
# scheme can reach the network. relrotate's own "--proto X", "--proto-redir X"
# and "--" arguments are dropped (the wrapper imposes =file itself); a proto
# setting arriving in a --config on stdin, which could widen that again, is
# refused. Arguments are logged as given; a --config - on stdin is logged to
# curl-config with Authorization values redacted and then handed on to the
# real curl.
real_curl="$RELROTATE_TEST_CURL"
cat > "$T/bin/curl" <<EOF
#!/usr/bin/env bash
printf '%s\n' "curl \$*" >> "$T/log/curl"
cfg=""
if [[ " \$* " == *" --config - "* ]]; then
    cfg="\$(cat)"
    sed -E 's/(Authorization: [A-Za-z]+) [^"]+/\1 REDACTED/' <<<"\$cfg" >> "$T/log/curl-config"
fi
if [[ "\$(grep -Ev '^(data-raw|header) = ' <<<"\$cfg")" =~ (^|[[:space:]])-*proto ]]; then
    echo "curl stub: refusing a proto setting in --config" >> "$T/log/curl"; exit 2
fi
args=()
while (( \$# )); do
    case "\$1" in
        --proto|--proto-redir) shift ;;
        --) ;;
        *) args+=("\$1") ;;
    esac
    shift
done
url="\${args[\${#args[@]}-1]}"
# A notification: its URL arrives only in the config; logged above, never fetched.
# fail-notify: every notification fails; fail-notify-url: only those whose URL holds its text.
# The body of a notification arrives as a data-raw entry of the config: curl's
# unescaping is applied to it (unquote.awk) and the exact bytes land in
# log/body-last, and one per line in log/bodies. A delivered one is recorded in
# log/sent: its URL line, its arguments and its body on one line.
if [[ "\$cfg" == "url = "* && "\$url" != file://* ]]; then
    grep '^data-raw = ' <<<"\$cfg" | awk -f "$T/unquote.awk" > "$T/log/body-last"
    { cat "$T/log/body-last"; echo; } >> "$T/log/bodies"
    [[ ! -e "$T/fail-notify" ]] || exit 1
    [[ ! -s "$T/fail-notify-url" || "\$cfg" != *"\$(cat "$T/fail-notify-url")"* ]] || exit 1
    body="\$(<"$T/log/body-last")"
    printf '%s %s %s\n' "\${cfg%%\$'\n'*}" "\${args[*]//\$'\n'/ }" "\${body//\$'\n'/ }" >> "$T/log/sent"
    exit
fi
if [[ "\$url" == file://* ]]; then
    exec "$real_curl" -q --proto =file --proto-redir =file "\${args[@]}" <<<"\$cfg"
fi
cat "\${STUB_RELEASES:-$T/releases.json}"
EOF
cat > "$T/unquote.awk" <<'AWK'
# the value of one `data-raw = "..."` line, unescaped as curl's config parser does
{
    sub(/^data-raw = "/, ""); sub(/"$/, ""); n = length($0); out = ""
    for (i = 1; i <= n; i++) {
        c = substr($0, i, 1)
        if (c == "\\") {
            d = substr($0, ++i, 1)
            c = (d == "n") ? "\n" : (d == "t") ? "\t" : (d == "r") ? "\r" : (d == "v") ? "\v" : d
        }
        out = out c
    }
    printf "%s", out
}
AWK
cat > "$T/bin/sendmail" <<EOF
#!/usr/bin/env bash
cat >> "$T/log/mail"; echo "----" >> "$T/log/mail"
EOF
chmod +x "$T/bin/"*
section "test harness"
echo '[]' > "$T/releases.json"
check "curl wrapper fetches a file:// URL" "$T/bin/curl" -fs -o /dev/null "file://$T/releases.json"
check "curl wrapper refuses a non-file URL from --config (protocol disabled, rc 1)" bash -c "printf 'url = \"http://127.0.0.1:9/\"\\n' | '$T/bin/curl' -fs --fail-early -o /dev/null -o /dev/null --config - 'file://$T/releases.json' 2>/dev/null; test \$? = 1"
check "curl wrapper refuses a proto setting in --config (rc 2)" bash -c "printf 'proto = \"=all\"\\n' | '$T/bin/curl' -fs -o /dev/null --config - 'file://$T/releases.json'; test \$? = 2"
check "curl wrapper drops relrotate's own --proto, --proto-redir and --" "$T/bin/curl" -fs -o /dev/null --proto =https --proto-redir =https -- "file://$T/releases.json"
export RELROTATE_SYSTEMCTL="$T/bin/systemctl" RELROTATE_PODMAN="$T/bin/podman" \
       RELROTATE_SENDMAIL="$T/bin/sendmail" \
       RELROTATE_CURL="$T/bin/curl"
export RELROTATE_CONF_DIR="$T/etc" RELROTATE_STATE_DIR="$T/state"
mkdir -p "$T/etc/apps.d" "$T/state" "$T/assets"
echo 'MAIL_TO=root@example.net' > "$T/etc/relrotate.conf"

# --------------------------------------------------------- fake releases ---
sha() { sha256sum "$1" | awk '{print $1}'; }

make_tarball() {   # version
    local v="$1" d="$T/build/demo-$1"
    mkdir -p "$d/data"
    echo "demo $v" > "$d/VERSION"
    echo "stock data" > "$d/data/readme"
    tar -czf "$T/assets/demo-$v.tar.gz" -C "$T/build" "demo-$v"
    sha "$T/assets/demo-$v.tar.gz" > "$T/assets/demo-$v.tar.gz.sha256"
}
make_binary() {
    local v="$1"
    printf '#!/bin/sh\necho "demobin %s"\n' "$v" > "$T/assets/demobin_${v}_linux_amd64"
    chmod +x "$T/assets/demobin_${v}_linux_amd64"
    bzip2 -kf "$T/assets/demobin_${v}_linux_amd64"
}
for v in 1.2.3 1.2.4 1.3.0 2.0.0; do make_tarball "$v"; make_binary "$v"; done
( cd "$T/assets" && sha256sum demobin_*_linux_amd64 demobin_*_linux_amd64.bz2 > checksums.txt )

# GitHub-shaped release list, newest first, plus a prerelease and a draft.
releases_json() {
    local out="[" first=1 v
    for v in 2.0.0 1.4.0-rc1 1.3.0 1.2.4 1.2.3; do
        local pre=false draft=false
        [[ "$v" == *-rc* ]] && pre=true
        local assets="[]"
        if [[ "$v" != *-rc* ]]; then
            assets="$(jq -n --arg v "$v" --arg d "$T/assets" \
                --arg td "sha256:$(sha "$T/assets/demo-$v.tar.gz")" \
                --arg bd "sha256:$(sha "$T/assets/demobin_${v}_linux_amd64")" '[
                {name: "demo-\($v).tar.gz", browser_download_url: "file://\($d)/demo-\($v).tar.gz", digest: $td},
                {name: "demo-\($v).tar.gz.sha256", browser_download_url: "file://\($d)/demo-\($v).tar.gz.sha256"},
                {name: "demobin_\($v)_linux_amd64", browser_download_url: "file://\($d)/demobin_\($v)_linux_amd64", digest: $bd},
                {name: "demobin_\($v)_linux_amd64.bz2", browser_download_url: "file://\($d)/demobin_\($v)_linux_amd64.bz2"},
                {name: "checksums.txt", browser_download_url: "file://\($d)/checksums.txt"}]')"
        fi
        (( first )) || out+=","
        first=0
        out+="$(jq -n --arg t "v$v" --argjson pre "$pre" --argjson draft "$draft" --argjson a "$assets" \
            '{tag_name: $t, prerelease: $pre, draft: $draft, assets: $a}')"
    done
    out+=",$(jq -n '{tag_name: "v9.9.9", draft: true, prerelease: false, assets: []}')"
    echo "$out]"
}
releases_json > "$T/releases.json"
# The same list with a wrong API digest for 1.3.0's tarball.
jq '(.[] | select(.tag_name=="v1.3.0") | .assets[0].digest) = "sha256:'"$(printf '0%.0s' {1..64})"'"' \
    "$T/releases.json" > "$T/releases-bad.json"

reset_logs() { rm -f "$T/log/"* "$T/healthz" "$T/unhealthy" "$T/fail-pull" "$T/fail-reload" "$T/fail-reload-once" "$T/fail-restart" "$T/fail-notify" "$T/fail-notify-url" "$T/no-digest" "$T/image-gone" "$T"/pulled-* "$T/fail-dump" "$T/empty-dump" "$T/fail-tag"; }

# ------------------------------------------------- symlink layout recipe ---
web_recipe() {   # policy verify
    cat > "$T/etc/apps.d/web.conf" <<EOF
SOURCE=github:example/demo
ASSET='demo-\${VERSION}.tar.gz'
VERIFY="$2"
POLICY=$1
LAYOUT=symlink
TARGET=$T/www/demo
RELEASES_DIR=$T/www/demo-releases
LINKS=('data:$T/www/shared-data')
SERVICE=demo.service
HEALTH_RETRIES=2
HEALTH_DELAY=0
EOF
}
web_install_old() {
    rm -rf "$T/www" "$T/state/web"
    mkdir -p "$T/www/demo-releases/1.2.3" "$T/www/shared-data"
    echo "demo 1.2.3" > "$T/www/demo-releases/1.2.3/VERSION"
    ln -s "$T/www/demo-releases/1.2.3" "$T/www/demo"
}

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

section "health check fails -> rollback"
reset_logs; web_install_old; web_recipe minor api-digest
touch "$T/unhealthy"
# healthy again once we are back on the old version
cat >> "$T/etc/apps.d/web.conf" <<EOF
healthcheck() { [[ "\$(cat "\$TARGET/VERSION")" == "demo 1.2.3" ]]; }
EOF
check "update fails" bash -c "! '$RR' update web 2>/dev/null"
check "symlink rolled back to 1.2.3" test "$(readlink "$T/www/demo")" = "$T/www/demo-releases/1.2.3"
check "installed state not advanced" test ! -e "$T/state/web/installed"
check "mail: rolled back" grep -q 'rolled back to 1.2.3' "$T/log/mail"
check "no wait after the last failed attempt (#141)" test "$(bash -c ". '$here/../lib/common.sh'; log() { :; }; health_once() { HEALTH_OK=0; }; sleep() { echo slept; }
    HEALTH_RETRIES=3 HEALTH_DELAY=5; run_healthcheck" | wc -l)" = 2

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

section "failing on_rollback hook during an automatic rollback"
reset_logs; web_install_old; web_recipe minor api-digest
echo "post_flip() { return 1; }; on_rollback() { return 1; }" >> "$T/etc/apps.d/web.conf"
check "update fails" bash -c "! '$RR' update web 2>/dev/null"
check "still restarted and back on 1.2.3" bash -c "grep -q 'restart demo.service' '$T/log/systemctl' && [[ \$(readlink '$T/www/demo') == '$T/www/demo-releases/1.2.3' ]]"
check "last-result names the hook" grep -q 'on_rollback hook failed' "$T/state/web/last-result"
check "mail names the hook" grep -q 'on_rollback hook failed' "$T/log/mail"

section "candidate already live, state behind (after a failed rollback)"
# The new release is live while state still names the old one, so the next
# run picks the live version again. Staging it would rm -rf the directory
# the symlink serves.
reset_logs; web_install_old; web_recipe minor api-digest
mkdir -p "$T/www/demo-releases/1.3.0/logs" "$T/state/web"
echo "demo 1.3.0" > "$T/www/demo-releases/1.3.0/VERSION"
echo "live" > "$T/www/demo-releases/1.3.0/logs/live.log"
ln -sfn "$T/www/demo-releases/1.3.0" "$T/www/demo"
echo 1.2.3 > "$T/state/web/installed"
check "update refuses" bash -c "! '$RR' update web 2>/dev/null"
check "symlink still on 1.3.0" test "$(readlink "$T/www/demo")" = "$T/www/demo-releases/1.3.0"
check "live release dir untouched" test -s "$T/www/demo-releases/1.3.0/logs/live.log"
check "no restart" bash -c "! grep -q restart '$T/log/systemctl' 2>/dev/null"
check "state still 1.2.3" test "$(cat "$T/state/web/installed")" = 1.2.3
check "last-result says refused" grep -q 'refused: 1.3.0 already live, state says 1.2.3' "$T/state/web/last-result"
check "mail says adopt" grep -q 'relrotate adopt web 1.3.0' "$T/log/mail"

section "manual rollback"
web_on_new() {   # installed 1.3.0, previous 1.2.3, both release dirs present
    reset_logs; web_install_old; web_recipe minor api-digest
    mkdir -p "$T/www/demo-releases/1.3.0"; echo "demo 1.3.0" > "$T/www/demo-releases/1.3.0/VERSION"
    ln -sfn "$T/www/demo-releases/1.3.0" "$T/www/demo"
    mkdir -p "$T/state/web"; echo 1.3.0 > "$T/state/web/installed"; echo 1.2.3 > "$T/state/web/previous"
}
web_on_new
check "rollback exits 0" "$RR" rollback web
check "symlink on 1.2.3" test "$(readlink "$T/www/demo")" = "$T/www/demo-releases/1.2.3"
check "state installed=1.2.3 previous=1.3.0 skip=1.3.0" bash -c "[[ \$(cat '$T/state/web/installed') == 1.2.3 && \$(cat '$T/state/web/previous') == 1.3.0 && \$(cat '$T/state/web/skip') == 1.3.0 ]]"
check "no mail on success" test ! -s "$T/log/mail"
check "unskip clears the skip and logs it" \
    bash -c "'$RR' unskip web 2>&1 | grep -q 'event=unskipped version=1.3.0' && test ! -e '$T/state/web/skip'"
check "  then update installs the version again" \
    bash -c "'$RR' update web >/dev/null 2>&1 && test \"\$(readlink '$T/www/demo')\" = '$T/www/demo-releases/1.3.0'"
check "unskip with nothing skipped says so (exit 0)" bash -c "'$RR' unskip web 2>/dev/null | grep -q 'nothing skipped'"
web_on_new
"$RR" rollback web > "$T/rb.out" 2>/dev/null || true
check "the rollback message names unskip" grep -q 'relrotate unskip web clears that' "$T/rb.out"
web_on_new
check "rollback --no-skip goes back without a skip" \
    bash -c "'$RR' rollback --no-skip web > '$T/rb.out' 2>/dev/null && test ! -e '$T/state/web/skip' && test \"\$(cat '$T/state/web/installed')\" = 1.2.3 && ! grep -q skipped '$T/rb.out'"

web_on_new
echo "on_rollback() { return 1; }" >> "$T/etc/apps.d/web.conf"
check "hook failure: rollback exits non-zero" bash -c "! '$RR' rollback web 2>/dev/null"
check "hook failure: still restarted" grep -q 'restart demo.service' "$T/log/systemctl"
check "hook failure: state records 1.2.3 as installed" test "$(cat "$T/state/web/installed")" = 1.2.3
check "hook failure: last-result names the hook" grep -q 'on_rollback hook failed' "$T/state/web/last-result"
check "hook failure: 'with problems', not UNHEALTHY" bash -c "grep -q 'with problems' '$T/state/web/last-result' && ! grep -q UNHEALTHY '$T/state/web/last-result' && test ! -e '$T/state/web/unhealthy'"
check "hook failure: mail sent" grep -q 'manual rollback' "$T/log/mail"

web_on_new
rm -rf "$T/www/demo-releases/1.2.3"
check "switch fails: rollback exits non-zero" bash -c "! '$RR' rollback web 2>/dev/null"
check "switch fails: symlink still on 1.3.0" test "$(readlink "$T/www/demo")" = "$T/www/demo-releases/1.3.0"
check "switch fails: state still 1.3.0" test "$(cat "$T/state/web/installed")" = 1.3.0
check "switch fails: no skip written" test ! -e "$T/state/web/skip"
check "switch fails: no restart" bash -c "! grep -q restart '$T/log/systemctl' 2>/dev/null"
check "switch fails: mail sent" grep -q 'manual rollback' "$T/log/mail"
rm -rf "$T/state/web"

section "flip failure is caught"
reset_logs; web_install_old; web_recipe minor api-digest
# a directory where the temporary symlink must go makes ln -sfn fail
mkdir -p "$T/www/demo.relrotate-new/blocker"
check "update fails when the flip fails" bash -c "! '$RR' update web 2>/dev/null"
check "installed state not advanced" test ! -e "$T/state/web/installed"
check "symlink still on 1.2.3" test "$(readlink "$T/www/demo")" = "$T/www/demo-releases/1.2.3"
rm -rf "$T/www/demo.relrotate-new"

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

section "binary layout"
reset_logs; rm -rf "$T/state/bin"
mkdir -p "$T/usr/bin"
cp "$T/assets/demobin_1.2.3_linux_amd64" "$T/usr/bin/demobin"
cat > "$T/etc/apps.d/bin.conf" <<EOF
SOURCE=github:example/demobin
ASSET='demobin_\${VERSION}_linux_amd64'
VERIFY="api-digest checksums-file"
CHECKSUM_ASSET=checksums.txt
POLICY=patch
LAYOUT=binary
TARGET=$T/usr/bin/demobin
SERVICE=demobin.service
HEALTH_RETRIES=1
HEALTH_DELAY=0
current_version() { "\$TARGET" | awk '{print \$2}'; }
EOF
if [[ "$(uname -m)" != x86_64 ]]; then echo "  (skipping binary tests: not amd64)"; else
check "update exits 0" "$RR" update bin
check "binary is 1.2.4 (patch policy)" test "$("$T/usr/bin/demobin")" = "demobin 1.2.4"
check "pre-relrotate binary kept for rollback" test -x "$T/state/bin/bin/1.2.3/demobin"
check "rollback command" "$RR" rollback bin
check "binary back to 1.2.3" test "$("$T/usr/bin/demobin")" = "demobin 1.2.3"
check "1.2.4 marked as skipped" test "$(cat "$T/state/bin/skip")" = 1.2.4
check "next update skips 1.2.4" bash -c "'$RR' update bin 2>&1 | grep -q 'event=up-to-date'"

section "binary flip failure is caught"
reset_logs; rm -rf "$T/state/bin"
cp "$T/assets/demobin_1.2.3_linux_amd64" "$T/usr/bin/demobin"
mkdir -p "$T/usr/bin/demobin.relrotate-new/blocker"
check "update fails when the flip fails" bash -c "! '$RR' update bin 2>/dev/null"
check "binary still 1.2.3" test "$("$T/usr/bin/demobin")" = "demobin 1.2.3"
check "installed state not advanced" test ! -e "$T/state/bin/installed"
check "service not restarted" bash -c "! grep -q restart '$T/log/systemctl'"
rm -rf "$T/usr/bin/demobin.relrotate-new"
fi

section "container layout"
reset_logs; rm -rf "$T/state/ctr"
mkdir -p "$T/quadlet"
printf '[Container]\nImage=ghcr.io/example/demo:v1.2.3\nPublishPort=8080:8080\n' > "$T/quadlet/demo.container"
cat > "$T/etc/apps.d/ctr.conf" <<EOF
SOURCE=github:example/demo
POLICY=minor
LAYOUT=container
QUADLET=$T/quadlet/demo.container
IMAGE='ghcr.io/example/demo:\${TAG}'
SERVICE=demo.service
HEALTH_RETRIES=1
HEALTH_DELAY=0
EOF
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

section "bz2 single-file binary"
reset_logs; rm -rf "$T/state/bz"
cp "$T/assets/demobin_1.2.3_linux_amd64" "$T/usr/bin/demobz"
cat > "$T/etc/apps.d/bz.conf" <<EOF
SOURCE=github:example/demobin
ASSET='demobin_\${VERSION}_linux_amd64.bz2'
VERIFY=checksums-file
CHECKSUM_ASSET=checksums.txt
POLICY=minor
LAYOUT=binary
TARGET=$T/usr/bin/demobz
current_version() { "\$TARGET" | awk '{print \$2}'; }
healthcheck() { [[ "\$("\$TARGET")" == "demobin \$VERSION" ]]; }
HEALTH_RETRIES=1
HEALTH_DELAY=0
EOF
if [[ "$(uname -m)" != x86_64 ]]; then echo "  (skipping: not amd64)"; else
check "bz2 update exits 0" "$RR" update bz
check "binary unpacked from .bz2 is 1.3.0" test "$("$T/usr/bin/demobz")" = "demobin 1.3.0"
check "binary is executable" test -x "$T/usr/bin/demobz"
fi

section "multi-container set (Immich style)"
multi_reset() {
    reset_logs; rm -rf "$T/state/multi"
    printf '[Container]\nImage=ghcr.io/example/server:v1.2.3\n' > "$T/quadlet/server.container"
    printf '[Container]\nImage=ghcr.io/example/ml:v1.2.3\n' > "$T/quadlet/ml.container"
}
cat > "$T/etc/apps.d/multi.conf" <<EOF
SOURCE=github:example/demo
POLICY=minor
LAYOUT=container
CONTAINERS=(
    '$T/quadlet/server.container|ghcr.io/example/server:\${TAG}'
    '$T/quadlet/ml.container|ghcr.io/example/ml:\${TAG}'
)
SERVICE="ml.service server.service"
HEALTH_RETRIES=1
HEALTH_DELAY=0
EOF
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

section "0.x versions: minor policy means patches only"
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

section "release sources"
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
STUB_RELEASES="$T/rel-empty.json" "$RR" update web >/dev/null 2>&1 || true
check "second failing run: not mailed again" test "$(grep -c 'release check failed' "$T/log/mail")" = 1
STUB_RELEASES="$T/rel-garbage.json" "$RR" update web >/dev/null 2>&1 || true
check "failure of another kind while failing: still one mail" test "$(grep -c 'release check failed' "$T/log/mail")" = 1
check "update after recovery succeeds" "$RR" update web
check "success overwrites last-result" grep -q '^updated' "$T/state/web/last-result"
STUB_RELEASES="$T/rel-empty.json" "$RR" update web >/dev/null 2>&1 || true
check "a new failure after a success mails again" test "$(grep -c 'release check failed' "$T/log/mail")" = 2
# A directory in place of NAME.tmp fails that one state write (#179): NAME MAILS-IN-TWO-RUNS
while read -r m mails; do
    reset_logs; web_install_old; mkdir -p "$T/state/web/$m.tmp"
    rc=0; out="$(STUB_RELEASES="$T/rel-empty.json" "$RR" update web 2>&1)" || rc=$?
    check "the $m write fails: exit 1, logged (#179)" bash -c "[[ $rc == 1 ]] && grep -q 'event=state-write-failed marker=$m' <<<\"\$1\"" _ "$out"
    check "  mailed, naming the failed write" bash -c "grep -q '^Subject:.*release check failed' '$T/log/mail' && grep -q 'Could not write $m in ' '$T/log/mail'"
    STUB_RELEASES="$T/rel-empty.json" "$RR" update web >/dev/null 2>&1 || true
    check "  mails after two failing runs: $mails" test "$(grep -c '^Subject:.*release check failed' "$T/log/mail")" = "$mails"
    rm -r "$T/state/web/$m.tmp"; : > "$T/log/mail"
    STUB_RELEASES="$T/rel-empty.json" "$RR" update web >/dev/null 2>&1 || true
    STUB_RELEASES="$T/rel-empty.json" "$RR" update web >/dev/null 2>&1 || true
    check "  writable again: $(( mails - 1 )) more mail(s) in two runs, then deduplicated" \
        test "$(grep -c '^Subject:.*release check failed' "$T/log/mail")" = "$(( mails - 1 ))"
done <<'END'
check-failed 2
last-result 1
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

section "release sources: filters and ordering"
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

section "state module"
st() { bash -c "set -Eeuo pipefail; STATE_DIR='$T/st'; . '$here/../lib/state.sh'; $1"; }
rm -rf "$T/st"; mkdir -p "$T/st"
# shellcheck disable=SC2016  # expands in the child shell
check "state: nothing set -> not blocked, no held, empty get" st '{ ! state_blocked || exit 1; }; { ! state_has held || exit 1; }; [[ -z "$(state_get held)" ]]'
# shellcheck disable=SC2016  # expands in the child shell
check "state: state_set writes the value, leaves no .tmp" st 'state_set skip 1.2.3; [[ "$(state_get skip)" == 1.2.3 ]]; [[ -z "$(ls "$STATE_DIR"/*.tmp 2>/dev/null)" ]]'
# shellcheck disable=SC2016  # expands in the child shell
check "state: incomplete blocks and names the version; held and unhealthy answer too" st 'state_set incomplete 1.0.0; state_set held why; state_set unhealthy 1.1.0; [[ "$(state_blocked)" == 1.0.0 ]]; state_has held; [[ "$(state_get unhealthy)" == 1.1.0 ]]'
# shellcheck disable=SC2016  # expands in the child shell
check "state: state_clear removes markers, absent ones are fine" st 'state_clear incomplete held nothing-here; { ! state_blocked || exit 1; }; { ! state_has held || exit 1; }; state_has unhealthy'
# shellcheck disable=SC2016  # expands in the child shell
check "state: a failed write returns 1 and leaves no .tmp (#214)" st 'trap "" XFSZ; { ! ( ulimit -f 0; state_set skip x ) || exit 1; }; [[ -z "$(ls "$STATE_DIR"/*.tmp 2>/dev/null)" ]]'
# shellcheck disable=SC2016  # expands in the child shell
check "state: a directory at NAME fails the write (#214)" st 'mkdir "$STATE_DIR/previous"; { ! state_set previous x || exit 1; }; [[ -z "$(ls -A "$STATE_DIR/previous")" && ! -e "$STATE_DIR/previous.tmp" ]]'
rm -rf "$T/st"

section "layout seam: a fourth adapter drives the transaction"
# lt 'adapter overrides' 'asserts': layout.sh dispatches by LAYOUT=fake; the
# steps around the layout are stubbed, notify lands in $STATE_DIR/alert.
lt() {
    bash -c "set -Eeuo pipefail; LIB_DIR='$here/../lib'; STATE_DIR='$T/lt'; rm -rf \"\$STATE_DIR\"; mkdir -p \"\$STATE_DIR\"
        . '$here/../lib/state.sh'; . '$here/../lib/marks.sh'; . '$here/../lib/outcome.sh'; . '$here/../lib/layout.sh'; . '$here/../lib/transaction.sh'
        log() { :; }; notify() { printf '%s\n' \"\$1\" > \"\$STATE_DIR/alert\"; }
        run_hook() { HOOK_RC=0; }; restart_service() { :; }; run_healthcheck() { HEALTHY=1; }
        doctor_ok() { echo \"ok \$1\"; }; doctor_note() { :; }; doctor_bad() { echo \"bad \$1\"; }
        layout_fake_validate() { :; }; layout_fake_needs_download() { return 1; }
        layout_fake_stage() { :; }; layout_fake_flip() { :; }; layout_fake_prune() { :; }; layout_fake_sweep() { :; }
        layout_fake_revert() { echo \"\$1\" > \"\$STATE_DIR/reverted\"; }
        layout_fake_doctor() { doctor_ok fake-paths; }
        LAYOUT=fake APP=a VERSION=2.0 OLD_VERSION=1.0 DRY_RUN=0 TARGET=/t RELEASE_DIR=/t/2.0 POLICY=minor ON_SECURITY_FAILURE=rollback
        $1; $2"
}
# shellcheck disable=SC2016  # expands in the child shell
{
check "seam: layout_known and doctor dispatch to the adapter" lt ':' 'layout_known; [[ "$(layout doctor)" == "ok fake-paths" ]]'
check "seam: stage 3 records already live, exits 1, flips nothing" lt 'layout_fake_stage() { return 3; }; layout_fake_flip() { touch "$STATE_DIR/flipped"; }; state_set installed 1.0' '{ ! ( transaction_apply ) >/dev/null 2>&1 || exit 1; }; [[ "$(state_get last-result)" == "refused: 2.0 already live, state says 1.0" ]]; [[ "$(state_get alert)" == "2.0 is already live, state says 1.0" ]]; [[ ! -e "$STATE_DIR/flipped" && ! -e "$STATE_DIR/reverted" ]]; [[ "$(state_get installed)" == 1.0 ]]'
check "seam: stage 1 is a plain failure, nothing changed" lt 'layout_fake_stage() { return 1; }' '{ ! ( transaction_apply ) >/dev/null 2>&1 || exit 1; }; [[ "$(state_get last-result)" == "failed 2.0 (staging failed), nothing changed" ]]'
check "seam: flip 2 reverts through the adapter" lt 'layout_fake_flip() { return 2; }' '{ ! ( transaction_apply ) >/dev/null 2>&1 || exit 1; }; [[ "$(cat "$STATE_DIR/reverted")" == 1.0 ]]; [[ "$(state_get last-result)" == "failed 2.0 (flip failed half-way), rolled back to 1.0" ]]'
check "seam: a good flip installs" lt 'state_set installed 1.0' '( transaction_apply ) >/dev/null 2>&1; [[ "$(state_get installed)" == 2.0 ]]; [[ "$(state_get last-result)" == "updated 1.0 -> 2.0" ]]'
check "seam: only an adapter with a maintenance op supports it (not binary, container or fake)" lt ':' 'for LAYOUT in binary container fake; do { ! layout_supports maintenance || exit 1; }; done; LAYOUT=symlink; layout_supports maintenance'
check "seam: a failed security release calls the adapter's maintenance op, no revert" lt 'ON_SECURITY_FAILURE=maintenance; release_is_security() { :; }; run_healthcheck() { HEALTHY=0; }; layout_fake_maintenance() { touch "$STATE_DIR/page"; }' '{ ! ( transaction_apply ) >/dev/null 2>&1 || exit 1; }; [[ -e "$STATE_DIR/page" && ! -e "$STATE_DIR/reverted" && "$(state_get maintenance)" == 2.0 ]]'
check "seam: layout maintenance on symlink points TARGET at the page" lt 'LAYOUT=symlink TARGET="$STATE_DIR/live" RELEASES_DIR="$STATE_DIR/releases" OWNER=; selinux_on() { return 1; }' 'layout maintenance; [[ "$(readlink "$TARGET")" == "$RELEASES_DIR/.maintenance" && -s "$TARGET/index.html" ]]'
# One line per revert: layout rc, hook rc, restart rc, healthy; then CASE|PROBLEMS.
check "seam: revert_to hands over one case and the problem text" lt 'layout_fake_revert() { return $r; }; run_hook() { HOOK_RC=$h; }; restart_service() { return $s; }; run_healthcheck() { HEALTHY=$ok; }' 'while read -r r h s ok want; do revert_to 1.0; [[ "$REVERT_CASE|$REVERT_PROBLEMS" == "$want" ]] || { echo "$r $h $s $ok: $REVERT_CASE|$REVERT_PROBLEMS"; exit 1; }; done <<END
0 0 0 1 clean|
0 1 0 1 problems|on_rollback hook failed
0 0 1 1 problems|restart failed
0 1 1 0 unhealthy|on_rollback hook failed; restart failed; health check failed
2 0 0 1 incomplete|switching back to 1.0 incomplete
2 0 0 0 incomplete|switching back to 1.0 incomplete; health check failed
1 1 1 0 unswitched|switching back to 1.0 failed
END'
# A container flip that fails on its first quadlet; the tags file: moved tags put back.
ctr='LAYOUT=container; CONTAINERS=("$STATE_DIR/a.container|img"); expand() { echo img; }; rewrite_image() { return 1; }; quadlet_put() { :; }; systemctl_for_app() { :; }; unmove_tags() { touch "$STATE_DIR/tags"; }'
check "seam: container flip failed, quadlets restored: 1 (nothing changed), tags put back" lt "$ctr" 'rc=0; layout flip || rc=$?; [[ $rc == 1 && -e "$STATE_DIR/tags" ]]'
check "seam: container flip failed, restore failed: 2, tags left alone" lt "$ctr; quadlet_put() { return 1; }" 'rc=0; layout flip || rc=$?; [[ $rc == 2 && ! -e "$STATE_DIR/tags" ]]'
check "seam: container flip failed, reload after restore failed: 2" lt "$ctr; systemctl_for_app() { return 1; }" 'rc=0; layout flip || rc=$?; [[ $rc == 2 && ! -e "$STATE_DIR/tags" ]]'
}
rm -rf "$T/lt"

section "outcome module: the table of revert results"
# oc 'REVERT_CASE=... state...' 'function' 'asserts': fresh STATE_DIR, notify and
# log stubbed; the alert title lands in $STATE_DIR/alert, the record in last-result.
oc() {
    bash -c "set -Eeuo pipefail; STATE_DIR='$T/oc'; rm -rf \"\$STATE_DIR\"; mkdir -p \"\$STATE_DIR\"
        . '$here/../lib/state.sh'; . '$here/../lib/marks.sh'; . '$here/../lib/outcome.sh'
        log() { :; }; commit_result() { state_set last-result \"\$1\"; }
        notify() { printf '%s\n' \"\$1\" > \"\$STATE_DIR/alert\"; }
        APP=a VERSION=2.0 OLD_VERSION=1.0
        $1; $2; $3"
}
# shellcheck disable=SC2016  # expands in the child shell
{
check "update revert, clean: rolled back, no markers, healthy" oc "REVERT_CASE=clean REVERT_PROBLEMS=; state_set unhealthy 9" 'outcome_update_reverted why' '[[ "$(state_get last-result)" == "failed 2.0 (why), rolled back to 1.0" ]]; [[ "$(state_get alert)" == "FAILED 2.0, rolled back to 1.0" ]]; { ! state_has unhealthy || exit 1; }; { ! state_blocked || exit 1; }'
check "update revert, hook problem only: not unhealthy, not blocked" oc "REVERT_CASE=problems REVERT_PROBLEMS='on_rollback hook failed'" 'outcome_update_reverted why' '[[ "$(state_get last-result)" == "failed 2.0 (why), rolled back to 1.0; on_rollback hook failed" ]]; [[ "$(state_get alert)" == "FAILED 2.0, rolled back to 1.0 with problems" ]]; { ! state_has unhealthy || exit 1; }; { ! state_blocked || exit 1; }'
check "update revert, health check failed: ROLLBACK ALSO FAILED, unhealthy marked" oc "REVERT_CASE=unhealthy REVERT_PROBLEMS='restart failed; health check failed'" 'outcome_update_reverted why' '[[ "$(state_get last-result)" == "failed 2.0 (why), ROLLBACK ALSO FAILED: restart failed; health check failed" ]]; [[ "$(state_get alert)" == "FAILED 2.0 and ROLLBACK FAILED" ]]; [[ "$(state_get unhealthy)" == 1.0 ]]; { ! state_blocked || exit 1; }'
check "update revert, incomplete: blocks updates (flip failed half-way)" oc "REVERT_CASE=incomplete REVERT_PROBLEMS='switching back to 1.0 incomplete'" 'outcome_update_reverted "flip failed half-way"' '[[ "$(state_blocked)" == 1.0 ]]; [[ "$(state_get last-result)" == "failed 2.0 (flip failed half-way), ROLLBACK INCOMPLETE: switching back to 1.0 incomplete; updates blocked until: relrotate rollback a" ]]; [[ "$(state_get alert)" == "FAILED 2.0 and ROLLBACK INCOMPLETE" ]]'
check "update revert, nothing switched: blocks updates, files still on new version" oc "REVERT_CASE=unswitched REVERT_PROBLEMS='switching back to 1.0 failed'" 'outcome_update_reverted why' '[[ "$(state_blocked)" == 1.0 ]]; [[ "$(state_get last-result)" == "failed 2.0 (why), ROLLBACK FAILED, files still (partly) on 2.0: switching back to 1.0 failed; updates blocked until: relrotate rollback a" ]]; [[ "$(state_get alert)" == "FAILED 2.0 and ROLLBACK FAILED" ]]'
check "update revert: maintenance goes only when the old version is live again (#160)" oc ':' 'for c in "clean " "problems hook" "unhealthy health" "incomplete partly" "unswitched failed"; do read -r REVERT_CASE REVERT_PROBLEMS <<<"$c"; state_set maintenance 2.0; outcome_update_reverted why; if [[ $REVERT_CASE != incomplete && $REVERT_CASE != unswitched ]]; then ! state_has maintenance || exit 1; else state_has maintenance || exit 1; fi; done' ':'
check "the case alone decides the unhealthy mark, not the problem text" oc 'REVERT_PROBLEMS="health check failed"' 'for REVERT_CASE in clean problems unhealthy; do state_set unhealthy 9; outcome_update_reverted why; if [[ $REVERT_CASE == unhealthy ]]; then [[ "$(state_get unhealthy)" == 1.0 ]]; else ! state_has unhealthy || exit 1; fi; done' ':'
check "update revert that blocks: incomplete, then maintenance, then the result; a failed first write stops there" oc 'REVERT_PROBLEMS=x; state_set maintenance 3.0; state_set() { echo "$1" >> "$STATE_DIR/order"; [[ "$1" != "${full:-}" ]] || return 1; printf "%s\n" "$2" > "$STATE_DIR/$1"; }' 'for REVERT_CASE in incomplete unswitched; do rm -f "$STATE_DIR/order"; outcome_update_reverted why; [[ "$(tr "\n" " " < "$STATE_DIR/order")" == "incomplete maintenance last-result " ]]; done; full=incomplete; rm "$STATE_DIR/order" "$STATE_DIR/last-result"; outcome_update_reverted why; [[ "$(< "$STATE_DIR/order")" == incomplete && ! -e "$STATE_DIR/last-result" ]]' ':'
check "before the flip: nothing changed, no markers" oc "VERSION=3.0" 'outcome_nothing_changed "staging failed"' '[[ "$(state_get last-result)" == "failed 3.0 (staging failed), nothing changed" ]]; [[ "$(state_get alert)" == "update to 3.0 failed before install" ]]; { ! state_blocked || exit 1; }'
check "rollback, clean: installed/previous/skip move, incomplete cleared, no alert" oc "REVERT_CASE=clean REVERT_PROBLEMS=; state_set incomplete 1.0; state_set installed 2.0" 'outcome_rollback >/dev/null' '[[ "$(state_get installed)" == 1.0 ]]; [[ "$(state_get previous)" == 2.0 ]]; [[ "$(state_get skip)" == 2.0 ]]; { ! state_blocked || exit 1; }; [[ "$(state_get last-result)" == "manual rollback 2.0 -> 1.0" ]]; [[ ! -e "$STATE_DIR/alert" ]]'
check "rollback, finishing an incomplete one (same version): no skip" oc "REVERT_CASE=clean REVERT_PROBLEMS=; VERSION=1.0; state_set incomplete 1.0" 'outcome_rollback >/dev/null' '[[ "$(state_get last-result)" == "finished rollback to 1.0" ]]; { ! state_has skip || exit 1; }; { ! state_blocked || exit 1; }'
check "rollback killed after its first state write: skip already names the version rolled away from" oc "REVERT_CASE=clean REVERT_PROBLEMS=; state_set incomplete 1.0; state_set installed 2.0; n=0; state_set() { n=\$((n+1)); (( n < 2 )) || exit 137; printf '%s\n' \"\$2\" > \"\$STATE_DIR/\$1\"; }" '( outcome_rollback >/dev/null ) || true' '[[ "$(state_get skip)" == 2.0 ]]'
check "rollback, hook problem: switched, healthy, exit 1" oc "REVERT_CASE=problems REVERT_PROBLEMS='restart failed'" '{ ! outcome_rollback 2>/dev/null || exit 1; }' '[[ "$(state_get installed)" == 1.0 ]]; [[ "$(state_get last-result)" == "manual rollback 2.0 -> 1.0, with problems: restart failed" ]]; [[ "$(state_get alert)" == "manual rollback to 1.0: with problems" ]]; { ! state_has unhealthy || exit 1; }'
check "rollback, health check failed: switched and unhealthy marked" oc "REVERT_CASE=unhealthy REVERT_PROBLEMS='health check failed'" '{ ! outcome_rollback 2>/dev/null || exit 1; }' '[[ "$(state_get installed)" == 1.0 ]]; [[ "$(state_get unhealthy)" == 1.0 ]]; [[ "$(state_get last-result)" == "manual rollback 2.0 -> 1.0, UNHEALTHY: health check failed" ]]; [[ "$(state_get alert)" == "manual rollback to 1.0: UNHEALTHY" ]]'
check "rollback, problems and unhealthy: the same stderr line, exit 1" oc 'REVERT_PROBLEMS=x' 'for REVERT_CASE in problems unhealthy; do rc=0; err="$(outcome_rollback 2>&1 >/dev/null)" || rc=$?; [[ $rc == 1 && "$err" == "a: rolled back to 1.0, but x." ]]; done' ':'
check "rollback, incomplete: installed untouched, updates blocked" oc "REVERT_CASE=incomplete REVERT_PROBLEMS='switching back to 1.0 incomplete'; state_set installed 2.0" '{ ! outcome_rollback 2>/dev/null || exit 1; }' '[[ "$(state_get installed)" == 2.0 ]]; [[ "$(state_blocked)" == 1.0 ]]; [[ "$(state_get alert)" == "manual rollback to 1.0 INCOMPLETE" ]]'
check "rollback, nothing switched: installed untouched, not blocked" oc "REVERT_CASE=unswitched REVERT_PROBLEMS='no such version'; state_set installed 2.0" '{ ! outcome_rollback 2>/dev/null || exit 1; }' '[[ "$(state_get installed)" == 2.0 ]]; { ! state_blocked || exit 1; }; [[ "$(state_get last-result)" == "manual rollback to 1.0 FAILED (no such version); 2.0 still live" ]]; [[ "$(state_get alert)" == "manual rollback to 1.0 FAILED" ]]'
check "rollback, retry that changed nothing: stays blocked" oc "REVERT_CASE=unswitched REVERT_PROBLEMS='no such version'; state_set incomplete 1.0" '{ ! outcome_rollback 2>/dev/null || exit 1; }' '[[ "$(state_blocked)" == 1.0 ]]; [[ "$(state_get alert)" == "manual rollback to 1.0 still INCOMPLETE" ]]'
check "recheck: passes again clears unhealthy, still failing keeps it" oc "state_set unhealthy 1.0; HEALTHY=1" 'outcome_recheck 1.0' '{ ! state_has unhealthy || exit 1; }; [[ "$(state_get alert)" == "1.0 healthy again" ]]; HEALTHY=0; state_set unhealthy 1.0; outcome_recheck 1.0; state_has unhealthy; [[ "$(state_get last-result)" == "still UNHEALTHY: 1.0 fails"* ]]'
}
rm -rf "$T/oc"

section "state write policy: the transaction phase decides what a failed write does"
# wp PHASE CALL: CALL with a write (skip) and a removal (held) that fail, a
# directory in the way, also as root; prints log lines, alerts, then rc and
# phase. PHASE "-" leaves TXN_PHASE unset.
wp() {
    bash -c "set -Eeuo pipefail; STATE_DIR='$T/wp'; rm -rf \"\$STATE_DIR\"; mkdir -p \"\$STATE_DIR/skip.tmp\" \"\$STATE_DIR/held\" \"\$STATE_DIR/last-result.tmp\"
        . '$here/../lib/state.sh'; . '$here/../lib/outcome.sh'; . '$here/../lib/transaction.sh'
        log() { echo \"log \$*\"; }; notify() { echo \"alert \$1|\$2\"; }
        APP=a; unset TXN_PHASE; [[ $1 == - ]] || TXN_PHASE=$1
        state_on_disk 'the new files'
        rc=0; $2 || rc=\$?; echo \"rc \$rc \${TXN_PHASE:-unset}\""
}
# alerted VERB NAME [LOST]: what an alerted failure prints, up to the rc line.
alerted() {
    printf '%s\n' "log err event=state-write-failed marker=$2 live=the new files recorded=none" \
        "alert state write FAILED for a, the new files is on disk|relrotate could not $1 $2 in $T/wp (full or read-only filesystem?). On disk: the new files. The state says nothing.${3:-} Fix the filesystem, check what runs, then run: relrotate adopt a <version> (the version that is live)." \
        "rc 1 done"
}
for p in - pre; do
    ph="$p"; [[ "$p" != - ]] || ph="unset"
    check "phase $ph: a failed write and removal are logged, rc 1, no alert" test \
        "$(wp "$p" 'state_write skip 1.0'; wp "$p" 'state_remove held')" = \
        "$(printf 'log err event=state-write-failed marker=%s\nrc 1 %s\n' skip "$ph" held "$ph")"
done
for p in switched "done"; do
    check "phase $p: logged and alerted with what is on disk, rc 1" test \
        "$(wp "$p" 'state_write skip 1.0'; wp "$p" 'state_remove held')" = "$(alerted write skip; alerted remove held)"
done
check "commit_result alerts in pre too, with the result that was not recorded" test \
    "$(wp pre 'commit_result lost')" = "$(alerted write last-result ' Not recorded: lost.')"
rm -rf "$T/wp"

section "marks module: which event clears which mark, the rollback target"
# mk 'setup' 'asserts': fresh STATE_DIR; $all sets every failure mark, left
# prints the ones still set; die prints its message and exits 1. The rollback
# checks feed rollback_target into outcome_rollback (a clean revert), as
# cmd_rollback does.
mk() {
    bash -c "set -Eeuo pipefail; STATE_DIR='$T/mk'; rm -rf \"\$STATE_DIR\"; mkdir -p \"\$STATE_DIR\"
        . '$here/../lib/state.sh'; . '$here/../lib/marks.sh'; . '$here/../lib/outcome.sh'
        log() { :; }; commit_result() { state_set last-result \"\$1\"; }; notify() { :; }
        die() { shift; echo \"\$*\"; exit 1; }
        left() { local m o=''; for m in incomplete maintenance unhealthy failed-notified skip; do if state_has \$m; then o+=\"\$m \"; fi; done; echo \"\${o% }\"; }
        APP=a REVERT_CASE=clean REVERT_PROBLEMS=
        $1; $2"
}
# shellcheck disable=SC2016  # expands in the child shell
all='for m in incomplete maintenance unhealthy failed-notified skip; do state_set $m 9; done'
# shellcheck disable=SC2016  # expands in the child shell
{
check "marks: updated leaves incomplete and skip" mk "$all" 'marks_clear updated; [[ "$(left)" == "incomplete skip" ]]'
check "marks: rolled-back leaves unhealthy (set_health owns it) and skip" mk "$all" 'marks_clear rolled-back; [[ "$(left)" == "unhealthy skip" ]]'
check "marks: adopted leaves only skip" mk "$all" 'marks_clear adopted; [[ "$(left)" == skip ]]'
check "marks: history clears only failed-notified" mk "$all" 'marks_clear history; [[ "$(left)" == "incomplete maintenance unhealthy skip" ]]'
check "marks: unskip clears only skip" mk "$all" 'marks_clear unskip; [[ "$(left)" == "incomplete maintenance unhealthy failed-notified" ]]'
check "marks: reverted clears maintenance and its alert key (#160)" mk "$all" 'marks_clear reverted; [[ "$(left)" == "incomplete unhealthy skip" ]]'
check "marks: an unknown event returns 2 and clears nothing" mk "$all" 'rc=0; marks_clear bogus 2>/dev/null || rc=$?; [[ $rc == 2 && "$(left)" == "incomplete maintenance unhealthy failed-notified skip" ]]'
check "target: incomplete wins over previous" mk 'state_set incomplete 1.0; state_set previous 2.0' 'rollback_target 2.5; [[ "$VERSION $OLD_VERSION" == "2.5 1.0" ]]'
check "target: incomplete with maintenance leaves the failed release (#150)" mk 'state_set incomplete 1.0; state_set maintenance 3.0; state_set previous 2.0' 'rollback_target 1.0; [[ "$VERSION $OLD_VERSION" == "3.0 1.0" ]]'
check "target: incomplete naming the failed release goes to installed instead (#149)" mk 'state_set incomplete 3.0; state_set maintenance 3.0; state_set installed 2.0' 'rollback_target 3.0; [[ "$VERSION $OLD_VERSION" == "3.0 2.0" ]]'
check "target: incomplete with the live version unknown still retries" mk 'state_set incomplete 1.0' 'rollback_target ""; [[ "$VERSION|$OLD_VERSION" == "|1.0" ]]'
check "target: maintenance goes from the release back to the recorded version" mk 'state_set maintenance 3.0; state_set installed 2.0; state_set previous 1.0' 'rollback_target ""; [[ "$VERSION $OLD_VERSION" == "3.0 2.0" ]]'
check "target: maintenance with the release still live goes to the recorded version (#149)" mk 'state_set maintenance 3.0; state_set installed 2.0; state_set previous 1.0' 'rollback_target 3.0; [[ "$VERSION $OLD_VERSION" == "3.0 2.0" ]]'
check "target: maintenance with no recorded version dies, even with a live one" mk 'state_set maintenance 3.0' '[[ "$(rollback_target 3.0)" == "a: no installed version recorded" ]]'
check "target: otherwise previous" mk 'state_set previous 1.0' 'rollback_target 2.0; [[ "$VERSION $OLD_VERSION" == "2.0 1.0" ]]'
check "target: nothing recorded dies" mk ':' '[[ "$(rollback_target 2.0)" == "a: no previous version recorded" ]]'
check "rollback to previous: the version left is skipped, failure marks cleared" mk "$all; state_clear incomplete maintenance skip; state_set installed 2.0; state_set previous 1.0" 'rollback_target 2.0; outcome_rollback >/dev/null; [[ "$(state_get installed) $(state_get previous) $(left) $(state_get skip)" == "1.0 2.0 skip 2.0" ]]'
check "rollback to previous, NO_SKIP=1: nothing skipped" mk 'state_set installed 2.0; state_set previous 1.0; NO_SKIP=1' 'rollback_target 2.0; outcome_rollback >/dev/null; [[ "$(state_get installed) $(state_get previous) [$(left)]" == "1.0 2.0 []" ]]'
check "rollback from maintenance: the release is skipped, maintenance cleared, previous kept (#147)" mk 'state_set maintenance 3.0; state_set installed 2.0; state_set previous 1.0' 'rollback_target 2.0; outcome_rollback >/dev/null; [[ "$(state_get installed) $(state_get previous) $(left) $(state_get skip)" == "2.0 1.0 skip 3.0" ]]'
check "a second rollback after leaving maintenance goes to previous, not the failed release (#147)" mk 'state_set maintenance 3.0; state_set installed 2.0; state_set previous 1.0' 'rollback_target 2.0; outcome_rollback >/dev/null; rollback_target 2.0; [[ "$VERSION $OLD_VERSION" == "2.0 1.0" ]]'
check "rollback from maintenance, NO_SKIP=1: nothing skipped" mk 'state_set maintenance 3.0; state_set installed 2.0; NO_SKIP=1' 'rollback_target 2.0; outcome_rollback >/dev/null; [[ "$(state_get installed) [$(left)]" == "2.0 []" ]]'
check "rollback finishing an incomplete one: no skip, unblocked" mk 'state_set incomplete 1.0; state_set installed 1.0; state_set previous 0.9' 'rollback_target 1.0; outcome_rollback >/dev/null; [[ "$(state_get installed) $(state_get previous) [$(left)]" == "1.0 0.9 []" && "$(state_get last-result)" == "finished rollback to 1.0" ]]'
check "retry of an interrupted rollback from maintenance skips the release, previous kept (#150)" mk 'state_set incomplete 2.0; state_set maintenance 3.0; state_set installed 2.0; state_set previous 1.0' 'rollback_target 2.0; outcome_rollback >/dev/null; [[ "$(state_get installed) $(state_get previous) $(left) $(state_get skip)" == "2.0 1.0 skip 3.0" ]]'
check "  with NO_SKIP=1: nothing skipped" mk 'state_set incomplete 2.0; state_set maintenance 3.0; state_set installed 2.0; NO_SKIP=1' 'rollback_target 2.0; outcome_rollback >/dev/null; [[ "$(state_get installed) [$(left)]" == "2.0 []" ]]'
# A newer release (3.1) tried under maintenance for 3.0, then rolled back.
newer='state_set maintenance 3.0; state_set installed 2.0; VERSION=3.1 OLD_VERSION=2.0'
back='REVERT_CASE=clean REVERT_PROBLEMS=; rollback_target 2.0; outcome_rollback >/dev/null; [[ "$(state_get installed) $(state_get skip)" == "2.0 3.1" ]]'
check "rollback after a newer release's incomplete revert skips that release (#163)" mk "$newer; REVERT_CASE=incomplete REVERT_PROBLEMS=partly" "outcome_update_reverted why; $back"
check "  after a revert that switched nothing, too (#163)" mk "$newer; REVERT_CASE=unswitched REVERT_PROBLEMS=failed" "outcome_update_reverted why; $back"
check "  without maintenance, neither sets it (#163)" mk 'VERSION=3.1 OLD_VERSION=2.0; REVERT_PROBLEMS=x' 'for REVERT_CASE in incomplete unswitched; do outcome_update_reverted why; ! state_has maintenance || exit 1; done'
# The maintenance questions, state by state. Columns: the maintenance mark,
# installed, ON_SECURITY_FAILURE, whether the version asked about is a security
# release (- is unset); then what each answers: maint_active and maint_recorded
# print or "no", the rest are y/n for version 3.0. 3.1 is never "the release".
while read -ra row; do
    mark="${row[0]}" installed="${row[1]}" onfail="${row[2]}" security="${row[3]}" want="${row[*]:4}"
    set='release_is_security() { [[ $security == y ]]; }'
    set+="; security=$security ON_SECURITY_FAILURE=$onfail"
    [[ "$mark" == - ]] || set+="; state_set maintenance $mark"
    [[ "$installed" == - ]] || set+="; state_set installed $installed"
    check "maint: mark=$mark installed=$installed $onfail security=$security -> $want" mk "$set" \
        'p() { local o; if o="$("$@")"; then echo "${o:-y}"; else echo "${o:-no}"; fi; }
         got="$(echo $(p maint_active) $(p maint_recorded) $(p maint_is_retry 3.0) $(p maint_wants_page 3.0) $(p maint_keeps_previous 3.0) $(p maint_blocks_ok))"
         [[ "$got" == "'"$want"'" ]] || { echo "got $got"; exit 1; }
         ! maint_is_retry 3.1 && ! maint_keeps_previous 3.1'
done <<'TABLE'
-   2.0 maintenance n no  no  no no no no
-   2.0 maintenance y no  no  no y  no no
-   2.0 rollback    y no  no  no no no no
3.0 2.0 maintenance n 3.0 2.0 y  y  y  y
3.0 2.0 rollback    y 3.0 2.0 y  no y  y
3.0 -   maintenance n 3.0 no  y  y  y  y
TABLE
}
rm -rf "$T/mk"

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

section "config errors"
printf 'SOURCE=github:a/b\nASSET=x\nLAYOUT=binary\nTARGET=/tmp/x\n' > "$T/etc/apps.d/noverify.conf"
"$RR" check noverify >/dev/null 2>&1 && rc=0 || rc=$?
check "missing VERIFY is exit 2 (got $rc)" test "$rc" = 2
printf 'SOURCE=github:a/b\nLAYOUT=rpm\n' > "$T/etc/apps.d/badlayout.conf"
"$RR" check badlayout >/dev/null 2>&1 && rc=0 || rc=$?
check "unknown LAYOUT is exit 2 (got $rc)" test "$rc" = 2
rm -f "$T/etc/apps.d/badlayout.conf"
"$RR" update ../etc >/dev/null 2>&1 && rc=0 || rc=$?
check "path-like app name rejected (got $rc)" test "$rc" = 2
check "status lists apps" bash -c "'$RR' status | grep -q '^web '"

# Fails without the fix only where neither /usr/sbin/sendmail nor
# /usr/lib/sendmail exists (CI runners; not a host with an MTA).
check "relrotate runs when it has to look for sendmail itself (no MTA: still exit 0)" \
    bash -c "env -u RELROTATE_SENDMAIL '$RR' list >/dev/null"

section "install layout: PREFIX/sbin and PREFIX/lib/relrotate"
rm -rf "$T/pfx"; mkdir -p "$T/pfx/sbin" "$T/pfx/lib/relrotate"
cp "$RR" "$T/pfx/sbin/relrotate"; cp "$here"/../lib/*.sh "$T/pfx/lib/relrotate/"
check "relrotate finds PREFIX/lib/relrotate next to PREFIX/sbin (RELROTATE_LIB_DIR unset)" \
    bash -c "unset RELROTATE_LIB_DIR; '$T/pfx/sbin/relrotate' --version | grep -q '^relrotate [0-9]'"
ln -s "$T/pfx/sbin/relrotate" "$T/pfx-link"
check "  also through a symlink" bash -c "unset RELROTATE_LIB_DIR; '$T/pfx-link' --version | grep -q '^relrotate [0-9]'"
check "  RELROTATE_LIB_DIR still wins" bash -c "RELROTATE_LIB_DIR='$T/nowhere' '$T/pfx/sbin/relrotate' --version 2>/dev/null; test \$? != 0"
rm -rf "$T/pfx" "$T/pfx-link"

section "CLI parsing"
reset_logs; web_install_old; web_recipe minor api-digest
rc_of() { local rc=0; "$@" >/dev/null 2>&1 || rc=$?; echo "$rc"; }
check "unknown option rejected, exit 2" test "$(rc_of "$RR" update web --dryrun)" = 2
check "unknown option: nothing installed" test "$(readlink "$T/www/demo")" = "$T/www/demo-releases/1.2.3"
check "unknown option before the command rejected" test "$(rc_of "$RR" --bogus list)" = 2
check "--no-skip on another command: exit 2" test "$(rc_of "$RR" update --no-skip web)" = 2
check "unskip -n: exit 2" test "$(rc_of "$RR" unskip -n web)" = 2
check "extra argument to update rejected" test "$(rc_of "$RR" update web extra)" = 2
check "extra argument to list rejected" test "$(rc_of "$RR" list extra)" = 2
check "extra argument to status rejected" test "$(rc_of "$RR" status web extra)" = 2
check "adopt -n rejected, exit 2" test "$(rc_of "$RR" adopt web 1.0 -n)" = 2
check "adopt -n wrote no state" test ! -e "$T/state/web/installed"
check "rollback -n rejected" test "$(rc_of "$RR" rollback web -n)" = 2
check "bare relrotate exits 2" test "$(rc_of "$RR")" = 2
check "bare relrotate prints usage on stderr" bash -c "'$RR' 2>&1 >/dev/null | grep -q 'Usage: relrotate'"
check "relrotate help exits 0" test "$(rc_of "$RR" help)" = 0
check "options after the app still work (update web -n)" test "$(rc_of "$RR" update web -n)" = 0

section "app names"
cp "$T/etc/apps.d/web.conf" "$T/etc/apps.d/..conf"
cp "$T/etc/apps.d/web.conf" "$T/etc/apps.d/...conf"
check "app name . rejected" test "$(rc_of "$RR" update .)" = 2
check "app name .. rejected" test "$(rc_of "$RR" update ..)" = 2
check "app name .. did not chmod the parent of the state dir" bash -c "find '$T' -maxdepth 0 -perm 700 | grep -q ."
check "status .. rejected" test "$(rc_of "$RR" status ..)" = 2
check "status of a name with a slash rejected" test "$(rc_of "$RR" status ../etc)" = 2
rm -f "$T/etc/apps.d/..conf" "$T/etc/apps.d/...conf"

section "numeric settings"
for kv in HEALTH_RETRIES=0 HEALTH_RETRIES=x HEALTH_DELAY=abc HEALTH_DELAY= KEEP=0 KEEP=a1; do
    web_install_old; web_recipe minor api-digest; echo "${kv%%=*}='${kv#*=}'" >> "$T/etc/apps.d/web.conf"
    check "$kv rejected before anything runs, exit 2" test "$(rc_of "$RR" update web)" = 2
    check "$kv: nothing installed" test "$(readlink "$T/www/demo")" = "$T/www/demo-releases/1.2.3"
done

web_install_old; web_recipe minor api-digest; echo "HEALTH_DELAY=1s" >> "$T/etc/apps.d/web.conf"
check "HEALTH_DELAY=1s (a sleep duration) is accepted" test "$(rc_of "$RR" check web)" = 0
cp "$T/etc/apps.d/web.conf" "$T/etc/apps.d/_web.conf"; cp "$T/etc/apps.d/web.conf" "$T/etc/apps.d/.web.conf"
check "app name starting with _ is accepted" test "$(rc_of "$RR" check _web)" = 0
check "app name starting with . is rejected" test "$(rc_of "$RR" check .web)" = 2
rm -f "$T/etc/apps.d/_web.conf" "$T/etc/apps.d/.web.conf"; web_recipe minor api-digest

section "log escaping"
out="$(bash -c ". '$here/../lib/common.sh'; APP=web; log err msg=\$'x\nrelrotate level=err app=evil'" 2>&1)"
check "a newline in a value cannot forge a log line" test "$(wc -l <<<"$out")" = 1
check "newline is escaped as \\n" grep -q 'x\\nrelrotate' <<<"$out"
out="$(bash -c ". '$here/../lib/common.sh'; APP=web; log err msg='a\\nb'" 2>&1)"
check "a literal backslash-n is escaped, so it differs from a newline" grep -qF 'msg=a\\nb' <<<"$out"
out="$(bash -c ". '$here/../lib/common.sh'; APP=web; log err msg=\$'a\rb'" 2>&1)"
check "a carriage return is escaped too" bash -c "[[ '$out' != *$'\r'* ]]"
check "  as \\r" grep -qF 'msg=a\rb' <<<"$out"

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

section "failures before install: one alert per version and reason"
reset_logs; web_install_old; web_recipe minor api-digest
echo 'pre_update() { false; }' >> "$T/etc/apps.d/web.conf"
for i in 1 2 3; do "$RR" update web >/dev/null 2>&1 || true; done
check "the same failure three times: one alert" test "$(grep -c 'failed before install' "$T/log/mail")" = 1
check "  last-result is still written" grep -q '^failed 1.3.0 (pre_update hook failed), nothing changed' "$T/state/web/last-result"
check "  failed-notified holds version and reason" test "$(cat "$T/state/web/failed-notified")" = "1.3.0 pre_update hook failed"
web_recipe minor api-digest; echo 'post_extract() { false; }' >> "$T/etc/apps.d/web.conf"
"$RR" update web >/dev/null 2>&1 || true
check "a different reason: a second alert" test "$(grep -c 'failed before install' "$T/log/mail")" = 2
web_recipe minor api-digest
check "a successful update" "$RR" update web
check "  clears failed-notified" test ! -e "$T/state/web/failed-notified"
rm -rf "$T/www/demo-releases/1.3.0"; ln -sfn "$T/www/demo-releases/1.2.3" "$T/www/demo"; echo 1.2.3 > "$T/state/web/installed"
echo 'pre_update() { false; }' >> "$T/etc/apps.d/web.conf"
"$RR" update web >/dev/null 2>&1 || true
check "  so the same failure later alerts again" test "$(grep -c 'failed before install' "$T/log/mail")" = 3
reset_logs; web_install_old; web_recipe minor api-digest
echo 'pre_update() { kill -TERM $$; sleep 0.1; }' >> "$T/etc/apps.d/web.conf"
check "TERM before the flip exits 143" test "$(rc_of "$RR" update web)" = 143
check "  symlink unchanged" test "$(readlink "$T/www/demo")" = "$T/www/demo-releases/1.2.3"
check "  last-result says nothing changed" grep -q 'interrupted before install of 1.3.0, nothing changed' "$T/state/web/last-result"
check "  no incomplete marker" test ! -e "$T/state/web/incomplete"
check "  work dir cleaned up" bash -c "[[ -z \$(ls -d '$T'/state/web/work.* 2>/dev/null) ]]"
check "  one alert" test "$(grep -c 'INTERRUPTED before install' "$T/log/mail")" = 1
"$RR" update web >/dev/null 2>&1 || true
check "  none for the same interruption again" test "$(grep -c 'INTERRUPTED before install' "$T/log/mail")" = 1
check "  last-result is written each time" grep -q 'interrupted before install of 1.3.0, nothing changed' "$T/state/web/last-result"
reset_logs; web_install_old; web_recipe minor api-digest
jq '(.[] | select(.tag_name=="v1.3.0") | .assets[0].browser_download_url) = "file:///nonexistent/demo.tar.gz"' "$T/releases.json" > "$T/releases-gone.json"
STUB_RELEASES="$T/releases-gone.json" "$RR" update web >/dev/null 2>&1 || true
check "download fails: one alert" test "$(grep -c 'failed before install' "$T/log/mail")" = 1
STUB_RELEASES="$T/releases-bad.json" "$RR" update web >/dev/null 2>&1 || true
check "  the same version failing its checksum instead: a second alert" test "$(grep -c 'failed before install' "$T/log/mail")" = 2
STUB_RELEASES="$T/releases-bad.json" "$RR" update web >/dev/null 2>&1 || true
check "  the same mismatch again: none" test "$(grep -c 'failed before install' "$T/log/mail")" = 2
check "  last-result keeps its text" grep -q '^failed 1.3.0 (download/verification failed), nothing changed' "$T/state/web/last-result"

section "TERM after the flip"
reset_logs; web_install_old; web_recipe minor api-digest
echo 'post_flip() { kill -TERM $$; sleep 0.1; }' >> "$T/etc/apps.d/web.conf"
check "TERM after the flip exits 143" test "$(rc_of "$RR" update web)" = 143
check "TERM after the flip: incomplete names the old version" test "$(cat "$T/state/web/incomplete" 2>/dev/null)" = 1.2.3
check "TERM after the flip: last-result says so" grep -q 'interrupted while switching between 1.2.3 and 1.3.0; updates blocked until: relrotate rollback web' "$T/state/web/last-result"
check "TERM after the flip: mail sent" grep -q 'INTERRUPTED' "$T/log/mail"
check "TERM after the flip: installed still names the old version" test "$(cat "$T/state/web/installed" 2>/dev/null || echo 1.2.3)" = 1.2.3
web_recipe minor api-digest
check "update is blocked after the interrupt" test "$(rc_of "$RR" update web)" = 1
check "update stays blocked: symlink untouched" test "$(readlink "$T/www/demo")" = "$T/www/demo-releases/1.3.0"
check "rollback after the interrupt succeeds" test "$(rc_of "$RR" rollback web)" = 0
check "rollback restores the old version" test "$(readlink "$T/www/demo")" = "$T/www/demo-releases/1.2.3"
check "rollback clears the incomplete marker" test ! -e "$T/state/web/incomplete"

section "TERM during the flip, after the commit, during a rollback"
reset_logs; web_install_old; web_recipe minor api-digest
echo 'layout_symlink_flip() { kill -TERM $$; sleep 0.1; }' >> "$T/etc/apps.d/web.conf"   # simulates a signal inside the flip
"$RR" update web >/dev/null 2>&1 || true
check "TERM inside the flip leaves the incomplete marker" test "$(cat "$T/state/web/incomplete" 2>/dev/null)" = 1.2.3
reset_logs; web_install_old; web_recipe minor api-digest
# shellcheck disable=SC2016  # written into the recipe literally
echo 'notify() { [[ "$1" == updated* ]] || return 0; kill -TERM $$; sleep 0.1; }' >> "$T/etc/apps.d/web.conf"   # a signal during the success mail
check "TERM during the success mail exits 143" test "$(rc_of "$RR" update web)" = 143
check "  the recorded success is not overwritten" grep -q '^updated 1.2.3 -> 1.3.0$' "$T/state/web/last-result"
check "  no incomplete marker" test ! -e "$T/state/web/incomplete"
reset_logs; web_install_old; web_recipe minor api-digest; "$RR" update web >/dev/null 2>&1
echo 'on_rollback() { kill -TERM $$; sleep 0.1; }' >> "$T/etc/apps.d/web.conf"
check "TERM during a manual rollback exits 143" test "$(rc_of "$RR" rollback web)" = 143
check "  leaves the incomplete marker naming the target" test "$(cat "$T/state/web/incomplete" 2>/dev/null)" = 1.2.3
web_recipe minor api-digest
check "  rollback again finishes it" bash -c "'$RR' rollback web >/dev/null 2>&1 && test ! -e '$T/state/web/incomplete' && test \"\$(readlink '$T/www/demo')\" = '$T/www/demo-releases/1.2.3'"

section "unhealthy after a rollback is checked again"
reset_logs; web_install_old; web_recipe minor api-digest; "$RR" update web >/dev/null 2>&1
touch "$T/unhealthy"
check "rollback with a failing health check exits 1" test "$(rc_of "$RR" rollback web)" = 1
check "  unhealthy marker names 1.2.3" test "$(cat "$T/state/web/unhealthy" 2>/dev/null)" = 1.2.3
check "  state records 1.2.3 as installed, 1.3.0 skipped" test "$(cat "$T/state/web/installed"):$(cat "$T/state/web/skip")" = 1.2.3:1.3.0
check "  last-result says UNHEALTHY" grep -q UNHEALTHY "$T/state/web/last-result"
check "  mail sent" grep -q 'manual rollback' "$T/log/mail"
check "  status shows UNHEALTHY before last=" bash -c "'$RR' status web | sed 's/ last=.*//' | grep -q 'UNHEALTHY(1.2.3)'"
# Only 1.2.3 and the skipped 1.3.0 exist, so these runs have nothing to install.
releases_json | jq '[.[] | select(.tag_name == "v1.2.3" or .tag_name == "v1.3.0")]' > "$T/rel-nonew.json"
export STUB_RELEASES="$T/rel-nonew.json"
rm -f "$T/log/mail"
check "next run, still failing: exit 1" test "$(rc_of "$RR" update web)" = 1
check "  last-result says still UNHEALTHY, not ok" grep -q '^still UNHEALTHY: 1.2.3' "$T/state/web/last-result"
check "  a still-unhealthy run sends no mail" test ! -s "$T/log/mail"
echo '' > "$T/rel-empty2.json"
STUB_RELEASES="$T/rel-empty2.json" "$RR" update web >/dev/null 2>&1 || true
check "  a failed check while unhealthy is mailed" test "$(grep -c 'release check failed' "$T/log/mail")" = 1
"$RR" update web >/dev/null 2>&1 || true
check "  then a good check while still unhealthy: still UNHEALTHY recorded" grep -q '^still UNHEALTHY' "$T/state/web/last-result"
STUB_RELEASES="$T/rel-empty2.json" "$RR" update web >/dev/null 2>&1 || true
check "  a failure after a good check is a new episode: mailed again" test "$(grep -c 'release check failed' "$T/log/mail")" = 2
rm -f "$T/unhealthy" "$T/log/mail"
check "next run, health passes: exit 0" test "$(rc_of "$RR" update web)" = 0
check "  marker cleared, last-result says healthy again" bash -c "test ! -e '$T/state/web/unhealthy' && grep -q '^healthy again: 1.2.3' '$T/state/web/last-result'"
check "  recovery mailed" grep -q '1.2.3 healthy again' "$T/log/mail"
check "  then a plain run records ok" bash -c "'$RR' update web >/dev/null 2>&1 && grep -qx ok '$T/state/web/last-result'"
unset STUB_RELEASES
echo 1.2.3 > "$T/state/web/unhealthy"
check "adopt clears the unhealthy marker" bash -c "'$RR' adopt web 1.2.3 >/dev/null && test ! -e '$T/state/web/unhealthy'"
echo 'failed 1.3.0 (health check failed), ROLLBACK ALSO FAILED: switching back to 1.2.2 failed' > "$T/state/web/last-result"
check "adopt <app> <version> replaces a past failure in status" \
    bash -c "'$RR' adopt web 1.2.3 >/dev/null && s=\$('$RR' status web) && grep -q 'last=adopted 1.2.3 by hand (' <<<\"\$s\" && ! grep -q FAILED <<<\"\$s\""
web_recipe minor api-digest

section "automatic rollback that leaves the old version unhealthy"
reset_logs; web_install_old; web_recipe minor api-digest; touch "$T/unhealthy"
check "update fails" test "$(rc_of "$RR" update web)" = 1
check "  rolled back, old version marked unhealthy" bash -c "test \"\$(readlink '$T/www/demo')\" = '$T/www/demo-releases/1.2.3' && test \"\$(cat '$T/state/web/unhealthy')\" = 1.2.3"
rm -f "$T/unhealthy"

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

section "mail"
reset_logs; web_install_old; web_recipe minor api-digest
hn="$(readlink -f "$T/sysbin/hostname" 2>/dev/null || true)"
rm -f "$T/sysbin/hostname"
rc=0; "$RR" update web >/dev/null 2>&1 || rc=$?
[[ -z "$hn" ]] || ln -s "$hn" "$T/sysbin/hostname"
check "update succeeds without a hostname command (rc $rc)" test "$rc" = 0
check "mail is sent without a hostname command" grep -q 'updated 1.2.3 -> 1.3.0' "$T/log/mail"
reset_logs; web_install_old
out="$(RELROTATE_SENDMAIL=/nonexistent/sendmail "$RR" update web 2>&1 >/dev/null || true)"
check "MAIL_TO set but no sendmail is a warning" grep -q 'level=warning.*no sendmail' <<<"$out"
# An empty or unset MAIL_TO is the local root account, none turns mail off (#213).
for c in 'MAIL_TO=""' '# MAIL_TO unset'; do
    reset_logs; web_install_old; echo "$c" > "$T/etc/relrotate.conf"; "$RR" update web >/dev/null 2>&1 || true
    check "$c: the mail goes to root (#213)" grep -qx 'To: root' "$T/log/mail"
done
reset_logs; web_install_old; echo 'MAIL_TO=none' > "$T/etc/relrotate.conf"
rc=0; "$RR" update web >/dev/null 2>&1 || rc=$?
check "MAIL_TO=none, policy each: the update succeeds, no mail (#213)" bash -c "[[ $rc == 0 && ! -e '$T/log/mail' ]]"
echo 'MAIL_TO=root@example.net' > "$T/etc/relrotate.conf"

section "update-all"
rm -rf "$T/etc2" "$T/state/a1" "$T/state/a2"; mkdir -p "$T/etc2/apps.d"
reset_logs; web_install_old; web_recipe minor api-digest
cp "$T/etc/apps.d/web.conf" "$T/etc2/apps.d/a1.conf"
cp "$T/etc/apps.d/web.conf" "$T/etc2/apps.d/a2.conf"
echo 'pre_update() { cat >/dev/null; }' >> "$T/etc2/apps.d/a1.conf"
RELROTATE_CONF_DIR="$T/etc2" "$RR" update-all >/dev/null 2>&1 || true
check "update-all: a1 updated" test "$(readlink "$T/www/demo")" = "$T/www/demo-releases/1.3.0"
check "update-all: a hook reading stdin does not eat the app list (a2 ran)" test -s "$T/state/a2/last-check"
rm -rf "$T/etc2" "$T/state/a1" "$T/state/a2"

section "adopt takes the lock"
web_install_old; web_recipe minor api-digest; mkdir -p "$T/state/web"
# The test shell holds the lock, as a running update would: relrotate opens
# its own descriptor on the file, so its flock -n is refused.
exec 8>"$T/state/web/lock"; flock 8
check "adopt refused while update holds the lock" test "$(rc_of "$RR" adopt web 1.2.3)" = 1
exec 8>&-
check "adopt works when the lock is free" test "$(rc_of "$RR" adopt web 1.2.3)" = 0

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
check "  last-result: health check failed" grep -q 'health check failed' "$T/state/web/last-result"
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

section "chat notifications"
printf 'https://discord.example/api/webhooks/1/DSECRET\n' > "$T/etc/discord.url"
printf 'TGSECRET\n-100123\n' > "$T/etc/tg"
printf 'https://ntfy.example/NSECRET\n' > "$T/etc/ntfy.url"
printf 'http://127.0.0.1:8099/hook/WSECRET\n' > "$T/etc/hook.url"
cat > "$T/etc/relrotate.conf" <<EOF
MAIL_TO=root@example.net
NOTIFY=(discord:$T/etc/discord.url telegram:$T/etc/tg ntfy:$T/etc/ntfy.url webhook:$T/etc/hook.url)
EOF
reset_logs; web_install_old; web_recipe minor api-digest
rc=0; out="$("$RR" update web 2>&1)" || rc=$?
check "update with NOTIFY destinations succeeds" test "$rc" = 0
check "discord URL handed to curl on stdin" grep -qF 'url = "https://discord.example/api/webhooks/1/DSECRET"' "$T/log/curl-config"
check "telegram bot URL built from the file" grep -qF 'url = "https://api.telegram.org/botTGSECRET/sendMessage"' "$T/log/curl-config"
check "ntfy and a local http webhook too" bash -c "grep -qF 'https://ntfy.example/NSECRET' '$T/log/curl-config' && grep -qF 'http://127.0.0.1:8099/hook/WSECRET' '$T/log/curl-config'"
check "no secret on a curl command line" bash -c "! grep -qE 'DSECRET|TGSECRET|NSECRET|WSECRET' '$T/log/curl'"
# shellcheck disable=SC2016  # $1 expands in the inner shell
check "no secret in the log" bash -c '! grep -qE "DSECRET|TGSECRET|NSECRET|WSECRET" <<<"$1"' _ "$out"
check "discord gets the message as content" grep -qE '^\{"content":"\[relrotate\] [^ ]+ web: updated 1.2.3 -> 1.3.0' "$T/log/bodies"
check "discord mentions are disabled" grep -qF '"allowed_mentions":{"parse":[]}' "$T/log/bodies"
check "telegram gets the chat id" grep -qF '"chat_id":"-100123"' "$T/log/bodies"
check "ntfy gets a Title header, from the config on stdin" grep -qE '^header = "Title: \[relrotate\] [^ ]+ web: updated 1.2.3 -> 1.3.0' "$T/log/curl-config"
check "  and no Title on the curl command line" bash -c "! grep -q Title '$T/log/curl'"
check "webhook gets JSON with host, app and title" grep -qE '"source":"relrotate","host":"[^"]+","app":"web","title":"[^"]+ web: updated 1.2.3 -> 1.3.0"' "$T/log/bodies"
check "https only for https destinations" bash -c "grep -m1 'application/json' '$T/log/curl' | grep -qF -- '--proto =https --proto-redir =https'"
check "http allowed for an http destination" grep -qF -- '--proto =http,https' "$T/log/curl"
check "mail still sent" grep -q 'updated 1.2.3 -> 1.3.0' "$T/log/mail"
reset_logs; web_install_old; touch "$T/fail-notify"
rc=0; out="$("$RR" update web 2>&1)" || rc=$?
check "a destination that fails does not fail the update" test "$rc" = 0
check "  it is a warning" grep -q 'level=warning.*sending notification failed' <<<"$out"
printf 'MAIL_TO=""\nNOTIFY=(discord:%s)\n' "$T/etc/nonexistent" > "$T/etc/relrotate.conf"
reset_logs; web_install_old
out="$("$RR" update web 2>&1)" || true
check "an unreadable destination file is a warning" grep -q 'level=warning.*not readable' <<<"$out"
printf 'ftp://x.example/\n' > "$T/etc/ftp.url"
printf 'NOTIFY=(webhook:%s)\n' "$T/etc/ftp.url" > "$T/etc/relrotate.conf"
reset_logs; web_install_old
out="$("$RR" update web 2>&1)" || true
check "a non-http(s) URL is refused" grep -q 'notify URL must be http' <<<"$out"
printf 'http://discord.example/api/webhooks/1/DSECRET\n' > "$T/etc/discord-http.url"
printf 'NOTIFY=(discord:%s)\n' "$T/etc/discord-http.url" > "$T/etc/relrotate.conf"
reset_logs; web_install_old
out="$("$RR" update web 2>&1)" || true
check "http:// is refused for discord (it carries the secret)" bash -c "grep -q 'notify URL must be https' <<<\"\$1\" && ! grep -q DSECRET '$T/log/curl-config' 2>/dev/null" _ "$out"
printf 'NOTIFY=(slack:/etc/x)\n' > "$T/etc/relrotate.conf"
check "an unknown NOTIFY kind is a config error" test "$(rc_of "$RR" status)" = 2
printf 'NOTIFY=(discord:relative.url)\n' > "$T/etc/relrotate.conf"
check "a relative NOTIFY file is a config error" test "$(rc_of "$RR" status)" = 2
long="$(printf 'x%.0s' {1..3000})"
reset_logs
bash -c ". '$here/../lib/common.sh'; . '$here/../lib/source.sh'; . '$here/../lib/notify.sh'; CURL='$T/bin/curl'; APP=u
    send_chat discord '$T/etc/discord.url' title '$long'" >/dev/null 2>&1
check "a long message is cut below Discord's 2000 characters" \
    bash -c "c=\$(grep -o '\"content\":\"[^\"]*\"' '$T/log/bodies'); (( \${#c} < 2000 )) && grep -qF 'cut; see relrotate status' <<<\"\$c\""
printf 'https://ntfy.example/t\n' > "$T/etc/ntfy2.url"; reset_logs
bash -c ". '$here/../lib/common.sh'; . '$here/../lib/source.sh'; . '$here/../lib/notify.sh'; CURL='$T/bin/curl'; APP=u
    send_chat ntfy '$T/etc/ntfy2.url' title '$long$long'" >/dev/null 2>&1
check "a long ntfy body is cut below its 4096 bytes" \
    bash -c "l=\$(tr '\n' ' ' < '$T/log/bodies'); (( \${#l} < 4000 )) && grep -qF 'cut; see relrotate status' <<<\"\$l\""

section "notify adapters and policy"
# Each adapter builds its payload; the secret never leaves via the arguments.
nt() { bash -c ". '$here/../lib/common.sh'; . '$here/../lib/source.sh'; . '$here/../lib/notify.sh'; . '$here/../lib/spool.sh'; CURL='$T/bin/curl'; APP=a
    host_name() { echo h; }; x() { local s; printf -v s '%*s' \$1; printf '%s' \"\${s// /x}\"; }; $1" 2>&1; }
printf 'https://d.example/SECRETD\n' > "$T/etc/n-d"; printf 'TOKT\n42\n' > "$T/etc/n-t"
printf 'https://n.example/SECRETN\n' > "$T/etc/n-n"; printf 'http://10.0.0.1/SECRETW\n' > "$T/etc/n-w"
check "discord payload" test "$(nt "notify_discord '$T/etc/n-d' ti bo; printf '%s %s' \"\$NOTIFY_URL\" \"\$NOTIFY_DATA\"")" = \
    'https://d.example/SECRETD {"content":"[relrotate] ti\nbo","allowed_mentions":{"parse":[]}}'
check "telegram payload" test "$(nt "notify_telegram '$T/etc/n-t' ti bo; printf '%s %s' \"\$NOTIFY_URL\" \"\$NOTIFY_DATA\"")" = \
    'https://api.telegram.org/botTOKT/sendMessage {"chat_id":"42","text":"[relrotate] ti\nbo","disable_web_page_preview":true}'
check "ntfy payload: plain body, Title header" test "$(nt "notify_ntfy '$T/etc/n-n' ti bo; printf '%s|%s|%s|%s' \"\$NOTIFY_URL\" \"\$NOTIFY_DATA\" \"\$NOTIFY_CTYPE\" \"\${NOTIFY_HDR[*]}\"")" = \
    'https://n.example/SECRETN|bo|text/plain; charset=utf-8|-H Title: [relrotate] ti'
check "webhook payload" test "$(nt "notify_webhook '$T/etc/n-w' ti bo; printf '%s %s' \"\$NOTIFY_URL\" \"\$NOTIFY_DATA\"")" = \
    'http://10.0.0.1/SECRETW {"source":"relrotate","host":"h","app":"a","title":"ti","body":"bo"}'
# the cut marker adds 28 characters ("\n[cut; see relrotate status]")
check "discord text: 1900 stays, 1901 is cut to 1898" test "$(nt "notify_discord '$T/etc/n-d' ti \"\$(x 1885)\"; jq -r .content <<<\"\$NOTIFY_DATA\" | wc -c")" = 1901 \
    -a "$(nt "notify_discord '$T/etc/n-d' ti \"\$(x 1886)\"; jq -r .content <<<\"\$NOTIFY_DATA\" | wc -c")" = 1899
check "telegram text is cut like discord" test "$(nt "notify_telegram '$T/etc/n-t' ti \"\$(x 3000)\"; jq -r .text <<<\"\$NOTIFY_DATA\" | wc -c")" = 1899
check "ntfy body: 3500 stays, 3501 is cut to 3470 plus marker" test "$(nt "notify_ntfy '$T/etc/n-n' ti \"\$(x 3500)\"; echo \${#NOTIFY_DATA}")" = 3500 \
    -a "$(nt "notify_ntfy '$T/etc/n-n' ti \"\$(x 3501)\"; echo \${#NOTIFY_DATA}")" = 3498
check "webhook body: 60000 stays, 60001 is cut to 59970 plus marker" test "$(nt "notify_webhook '$T/etc/n-w' ti \"\$(x 60000)\"; jq -r '.body|length' <<<\"\$NOTIFY_DATA\"")" = 60000 \
    -a "$(nt "notify_webhook '$T/etc/n-w' ti \"\$(x 60001)\"; jq -r '.body|length' <<<\"\$NOTIFY_DATA\"")" = 59998
reset_logs
nt "send_chat discord '$T/etc/n-d' ti bo; send_chat telegram '$T/etc/n-t' ti bo; send_chat ntfy '$T/etc/n-n' ti bo; send_chat webhook '$T/etc/n-w' ti bo" >/dev/null
check "send_chat: all four kinds reach curl, webhook over http too" test "$(grep -c -- '--config -' "$T/log/curl")" = 4 -a "$(grep -c 'url = ' "$T/log/curl-config")" = 4
check "send_chat: no secret in the curl arguments" bash -c "! grep -qE 'SECRET|TOKT' '$T/log/curl'"
check "send_chat: --proto =http,https for the http webhook only" test "$(grep -c -- '--proto =http,https' "$T/log/curl")" = 1
reset_logs
check "webhook: http:// is accepted" test "$(nt "send_chat webhook '$T/etc/n-w' ti bo && echo ok" 2>/dev/null)" = ok
check "send_chat leaves no URL, token or text behind in the shell" test "$(nt "send_chat webhook '$T/etc/n-w' ti bo; send_chat telegram '$T/etc/n-t' ti bo; echo \"[\${NOTIFY_URL:-}\${NOTIFY_DATA:-}\${NOTIFY_TEXT:-}]\"" 2>/dev/null)" = '[]'
printf 'http://d.example/SECRETD\n' > "$T/etc/n-dh"; printf 'http://n.example/SECRETN\n' > "$T/etc/n-nh"
for k in discord ntfy; do
    reset_logs
    out="$(nt "send_chat $k '$T/etc/n-${k::1}h' ti bo || echo refused")"
    check "$k: http:// is refused, nothing sent, no secret in the message" bash -c "grep -q 'notify URL must be https' <<<\"\$1\" && grep -q refused <<<\"\$1\" && ! grep -q SECRET <<<\"\$1\" && test ! -e '$T/log/curl'" _ "$out"
done
# The payload goes to curl on stdin, not in its arguments, byte for byte.
printf 'a "q" \\ back\nline2\ttab \303\251 \342\202\254 PAYLOADWORD\n' > "$T/nasty"
rm -f "$T/body-expect"
for k in discord telegram ntfy webhook; do
    reset_logs
    nt "B=\"\$(cat '$T/nasty'; printf x)\"; B=\"\${B%x}\"; notify_$k '$T/etc/n-${k::1}' ti \"\$B\"; printf '%s' \"\$NOTIFY_DATA\" > '$T/body-expect'; send_chat $k '$T/etc/n-${k::1}' ti \"\$B\"" >/dev/null
    check "$k: the bytes curl is given as the body are the payload's" cmp -s "$T/body-expect" "$T/log/body-last"
    [[ "$k" != ntfy ]] || check "ntfy: the Title header is in the config, not in the arguments" bash -c "grep -qxF 'header = \"Title: [relrotate] ti\"' '$T/log/curl-config' && ! grep -q Title '$T/log/curl'"
    [[ "$k" != ntfy ]] || check "ntfy: the plain body is the message as it was, quote, backslash, newlines, tab, non-ASCII" cmp -s "$T/nasty" "$T/log/body-last"
    check "$k: no payload text and no chat id in the curl arguments" bash -c "! grep -qE 'PAYLOADWORD|chat_id|content|\"42\"|data-raw' '$T/log/curl'"
done
reset_logs
nt "timeout() { echo \"\$1\" >> '$T/log/timeout'; shift; \"\$@\"; }; MAIL_TO=a@b SENDMAIL='$T/bin/sendmail'; send_chat discord '$T/etc/n-d' ti bo; send_mail ti bo f" >/dev/null
check "a chat send and a mail send each get 20 s" test "$(tr '\n' ' ' < "$T/log/timeout")" = "20 20 "
check "curl's own limits stay inside it" bash -c "grep -q -- '--connect-timeout 10 --max-time 18' '$T/log/curl'"
# The policy is decided in one place: notify and update-all both ask it.
pol() { nt "NOTIFY_POLICY=$1; deliver() { echo \"deliver:\$2\"; }; spool_append() { echo \"queue:\$2\"; }; notify s1 b info; notify s2 b alert" 2>/dev/null | grep -E '^(deliver|queue)' | tr '\n' ' '; }
check "policy each: both sent" test "$(pol each)" = "deliver:b deliver:b "
check "policy failures: info queued, alert sent" test "$(pol failures)" = "queue:s1 deliver:b "
check "policy digest: both queued" test "$(pol digest)" = "queue:s1 queue:s2 "
check "update-all runs a digest unless policy is each" test "$(nt "NOTIFY_POLICY=each; notify_digest_wanted && echo y; NOTIFY_POLICY=failures; notify_digest_wanted && echo y")" = y
# A queue that cannot be written: full filesystem (the open works, the write fails), or no line to write.
unq() { nt "NOTIFY_POLICY=digest; deliver() { echo \"deliver:\$2\"; }; $1; notify s b alert"; }
out="$(unq 'spool_file() { echo /dev/full; }')"
check "digest, the queue write fails: sent at once, and logged" bash -c "grep -qx deliver:b <<<\"\$1\" && grep -q 'level=warning.*could not queue' <<<\"\$1\"" _ "$out"
check "digest, the queue line cannot be built: sent at once" grep -qx deliver:b <<<"$(unq 'jq() { return 1; }')"
echo 'MAIL_TO=root@example.net' > "$T/etc/relrotate.conf"

section "NOTIFY_POLICY and the summary"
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

section "spool module"
# sp SCRIPT: only common.sh and spool.sh, errexit off (as under update-all), in a state dir of its own.
sp() { bash -c "set -uo pipefail; . '$here/../lib/common.sh'; . '$here/../lib/spool.sh'; STATE_ROOT='$T/sp'; APP=u; cd '$T/sp'; $1" 2>/dev/null; }
sp_fresh() { rm -rf "$T/sp"; mkdir -p "$T/sp"; }
sp_fresh
# shellcheck disable=SC2016  # expands in the child shell
check "append, claim: the queue moves into the batch" test "$(sp 'spool_append info s1 b1 && spool_append alert s2 b2 && spool_claim; echo "$?:$SPOOL_N:$(wc -c < .outbox):$(head -n1 .outbox.batch):$(spool_pending mail | jq -r .subject | tr "\n" " ")"')" = "0:2:0:--:s1 s2 "
# shellcheck disable=SC2016
check "ack: only that destination moves on, and the count is in the batch" test "$(sp 'spool_claim && spool_ack "discord:/a b" 1 && spool_claim; echo "$?:$SPOOL_N:$(spool_pending "discord:/a b" | jq -r .subject):$(spool_pending mail | wc -l):$(head -n1 .outbox.batch)"')" = "0:2:s2:2:1 discord:/a b"
# shellcheck disable=SC2016
check "claim again: new events join behind the counts" test "$(sp 'spool_append info s3 b && spool_claim; echo "$SPOOL_N:$(spool_pending "discord:/a b" | jq -r .subject | tr "\n" " ")"')" = "3:s2 s3 "
# shellcheck disable=SC2016
check "finish: kept, rc 1, while a destination lacks events" test "$(sp 'spool_claim && spool_ack mail 3 && { spool_finish mail "discord:/a b"; echo "$?:$(spool_events | wc -l)"; }')" = "1:3"
# shellcheck disable=SC2016
check "finish: removed once every current one has all, with nothing left over" test "$(sp 'spool_claim && spool_ack "discord:/a b" 3 && { spool_finish mail "discord:/a b"; echo "$?:$(compgen -G ".outbox*" | tr "\n" " ")"; }')" = "0:.outbox "
sp_fresh
# shellcheck disable=SC2016
check "finish: a trim lowers the counts with the lines, in one write" test "$(sp 'DIGEST_KEEP=2; for i in 1 2 3 4; do spool_append info s$i b; done; spool_claim && spool_ack a 3 && spool_ack b 1 && { spool_finish a b; spool_claim; echo "$SPOOL_N:${SPOOL_GOT[a]}:${SPOOL_GOT[b]}:$(spool_pending b | jq -r .subject | tr "\n" " ")"; }')" = "2:1:0:s3 s4 "
sp_fresh
# shellcheck disable=SC2016
check "ack that cannot be saved: rc 1, the batch as it was, no tmp file left" test "$(sp 'spool_append info s1 b && spool_claim && cp .outbox.batch before && ln -s /dev/full .outbox.batch.tmp && { spool_ack mail 1; echo "$?:$(cmp .outbox.batch before && echo same):$(compgen -G ".*.tmp")"; }')" = "1:same:"
sp_fresh
# shellcheck disable=SC2016
check "a batch without the -- line is unreadable, not empty: kept, the queue untouched" test "$(sp 'spool_append info s1 b; echo junk > .outbox.batch; spool_claim; echo "$?:$SPOOL_ERR:$(cat .outbox.batch):$(wc -l < .outbox)"')" = "2:batch:junk:1"
sp_fresh
# shellcheck disable=SC2016
check "claim while another holds the lock: busy" test "$(flock "$T/sp/.digest.lock" bash -c ". '$here/../lib/common.sh'; . '$here/../lib/spool.sh'; STATE_ROOT='$T/sp'; spool_claim; echo \"\$?:\$SPOOL_ERR\"")" = 2:busy
rm -rf "$T/sp"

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

section "hold / unhold"
reset_logs; web_install_old; web_recipe minor api-digest
check "hold" "$RR" hold web "db migration"
check "a held update changes nothing and exits 0" \
    bash -c "'$RR' update web 2>/dev/null && test \"\$(readlink '$T/www/demo')\" = '$T/www/demo-releases/1.2.3'"
check "  no release check while held" bash -c "! grep -q api.github.com '$T/log/curl' 2>/dev/null"
check "  status shows HELD with the reason" bash -c "'$RR' status web | grep -q 'HELD(db migration (since '"
check "  check says held" bash -c "'$RR' check web 2>/dev/null | grep -q '^held *db migration'"
check "hold has no --dry-run" test "$(rc_of "$RR" hold web -n)" = 2
check "unhold" "$RR" unhold web
check "  updates run again" bash -c "'$RR' update web 2>/dev/null && test \"\$(readlink '$T/www/demo')\" = '$T/www/demo-releases/1.3.0'"
check "unhold when not held says so" bash -c "'$RR' unhold web | grep -q 'not held'"
check "hold an unknown app fails" test "$(rc_of "$RR" hold nosuch)" = 2

section "enable / disable"
reset_logs
check "enable turns the app's timer on" bash -c "'$RR' enable web >/dev/null && grep -qx 'systemctl enable --now relrotate@web.timer' '$T/log/systemctl'"
check "disable turns it off" bash -c "'$RR' disable web >/dev/null && grep -qx 'systemctl disable --now relrotate@web.timer' '$T/log/systemctl'"
touch "$T/fail-enable"
check "a failing systemctl exits 1" test "$(rc_of "$RR" enable web)" = 1
rm -f "$T/fail-enable"
reset_logs
check "enable an unknown app exits 2" test "$(rc_of "$RR" enable nosuch)" = 2
check "  and systemctl is not called" test ! -e "$T/log/systemctl"
check "enable has no --dry-run" test "$(rc_of "$RR" enable web -n)" = 2
check "enable without an app exits 2" test "$(rc_of "$RR" enable)" = 2
check "enable says nothing about notifications when MAIL_TO is set" bash -c "! '$RR' enable web | grep -q 'journal only'"
cp "$T/etc/relrotate.conf" "$T/etc/relrotate.conf.bak"; : > "$T/etc/relrotate.conf"
check "  nor with the root default (#213)" bash -c "! '$RR' enable web | grep -q 'journal only'"
echo 'MAIL_TO=none' > "$T/etc/relrotate.conf"
check "enable with MAIL_TO=none and no NOTIFY points at relrotate.conf" bash -c "'$RR' enable web | grep -q 'journal only.*MAIL_TO or NOTIFY in $T/etc/relrotate.conf'"
check "  disable does not" bash -c "! '$RR' disable web | grep -q 'journal only'"
mv "$T/etc/relrotate.conf.bak" "$T/etc/relrotate.conf"

section "setup"
rm -f "$T/etc/discord.url"
cp "$T/etc/relrotate.conf" "$T/etc/relrotate.conf.bak"
check "setup with notifications already set says so" bash -c "'$RR' setup </dev/null | grep -q 'already set'"
check "  and changes nothing" cmp -s "$T/etc/relrotate.conf" "$T/etc/relrotate.conf.bak"
printf '# top\nMAIL_TO=""\nNOTIFY=()\n# end\n' > "$T/etc/relrotate.conf"; cp "$T/etc/relrotate.conf" "$T/etc/empty.conf"
check "setup asks when mail goes to root only by default, and says so (#213)" bash -c "out=\$('$RR' setup </dev/null) && grep -q 'root account by default' <<<\"\$out\" && ! grep -q 'already set' <<<\"\$out\""
check "setup at end of input changes nothing" bash -c "'$RR' setup </dev/null >/dev/null && cmp -s '$T/etc/relrotate.conf' '$T/etc/empty.conf'"
check "setup answered no twice changes nothing" bash -c "printf 'n\n\n' | '$RR' setup >/dev/null && cmp -s '$T/etc/relrotate.conf' '$T/etc/empty.conf'"
check "setup refuses a URL that is not https (exit 2)" test "$(printf 'n\ny\ndiscord\nhttp://x.example/hook\n' | rc_of "$RR" setup)" = 2
check "  and writes no URL file" test ! -e "$T/etc/discord.url"
check "setup refuses an unknown kind (exit 2)" test "$(printf 'n\ny\nslack\n' | rc_of "$RR" setup)" = 2
check "setup refuses a bad mail address (exit 2)" test "$(printf 'y\nroot example\n' | rc_of "$RR" setup)" = 2
check "  the config is still untouched" cmp -s "$T/etc/relrotate.conf" "$T/etc/empty.conf"
check "setup does not print the URL" bash -c "! printf 'n\ny\nwebhook\nhttps://hook.example/s3cret\n' | '$RR' setup 2>&1 | grep -q s3cret"
cp "$T/etc/empty.conf" "$T/etc/relrotate.conf"; rm -f "$T/etc/webhook.url"
echo old > "$T/etc/discord.url"; chmod 644 "$T/etc/discord.url"   # a leftover, loose file
check "setup with mail and discord" bash -c "printf 'y\nops@example.net\ny\n\nhttps://discord.example/api/webhooks/1/tok\n' | '$RR' setup >/dev/null"
check "  MAIL_TO written in place" bash -c "sed -n 2p '$T/etc/relrotate.conf' | grep -qx 'MAIL_TO=\"ops@example.net\"'"
check "  NOTIFY written in place" bash -c "sed -n 3p '$T/etc/relrotate.conf' | grep -qx 'NOTIFY=(discord:$T/etc/discord.url)'"
check "  other lines kept" bash -c "test \"\$(sed -n '1p;4p' '$T/etc/relrotate.conf' | tr '\n' ' ')\" = '# top # end '"
check "  URL file holds the URL, mode 600" bash -c "test \"\$(cat '$T/etc/discord.url')\" = https://discord.example/api/webhooks/1/tok && test \"\$(stat -c %a '$T/etc/discord.url')\" = 600"
check "  doctor accepts the result" bash -c "'$RR' doctor web 2>&1 | grep -q 'ok    discord destination file readable'"
check "setup has no --dry-run" test "$(rc_of "$RR" setup -n)" = 2
rm -f "$T/etc/discord.url" "$T/etc/webhook.url" "$T/etc/empty.conf"; mv "$T/etc/relrotate.conf.bak" "$T/etc/relrotate.conf"

section "large release list"
# headscale's list is 2.5 MB; a per-character bash rewrite of it took minutes.
jq '.[0].body = ("release notes line with words\n" * 85000)' "$T/releases.json" > "$T/releases-big.json"
check "check finishes on a 2.5 MB release list" \
    bash -c "STUB_RELEASES='$T/releases-big.json' timeout 30 '$RR' check web 2>/dev/null | grep -q '^newest'"

section "doctor says whether backups are taken"
web_recipe minor api-digest
check "no backup hook: doctor says so" bash -c "'$RR' doctor web 2>&1 | grep -q 'note  no backup hook: updates take no backup'"
echo "pre_update() { backup_sqlite '$T/none.db' db; }" >> "$T/etc/apps.d/web.conf"
check "backup hook: doctor says a backup runs and how to turn it off" \
    bash -c "'$RR' doctor web 2>&1 | grep -q 'note  a hook takes a backup before every update, to .*remove the hook'"
web_recipe minor api-digest

section "status --json"
reset_logs; web_install_old; web_recipe minor api-digest; "$RR" update web >/dev/null 2>&1
out="$("$RR" status --json)"
check "status --json is one JSON array" jq -e 'type == "array" and length >= 1' <<<"$out"
check "  with the fields of each app" jq -e '.[] | select(.app == "web") | .installed == "1.3.0" and .previous == "1.2.3" and .held == null and (.last_result | startswith("updated"))' <<<"$out"
check "  for one app" bash -c "'$RR' status web --json | jq -e 'length == 1 and .[0].app == \"web\"' >/dev/null"
check "--json is refused for other commands" test "$(rc_of "$RR" list --json)" = 2
check "text status keeps its columns" bash -c "'$RR' status web | grep -qE '^web {14}installed=1\.3\.0 {8}previous=1\.2\.3 {8}last-check=[^ ]+ +last=updated 1\.2\.3 -> 1\.3\.0$'"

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
        gpg)            extra="GPG_SIG_ASSET=demo.sig"; need="demo.sig" ;;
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

section "version comparison"
tags_release() {   # tag...: releases carrying a demo-<version>.tar.gz asset each
    local t v u
    local -a rs=()
    for t in "$@"; do
        v="${t#v}"; u="${TAGS_URL:-file://$T/assets/demo-1.2.4.tar.gz}"
        rs+=("$(jq -n --arg t "$t" --arg n "demo-$v.tar.gz" --arg u "$u" '{tag_name:$t,prerelease:false,draft:false,assets:[{name:$n,browser_download_url:$u}]}')")
    done
    ( IFS=,; echo "[${rs[*]}]" ) > "$T/rel-tags.json"
}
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

section "container image digests"
cat > "$T/etc/apps.d/ctr.conf" <<EOF
SOURCE=github:example/demo
POLICY=minor
LAYOUT=container
QUADLET=$T/quadlet/demo.container
IMAGE='ghcr.io/example/demo:\${TAG}'
SERVICE=demo.service
HEALTH_RETRIES=1
HEALTH_DELAY=0
EOF
ctr_fresh() { reset_logs; rm -rf "$T/state/ctr"; printf '[Container]\nImage=ghcr.io/example/demo:v1.2.3\n' > "$T/quadlet/demo.container"; }
dig() { printf 'sha256:%s' "$(printf '%s' "$1" | sha256sum | cut -c1-64)"; }
d123="$(dig ghcr.io/example/demo:v1.2.3)"
ctr_fresh
check "update records the digest of the image it replaces" \
    bash -c "'$RR' update ctr 2>/dev/null && grep -qx '$d123' '$T/state/ctr'/quadlet.1.2.3.*.digest"
check "rollback points the tag back at that exact image" \
    bash -c "'$RR' rollback ctr 2>/dev/null && grep -qF 'tag ghcr.io/example/demo@$d123 ghcr.io/example/demo:v1.2.3' '$T/log/podman'"
ctr_fresh; "$RR" update ctr >/dev/null 2>&1; touch "$T/image-gone"
rc=0; out="$("$RR" rollback ctr 2>&1)" || rc=$?
check "an image that is gone everywhere: rollback still succeeds" test "$rc" = 0
check "  with a warning" grep -q 'level=warning.*could not point the tag back' <<<"$out"
ctr_fresh; touch "$T/no-digest"
check "no digest available: update still works" "$RR" update ctr
check "  and records none" bash -c "! ls '$T/state/ctr'/quadlet.*.digest 2>/dev/null"
ctr_fresh; echo PIN_DIGEST=yes >> "$T/etc/apps.d/ctr.conf"
check "PIN_DIGEST=yes: update succeeds" "$RR" update ctr
check "  Image= names tag and digest" grep -qx "Image=ghcr.io/example/demo:v1.3.0@$(dig ghcr.io/example/demo:v1.3.0+pulled)" "$T/quadlet/demo.container"
rm -f "$T/state/ctr/installed"
check "  the version is still read from the tag" bash -c "'$RR' check ctr 2>/dev/null | grep -q 'installed *1.3.0'"
ctr_fresh; touch "$T/no-digest"
check "PIN_DIGEST=yes without a digest fails before install" bash -c "! '$RR' update ctr 2>/dev/null && grep -qx 'Image=ghcr.io/example/demo:v1.2.3' '$T/quadlet/demo.container'"
sed -i 's/^PIN_DIGEST=yes/PIN_DIGEST=maybe/' "$T/etc/apps.d/ctr.conf"
check "PIN_DIGEST must be yes or no" test "$(rc_of "$RR" check ctr)" = 2
sed -i '/^PIN_DIGEST=/d' "$T/etc/apps.d/ctr.conf"
ctr_fresh; sed -i 's/^Image=.*/Image=ghcr.io\/example\/demo:latest/' "$T/quadlet/demo.container"
sed "s/^IMAGE=.*/IMAGE='ghcr.io\/example\/demo:latest'/" "$T/etc/apps.d/ctr.conf" > "$T/etc/apps.d/ctrl.conf"
rm -rf "$T/state/ctrl"; "$RR" adopt ctrl 1.2.3 >/dev/null
check "a tag that does not change (latest): the digest is read before the pull" \
    bash -c "'$RR' update ctrl 2>/dev/null && grep -qx '$(dig ghcr.io/example/demo:latest)' '$T/state/ctrl'/quadlet.1.2.3.*.digest"
rm -rf "$T/state/ctrl" "$T/etc/apps.d/ctrl.conf"
repo_of() { bash -c ". '$here/../lib/common.sh'; . '$here/../lib/layout-container.sh'; image_repo '$1'"; }
check "image_repo drops the tag" test "$(repo_of reg.example:5000/a/b:v1)" = reg.example:5000/a/b
check "image_repo keeps a registry port when there is no tag" test "$(repo_of reg.example:5000/a/b)" = reg.example:5000/a/b

section "container: quadlet on another version than recorded (killed after the flip)"
ctr_fresh; "$RR" update ctr >/dev/null 2>&1
echo 1.2.3 > "$T/state/ctr/installed"   # the run died before "installed" was written
cp "$T"/state/ctr/quadlet.1.2.3.*.bak "$T/bak.before"; ls "$T"/state/ctr/quadlet.1.2.3.*.digest > "$T/dig.list"
rm -f "$T/log/podman"
rc=0; out="$("$RR" update ctr 2>&1)" || rc=$?
check "quadlet on v1.3.0, installed 1.2.3: update exits 1" test "$rc" = 1
check "  names the tag found and the recorded version, advises adopt" grep -q 'tag v1.3.0 is not the recorded version 1.2.3.*relrotate adopt ctr 1.3.0' <<<"$out"
check "  says where the backup is to go back" grep -q 'restore .*demo.container from .*quadlet.1.2.3' <<<"$out"
check "  the 1.2.3 backup is unchanged" test "$(sha "$T/bak.before")" = "$(sha "$T"/state/ctr/quadlet.1.2.3.*.bak)"
check "  nothing was pulled" bash -c "! grep -q pull '$T/log/podman' 2>/dev/null"
check "  recorded as failed before install" grep -q 'nothing changed' "$T/state/ctr/last-result"
ctr_fresh; printf '[Container]\nImage=ghcr.io/example/demo:v1.2.3 \r\n' > "$T/quadlet/demo.container"
check "Image= with trailing space and CR: the guard does not refuse" bash -c "'$RR' update ctr 2>/dev/null && grep -q '^Image=ghcr.io/example/demo:v1.3.0\$' '$T/quadlet/demo.container'"
ctr_fresh; printf '[Container]\nImage=ghcr.io/example/demo@sha256:%064d\n' 7 > "$T/quadlet/demo.container"; "$RR" adopt ctr 1.2.3 >/dev/null
check "digest-only Image= (no tag): the guard does not refuse" bash -c "'$RR' update ctr 2>/dev/null && grep -q '^Image=ghcr.io/example/demo:v1.3.0\$' '$T/quadlet/demo.container'"
section "container: how Image= is found and rewritten"
Q="$T/quadlet/demo.container"
q_img() { grep -qxF "$1" "$Q"; }
ctr_fresh; rm -rf "$T/quadlet-real"; mkdir -p "$T/quadlet-real"; printf '[Container]\nImage=ghcr.io/example/demo:v1.2.3\n' > "$T/quadlet-real/demo.container"
chmod 640 "$T/quadlet-real/demo.container"; rm -f "$Q"; ln -s "$T/quadlet-real/demo.container" "$Q"
check "symlinked quadlet: update works" "$RR" update ctr
check "  the link is still a link" test -L "$Q"
check "  the target has the new image" grep -qxF 'Image=ghcr.io/example/demo:v1.3.0' "$T/quadlet-real/demo.container"
check "  and keeps its mode" test "$(stat -c %a "$T/quadlet-real/demo.container")" = 640
rm -f "$Q"; rm -rf "$T/quadlet-real"
ctr_fresh
printf '[Service]\nImage=not-this\n\n[Unit]\n# Image=old\n; Image=old\n\n[Container]\n# Image=old\nImage=second\nImage=ghcr.io/example/demo:v1.2.3\n\n[Install]\nImage=keep\n' > "$Q"
check "update with other Image= lines around" "$RR" update ctr
check "  the last Image= of [Container] is rewritten" q_img 'Image=ghcr.io/example/demo:v1.3.0'
check "  comments, other sections and an earlier Image= are left alone" bash -c "grep -qxF 'Image=not-this' '$Q' && grep -qxF '# Image=old' '$Q' && grep -qxF '; Image=old' '$Q' && grep -qxF 'Image=second' '$Q' && grep -qxF 'Image=keep' '$Q' && test \$(grep -c '^Image=ghcr' '$Q') = 1"
ctr_fresh; printf '[Container]\nImage=ghcr.io/example/other:v9.9.9\n[Container]\nImage=ghcr.io/example/demo:v1.2.3\n' > "$Q"
check "two [Container] sections: the last Image= is read" bash -c "'$RR' check ctr 2>/dev/null | grep -q 'installed *1.2.3'"
check "  and the only one rewritten" bash -c "'$RR' update ctr 2>/dev/null && grep -qxF 'Image=ghcr.io/example/other:v9.9.9' '$Q' && grep -qxF 'Image=ghcr.io/example/demo:v1.3.0' '$Q'"
ctr_fresh; printf '[Container]\nImage=ghcr.io/example/demo:v1.2.3 \\\n  extra\n' > "$Q"; cp "$Q" "$T/q.before"
rc=0; out="$("$RR" update ctr 2>&1)" || rc=$?
check "a continued Image= line (trailing backslash): refused with a clear message, quadlet untouched" bash -c "test $rc != 0 && grep -q 'continued Image= line.*not supported' <<<\"\$1\" && cmp -s '$T/q.before' '$Q'" _ "$out"
out="$("$RR" doctor ctr 2>&1)" || true
check "  doctor reports it" grep -q 'continued Image= line.*not supported' <<<"$out"
if [[ "$(id -u)" != 0 ]]; then
    ctr_fresh; chmod 555 "$T/quadlet"
    rc=0; out="$("$RR" update ctr 2>&1)" || rc=$?
    chmod 755 "$T/quadlet"
    check "a quadlet that cannot be written (read-only directory): its own message, not 'no Image= line'" bash -c "test $rc != 0 && grep -q 'could not write the quadlet' <<<\"\$1\" && ! grep -q 'no Image= line' <<<\"\$1\"" _ "$out"
fi
ctr_fresh; printf '[Container]\nImage = ghcr.io/example/demo:v1.2.3\n' > "$Q"
check "Image = x with blanks around the = : check reads the version" bash -c "'$RR' check ctr 2>/dev/null | grep -q 'installed *1.2.3'"
check "  update works" "$RR" update ctr
check "  and writes Image=<image>" q_img 'Image=ghcr.io/example/demo:v1.3.0'
ctr_fresh; printf '[Container]\n  Image\t=  ghcr.io/example/demo:v1.2.3  \n' > "$Q"; "$RR" adopt ctr 1.2.3 >/dev/null
check "  tab and leading blanks too, the guard does not refuse" bash -c "'$RR' update ctr 2>/dev/null && grep -qxF 'Image=ghcr.io/example/demo:v1.3.0' '$Q'"
sed "s|^IMAGE=.*|IMAGE='ghcr.io/example/de\&mo\\\\1:\${TAG}'|" "$T/etc/apps.d/ctr.conf" > "$T/etc/apps.d/ctrx.conf"
ctr_fresh; rm -rf "$T/state/ctrx"; printf '[Container]\nImage=ghcr.io/example/de&mo\\1:v1.2.3\n' > "$Q"
check "an image with & and a backslash: update works" "$RR" update ctrx
check "  and is written as it is" q_img 'Image=ghcr.io/example/de&mo\1:v1.3.0'
rm -f "$T/etc/apps.d/ctrx.conf"; rm -rf "$T/state/ctrx"
ctr_fresh; printf '[Install]\nImage=x:v1.2.3\n[Container]\nPublishPort=1:1\n' > "$Q"
rc=0; out="$("$RR" update ctr 2>&1)" || rc=$?
check "no Image= in [Container]: refused, the quadlet is untouched" bash -c "test $rc != 0 && grep -qxF 'Image=x:v1.2.3' '$Q' && ! grep -q v1.3.0 '$Q'"

ctr_fresh; sed 's/^POLICY=.*/POLICY=major/' "$T/etc/apps.d/ctr.conf" > "$T/etc/apps.d/ctrp.conf"; echo PIN_DIGEST=yes >> "$T/etc/apps.d/ctrp.conf"
rm -rf "$T/state/ctrp"; "$RR" update ctrp >/dev/null 2>&1; echo 1.2.3 > "$T/state/ctrp/installed"; rm -f "$T/log/podman"
check "PIN_DIGEST=yes, quadlet on v2.0.0@sha256, installed 1.2.3: still refused" bash -c "! '$RR' update ctrp 2>/dev/null && ! grep -q pull '$T/log/podman' 2>/dev/null"
rm -rf "$T/state/ctrp" "$T/etc/apps.d/ctrp.conf"
ctr_fresh; sed -i 's/^Image=.*/Image=ghcr.io\/example\/demo:latest/' "$T/quadlet/demo.container"
sed "s/^IMAGE=.*/IMAGE='ghcr.io\/example\/demo:latest'/" "$T/etc/apps.d/ctr.conf" > "$T/etc/apps.d/ctrl.conf"
rm -rf "$T/state/ctrl"; "$RR" adopt ctrl 1.2.3 >/dev/null
check "constant tag (latest): the guard does not refuse" "$RR" update ctrl
rm -rf "$T/state/ctrl" "$T/etc/apps.d/ctrl.conf"
ctr_fresh; sed 's/^POLICY=.*/POLICY=major/' "$T/etc/apps.d/ctr.conf" > "$T/etc/apps.d/ctrp.conf"; echo PIN_DIGEST=yes >> "$T/etc/apps.d/ctrp.conf"
rm -rf "$T/state/ctrp"
check "PIN_DIGEST=yes: a second update from name:tag@sha256 works" bash -c "'$RR' update ctrp 2>/dev/null && '$RR' update ctrp 2>/dev/null && grep -q '^Image=ghcr.io/example/demo:v2.0.0@sha256:' '$T/quadlet/demo.container'"
rm -rf "$T/state/ctrp" "$T/etc/apps.d/ctrp.conf"
multi_reset; "$RR" adopt multi 1.2.3 >/dev/null
printf '[Container]\nImage=ghcr.io/example/ml:v1.3.0\n' > "$T/quadlet/ml.container"
check "set: the 2nd quadlet on another version refuses the update" bash -c "! '$RR' update multi 2>/dev/null && ! grep -q pull '$T/log/podman' 2>/dev/null && grep -q ':v1.2.3\$' '$T/quadlet/server.container'"
multi_reset; "$RR" adopt multi 1.2.3 >/dev/null
check "set: both quadlets on the recorded version update" "$RR" update multi
ctr_fresh; "$RR" update ctr >/dev/null 2>&1; rm -f "$T/state/ctr"/quadlet.*; "$RR" rollback ctr >/dev/null 2>&1
check "after a manual rollback without backup the next update works" bash -c "rm -f '$T/state/ctr/skip'; '$RR' update ctr 2>/dev/null && grep -q ':v1.3.0\$' '$T/quadlet/demo.container'"

section "state dir unwritable after the flip"
if [[ "$(id -u)" == 0 ]]; then echo "  (skipping: root ignores directory modes)"; else
reset_logs; web_install_old; web_recipe minor api-digest
{ cat "$T/etc/apps.d/web.conf"; echo "post_flip() { chmod 555 '$T/state/ws'; }"; } > "$T/etc/apps.d/ws.conf"
rm -rf "$T/state/ws"; "$RR" adopt ws 1.2.3 >/dev/null
rc=0; out="$("$RR" update ws 2>&1)" || rc=$?
chmod 755 "$T/state/ws"
check "commit-time state write fails: update exits 1" test "$rc" = 1
check "  logs event=state-write-failed with the versions" grep -q 'event=state-write-failed.*live=1.3.0.*recorded=1.2.3' <<<"$out"
check "  alerts: which version is live, what the state says, adopt" bash -c "grep -q 'state write FAILED' '$T/log/mail' && grep -q 'relrotate adopt ws' '$T/log/mail' && grep -q 'state says 1.2.3' '$T/log/mail'"
check "  the new version is what is live" test "$(readlink "$T/www/demo")" = "$T/www/demo-releases/1.3.0"
check "  the state still names 1.2.3" test "$(cat "$T/state/ws/installed")" = 1.2.3
reset_logs; ctr_fresh
{ cat "$T/etc/apps.d/ctr.conf"; echo "post_flip() { touch '$T/fail-reload'; chmod 555 '$T/state/ctrw'; return 1; }"; } > "$T/etc/apps.d/ctrw.conf"
rm -rf "$T/state/ctrw"; "$RR" adopt ctrw 1.2.3 >/dev/null
rc=0; out="$("$RR" update ctrw 2>&1)" || rc=$?
chmod 755 "$T/state/ctrw"
check "revert: the incomplete marker cannot be written: exit 1" test "$rc" = 1
check "  logged and alerted" bash -c "grep -q 'event=state-write-failed' <<<\"\$1\" && grep -q 'state write FAILED' '$T/log/mail'" _ "$out"
rm -rf "$T/state/ws" "$T/state/ctrw" "$T/etc/apps.d/ws.conf" "$T/etc/apps.d/ctrw.conf"
reset_logs; ctr_fresh; "$RR" update ctr >/dev/null 2>&1; : > "$T/log/mail"
echo "on_rollback() { chmod 555 '$T/state/ctr'; }" >> "$T/etc/apps.d/ctr.conf"
touch "$T/fail-reload"
rc=0; out="$("$RR" rollback ctr 2>&1)" || rc=$?
chmod 755 "$T/state/ctr"; rm -f "$T/fail-reload"
check "incomplete rollback, the incomplete marker cannot be written: exit 1" test "$rc" = 1
check "  logs event=state-write-failed for it" grep -q 'event=state-write-failed.*marker=incomplete.*recorded=1.3.0' <<<"$out"
check "  alerts: state write failed, adopt" bash -c "grep -q 'state write FAILED' '$T/log/mail' && grep -q 'relrotate adopt ctr' '$T/log/mail'"
reset_logs; web_install_old; web_recipe minor api-digest
echo "post_flip() { chmod 555 '$T/state/web'; kill -TERM \$\$; sleep 0.1; }" >> "$T/etc/apps.d/web.conf"
rc=0; out="$("$RR" update web 2>&1)" || rc=$?
chmod 755 "$T/state/web"
check "TERM after the flip, state dir unwritable: still exits 143 (#173)" test "$rc" = 143
check "  logs event=state-write-failed once, for incomplete" test "$(grep -c 'event=state-write-failed' <<<"$out"):$(grep -c 'event=state-write-failed.*marker=incomplete.*recorded=none' <<<"$out")" = 1:1
check "  one alert, saying what may be on disk; no INTERRUPTED mail" bash -c "[[ \$(grep -c '^Subject:.*state write FAILED for web, 1.3.0 or a mix of it with 1.2.3 is on disk' '$T/log/mail') == 1 ]] && ! grep -q INTERRUPTED '$T/log/mail'"
# The signal above arrives in a hook, where errexit is off; between two health
# attempts it is on, and a failing cleanup must not turn 143 into 1.
reset_logs; web_install_old; web_recipe minor api-digest; touch "$T/unhealthy"
echo "sleep() { chmod 555 '$T/state/web'; kill -TERM \$\$; command sleep 0.1; }" >> "$T/etc/apps.d/web.conf"
rc=0; "$RR" update web >/dev/null 2>&1 || rc=$?
chmod 755 "$T/state/web"; rm -f "$T/unhealthy"
check "  the same with errexit on: still 143" test "$rc" = 143
fi
# A directory in place of NAME.tmp fails that one state write, also as root.
# The earlier writes succeed, so each of rollback's writes gets its turn.
for m in skip installed previous unhealthy last-result; do
    web_on_new
    echo "on_rollback() { mkdir '$T/state/web/$m.tmp'; }" >> "$T/etc/apps.d/web.conf"
    [[ "$m" != unhealthy ]] || touch "$T/unhealthy"
    rc=0; out="$("$RR" rollback web 2>&1)" || rc=$?
    rm -f "$T/unhealthy"
    check "rollback, the $m write fails: exit 1, logged" bash -c "[[ $rc == 1 ]] && grep -q 'event=state-write-failed.*marker=$m.*live=1.2.3' <<<\"\$1\"" _ "$out"
    check "  alerted: 1.2.3 is on disk, adopt" bash -c "grep -q 'state write FAILED for web, 1.2.3 is on disk' '$T/log/mail' && grep -q 'relrotate adopt web' '$T/log/mail'"
done
# A directory in place of a marker fails that one removal, also as root (#175).
# After an update (HOOK-END true) or its revert (false): HOOK-END MARKER LIVE
while read -r end m live; do
    reset_logs; web_install_old; web_recipe minor api-digest
    echo "post_flip() { mkdir '$T/state/web/$m'; $end; }" >> "$T/etc/apps.d/web.conf"
    rc=0; out="$("$RR" update web 2>&1)" || rc=$?
    check "update ($end), removing $m fails: exit 1, logged (#175)" bash -c "[[ $rc == 1 ]] && grep -q 'event=state-write-failed.*marker=$m.*live=$live ' <<<\"\$1\"" _ "$out"
    check "  alerted: $live is on disk, adopt" bash -c "grep -q 'state write FAILED for web, $live is on disk' '$T/log/mail' && grep -q 'could not remove $m ' '$T/log/mail' && grep -q 'relrotate adopt web' '$T/log/mail'"
done <<'END'
true unhealthy 1.3.0
true failed-notified 1.3.0
false unhealthy 1.2.3
false failed-notified 1.2.3
END
for m in incomplete unhealthy failed-notified; do
    web_on_new
    echo "on_rollback() { mkdir '$T/state/web/$m'; }" >> "$T/etc/apps.d/web.conf"
    rc=0; out="$("$RR" rollback web 2>&1)" || rc=$?
    check "rollback, removing $m fails: exit 1, logged (#175)" bash -c "[[ $rc == 1 ]] && grep -q 'event=state-write-failed.*marker=$m.*live=1.2.3 ' <<<\"\$1\"" _ "$out"
    check "  alerted: 1.2.3 is on disk, adopt" bash -c "grep -q 'state write FAILED for web, 1.2.3 is on disk' '$T/log/mail' && grep -q 'relrotate adopt web' '$T/log/mail'"
done
reset_logs; web_install_old; web_recipe minor api-digest; mkdir -p "$T/state/web"
echo 1.2.3 > "$T/state/web/unhealthy"
echo "healthcheck() { rm '$T/state/web/unhealthy'; mkdir '$T/state/web/unhealthy'; }" >> "$T/etc/apps.d/web.conf"
rc=0; out="$("$RR" update web 2>&1)" || rc=$?
check "recheck passes, removing unhealthy fails: exit 1, logged (#175)" bash -c "[[ $rc == 1 ]] && grep -q 'event=state-write-failed.*marker=unhealthy.*live=1.2.3 ' <<<\"\$1\"" _ "$out"
check "  alerted; nothing installed" bash -c "grep -q 'state write FAILED for web, 1.2.3 is on disk' '$T/log/mail' && [[ \$(readlink '$T/www/demo') == '$T/www/demo-releases/1.2.3' ]]"
# The recheck's last-result write, healthy again and still unhealthy (#177): HEALTHY RECORD
while read -r healthy record; do
    reset_logs; web_install_old; web_recipe minor api-digest; mkdir -p "$T/state/web/last-result.tmp"
    echo 1.2.3 > "$T/state/web/unhealthy"
    (( healthy )) || touch "$T/unhealthy"
    rc=0; out="$("$RR" update web 2>&1)" || rc=$?
    rm -f "$T/unhealthy"
    check "recheck (healthy=$healthy), the last-result write fails: exit 1, logged (#177)" bash -c "[[ $rc == 1 ]] && grep -q 'event=state-write-failed.*marker=last-result.*live=1.2.3 ' <<<\"\$1\"" _ "$out"
    check "  alerted, with the result that was not recorded; nothing installed" bash -c "grep -q 'state write FAILED for web, 1.2.3 is on disk' '$T/log/mail' && grep -qF 'Not recorded: $record' '$T/log/mail' && [[ \$(readlink '$T/www/demo') == '$T/www/demo-releases/1.2.3' ]]"
done <<'END'
1 healthy again: 1.2.3 passes its health check.
0 still UNHEALTHY: 1.2.3 fails its health check (checked
END
# The update outcomes' last-result write (#173): HOOK-END LIVE RECORD
while read -r end live record; do
    reset_logs; web_install_old; web_recipe minor api-digest
    echo "post_flip() { mkdir '$T/state/web/last-result.tmp'; $end; }" >> "$T/etc/apps.d/web.conf"
    rc=0; out="$("$RR" update web 2>&1)" || rc=$?
    check "update ($end), the last-result write fails: exit 1, logged" bash -c "[[ $rc == 1 ]] && grep -q 'event=state-write-failed.*marker=last-result.*live=$live' <<<\"\$1\"" _ "$out"
    check "  alerted, with the result that was not recorded" bash -c "grep -q 'state write FAILED for web, $live is on disk' '$T/log/mail' && grep -qF 'Not recorded: $record' '$T/log/mail'"
done <<'END'
true 1.3.0 updated 1.2.3 -> 1.3.0.
false 1.2.3 failed 1.3.0 (post_flip hook failed), rolled back to 1.2.3.
END
# TERM/INT (#173): each of the handler's writes alone. HOOK MARKER
while read -r hook m; do
    reset_logs; web_install_old; web_recipe minor api-digest; mkdir -p "$T/state/web"
    [[ "$m" != maintenance ]] || echo 1.3.0 > "$T/state/web/maintenance"
    echo "$hook() { mkdir '$T/state/web/$m.tmp'; kill -TERM \$\$; sleep 0.1; }" >> "$T/etc/apps.d/web.conf"
    rc=0; out="$("$RR" update web 2>&1)" || rc=$?
    check "TERM in $hook, the $m write fails: exit 143, logged once" test "$rc:$(grep -c 'event=state-write-failed' <<<"$out"):$(grep -c "event=state-write-failed.*marker=$m " <<<"$out")" = 143:1:1
    check "  one alert, no INTERRUPTED mail" bash -c "[[ \$(grep -c '^Subject:.*state write FAILED' '$T/log/mail') == 1 ]] && ! grep -q INTERRUPTED '$T/log/mail'"
done <<'END'
post_flip incomplete
post_flip maintenance
post_flip last-result
pre_update last-result
END
reset_logs; web_install_old; web_recipe minor api-digest
# shellcheck disable=SC2016  # $$ is written into the recipe literally
echo 'post_flip() { mkdir "$STATE_DIR/last-result.tmp"; }; notify() { [[ "$1" == "state write"* ]] || return 0; kill -TERM $$; sleep 0.1; }' >> "$T/etc/apps.d/web.conf"
rc=0; out="$("$RR" update web 2>&1)" || rc=$?
check "TERM during the state-write-failed alert: 143, logged once, nothing more recorded (#173)" \
    test "$rc:$(grep -c 'event=state-write-failed' <<<"$out"):$([[ -e "$T/state/web/incomplete" ]] && echo blocked || echo free)" = 143:1:free
rm -rf "$T/state/web"

# The release check's bookkeeping writes only log (#181). A directory at NAME.tmp fails the write.
jq --arg n "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
    'map(.published_at = (if .tag_name == "v1.3.0" then $n else "2020-01-01T00:00:00Z" end))' \
    "$T/releases.json" > "$T/rel-young.json"
for m in last-check waiting notified; do
    reset_logs; web_install_old; web_recipe minor api-digest; mkdir -p "$T/state/web/$m.tmp"
    [[ "$m" != waiting ]] || echo MIN_AGE_DAYS=3 >> "$T/etc/apps.d/web.conf"
    rel="$T/releases.json"; new=1.3.0
    [[ "$m" != waiting ]] || { rel="$T/rel-young.json"; new=1.2.4; }
    rc=0; out="$(STUB_RELEASES="$rel" "$RR" update web 2>&1)" || rc=$?
    check "the $m write fails: logged, exit 0 (#181)" bash -c "[[ $rc == 0 ]] && grep -q 'event=state-write-failed marker=$m\$' <<<\"\$1\"" _ "$out"
    check "  $new is installed and recorded" test "$(readlink "$T/www/demo"):$(cat "$T/state/web/installed")" = "$T/www/demo-releases/$new:$new"
done
# The removals; a recipe rm() fails that one: MARKER CONTENT
while read -r m content; do
    reset_logs; web_install_old; web_recipe minor api-digest; mkdir -p "$T/state/web"
    echo "$content" > "$T/state/web/$m"
    echo "rm() { [[ \"\${*: -1}\" != */state/web/$m ]] || return 1; command rm \"\$@\"; }" >> "$T/etc/apps.d/web.conf"
    rc=0; out="$("$RR" update web 2>&1)" || rc=$?
    check "removing $m fails after the check: logged, exit 0 (#181)" bash -c "[[ $rc == 0 ]] && grep -q 'event=state-write-failed marker=$m\$' <<<\"\$1\"" _ "$out"
    check "  1.3.0 is installed" test "$(readlink "$T/www/demo")" = "$T/www/demo-releases/1.3.0"
done <<'END'
check-failed earlier failure
waiting 1.3.0 unknown
skip 1.2.4
END
reset_logs; web_install_old; web_recipe minor api-digest; "$RR" update web >/dev/null 2>&1
mkdir "$T/state/web/last-result.tmp"
rc=0; out="$("$RR" update web 2>&1)" || rc=$?
check "up to date, the 'last-result ok' write fails: logged, exit 0 (#181)" bash -c "[[ $rc == 0 ]] && grep -q 'event=state-write-failed marker=last-result\$' <<<\"\$1\"" _ "$out"
rm -rf "$T/state/web"

section "unwritable state dir: every command fails loudly"
# No chmod 555 (root ignores it). Three ways in: every state write, removal and
# the work dir fail (ro_state); a directory sits where the lock file goes; the
# chmod in load_recipe fails (read-only filesystem, or not the directory's owner).
STATE_MARKERS="installed previous last-check last-result waiting notified check-failed held skip incomplete maintenance unhealthy failed-notified"
# shellcheck disable=SC2016  # written into the recipe literally
no_workdir() { echo 'mktemp() { [[ "$*" != *"$STATE_DIR/work."* ]] || return 1; command mktemp "$@"; }' >> "$T/etc/apps.d/web.conf"; }
ro_state() {
    local m; for m in $STATE_MARKERS; do mkdir -p "$T/state/web/$m.tmp"; done
    no_workdir
    # shellcheck disable=SC2016
    echo 'rm() { local a; for a in "$@"; do [[ "$a" != "$STATE_DIR/"* || ! -e "$a" ]] || return 1; done; command rm "$@"; }' >> "$T/etc/apps.d/web.conf"
}
sweep_case() {   # CASE: app web ready for that command; sets CMD
    reset_logs; web_install_old; web_recipe minor api-digest; mkdir -p "$T/state/web"; echo 1.2.3 > "$T/state/web/installed"
    CMD=(update web)
    case "$1" in
        up-to-date) "$RR" update web >/dev/null 2>&1; reset_logs ;;
        rollback) web_on_new; CMD=(rollback web) ;;
        adopt) CMD=(adopt web 1.3.0) ;;
        takeover) CMD=(adopt web); echo "failed 1.3.0" > "$T/state/web/last-result"; echo "1.3.0 x" > "$T/state/web/failed-notified" ;;
        hold) CMD=(hold web) ;;
        unhold) CMD=(unhold web); echo x > "$T/state/web/held" ;;
        unskip) CMD=(unskip web); echo 1.3.0 > "$T/state/web/skip" ;;
    esac
}
sweep_run() { rc=0; out="$("$RR" "${CMD[@]}" </dev/null 2>&1)" || rc=$?; }
mails() { local n; n="$(grep -c "^Subject:.*$1" "$T/log/mail" 2>/dev/null)" || true; echo "${n:-0}"; }
snap() { grep -r . "$T/state/web" 2>/dev/null | sort; readlink "$T/www/demo"; }
# State writes fail: CASE RC MARKER ALERTS (up-to-date: exit 0 is the documented result, #181)
while read -r c want m alerts; do
    sweep_case "$c"
    if [[ "$c" == after-flip ]]; then
        echo "post_flip() { local m; for m in $STATE_MARKERS; do mkdir -p '$T/state/web/'\$m.tmp; done; return 1; }" >> "$T/etc/apps.d/web.conf"
    else ro_state; fi
    sweep_run
    check "writes fail, $c: exit $want, state-write-failed for $m" bash -c "[[ $rc == $want ]] && grep -Eq 'level=err.*event=state-write-failed marker=$m( |\$)' <<<\"\$1\"" _ "$out"
    check "  state write alerts: $alerts" test "$(mails 'state write FAILED')" = "$alerts"
    [[ "$c" != update ]] || check "  work dir: logged, the one alert carries the reason, nothing installed (#187)" bash -c "grep -q 'event=update-failed version=1.3.0 reason=\"could not create the work directory in $T/state/web\"' <<<\"\$1\" && grep -qF 'Not recorded: failed 1.3.0 (could not create the work directory in $T/state/web), nothing changed.' '$T/log/mail' && [[ \$(readlink '$T/www/demo') == '$T/www/demo-releases/1.2.3' ]]" _ "$out"
done <<'END'
up-to-date 0 last-result 0
update 1 last-result 1
after-flip 1 last-result 1
rollback 1 skip 1
adopt 1 installed 1
takeover 1 failed-notified 1
hold 1 held 0
unhold 1 held 0
unskip 1 skip 0
END
# adopt's later writes, one at a time
for m in incomplete last-result; do
    sweep_case adopt
    if [[ "$m" == incomplete ]]; then mkdir "$T/state/web/$m"; else mkdir "$T/state/web/$m.tmp"; fi
    sweep_run
    check "adopt, $m fails: exit 1, logged and alerted" bash -c "[[ $rc == 1 ]] && grep -q 'event=state-write-failed marker=$m ' <<<\"\$1\" && grep -q 'state write FAILED' '$T/log/mail'" _ "$out"
done
# Only the dedupe write fails: logged, and every run mails and says so (#211).
sweep_case update; echo 'pre_update() { false; }' >> "$T/etc/apps.d/web.conf"; mkdir "$T/state/web/failed-notified.tmp"
for i in 1 2; do
    sweep_run
    check "failed-notified write fails, run $i: exit 1, logged (#211)" bash -c "[[ $rc == 1 ]] && grep -q 'level=err.*event=state-write-failed marker=failed-notified\$' <<<\"\$1\"" _ "$out"
done
check "  both runs mail, each says it repeats" test "$(mails 'failed before install'):$(grep -c "so it repeats on every run until $T/state/web/failed-notified can be written\." "$T/log/mail")" = 2:2
# Only the work dir fails: the usual failure before install, mailed once (#187).
sweep_case update; no_workdir; sweep_run
check "no work dir, state writable: exit 1, recorded and mailed (#187)" bash -c "[[ $rc == 1 && \$(cat '$T/state/web/last-result') == 'failed 1.3.0 (could not create the work directory in $T/state/web), nothing changed' ]] && grep -q 'update to 1.3.0 failed before install' '$T/log/mail'"
: > "$T/log/mail"; sweep_run
check "  the next run fails again without a second mail" test "$rc:$(mails 'failed before install')" = 1:0
sweep_case update; no_workdir; CMD=(update -n web); sweep_run
check "  dry run: exit 1, logged, no mail" bash -c "[[ $rc == 1 ]] && grep -q 'event=update-failed' <<<\"\$1\" && [[ ! -s '$T/log/mail' ]]" _ "$out"
for c in up-to-date update rollback adopt takeover hold unhold unskip; do
    sweep_case "$c"; rm -f "$T/state/web/lock"; mkdir "$T/state/web/lock"
    before="$(snap)"; sweep_run
    check "lock cannot be opened, $c: exit 1, logged, one alert" bash -c "[[ $rc == 1 && $(mails 'cannot open the lock file') == 1 ]] && grep -q 'level=err.*cannot open the lock file' <<<\"\$1\"" _ "$out"
    check "  nothing changed" test "$(snap)" = "$before"
done
sweep_case update; mkdir "$T/state/web/lock"; CMD=(update -n web); sweep_run
check "lock cannot be opened, dry run: exit 1, logged, no mail" bash -c "[[ $rc == 1 ]] && grep -q 'level=err.*cannot open the lock file' <<<\"\$1\" && [[ ! -s '$T/log/mail' ]]" _ "$out"
# A failed chmod alone does not end the run, so a read-only filesystem gets to the alerts above.
for c in up-to-date update rollback adopt takeover hold unhold unskip; do
    sweep_case "$c"
    # shellcheck disable=SC2016
    echo 'chmod() { [[ "${*: -1}" != "$STATE_DIR" ]] || return 1; command chmod "$@"; }' >> "$T/etc/apps.d/web.conf"
    sweep_run
    check "chmod of the state dir fails, $c: logged, the command still works" bash -c "[[ $rc == 0 ]] && grep -q 'level=err.*cannot set the mode of the state directory' <<<\"\$1\"" _ "$out"
done
sweep_case update; rm -rf "$T/state/web"; : > "$T/state/web"; sweep_run
check "the state dir cannot be created: exit 1, logged" bash -c "[[ $rc == 1 ]] && grep -q 'level=err.*cannot create the state directory' <<<\"\$1\"" _ "$out"
rm -f "$T/state/web"
# update-all with a summary: the alert arrives in it, or at once when the queue is unwritable.
printf 'MAIL_TO=root@example.net\nNOTIFY_POLICY=digest\n' > "$T/etc/relrotate.conf"
for blocked in nothing .outbox '.outbox .digest.lock'; do
    sweep_case update; ro_state
    rm -rf "$T/etc2" "$T/state/.outbox" "$T/state/.outbox.batch" "$T/state/.digest.lock"
    mkdir -p "$T/etc2/apps.d"; cp "$T/etc/apps.d/web.conf" "$T/etc/relrotate.conf" "$T/etc2/"; mv "$T/etc2/web.conf" "$T/etc2/apps.d/"
    [[ "$blocked" == nothing ]] || for m in $blocked; do mkdir "$T/state/$m"; done
    rc=0; out="$(RELROTATE_CONF_DIR="$T/etc2" "$RR" update-all 2>&1)" || rc=$?
    check "update-all digest, blocked: $blocked: exit 1, logged, the alert is mailed" bash -c "[[ $rc == 1 ]] && grep -q 'event=state-write-failed marker=last-result ' <<<\"\$1\" && grep -q 'state write FAILED' '$T/log/mail'" _ "$out"
    [[ "$blocked" != .outbox ]] || check "  queue unopenable: the err line names it, not 'empty', one alert (#196)" bash -c "grep -q 'level=err.*cannot open the queue file $T/state/.outbox ' <<<\"\$1\" && ! grep -q digest-empty <<<\"\$1\" && [[ $(mails 'cannot open the summary queue file') == 1 ]]" _ "$out"
done
check "  digest lock unopenable: the err line names the file, not another run (#191)" bash -c "grep -q 'level=err.*cannot open the lock file $T/state/.digest.lock' <<<\"\$1\" && ! grep -q 'another relrotate digest' <<<\"\$1\"" _ "$out"
check "  and one alert is mailed at once (#191)" test "$(mails 'cannot open the digest lock file')" = 1
# The queue is writable here: the alert must not wait in the summary that cannot be sent.
reset_logs; rm -rf "$T/state/.outbox" "$T/state/.outbox.batch"
rc=0; out="$("$RR" digest 2>&1)" || rc=$?
check "digest, lock unopenable: exit 1, mailed, not queued (#191)" bash -c "[[ $rc == 1 && $(mails 'cannot open the digest lock file') == 1 && ! -s '$T/state/.outbox' ]] && grep -q 'level=err.*cannot open the lock file' <<<\"\$1\"" _ "$out"
reset_logs; rm -r "$T/state/.digest.lock"
rc=0; out="$(flock "$T/state/.digest.lock" "$RR" digest 2>&1)" || rc=$?
check "digest, lock held: exit 1, says another run, no mail" bash -c "[[ $rc == 1 && ! -e '$T/log/mail' ]] && grep -q 'level=err.*another relrotate digest is running' <<<\"\$1\"" _ "$out"
rm -rf "$T/etc2" "$T/state/web" "$T/state/.outbox" "$T/state/.outbox.batch" "$T/state/.digest.lock"
echo 'MAIL_TO=root@example.net' > "$T/etc/relrotate.conf"

section "leftovers of a killed run, and a backup cut short"
reset_logs; web_install_old; web_recipe minor api-digest
mkdir -p "$T/state/web/work.x" "$T/www/demo-releases/1.0.0.relrotate-new"; echo asset > "$T/state/web/work.x/file"
check "a dry run leaves stale work dirs alone" bash -c "'$RR' update -n web 2>/dev/null; test -e '$T/state/web/work.x/file' && test -d '$T/www/demo-releases/1.0.0.relrotate-new'"
check "update: exits 0" "$RR" update web
check "  stale work dir removed" test ! -e "$T/state/web/work.x"
check "  stale RELEASES_DIR/*.relrotate-new removed" test ! -e "$T/www/demo-releases/1.0.0.relrotate-new"
check "  the new release is in place" test "$(readlink "$T/www/demo")" = "$T/www/demo-releases/1.3.0"
reset_logs; web_install_old; mv "$T/www/demo-releases" "$T/www/real-releases"; ln -s real-releases "$T/www/demo-releases"
mkdir -p "$T/www/real-releases/1.0.0.relrotate-new"
check "RELEASES_DIR is a symlink: stale *.relrotate-new is removed too" bash -c "'$RR' update web 2>/dev/null && test ! -e '$T/www/real-releases/1.0.0.relrotate-new'"
rm -rf "$T/www/real-releases" "$T/www/demo-releases"
if [[ "$(uname -m)" != x86_64 ]]; then echo "  (skipping binary tests: not amd64)"; else
reset_logs; rm -rf "$T/state/bin"; cp "$T/assets/demobin_1.2.3_linux_amd64" "$T/usr/bin/demobin"
cat > "$T/bin/cp" <<EOF2
#!/usr/bin/env bash
# the copy is cut short: 5 bytes arrive, then the run dies
if [[ -e "$T/cp-truncate" && "\${*: -1}" == */bin/1.2.3/* ]]; then head -c 5 "\${*: -2:1}" > "\${*: -1}"; exit 1; fi
exec "$T/sysbin/cp" "\$@"
EOF2
chmod +x "$T/bin/cp"; touch "$T/cp-truncate"
check "backup of the running binary cut short: update fails" bash -c "! '$RR' update bin 2>/dev/null"
check "  the cut-short file does not count as the backup" test ! -e "$T/state/bin/bin/1.2.3/demobin"
rm -f "$T/cp-truncate"
check "  the next update succeeds" "$RR" update bin
check "  and the backup is the whole old binary" test "$(sha "$T/state/bin/bin/1.2.3/demobin")" = "$(sha "$T/assets/demobin_1.2.3_linux_amd64")"
check "  rollback installs it" bash -c "'$RR' rollback bin 2>/dev/null && test \"\$('$T/usr/bin/demobin')\" = 'demobin 1.2.3'"
rm -f "$T/bin/cp"
fi

section "constant tag: a failed update puts the tags a pull moved back"
cat > "$T/etc/apps.d/multil.conf" <<EOF
SOURCE=github:example/demo
POLICY=minor
LAYOUT=container
CONTAINERS=(
    '$T/quadlet/server.container|ghcr.io/example/server:latest'
    '$T/quadlet/ml.container|ghcr.io/example/ml:latest'
)
SERVICE="ml.service server.service"
HEALTH_RETRIES=1
HEALTH_DELAY=0
EOF
multil_reset() {
    reset_logs; rm -rf "$T/state/multil"
    printf '[Container]\nImage=ghcr.io/example/server:latest\n' > "$T/quadlet/server.container"
    printf '[Container]\nImage=ghcr.io/example/ml:latest\n' > "$T/quadlet/ml.container"
    "$RR" adopt multil 1.2.3 >/dev/null
}
tagged() { local r="ghcr.io/example/$1"; grep -qF "podman tag $r@$(dig "$r:latest") $r:latest" "$T/log/podman"; }
tagged_both() { tagged server && tagged ml; }
multil_reset; echo "ghcr.io/example/ml:latest" > "$T/fail-pull"
check "latest: 2nd pull fails: the update fails" bash -c "! '$RR' update multil 2>/dev/null"
check "  the 1st image's tag is pointed back at its recorded digest" tagged server
check "  the image whose pull failed is left alone" bash -c "! grep -q 'podman tag ghcr.io/example/ml' '$T/log/podman'"
multil_reset; touch "$T/fail-reload-once"
check "latest: daemon-reload fails in the flip: the update fails" bash -c "! '$RR' update multil 2>/dev/null"
check "  both tags are pointed back" tagged_both
multil_reset; touch "$T/fail-reload"
"$RR" update multil >/dev/null 2>&1 || true
check "latest: daemon-reload keeps failing: both tags are pointed back" tagged_both
multil_reset; echo "ghcr.io/example/ml:latest" > "$T/fail-pull"; touch "$T/fail-tag"
out="$("$RR" update multil 2>&1)" || true
check "latest: a retag that fails is logged as an error with image and digest" grep -q "level=err.*could not point the tag back.*image=ghcr.io/example/server:latest digest=$(dig ghcr.io/example/server:latest)" <<<"$out"
multi_reset; echo "ghcr.io/example/ml:v1.3.0" > "$T/fail-pull"; "$RR" update multi >/dev/null 2>&1 || true
check "version tags: a failed pull logs no tag call" bash -c "! grep -q '^podman tag' '$T/log/podman'"
multi_reset; touch "$T/fail-reload-once"; "$RR" update multi >/dev/null 2>&1 || true
check "version tags: a failed daemon-reload logs no tag call" bash -c "! grep -q '^podman tag' '$T/log/podman'"
rm -rf "$T/state/multil" "$T/etc/apps.d/multil.conf"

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

section "backup helpers"
bk="$T/bk"
backup_recipe() {   # hook-body [extra recipe lines]
    rm -rf "$bk"; reset_logs; web_install_old; web_recipe minor api-digest
    printf 'BACKUP_DIR=%s\n%s\npre_update() { %s; }\n' "$bk" "${2:-}" "$1" >> "$T/etc/apps.d/web.conf"
}
if command -v sqlite3 >/dev/null; then
    db="$T/app.db"; rm -f "$db"; sqlite3 "$db" 'CREATE TABLE t(x); INSERT INTO t VALUES (42);'
    backup_recipe "backup_sqlite '$db' db"
    check "backup_sqlite: update succeeds" "$RR" update web
    check "  one backup, named NAME-OLD_VERSION-stamp" bash -c "ls '$bk' | grep -qxE 'db-1\.2\.3-[0-9]{14}\.sqlite3' && test \$(ls '$bk' | wc -l) = 1"
    check "  it holds the data" test "$(sqlite3 "$bk"/db-1.2.3-*.sqlite3 'SELECT x FROM t')" = 42
    check "  BACKUP_DIR is private" test "$(find "$bk" -maxdepth 0 -perm 0700 | wc -l)" = 1
    backup_recipe "backup_sqlite '$db' db" "BACKUP_KEEP=2"
    mkdir -m 0700 "$bk"
    for i in 1 2 3; do touch "$bk/db-1.0.$i-2020010100000$i.sqlite3"; done
    touch "$bk/other-1.0.0-20200101000000.sqlite3"
    # same prefix, another name: must never count as "db" (stamped newer than those)
    for i in 4 5 6; do touch "$bk/db-old-1.0.$i-2020010100000$i.sqlite3"; done
    "$RR" update web >/dev/null 2>&1
    check "BACKUP_KEEP: the newest 2 of a name are kept" bash -c "test \$(ls '$bk'/db-[0-9]* | wc -l) = 2 && test -e '$bk/db-1.0.3-20200101000003.sqlite3' && ls '$bk'/db-1.2.3-* >/dev/null"
    check "  other names are left alone" test -e "$bk/other-1.0.0-20200101000000.sqlite3"
    check "  a name that starts the same (db-old) is left alone" test "$(find "$bk" -name 'db-old-*' | wc -l)" = 3
    chmod 0755 "$bk"; backup_recipe "backup_sqlite '$db' db"; mkdir -m 0755 "$bk"
    "$RR" update web >/dev/null 2>&1
    check "an existing BACKUP_DIR is made private" test "$(find "$bk" -maxdepth 0 -perm 0700 | wc -l)" = 1
    check "  and the backup is 0600" test "$(find "$bk" -name 'db-*.sqlite3' -perm 0600 | wc -l)" = 1
    backup_recipe "backup_sqlite '$T' db"
    check "a database path that is a directory fails" bash -c "! '$RR' update web 2>/dev/null"
    printf 'not a database\n' > "$T/bad.db"
    backup_recipe "backup_sqlite '$T/bad.db' bad"
    check "a backup that fails stops the update before install" bash -c "! '$RR' update web 2>/dev/null && test \"\$(readlink '$T/www/demo')\" = '$T/www/demo-releases/1.2.3'"
    check "  and leaves no partial file" bash -c "! ls '$bk'/*.part 2>/dev/null"
    check "  last-result names the hook" grep -q 'pre_update hook failed' "$T/state/web/last-result"
    rm -rf "$T/etc3"; mkdir -p "$T/etc3/apps.d"; cp "$T/etc/relrotate.conf" "$T/etc3/"
    backup_recipe "backup_sqlite '$db' db"; cp "$T/etc/apps.d/web.conf" "$T/etc3/apps.d/"
    check "doctor checks the backup tool" bash -c "RELROTATE_CONF_DIR='$T/etc3' '$RR' doctor web 2>&1 | grep -q 'ok    sqlite3 for backup_sqlite'"
    rm -rf "$T/etc3"
else
    echo "  (sqlite3 not installed: backup_sqlite tests skipped)"
fi
backup_recipe "backup_sqlite '$T/nonexistent.db' db"
rc=0; out="$("$RR" update web 2>&1)" || rc=$?
check "a database that does not exist yet: update goes on" test "$rc" = 0
check "  with a warning" grep -q 'level=warning.*backup skipped: database does not exist' <<<"$out"
backup_recipe "backup_pg pg-ctr postgres app"
check "backup_pg: update succeeds" "$RR" update web
check "  the dump is gzipped and complete" bash -c "f=\$(ls '$bk'/app-1.2.3-*.sql.gz) && gzip -t \"\$f\" && gzip -dc \"\$f\" | grep -q 'PostgreSQL database cluster dump'"
check "  pg_dumpall ran in the container" grep -q 'exec pg-ctr pg_dumpall --clean --if-exists -U postgres' "$T/log/podman"
backup_recipe "backup_pg pg-ctr"; touch "$T/fail-dump"
check "a failing pg_dumpall stops the update" bash -c "! '$RR' update web 2>/dev/null && ! ls '$bk'/*.sql.gz '$bk'/*.part 2>/dev/null"
backup_recipe "backup_pg pg-ctr"; touch "$T/empty-dump"
check "an empty dump stops the update" bash -c "! '$RR' update web 2>/dev/null && ! ls '$bk'/*.sql.gz 2>/dev/null"
backup_recipe "backup_pg pg-ctr postgres 'bad name'"
check "a backup name with a space is refused" bash -c "! '$RR' update web 2>/dev/null"
backup_recipe ":" "BACKUP_KEEP=0"
check "BACKUP_KEEP must be 1 or more" test "$(rc_of "$RR" check web)" = 2
backup_recipe ":" "BACKUP_DIR=relative/dir"
check "BACKUP_DIR must be absolute" test "$(rc_of "$RR" check web)" = 2
backup_recipe "backup_pg pg-ctr postgres app" "current_version() { echo 1.2.3-rc1; }"
check "a prerelease version is made safe in the file name" \
    bash -c "'$RR' update web 2>/dev/null; ls '$bk' | grep -qxE \"app-1\\.2\\.3_rc1-[0-9]{14}\\.sql\\.gz\""
# A further backup from the same installed version is a retry's: named and
# pruned apart, so retries never push out the first one (#156, #162).
prune() {   # BACKUP_KEEP, on name app: the helper alone, without an update
    bash -c ". '$here/../lib/backup.sh'; log() { :; }; BACKUP_DIR='$bk' BACKUP_KEEP=$1; backup_prune app sql.gz"
}
backup_recipe "backup_pg pg-ctr postgres app" "BACKUP_KEEP=2"
mkdir -p "$bk"; first="$bk/app-1.2.3-20200101000000.sql.gz"; touch "$first"
check "a second backup from the same installed version succeeds" "$RR" update web
check "  it is named .retry.<ext>" bash -c "ls '$bk' | grep -qxE 'app-1\.2\.3-[0-9]{14}\.retry\.sql\.gz' && test \$(ls '$bk' | wc -l) = 2"
# Many retries (the app put back on 1.2.3 each time), no maintenance mark.
for i in 1 2 3; do web_install_old; "$RR" update web >/dev/null 2>&1; done
check "many retries keep the backup from before the first attempt (#162)" test -e "$first"
check "  retry backups are pruned to BACKUP_KEEP" test "$(find "$bk" -name 'app-*.retry.sql.gz' | wc -l)" = 2
# The same end to end (#162): a release whose health check fails after the flip
# is reverted and tried again by later runs, with a failed release check and a
# pre_update that fails before its backup in between. Two plain 1.2.3 backups
# are already there, so every backup here, the first attempt's too, is a retry.
backup_recipe "[[ ! -e '$T/fail-pre' ]] || return 1; backup_pg pg-ctr postgres app" "BACKUP_KEEP=2"
echo "healthcheck() { [[ \"\$(cat \"\$TARGET/VERSION\")\" == 'demo 1.2.3' ]]; }" >> "$T/etc/apps.d/web.conf"
mkdir -p "$bk"; touch "$bk/app-1.2.3-20200101000001.sql.gz" "$bk/app-1.2.3-20200101000002.sql.gz"
retry_max=0
attempt() {   # one update run, which must fail; notes the largest retry set seen
    local rc=0 n
    "$RR" update web >/dev/null 2>&1 || rc=$?
    n="$(find "$bk" -name 'app-*.retry.sql.gz' | wc -l)"
    (( n <= retry_max )) || retry_max=$n
    (( rc != 0 ))
}
check "first attempt fails" attempt
check "  and is reverted" bash -c "grep -q 'rolled back to 1.2.3' '$T/log/mail' && test \"\$(readlink '$T/www/demo')\" = '$T/www/demo-releases/1.2.3'"
first="$(find "$bk" -name 'app-1.2.3-*.retry.sql.gz')"
check "  its backup is a retry's: a plain 1.2.3 one is there" test -f "$first"
echo '[]' > "$T/releases-none.json"
STUB_RELEASES="$T/releases-none.json" check "a failed release check in between" attempt
check "  it was the release check" test -s "$T/state/web/check-failed"
check "the next run retries the release" attempt
touch "$T/fail-pre"
check "a failure before the flip in between" attempt
check "  it was pre_update" grep -q 'pre_update hook failed' "$T/state/web/last-result"
rm -f "$T/fail-pre"
for i in 1 2; do check "retry $i after that is reverted too" attempt; done
check "four runs reached the backup, the two in between did not" test "$(grep -c 'pg_dumpall' "$T/log/podman")" = 4
check "reverted release retried: the plain backups are still the two from before the first attempt (#162)" \
    test "$(cd "$bk" && find . -type f ! -name '*.retry.*' -printf '%f\n' | sort | tr '\n' ' ')" = "app-1.2.3-20200101000001.sql.gz app-1.2.3-20200101000002.sql.gz "
check "  the retry set never exceeds BACKUP_KEEP" test "$retry_max" = 2
check "  and the first attempt's backup, the oldest retry, is pruned" bash -c "test -n '$first' && ! test -e '$first'"
rm -rf "$bk"; mkdir -p "$bk"
for i in 1 2 3; do touch "$bk/app-1.2.$i-2020010100000$i.sql.gz"; done
for i in 4 5 6; do touch "$bk/app-1.2.3-2020010100000$i.retry.sql.gz"; done
prune 2
check "each set is pruned to BACKUP_KEEP on its own" \
    test "$(cd "$bk" && echo *)" = "app-1.2.2-20200101000002.sql.gz app-1.2.3-20200101000003.sql.gz app-1.2.3-20200101000005.retry.sql.gz app-1.2.3-20200101000006.retry.sql.gz"
rm -rf "$bk"; mkdir -p "$bk"
# The higher version has the older stamp: the order is the stamp, not the name.
touch "$bk/app-1.3.0-20200101000001.sql.gz" "$bk/app-1.2.3-20200101000002.sql.gz"
touch -d "-1 day" "$bk/app-1.2.3-20200101000002.sql.gz"
prune 1
check "newest by the stamp in the name, not by mtime (#167)" test "$(cd "$bk" && echo *)" = app-1.2.3-20200101000002.sql.gz
backup_recipe "backup_pg pg-ctr postgres app"
mkdir -p "$bk" "$T/state/web"; touch "$bk/app-1.2.2-20200101000000.sql.gz" "$bk/app-1.2.3-20200101000000.retry.sql.gz"
echo 1.2.3 > "$T/state/web/installed"; echo 1.3.0 > "$T/state/web/maintenance"
check "the first backup from another installed version is plain, also under maintenance" \
    bash -c "'$RR' update web >/dev/null 2>&1 && ls '$bk' | grep -v 20200101 | grep -qxE 'app-1\.2\.3-[0-9]{14}\.sql\.gz'"
rm -rf "$bk"; web_recipe minor api-digest

section "rootless quadlet: its owner's account does the file work"
reset_logs; rm -rf "$T/state/rl"
printf '[Container]\nImage=ghcr.io/example/demo:v1.2.3\nPublishPort=8080:8080\n' > "$T/quadlet/rl.container"
chmod 600 "$T/quadlet/rl.container"
cat > "$T/etc/apps.d/rl.conf" <<EOF
SOURCE=github:example/demo
POLICY=minor
LAYOUT=container
QUADLET=$T/quadlet/rl.container
QUADLET_USER=tenant
IMAGE='ghcr.io/example/demo:\${TAG}'
SERVICE=rl.service
HEALTH_RETRIES=1
HEALTH_DELAY=0
EOF
check "the version is read" bash -c "'$RR' check rl 2>/dev/null | grep -q '^installed *1.2.3'"
check "  through the owner's account, not by root" grep -qx "runuser -u tenant -- cat -- $T/quadlet/rl.container" "$T/log/runuser"
reset_logs
check "update exits 0" "$RR" update rl
check "  Image= bumped, other lines kept" bash -c "grep -qx 'Image=ghcr.io/example/demo:v1.3.0' '$T/quadlet/rl.container' && grep -qx 'PublishPort=8080:8080' '$T/quadlet/rl.container'"
check "  the quadlet was written by the owner's account" grep -q "^runuser -u tenant -- bash -c .* bash $T/quadlet/rl.container\$" "$T/log/runuser"
check "  its mode is unchanged" test "$(stat -c %a "$T/quadlet/rl.container")" = 600
check "  nothing is left next to it" bash -c "! ls '$T/quadlet' | grep -q 'rl.container.'"
reset_logs
check "rollback puts the old quadlet back" bash -c "'$RR' rollback rl 2>/dev/null && grep -qx 'Image=ghcr.io/example/demo:v1.2.3' '$T/quadlet/rl.container'"
check "  also through the owner's account" grep -q "^runuser -u tenant -- bash -c .* bash $T/quadlet/rl.container\$" "$T/log/runuser"
# a quadlet the owner's account cannot read: reported, not worked around as root
printf '#!/usr/bin/env bash\nexit 1\n' > "$T/bin/runuser.fail"; chmod +x "$T/bin/runuser.fail"
mv "$T/bin/runuser" "$T/bin/runuser.ok"; mv "$T/bin/runuser.fail" "$T/bin/runuser"
rm -f "$T/state/rl/installed"
check "when the owner's account cannot read the quadlet, the version is unknown" \
    bash -c "'$RR' check rl 2>/dev/null | grep -q '^installed *unknown'"
mv "$T/bin/runuser.ok" "$T/bin/runuser"
rm -f "$T/etc/apps.d/rl.conf" "$T/quadlet/rl.container"; rm -rf "$T/state/rl"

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

section "date tags: VERSION_REGEX with groups v1..v4"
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
sec_recipe; sed -i 's/^LAYOUT=symlink/LAYOUT=binary/' "$T/etc/apps.d/web.conf"
check "ON_SECURITY_FAILURE=maintenance needs LAYOUT=symlink (exit 2)" test "$(rc_of "$RR" check web)" = 2
check "  with that message" bash -c "'$RR' check web 2>&1 | grep -q 'web: ON_SECURITY_FAILURE=maintenance needs LAYOUT=symlink'"
sec_recipe; echo 'ON_SECURITY_FAILURE=bogus' >> "$T/etc/apps.d/web.conf"
check "ON_SECURITY_FAILURE=bogus: exit 2" test "$(rc_of "$RR" check web)" = 2
sec_recipe; echo "SECURITY_REGEX='('" >> "$T/etc/apps.d/web.conf"
check "an invalid SECURITY_REGEX: exit 2" test "$(rc_of "$RR" check web)" = 2
reset_logs; web_install_old; web_recipe minor api-digest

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
check "setup from a checkout does not offer self-update" bash -c "'$RR' setup </dev/null | grep -q 'self-update is not offered'"
check "setup answered no writes no recipe" bash -c "$(declare -f selfrr); $(declare -p self_env); P='$P'; printf 'n\nn\nn\n' | selfrr setup >/dev/null && test ! -e '$P/etc/apps.d/relrotate.conf'"
check "setup answered yes writes the recipe" bash -c "$(declare -f selfrr); $(declare -p self_env); P='$P'; printf 'n\nn\ny\n' | selfrr setup >/dev/null 2>&1"
check "  with this PREFIX in place of /usr/local" bash -c "grep -qx 'TARGET=$P/pfx/lib/relrotate-current' '$P/etc/apps.d/relrotate.conf' && ! grep -q /usr/local '$P/etc/apps.d/relrotate.conf'"
check "  not readable by others" test "$(stat -c %a "$P/etc/apps.d/relrotate.conf")" = 640
check "  and enables the timer" grep -q 'enable --now relrotate@relrotate.timer' "$T/log/systemctl"
check "setup again says self-update is on and asks nothing" bash -c "$(declare -f selfrr); $(declare -p self_env); P='$P'; selfrr setup </dev/null | grep -q 'relrotate updates itself'"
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

section_end
echo
echo "slowest sections:"
printf '%s\n' "${timings[@]}" | sort -rn | head -n 10
if (( fail )); then
    echo
    echo "failed:"
    printf '  %s\n' "${failed[@]}"
fi
echo
echo "passed: $pass  failed: $fail"
(( fail == 0 ))
