# shellcheck shell=bash
# relrotate: who is told, when, and how.
#
#   notify SUBJECT BODY [info|alert]   one event for this app; never fails
#   notify_digest_wanted               true when NOTIFY_POLICY keeps a summary
#   notify_digest_due                  true when that, or queued events, call for a summary
#   digest_flush                       send the queued events, one message per destination
#   deliver TITLE BODY FOOTER          mail and every NOTIFY destination
#   deliver_to DEST TITLE BODY FOOTER  one of them
#   send_chat KIND FILE TITLE BODY     one chat destination
#   notify_<kind> FILE TITLE BODY      adapter: sets NOTIFY_URL, NOTIFY_DATA,
#                                      NOTIFY_CTYPE, NOTIFY_HDR (discord, telegram,
#                                      ntfy, webhook); a new kind is one more adapter
#   notify_curl PROTO ...              the one curl call; URL and payload go in on stdin
#
# NOTIFY_POLICY is decided only here (notify_queues, notify_digest_wanted,
# notify_digest_due).
# The queue and the batch of the summary: spool.sh.
# Needs log, host_name (common.sh), spool.sh and USER_AGENT (source.sh); the
# caller sets APP, STATE_ROOT. Nothing here may change the result of an update;
# a failed summary does make update-all exit 1.

# Policy, one place: does this event wait for the summary?
#   each      every event now (default)
#   failures  alerts now, info events (updates, recoveries) in the summary
#   digest    everything in the summary
notify_queues() { [[ "$NOTIFY_POLICY" == digest || ( "$NOTIFY_POLICY" == failures && "$1" == info ) ]]; }
# Is there ever a summary to send (so update-all should run one)?
notify_digest_wanted() { [[ "$NOTIFY_POLICY" != each ]]; }
# Should update-all send one? The policy keeps a summary, or events queued under an
# earlier policy are still waiting (#227).
notify_digest_due() { notify_digest_wanted || spool_waiting; }

# notify SUBJECT BODY [info|alert]: one event for this app, now or queued; an
# event that cannot be queued goes out now.
notify() {
    local subject="$1" body="$2" level="${3:-alert}"
    log info event=notify subject="$subject" level="$level"
    if notify_queues "$level" && spool_append "$level" "$subject" "$body"; then return 0; fi
    deliver "$(host_name) $APP: $subject" "$body" "relrotate status $APP" || true
}

