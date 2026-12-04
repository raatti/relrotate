# shellcheck shell=bash
# shellcheck disable=SC2034  # variables the area files read
# Shared harness of the test areas in tests/areas/: sourced by each of them, it
# re-executes the area under a scrubbed environment, stubs systemctl, podman,
# runuser, curl and sendmail, builds the fake releases and defines check/section.
# Each area file ends with harness_report. Run them with tests/run.sh [AREA...].
# No root, no network: releases are a JSON file, assets are file:// URLs,
# systemctl/podman/sendmail are stubs that log what they were asked to do.
set -Eeuo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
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
    mkdir -p "$T/bin" "$T/sysbin" "$T/home" "$T/tmp"
    token="$(od -An -N16 -tx1 /dev/urandom | tr -d ' \n')"
    printf '%s\n' "$token" > "$T/.token"
    for t in bash env awk basename bzip2 cat chmod chown cmp cp curl cut date dirname find flock \
             grep gzip head id install jq ln ls mkdir mkfifo mktemp mv readlink rm rmdir sed sha256sum sleep \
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
    exec env -i KEEP_T="${KEEP_T:-}" HOME="$T/home" TMPDIR="$T/tmp" LANG=C.UTF-8 TZ=UTC PATH="$T/bin:$T/sysbin" \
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
# enable and disable keep the wants link; show answers from the unit dir and $T/next
if [[ " \$* " == *"able --now "* ]]; then
    [[ ! -e "$T/fail-enable" ]] || exit 1
    mkdir -p "$T/unitdir/timers.target.wants"
    if [[ "\$1" == enable ]]; then ln -sf /nonexistent "$T/unitdir/timers.target.wants/\$3"
    else rm -f "$T/unitdir/timers.target.wants/\$3"; fi
    exit 0
fi
if [[ "\${1:-}" == show ]]; then
    [[ ! -e "$T/fail-show" ]] || exit 1
    case "\$3" in
        DropInPaths) shopt -s nullglob; echo "$T/unitdir/\${@: -1}.d/"*.conf ;;
        NextElapseUSecRealtime) cat "$T/next/\${@: -1}" 2>/dev/null ;;
    esac
    exit 0
fi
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
# The API answer. STUB_CURL_RC: curl fails with it before any answer.
# STUB_HTTP: the status (400 and up: exit 22, as -f does); STUB_HEADERS: more
# response header lines. Both go to the -D file.
[[ -z "\${STUB_CURL_RC:-}" ]] || exit "\$STUB_CURL_RC"
for (( i = 0; i < \${#args[@]}; i++ )); do
    [[ "\${args[i]}" != -D ]] || printf 'HTTP/2 %s \r\n%s\r\n\r\n' "\${STUB_HTTP:-200}" "\${STUB_HEADERS:-server: stub}" > "\${args[i+1]}"
done
(( \${STUB_HTTP:-200} < 400 )) || exit 22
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
export RELROTATE_SYSTEMCTL="$T/bin/systemctl" RELROTATE_PODMAN="$T/bin/podman" \
       RELROTATE_SENDMAIL="$T/bin/sendmail" \
       RELROTATE_CURL="$T/bin/curl"
export RELROTATE_CONF_DIR="$T/etc" RELROTATE_STATE_DIR="$T/state"
export RELROTATE_UNIT_DIR="$T/unitdir" RELROTATE_MACHINE_ID="$T/machine-id"
echo 0123456789abcdef0123456789abcdef > "$T/machine-id"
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

reset_logs() { rm -f "$T/log/"* "$T/healthz" "$T/unhealthy" "$T/fail-pull" "$T/fail-reload" "$T/fail-reload-once" "$T/fail-restart" "$T/fail-notify" "$T/fail-notify-url" "$T/no-digest" "$T/image-gone" "$T"/pulled-* "$T/fail-dump" "$T/empty-dump" "$T/fail-tag" "$T/fail-show"; }

# backoff_over: web's pause after a failed release check has run out.
backoff_over() { local f="$T/state/web/check-backoff"; [[ ! -f "$f" ]] || sed -i 's/^[0-9]*/0/' "$f"; }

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
# Fixtures several areas share: recipes, the multi-container quadlets, the symlink
# layout one release on, an image reset, and releases made of given tags.
bin_recipe() {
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
}
ctr_recipe() {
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
}
ctr_fresh() { reset_logs; rm -rf "$T/state/ctr"; printf '[Container]\nImage=ghcr.io/example/demo:v1.2.3\n' > "$T/quadlet/demo.container"; }
dig() { printf 'sha256:%s' "$(printf '%s' "$1" | sha256sum | cut -c1-64)"; }
multi_reset() {
    reset_logs; rm -rf "$T/state/multi"
    printf '[Container]\nImage=ghcr.io/example/server:v1.2.3\n' > "$T/quadlet/server.container"
    printf '[Container]\nImage=ghcr.io/example/ml:v1.2.3\n' > "$T/quadlet/ml.container"
}
multi_recipe() {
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
}
tags_release() {   # tag...: releases carrying a demo-<version>.tar.gz asset each
    local t v u
    local -a rs=()
    for t in "$@"; do
        v="${t#v}"; u="${TAGS_URL:-file://$T/assets/demo-1.2.4.tar.gz}"
        rs+=("$(jq -n --arg t "$t" --arg n "demo-$v.tar.gz" --arg u "$u" '{tag_name:$t,prerelease:false,draft:false,assets:[{name:$n,browser_download_url:$u}]}')")
    done
    ( IFS=,; echo "[${rs[*]}]" ) > "$T/rel-tags.json"
}
web_on_new() {   # installed 1.3.0, previous 1.2.3, both release dirs present
    reset_logs; web_install_old; web_recipe minor api-digest
    mkdir -p "$T/www/demo-releases/1.3.0"; echo "demo 1.3.0" > "$T/www/demo-releases/1.3.0/VERSION"
    ln -sfn "$T/www/demo-releases/1.3.0" "$T/www/demo"
    mkdir -p "$T/state/web"; echo 1.3.0 > "$T/state/web/installed"; echo 1.2.3 > "$T/state/web/previous"
}
# nt SCRIPT: SCRIPT in a child shell that has the notify library loaded (units and end-to-end areas)
nt() { bash -c ". '$here/../lib/common.sh'; . '$here/../lib/source.sh'; . '$here/../lib/notify.sh'; . '$here/../lib/spool.sh'; CURL='$T/bin/curl'; APP=a
    host_name() { echo h; }; x() { local s; printf -v s '%*s' \$1; printf '%s' \"\${s// /x}\"; }; $1" 2>&1; }
rc_of() { local rc=0; "$@" >/dev/null 2>&1 || rc=$?; echo "$rc"; }

# harness_report: close the last section, print the slowest ones, the failures
# and the totals; the exit status is non-zero when a check failed.
harness_report() {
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
}
