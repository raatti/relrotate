#!/usr/bin/env bash
# The curl stub every other area fetches through: file:// only, no proto settings.
# Run alone: bash tests/areas/NAME.sh; all areas: tests/run.sh [AREA...]
# shellcheck source=tests/harness.sh
. "$(dirname "$0")/../harness.sh"

section "test harness"
echo '[]' > "$T/releases.json"
check "curl wrapper fetches a file:// URL" "$T/bin/curl" -fs -o /dev/null "file://$T/releases.json"
check "curl wrapper refuses a non-file URL from --config (protocol disabled, rc 1)" bash -c "printf 'url = \"http://127.0.0.1:9/\"\\n' | '$T/bin/curl' -fs --fail-early -o /dev/null -o /dev/null --config - 'file://$T/releases.json' 2>/dev/null; test \$? = 1"
check "curl wrapper refuses a proto setting in --config (rc 2)" bash -c "printf 'proto = \"=all\"\\n' | '$T/bin/curl' -fs -o /dev/null --config - 'file://$T/releases.json'; test \$? = 2"
check "curl wrapper drops relrotate's own --proto, --proto-redir and --" "$T/bin/curl" -fs -o /dev/null --proto =https --proto-redir =https -- "file://$T/releases.json"

harness_report