# notify_dests: one line per destination, mail first, then the NOTIFY entries.
notify_dests() {
    local d
    (( ${#NOTIFY[@]} )) || [[ -n "$MAIL_TO" ]] || log debug msg="no notification destination configured, skipping"
    [[ -z "$MAIL_TO" ]] || echo mail
    for d in "${NOTIFY[@]+"${NOTIFY[@]}"}"; do echo "$d"; done
}

# deliver_to DEST TITLE BODY FOOTER: one destination, "mail" or "kind:/file".
deliver_to() {
    if [[ "$1" == mail ]]; then send_mail "$2" "$3" "$4"; else send_chat "${1%%:*}" "${1#*:}" "$2" "$3"; fi
}

# deliver TITLE BODY FOOTER: send to mail and every NOTIFY destination.
# Returns 1 if any of them failed (each failure is logged).
deliver() {
    local rc=0 d
    while IFS= read -r d; do deliver_to "$d" "$1" "$2" "$3" || rc=1; done < <(notify_dests)
    return "$rc"
}

send_mail() {
    local title="$1" body="$2" footer="$3"
    [[ -n "$SENDMAIL" && -x "$SENDMAIL" ]] || { log warning msg="no sendmail found, mail to $MAIL_TO not sent (MAIL_TO=none turns mail off)"; return 1; }
    {
        [[ -n "$MAIL_FROM" ]] && printf 'From: %s\n' "$MAIL_FROM"
        printf 'To: %s\n' "$MAIL_TO"
        printf 'Subject: [relrotate] %s\n' "${title//[$'\r\n']/ }"
        printf 'Content-Type: text/plain; charset=utf-8\n\n'
        printf '%s\n\n' "$body"
        printf -- '-- \n%s\n' "$footer"
    } | timeout 20 "$SENDMAIL" -t -oi 7>&- 9>&- || { log warning msg="sending mail failed"; return 1; }
}

# notify_cap VAR MAX KEEP: cut VAR to KEEP characters plus a marker when it
# is longer than MAX. Discord takes 2000 characters, Telegram and ntfy 4096;
# a webhook gets more, but one curl argument must stay well below 128 KiB.
notify_cap() {
    local -n _v="$1"
    (( ${#_v} <= $2 )) || _v="${_v:0:$3}"$'\n'"[cut; see relrotate status]"
}

# The message of the chat kinds with one text field. Sets NOTIFY_TEXT (not
# printed: $(...) would eat trailing newlines).
notify_text() {
    NOTIFY_TEXT="[relrotate] $1"$'\n'"$2"
    notify_cap NOTIFY_TEXT 1900 1870
}

# Adapters. FILE (root-only, like the token files) holds the secret part:
# the URL for discord, ntfy and webhook; the bot token and the chat id on two
# lines for telegram. TITLE has no newlines. Return 1 (logged) when FILE is
# unusable.
notify_discord() {
    notify_text "$2" "$3"
    NOTIFY_URL="$(head -n1 "$1")"
    NOTIFY_DATA="$(jq -nc --arg t "$NOTIFY_TEXT" '{content: $t, allowed_mentions: {parse: []}}')"
}
notify_telegram() {
    local tok chat
    notify_text "$2" "$3"
    { read -r tok; read -r chat; } < "$1" || true
    [[ -n "${tok:-}" && -n "${chat:-}" ]] || { log warning msg="telegram file needs the bot token and the chat id on two lines" file="$1"; return 1; }
    NOTIFY_URL="https://api.telegram.org/bot$tok/sendMessage"
    NOTIFY_DATA="$(jq -nc --arg c "$chat" --arg t "$NOTIFY_TEXT" '{chat_id: $c, text: $t, disable_web_page_preview: true}')"
}
notify_ntfy() {
    local body="$3"
    notify_cap body 3500 3470
    NOTIFY_URL="$(head -n1 "$1")"; NOTIFY_CTYPE="text/plain; charset=utf-8"
    NOTIFY_HDR=(-H "Title: [relrotate] $2"); NOTIFY_DATA="$body"
}
notify_webhook() {
    local body="$3"
    notify_cap body 60000 59970
    NOTIFY_URL="$(head -n1 "$1")"
    NOTIFY_DATA="$(jq -nc --arg h "$(host_name)" --arg a "$APP" --arg t "$2" --arg b "$body" \
        '{source: "relrotate", host: $h, app: $a, title: $t, body: $b}')"
}

# cfg_quote VAR: quote VAR for a curl config file ("..." value): backslash, double
# quote and the whitespace curl unescapes (\n \t \r), so curl reads back the same bytes.
cfg_quote() {
    local -n _q="$1"
    _q="${_q//\\/\\\\}"; _q="${_q//\"/\\\"}"
    _q="${_q//$'\n'/\\n}"; _q="${_q//$'\t'/\\t}"; _q="${_q//$'\r'/\\r}"
}

# notify_curl PROTO CTYPE DATA [-H HEADER]...: POST DATA to NOTIFY_URL. The URL,
# the payload and the extra headers reach curl on stdin (--config -), never on
# its command line (ps shows it), and are never logged. 20 s at most: the app
# lock is held. The lock fds are closed for the child.
notify_curl() {
    local proto="$1" ctype="$2" data="$3" url="$NOTIFY_URL" hdrs="" h; shift 3
    cfg_quote url; cfg_quote data
    while (( $# >= 2 )); do h="$2"; cfg_quote h; hdrs+="header = \"$h\""$'\n'; shift 2; done
    printf 'url = "%s"\ndata-raw = "%s"\n%s' "$url" "$data" "$hdrs" | timeout 20 "$CURL" -fsS --retry 2 --retry-delay 3 \
        --connect-timeout 10 --max-time 18 -o /dev/null \
        -A "$USER_AGENT" "${CURL_OPTS[@]+"${CURL_OPTS[@]}"}" --proto "$proto" --proto-redir "$proto" \
        -H "Content-Type: $ctype" --config - 7>&- 9>&-
}

# send_chat KIND FILE TITLE BODY: build the payload with the kind's adapter,
# check the URL scheme, send.
send_chat() {
    local kind="$1" file="$2" title="${3//[$'\r\n']/ }" body="$4"
    # Locals, seen by the adapter and notify_curl through dynamic scope: the
    # URL and token do not outlive the send (a hook runs in this process later).
    local NOTIFY_URL="" NOTIFY_DATA="" NOTIFY_TEXT="" NOTIFY_CTYPE=application/json
    local -a NOTIFY_HDR=()
    [[ -r "$file" ]] || { log warning msg="notify destination file is not readable" kind="$kind" file="$file"; return 1; }
    case "$kind" in
        discord|telegram|ntfy|webhook) "notify_$kind" "$file" "$title" "$body" || return 1 ;;
        *) log warning msg="unknown NOTIFY kind (discord|telegram|ntfy|webhook)" kind="$kind"; return 1 ;;
    esac
    NOTIFY_URL="${NOTIFY_URL//[[:space:]]/}"
    local proto="=https"
    case "$kind:$NOTIFY_URL" in
        *:https://*) ;;
        webhook:http://*) proto="=http,https" ;;   # a bot on the local network
        webhook:*) log warning msg="notify URL must be http(s)" kind="$kind" file="$file"; return 1 ;;
        *) log warning msg="notify URL must be https" kind="$kind" file="$file"; return 1 ;;
    esac
    notify_curl "$proto" "$NOTIFY_CTYPE" "$NOTIFY_DATA" "${NOTIFY_HDR[@]+"${NOTIFY_HDR[@]}"}" \
        || { log warning msg="sending notification failed" kind="$kind"; return 1; }
}

# digest_fail LOGMSG SUBJECT BODY: something the summary needs is broken.
digest_fail() {
    log err msg="$1"
    # deliver, not notify: a summary policy would queue this for the summary
    # that cannot be sent. No dry run gets here (digest, update-all).
    deliver "$(host_name): $2" "$3" "relrotate status" || true
}

# digest_flush: send everything queued (NOTIFY_POLICY failures|digest) as one
# message per destination (spool.sh keeps the batch and who has what). A
# destination that fails gets what it missed next time; the others are not held
# up. Fails when the summary did not go out everywhere (or had nowhere to go),
# events were held back, the progress could not be saved or the batch could not
# be removed; update-all then exits 1, as digest does. A lock or batch that
# cannot be used ends the run here with exit 1.
digest_flush() {
    # The summary belongs to no app: its log lines and the webhook payload carry app=""
    local APP="" rc=0 d f
    local -a dests=()
    spool_claim || { rc=1; f="${SPOOL_PATH:-}"; case "$SPOOL_ERR" in
        lock)
            digest_fail "cannot open the lock file $f (full or read-only filesystem, or no permission?); no summary was sent" \
                "cannot open the digest lock file, no summary sent" \
                "relrotate could not open $f (full or read-only filesystem, or no permission?). No summary was sent. Every summary run sends this until the lock file can be opened."
            exit 1 ;;
        busy) die 1 "another relrotate digest is running" ;;
        batch)
            digest_fail "cannot read the waiting batch $f (permissions or ownership, or a read error?); kept, no summary was sent" \
                "cannot read the waiting summary batch, no summary sent" \
                "relrotate could not read $f (permissions or ownership, or a read error?). It is kept and no summary is sent; queued events wait behind it. Every summary run sends this until the batch can be read."
            exit 1 ;;
        upgrade) return 1 ;;
        queue)
            digest_fail "cannot open the queue file $f (full or read-only filesystem, or no permission?); the queued events are not sent" \
                "cannot open the summary queue file, queued events not sent" \
                "relrotate could not open $f (full or read-only filesystem, or no permission?). Events in it are not sent; an older batch that is waiting is still tried. Every summary run sends this until the queue file can be opened." ;;
    esac; }
    if (( ! SPOOL_N )); then
        (( ! rc )) && spool_finish || return 1
        log info event=digest-empty; return 0
    fi
    mapfile -t dests < <(notify_dests)
    for d in "${dests[@]}"; do
        (( ${SPOOL_GOT[$d]:-0} < SPOOL_N )) || continue
        digest_send "$d" || continue
        spool_ack "$d" "$SPOOL_N" \
            || { log warning msg="could not save the send progress $(spool_batch); a later summary may send events again" dest="$d"; rc=1; }
    done
    spool_finish "${dests[@]}" || return 1
    return "$rc"
}

