# shellcheck shell=bash
# relrotate: the events waiting for the summary, as a small spool.
#
#   spool_append LEVEL SUBJECT BODY  queue one event (of $APP)
#   spool_claim                      take the digest lock, move the queue into the batch
#   spool_pending DEST               the batch lines DEST has not had
#   spool_waiting                    is anything queued or batched, whatever the policy
#   spool_ack DEST COUNT             DEST has the first COUNT batch lines
#   spool_finish DEST...             drop the batch once every DEST has all of it
#
# Two files in $STATE_ROOT. The queue, .outbox: one JSON line per event,
# appended under its own lock. The batch, .outbox.batch, is what is being sent,
# with the progress in the same file:
#   COUNT DEST    one line per destination: it has the first COUNT event lines
#   --            ends the progress (always there)
#   {...}         the event lines, as in the queue
# The batch is only ever replaced whole (spool_save: one tmp file, one rename),
# so its counts always belong to its lines. A failure leaves it as it was.
#
# Needs log (common.sh); the caller sets STATE_ROOT and APP.

DIGEST_KEEP=1000
SPOOL_N=0                # event lines in the claimed batch
declare -gA SPOOL_GOT=() # DEST -> how many of them it has

spool_file() { printf '%s/.outbox' "$STATE_ROOT"; }
spool_batch() { printf '%s.batch' "$(spool_file)"; }

# spool_append LEVEL SUBJECT BODY: returns 1 (logged) if the event was not queued.
spool_append() {
    local line q; q="$(spool_file)"
    # one condition: errexit is off here, since notify tests the result.
    # A failed append can leave half a line: end it first, or this event joins it and is dropped.
    # shellcheck disable=SC2094  # tail only reads; fd 8 appends under the lock
    if ! { line="$(jq -nc --arg t "$(date -Is)" --arg a "$APP" --arg l "$1" --arg s "$2" --arg b "$3" \
            '{t: $t, app: $a, level: $l, subject: $s, body: $b}')" \
        && { flock 8 && { [[ ! -s "$q" ]] || (( $(tail -c1 -- "$q" | wc -l) )) || echo >&8; } \
            && printf '%s\n' "$line" >&8; } 8>>"$q"; }; then
        log warning msg="could not queue the notification for the summary"
        return 1
    fi
}

# digest_events: the events among the queue or batch lines on stdin. A torn or
# edited line, or JSON that is no event, is left out: it must not block the rest.
digest_events() {
    jq -cR 'fromjson? | select(type == "object" and (.subject | type) == "string" and (.app | type) == "string" and (.level | type) == "string") | .t //= "" | .body //= ""'
}

# The batch's event lines, and the variants a rewrite needs. GNU sed keeps a
# last line without a newline as it is.
spool_events() { sed '0,/^--$/d' -- "$(spool_batch)"; }
spool_events_first() { spool_events | head -n "-$1"; }   # all but the last N
spool_events_last() { spool_events | tail -n "$1"; }
# The batch's lines plus LINES. A half line already there is ended first, so
# that no event joins it.
spool_events_plus() {
    local b; b="$(spool_batch)"
    [[ ! -s "$b" ]] || { spool_events && { (( $(tail -c1 -- "$b" | wc -l) )) || echo; }; } || return 1
    printf '%s\n' "$1"
}

spool_header() {
    local d
    # return inside the loop: its own status is only the last destination's
    for d in "${!SPOOL_GOT[@]}"; do printf '%s %s\n' "${SPOOL_GOT[$d]}" "$d" || return 1; done
    echo --
}

# spool_save CMD...: replace the batch: the progress in SPOOL_GOT, then the
# event lines CMD prints.
spool_save() {
    local b; b="$(spool_batch)"
    # -T: a directory at the batch fails the write instead of receiving the tmp file.
    # shellcheck disable=SC2015  # the cleanup is meant to run when either step fails
    { spool_header && "$@"; } > "$b.tmp" && mv -fT -- "$b.tmp" "$b" || { rm -f -- "$b.tmp" 2>/dev/null; return 1; }
}

