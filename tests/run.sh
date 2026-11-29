#!/usr/bin/env bash
# Runs the test areas in tests/areas/, each in its own process, one after
# another, and adds up their passes and failures. Exits non-zero when a check
# failed or an area died before its summary.
#   tests/run.sh                 every area
#   tests/run.sh state doctor    only tests/areas/state.sh and doctor.sh
# One area alone: bash tests/areas/NAME.sh. The harness each area sources is
# tests/harness.sh; it scrubs the environment, so nothing here has to.
set -Eeuo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
areas=()
if (( $# )); then
    for a in "$@"; do
        [[ -f "$here/areas/$a.sh" ]] || {
            echo "tests/run.sh: no area '$a'; areas: $(cd "$here/areas" && printf '%s ' *.sh | sed 's/\.sh//g')" >&2
            exit 2
        }
        areas+=("$a")
    done
else
    for f in "$here"/areas/*.sh; do a="${f##*/}"; areas+=("${a%.sh}"); done
fi

log="$(mktemp)"; trap 'rm -f "$log"' EXIT
pass=0 fail=0 failed=() summary=()
for a in "${areas[@]}"; do
    echo "######## area: $a"
    if bash "$here/areas/$a.sh" 2>&1 | tee "$log"; then rc=0; else rc="${PIPESTATUS[0]}"; fi
    if line="$(grep -E '^passed: [0-9]+  failed: [0-9]+$' "$log" | tail -n 1)"; then
        p="${line#passed: }"; p="${p%%  *}"; f="${line##*failed: }"
        pass=$((pass + p)); fail=$((fail + f))
        summary+=("$(printf '  %-12s %s' "$a" "$line")")
        (( f == 0 )) || failed+=("$a")
        # a clean summary with a non-zero exit is still a failure
        (( rc == 0 || f > 0 )) || { fail=$((fail + 1)); failed+=("$a (exit $rc)"); }
    else
        fail=$((fail + 1)); failed+=("$a (exit $rc before its summary)")
        summary+=("$(printf '  %-12s died, exit %s' "$a" "$rc")")
    fi
done

echo
echo "areas:"
printf '%s\n' "${summary[@]}"
if (( fail )); then
    echo
    echo "failed areas:"
    printf '  %s\n' "${failed[@]}"
fi
echo
echo "passed: $pass  failed: $fail"
(( fail == 0 ))