# digest_send DEST: one message to DEST for the events in the batch lines it
# has not had (spool_pending). Returns 1, nothing sent, if there is no event to
# show or it cannot be rendered.
digest_send() {
    local raw slice n alerts title body
    # one condition: errexit is off here, since digest_flush tests the result.
    # The body: alerts first, with their full text; then the rest, one line each.
    if ! { raw="$(spool_pending "$1")" && slice="$(digest_events <<<"$raw")" \
        && n="$(jq -s length <<<"$slice")" && (( n )) \
        && alerts="$(jq -s 'map(select(.level != "info")) | length' <<<"$slice")" \
        && body="$(jq -rs '
            (map(select(.level != "info")) | map("\(.t) \(.app): \(.subject)\n    \(.body)")) +
            (map(select(.level == "info")) | map("\(.t) \(.app): \(.subject)"))
            | join("\n")' <<<"$slice")" && [[ -n "$body" ]]; }; then
        log warning msg="no readable summary in the batch; not sent, batch kept" dest="$1"
        return 1
    fi
    local dropped=$(( $(wc -l <<<"$raw") - n ))
    (( ! dropped )) || log warning msg="dropped unreadable summary lines" lines="$dropped" dest="$1"
    title="$(host_name): $n event$( (( n == 1 )) || echo s)$( (( alerts == 0 )) || echo ", $alerts need attention")"
    deliver_to "$1" "$title" "$body" "relrotate status" && log info event=digest-sent events="$n" dest="$1"
}