# spool_load: SPOOL_N and SPOOL_GOT from the batch (nothing without one).
# Returns 1 if it cannot be read or has no "--" line: that is not an empty batch.
spool_load() {
    local b line="" total head=0 d; b="$(spool_batch)"
    SPOOL_N=0 SPOOL_GOT=()
    [[ -e "$b" ]] || return 0
    # grep -c, not wc -l: a half line without a newline counts, as it does for tail.
    # The file is an argument, so status 1 is only "no lines"; a failed open or read is 2.
    # grep's own error line stays: it says why.
    total="$(grep -c '' -- "$b")" || (( $? == 1 )) || return 1
    (( total )) || return 0
    while IFS= read -r line; do
        head=$(( head + 1 ))
        [[ "$line" != -- ]] || break
        [[ "$line" =~ ^([0-9]+)\ (.+)$ ]] || return 1
        SPOOL_GOT["${BASH_REMATCH[2]}"]="${BASH_REMATCH[1]}"
    done < "$b"
    [[ "$line" == -- ]] || return 1
    SPOOL_N=$(( total - head ))
    (( SPOOL_N )) || SPOOL_GOT=()
    for d in "${!SPOOL_GOT[@]}"; do
        (( ${SPOOL_GOT[$d]} <= SPOOL_N )) || {
            log warning msg="summary progress larger than the batch is stale; sending the batch from the start" dest="$d"
            SPOOL_GOT["$d"]=0
        }
    done
}

# Before 0.4.4 a batch was two files: .outbox.sending (the event lines) and
# .outbox.sending.sent ("COUNT DEST" lines; older still, bare destination names:
# they had the whole batch). Carry them over into the batch once and remove
# them. While one cannot be removed, the run stops before the queue is touched.
# Returns 2 with SPOOL_ERR set, as spool_claim does.
spool_upgrade() {
    local old b n line c d; old="$(spool_file).sending"; b="$(spool_batch)"
    if [[ -e "$old" ]]; then
        # A batch is waiting already (an older relrotate ran in between, or a kill
        # hit between the two steps below): the old one follows once it is gone.
        [[ ! -e "$b" ]] || return 0
        n="$(grep -c '' -- "$old")" || (( $? == 1 )) || { SPOOL_ERR=batch SPOOL_PATH="$old"; return 2; }
        SPOOL_GOT=()
        if [[ -r "$old.sent" ]]; then
            while IFS= read -r line; do
                [[ -n "$line" ]] || continue
                c="${line%% *}"; d="${line#* }"
                if [[ "$c" =~ ^[0-9]+$ && "$line" == *" "* ]]; then SPOOL_GOT["$d"]="$c"; else SPOOL_GOT["$line"]="$n"; fi
            done < "$old.sent"
        fi
        (( ! n )) || spool_save cat -- "$old" || {
            log warning msg="could not carry the waiting batch $old over into $b; no summary was sent, queued events kept"
            SPOOL_ERR=upgrade; return 2
        }
        # In one place only: if the old batch stays, the copy goes, and the next run starts over.
        rm -f -- "$old" || {
            (( ! n )) || rm -f -- "$b" || true
            log warning msg="cannot remove the old batch $old; no summary was sent, queued events kept"
            SPOOL_ERR=upgrade; return 2
        }
    fi
    rm -f -- "$old.sent" || {
        log warning msg="cannot remove the leftover send progress $old.sent; no summary was sent, queued events kept"
        SPOOL_ERR=upgrade; return 2
    }
    rm -f -- "$old.tmp" "$old.sent.tmp" 2>/dev/null || true   # temp files of a killed older run
}

# spool_take QUEUE: the locked part of spool_claim. The queue is emptied only
# once the batch holds its events. Returns 1 (logged) if events were held back.
spool_take() {
    local q="$1" n_in n_ok=0 new
    [[ -s "$q" ]] || return 0
    n_in="$(grep -c '' < "$q")"
    if ! { new="$(digest_events < "$q")" && { [[ -z "$new" ]] || spool_save spool_events_plus "$new"; }; }; then
        log warning msg="could not copy the queued events for sending; kept for the next summary"
        return 1
    fi
    [[ -z "$new" ]] || n_ok="$(wc -l <<<"$new")"
    SPOOL_N=$(( SPOOL_N + n_ok ))
    if : > "$q"; then
        (( n_in == n_ok )) || log warning msg="dropped unreadable summary lines" lines="$(( n_in - n_ok ))"
        return 0
    fi
    log warning msg="could not empty the queue file $q; its events are kept for the next summary"
    # A copy left in the batch would be added again every run, and DIGEST_KEEP would push out older events.
    if (( n_ok )); then
        if spool_save spool_events_first "$n_ok"; then SPOOL_N=$(( SPOOL_N - n_ok ))
        else log warning msg="could not take the copied events out of $(spool_batch) again; they may be sent twice"; fi
    fi
    return 1
}

