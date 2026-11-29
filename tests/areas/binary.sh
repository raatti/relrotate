#!/usr/bin/env bash
# The binary layout, including a bzip2 single-file binary.
# Run alone: bash tests/areas/NAME.sh; all areas: tests/run.sh [AREA...]
# shellcheck source=tests/harness.sh
. "$(dirname "$0")/../harness.sh"

section "binary layout"
reset_logs; rm -rf "$T/state/bin"
mkdir -p "$T/usr/bin"
cp "$T/assets/demobin_1.2.3_linux_amd64" "$T/usr/bin/demobin"
bin_recipe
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

harness_report
