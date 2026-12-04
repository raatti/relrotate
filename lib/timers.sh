# shellcheck shell=bash
# relrotate: the app timers (#260). Where each enabled one runs in the 4-hour
# cycle, and spreading them evenly with one drop-in per app.

TIMER_UNIT_DIR="${RELROTATE_UNIT_DIR:-/etc/systemd/system}"
TIMER_MACHINE_ID="${RELROTATE_MACHINE_ID:-/etc/machine-id}"
TIMER_SPREAD_CONF=50-spread.conf

# Apps with an enabled timer, by name: enable puts a link in timers.target.wants.
timer_apps() {
    local f
    for f in "$TIMER_UNIT_DIR"/timers.target.wants/relrotate@?*.timer; do
        f="${f##*/relrotate@}"; printf '%s\n' "${f%.timer}"
    done | LC_ALL=C sort
}

spread_active() {
    local f=("$TIMER_UNIT_DIR"/relrotate@*.timer.d/"$TIMER_SPREAD_CONF")
    (( ${#f[@]} ))
}

# spread, override or random: of the drop-ins that set the schedule, the last
# one wins (DropInPaths is in the order systemd applies them).
timer_source() {
    local paths f src=random
    local -a files
    paths="$("$SYSTEMCTL" show -p DropInPaths --value "relrotate@$1.timer")" || return 1
    read -ra files <<<"$paths"
    for f in "${files[@]}"; do
        if [[ "${f##*/}" == "$TIMER_SPREAD_CONF" ]]; then src=spread
        elif grep -qsE '^[[:space:]]*(OnCalendar|On[A-Za-z]+Sec|RandomizedDelaySec)[[:space:]]*=' "$f"; then src=override
        fi
    done
    echo "$src"
}

# One line per enabled app: APP|SLOT|SOURCE|NEXT RUN. SLOT is the minute in the
# 4-hour cycle (local time, as OnCalendar), - when unknown: a spread timer's
# from its drop-in, any other from the next run systemd names.
# Called in conditions, so every failure is checked here.
timer_rows() {
    local app next src text slot
    local -a apps
    mapfile -t apps < <(timer_apps)
    for app in "${apps[@]}"; do
        next="$("$SYSTEMCTL" show -p NextElapseUSecRealtime --value "relrotate@$app.timer")" || return 1
        src="$(timer_source "$app")" || return 1
        text="$next"
        [[ "$src" != spread ]] || text="$(cat "$TIMER_UNIT_DIR/relrotate@$app.timer.d/$TIMER_SPREAD_CONF")" || return 1
        slot=-
        [[ ! "$text" =~ [[:space:]]([0-9]{1,2})(/4)?:([0-5][0-9]):[0-5][0-9] ]] \
            || slot=$(( 10#${BASH_REMATCH[1]} % 4 * 60 + 10#${BASH_REMATCH[3]} ))
        printf '%s|%s|%s|%s\n' "$app" "$slot" "$src" "${next:--}"
    done
}

# timer_near ROWS APP SLOT: the other apps within 10 minutes of SLOT, around
# the cycle, comma separated.
timer_near() {
    local other s d
    local -a near=()
    [[ "$3" != - ]] || return 0
    while IFS='|' read -r other s _; do
        [[ "$other" != "$2" && "$s" != - ]] || continue
        d=$(( ($3 - s + 240) % 240 ))
        (( d > 10 && d < 230 )) || near+=("$other")
    done <<<"$1"
    local IFS=,
    echo "${near[*]}"
}

timers_list() {
    local rows app slot src next near w=0
    local -A mark=()
    rows="$(timer_rows)" || die 1 "cannot read the app timers from systemd"
    [[ -n "$rows" ]] || { echo "no enabled app timers (relrotate enable <app>)"; return 0; }
    while IFS='|' read -r app slot _; do
        near="$(timer_near "$rows" "$app" "$slot")"
        mark[$app]="${near:+!near $near}"
        (( ${#mark[$app]} <= w )) || w=${#mark[$app]}
    done <<<"$rows"
    printf '%-16s %-6s %-28s %-*s %s\n' APP SLOT "NEXT RUN" "$w" "" SOURCE
    while IFS='|' read -r app slot src next; do
        [[ "$slot" == - ]] && slot="?" || printf -v slot '+%d:%02d' $((slot / 60)) $((slot % 60))
        printf '%-16s %-6s %-28s %-*s %s\n' "$app" "$slot" "$next" "$w" "${mark[$app]}" "$src"
    done <<<"$rows"
}

# Give every enabled app its own minute: slot i of n is offset + i * (240/n),
# the offset a hash of the machine id below one step, so two hosts do not line
# up. enable and disable call this in a condition: check every failure here.
timers_spread() {
    local app f hash step=0 offset=0 slot i=0
    local -a apps
    mapfile -t apps < <(timer_apps)
    if (( ${#apps[@]} )); then
        (( ${#apps[@]} <= 240 )) || die 1 "more than 240 enabled app timers: no minute for each"
        { [[ -s "$TIMER_MACHINE_ID" ]] && hash="$(sha256sum < "$TIMER_MACHINE_ID")"; } \
            || die 1 "cannot read $TIMER_MACHINE_ID"
        step=$(( 240 / ${#apps[@]} ))
        offset=$(( 16#${hash:0:8} % step ))
    fi
    for app in "${apps[@]}"; do
        slot=$(( offset + i++ * step ))
        f="$TIMER_UNIT_DIR/relrotate@$app.timer.d/$TIMER_SPREAD_CONF"
        ( umask 022
          mkdir -p "${f%/*}" \
              && printf '[Timer]\nOnCalendar=\nOnCalendar=*-*-* %d/4:%02d:00\nRandomizedDelaySec=0\n' \
                  $((slot / 60)) $((slot % 60)) > "$f.tmp" \
              && mv -fT "$f.tmp" "$f" ) || die 1 "cannot write $f (run as root)"
    done
    for f in "$TIMER_UNIT_DIR"/relrotate@*.timer.d/"$TIMER_SPREAD_CONF"; do
        app="${f%.timer.d/*}"; app="${app##*/relrotate@}"
        [[ " ${apps[*]} " != *" $app "* ]] || continue
        rm -f -- "$f" || die 1 "cannot remove $f (run as root)"
        rmdir -- "${f%/*}" 2>/dev/null || true   # stays when it holds other drop-ins
    done
    "$SYSTEMCTL" daemon-reload || die 1 "systemctl daemon-reload failed"
}