# spool_claim: take the digest lock (fd 7, held until the process ends), then
# move the queue into the batch, so runs that queue meanwhile are not lost.
# Sets SPOOL_N. Returns:
#   0  ok
#   1  degraded, the batch can still be sent. SPOOL_ERR: queue (cannot be
#      opened; not logged yet) or held (queued events held back; logged)
#   2  nothing can be sent. SPOOL_ERR: lock, busy (another run has the lock),
#      batch (cannot be read; kept) - not logged yet - or upgrade (logged)
# SPOOL_PATH is the file SPOOL_ERR is about (lock, batch, queue).
spool_claim() {
    local q; q="$(spool_file)"
    SPOOL_N=0 SPOOL_ERR="" SPOOL_PATH="$STATE_ROOT/.digest.lock"
    mkdir -p "$STATE_ROOT" || true   # if this fails, so does the open below, which reports it
    # bash's own error line stays: it says why (read-only, permission, full).
    exec 7>"$SPOOL_PATH" || { SPOOL_ERR=lock; return 2; }
    flock -n 7 || { SPOOL_ERR=busy; return 2; }
    spool_upgrade || return 2
    spool_load || { SPOOL_ERR=batch SPOOL_PATH="$(spool_batch)"; return 2; }
    # Probed first: a failed redirection on the block below would pass for an empty queue.
    : >>"$q" || { SPOOL_ERR=queue SPOOL_PATH="$q"; return 1; }
    # shellcheck disable=SC2094  # fd 8 only holds the lock; writers append
    # shellcheck disable=SC2034  # SPOOL_ERR and SPOOL_PATH are read by the caller
    { flock 8 && spool_take "$q"; } 8>>"$q" || { SPOOL_ERR=held; return 1; }
}

# spool_waiting: is anything waiting for a summary, in the queue or the batch,
# whatever NOTIFY_POLICY says now? Reads only, takes no lock. A batch that cannot
# be read counts: the summary run reports why.
spool_waiting() {
    [[ -s "$(spool_file)" ]] && return 0
    spool_load 2>/dev/null || return 0
    (( SPOOL_N ))
}

# spool_pending DEST: the batch lines DEST has not had.
spool_pending() { spool_events | tail -n "+$(( ${SPOOL_GOT[$1]:-0} + 1 ))"; }

# spool_ack DEST COUNT: DEST has the first COUNT lines. Returns 1 if that could
# not be saved; this run still knows it.
spool_ack() { SPOOL_GOT["$1"]="$2"; spool_save spool_events; }

# spool_finish DEST...: the end of a run, with the current destinations. Removes
# the batch once each has all of it. Otherwise it stays, for the ones that lack
# events (without any destination, for a later one), cut to the newest
# DIGEST_KEEP, and the result is 1; so is a failed removal.
spool_finish() {
    local b d c drop all=$(( $# > 0 )) why="a destination keeps failing"
    b="$(spool_batch)"
    if (( ! SPOOL_N )); then
        rm -f -- "$b" || { log warning msg="nothing to send, but could not remove $b"; return 1; }
        return 0
    fi
    for d; do (( ${SPOOL_GOT[$d]:-0} >= SPOOL_N )) || all=0; done
    if (( all )); then
        log info event=digest-sent events="$SPOOL_N"
        rm -f -- "$b" || { log warning msg="summary sent, but could not remove $b; a later summary may send events again or stop here"; return 1; }
        return 0
    fi
    if (( $# )); then
        log warning msg="summary not sent everywhere; retried next time for the rest" events="$SPOOL_N"
    else
        why="no notification destination"
        log warning msg="no notification destination (MAIL_TO=none, no NOTIFY); $(( SPOOL_N > DIGEST_KEEP ? DIGEST_KEEP : SPOOL_N )) events kept"
    fi
    (( SPOOL_N > DIGEST_KEEP )) || return 1
    drop=$(( SPOOL_N - DIGEST_KEEP ))
    for d in "${!SPOOL_GOT[@]}"; do c="${SPOOL_GOT[$d]}"; SPOOL_GOT["$d"]=$(( c > drop ? c - drop : 0 )); done
    spool_save spool_events_last "$DIGEST_KEEP" \
        || { log warning msg="could not save the send progress $b; the batch is not trimmed"; return 1; }
    SPOOL_N="$DIGEST_KEEP"
    log warning msg="$why; dropped the oldest summary events" dropped="$drop" kept="$DIGEST_KEEP"
    return 1
}
