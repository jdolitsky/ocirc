#!/bin/sh
# ocirc — serverless IRC-style chat over an OCI registry.
#
# A room is a repo. For every hour of the clock a room has one
# deterministic "anchor" artifact, and each message is an empty artifact
# attached to the current hour's anchor as an OCI 1.1 referrer, with the
# nick and text inside manifest annotations. Clients poll the referrers
# API, which returns every message's annotations inline: reading an hour
# of the room is a single GET. The registry's own TTL garbage-collects
# the conversation, an hour at a time.
#
# Encryption is optional. Given a room passphrase, the client encrypts
# every message with a key stretched from it, and the registry (and
# anyone who finds the room) sees only ciphertext. The passphrase is
# asked for at startup and never leaves the container. With no
# passphrase, messages are plain annotations anyone can read.
#
# The client speaks the Distribution API directly with curl: no oras, no
# crane, no docker. Manifests are built with jq and pushed by digest, so
# messages never create tags.
set -eu

REG="${CHAT_REGISTRY:-tmp.cgruser.dev}"
ROOM_EXPLICIT="${ROOM:+1}"
ROOM="${ROOM:-lobby}"
POLL="${POLL_SECONDS:-2}"
HISTORY="${HISTORY:-20}"
HISTORY_HOURS="${HISTORY_HOURS:-24}"
case "$HISTORY_HOURS" in ''|*[!0-9]*) HISTORY_HOURS=24 ;; esac
[ "$HISTORY_HOURS" -le 48 ] || HISTORY_HOURS=48

INTERACTIVE=0
[ -t 0 ] && INTERACTIVE=1

# No nick given and a human is attached: let them pick one.
if [ -z "${NICK:-}" ] && [ "$INTERACTIVE" = 1 ]; then
    printf 'choose a nick: '
    IFS= read -r NICK || NICK=""
fi
NICK="${NICK:-anon-$(head -c3 /dev/urandom | od -An -tx1 | tr -d ' \n')}"

# The room passphrase, if any. Typed with echo off (rlwrap sees echo is
# off and keeps it out of the screen and the input history). Bots pass
# OCIRC_SECRET instead. No passphrase means an unencrypted session; rooms
# made with `newroom --plain` carry OCIRC_PLAIN so nobody is even asked.
SECRET="${OCIRC_SECRET:-}"
unset OCIRC_SECRET
if [ -z "$SECRET" ] && [ -z "${OCIRC_PLAIN:-}" ] && [ "$INTERACTIVE" = 1 ]; then
    printf 'room passphrase (enter for none): '
    stty -echo 2>/dev/null || :
    IFS= read -r SECRET || SECRET=""
    stty echo 2>/dev/null || :
    printf '\n'
fi

# Room names end up in registry paths, so restrict charset.
ROOM=$(printf '%s' "$ROOM" | tr '[:upper:]' '[:lower:]' | tr -cd 'a-z0-9_.-' | cut -c1-40)
[ -n "$ROOM" ] || { echo "invalid room name" >&2; exit 1; }

# Room images made by newroom.sh carry their own repo in OCIRC_REPO: the
# repo holds both the client image and the messages, so no ROOM env is
# needed. Explicit ROOM still works for direct runs (default room: lobby).
if [ -n "${OCIRC_REPO:-}" ] && [ -z "$ROOM_EXPLICIT" ]; then
    REPO="$OCIRC_REPO"
    REG="${OCIRC_REPO%%/*}"
    ROOM="${OCIRC_REPO##*/}"
else
    REPO="$REG/chat/$ROOM"
fi
RPATH="${REPO#*/}"

MANIFEST_MT='application/vnd.oci.image.manifest.v1+json'
MSG_AT='application/vnd.ocirc.msg.v2+json'

# The empty descriptor: config and sole layer of every ocirc artifact.
EMPTY_DIGEST='sha256:44136fa355b3678a1146ad16f7e8649e94fb4fc21fe77e8310c060f61caaff8a'
EMPTY=$(printf '{"mediaType":"application/vnd.oci.empty.v1+json","digest":"%s","size":2,"data":"e30="}' "$EMPTY_DIGEST")

# Messages hang off an anchor, and a registry may keep an anchor and
# everything attached to it alive together. One anchor per room would let
# a room that never goes quiet keep its whole history alive. So the
# anchor rotates every hour: each hour of conversation is its own small
# group that ages out on its own, however busy the room stays.
#
# An hour's anchor is a fixed artifact manifest that differs only in its
# hour number, so every client computes the same digest for the same
# hour with no coordination. This is protocol, not a knob: clients that
# disagreed on it would not see each other.
BUCKET_SECONDS=3600
anchor_json() { # $1 = hour number (unix time / 3600)
    printf '{"schemaVersion":2,"mediaType":"%s","artifactType":"application/vnd.ocirc.room.v2+json","config":%s,"layers":[%s],"annotations":{"chat.hour":"%s"}}' \
        "$MANIFEST_MT" "$EMPTY" "$EMPTY" "$1"
}
anchor_digest() { echo "sha256:$(anchor_json "$1" | sha256sum | cut -d' ' -f1)"; }

hex() { od -An -tx1 | tr -d ' \n'; }

# Stretch the passphrase into 64 bytes of key with Argon2id (memory-hard,
# so guessing passphrases against a captured room is expensive). The salt
# is the room's repo: the same passphrase in another room is another key.
# First half encrypts, second half authenticates. The passphrase itself
# is dropped as soon as the keys exist. No passphrase, no keys: the
# session is unencrypted.
ENC_KEY=""
MAC_KEY=""
if [ -n "$SECRET" ]; then
    KEYS=$(openssl kdf -keylen 64 \
        -kdfopt "hexpass:$(printf '%s' "$SECRET" | hex)" \
        -kdfopt "hexsalt:$(printf 'ocirc/v2/%s' "$REPO" | hex)" \
        -kdfopt iter:3 -kdfopt memcost:65536 -kdfopt lanes:1 \
        ARGON2ID | tr -d ':\n' | tr 'A-F' 'a-f')
    [ "${#KEYS}" = 128 ] || { echo "could not derive the room key" >&2; exit 1; }
    ENC_KEY=$(printf '%s' "$KEYS" | cut -c1-64)
    MAC_KEY=$(printf '%s' "$KEYS" | cut -c65-128)
    unset KEYS
fi
unset SECRET

mac() { # stdin -> hex HMAC-SHA256
    openssl dgst -sha256 -mac HMAC -macopt "hexkey:$MAC_KEY" -r | cut -d' ' -f1
}

# AES-256-CTR under a fresh random IV, then HMAC-SHA256 over the
# timestamp, IV and ciphertext (encrypt-then-MAC). Echoes iv.ct.tag.
seal() { # $1 = ts, $2 = plaintext
    iv=$(head -c16 /dev/urandom | hex)
    ct=$(printf '%s' "$2" | openssl enc -aes-256-ctr -K "$ENC_KEY" -iv "$iv" | base64 -w0)
    echo "$iv.$ct.$(printf '%s.%s.%s' "$1" "$iv" "$ct" | mac)"
}

# The tag is checked before anything is decrypted. A box that fails the
# check was sealed with a different passphrase (or tampered with) and
# stays shut. Echoes the plaintext.
unseal() { # $1 = ts, $2 = iv.ct.tag
    iv="${2%%.*}"
    rest="${2#*.}"
    ct="${rest%%.*}"
    tag="${rest#*.}"
    [ "${#tag}" = 64 ] || return 1
    [ "$(printf '%s.%s.%s' "$1" "$iv" "$ct" | mac)" = "$tag" ] || return 1
    printf '%s' "$ct" | base64 -d 2>/dev/null \
        | openssl enc -d -aes-256-ctr -K "$ENC_KEY" -iv "$iv" 2>/dev/null
}

STATE=$(mktemp -d)
LAST_DIGEST=""
ANCHORED=""
POLL_PID=""
trap 'kill "$POLL_PID" 2>/dev/null || :; stty echo 2>/dev/null || :; rm -rf "$STATE"' EXIT INT TERM
# The seen file is never empty (awk's NR==FNR idiom breaks on empty files).
echo '__none__' > "$STATE/seen"

say() { printf '\033[90m%s\033[0m\n' "$1"; }
prompt() { [ "$INTERACTIVE" = 1 ] && printf '> ' || :; }
clearline() { [ "$INTERACTIVE" = 1 ] && printf '\r\033[K' || :; }

TOKEN=$(curl -s "https://$REG/token?scope=repository:$RPATH:pull,push" \
    | jq -r '.token // "anonymous"')
AUTH="Authorization: Bearer $TOKEN"

ensure_empty_blob() {
    curl -sf -o /dev/null -H "$AUTH" \
        "https://$REG/v2/$RPATH/blobs/$EMPTY_DIGEST" && return 0
    loc=$(curl -sf -D - -o /dev/null -X POST -H "$AUTH" \
        "https://$REG/v2/$RPATH/blobs/uploads/" \
        | tr -d '\r' | awk -F': ' 'tolower($1)=="location"{print $2}')
    case "$loc" in /*) loc="https://$REG$loc" ;; esac
    case "$loc" in *\?*) sep='&' ;; *) sep='?' ;; esac
    curl -sf -o /dev/null -X PUT -H "$AUTH" \
        -H 'Content-Type: application/octet-stream' \
        --data-binary '{}' "$loc${sep}digest=$EMPTY_DIGEST"
}

put_manifest() { # $1 = manifest json; echoes its digest
    d="sha256:$(printf '%s' "$1" | sha256sum | cut -d' ' -f1)"
    curl -sf -o /dev/null -X PUT -H "$AUTH" \
        -H "Content-Type: $MANIFEST_MT" \
        --data-binary "$1" "https://$REG/v2/$RPATH/manifests/$d" || return 1
    echo "$d"
}

# The anchor for an hour has to exist before messages can point at it.
# Each client pushes it the first time it posts in that hour; the content
# is byte-identical for everyone, so repeats are harmless.
ensure_anchor() { # $1 = hour number
    [ "$ANCHORED" = "$1" ] && return 0
    put_manifest "$(anchor_json "$1")" >/dev/null || return 1
    ANCHORED="$1"
}

post() {
    ts=$(date +%s)
    hour=$((ts / BUCKET_SECONDS))
    if ! ensure_anchor "$hour"; then
        say "!! failed to send (registry hiccup, try again)"
        return 0
    fi
    anchor=$(anchor_json "$hour")
    # Sealed sessions put nick and text in one encrypted annotation.
    # Unencrypted ones put them in the open, with a random id so two
    # identical messages still get distinct digests.
    if [ -n "$ENC_KEY" ]; then
        box=$(seal "$ts" "$(jq -nc --arg n "$NICK" --arg m "$1" '{n: $n, m: $m}')")
        payload=$(jq -nc --arg ts "$ts" --arg box "$box" \
            '{"chat.ts": $ts, "chat.box": $box}')
    else
        payload=$(jq -nc --arg ts "$ts" --arg nick "$NICK" --arg msg "$1" \
            --arg id "$ts-$(head -c4 /dev/urandom | hex)" \
            '{"chat.id": $id, "chat.ts": $ts, "chat.nick": $nick, "chat.msg": $msg}')
    fi
    m=$(jq -nc \
        --argjson empty "$EMPTY" \
        --arg mt "$MANIFEST_MT" --arg at "$MSG_AT" \
        --arg anchor "$(anchor_digest "$hour")" --argjson asize "${#anchor}" \
        --argjson payload "$payload" \
        '{schemaVersion: 2, mediaType: $mt, artifactType: $at,
          config: $empty, layers: [$empty],
          subject: {mediaType: $mt, digest: $anchor, size: $asize},
          annotations: $payload}')
    if d=$(put_manifest "$m"); then
        LAST_DIGEST="$d"
    else
        say "!! failed to send (registry hiccup, try again)"
    fi
}

unsend() { # $1 = message digest
    code=$(curl -s -o /dev/null -w '%{http_code}' -X DELETE -H "$AUTH" \
        "https://$REG/v2/$RPATH/manifests/$1") || code=000
    case "$code" in
        2*) say "deleted ${1#sha256:} (clients that already saw it keep it on screen)" ;;
        401|403|405) say "!! $REG does not allow deleting. the message will expire with the rest of the room." ;;
        404) say "!! $1 is already gone" ;;
        *) say "!! could not delete $1 (registry hiccup, try again)" ;;
    esac
}

render() { # stdin: digest<TAB>ts<TAB>nick<TAB>msg lines, chronological
    while IFS="$(printf '\t')" read -r d ts nick msg; do
        hms=$(date -u -d "@$ts" +%H:%M:%S 2>/dev/null || echo '??:??:??')
        [ -n "${SHOW_IDS:-}" ] && hms="$hms ${d#sha256:}"
        printf '\033[90m[%s]\033[0m \033[36m<%s>\033[0m %b\n' "$hms" "$nick" "$msg"
    done
}

# One GET per hour returns that hour's messages with their annotations
# inline. The + in the
# artifactType must be %-encoded or it decodes as a space in the query.
# Rows are digest<TAB>ts<TAB>box<TAB>nick<TAB>msg. A sealed message has a
# box and "-" for nick and msg; an unencrypted one has "-" for the box.
# Anything whose fields are not shaped like ours is dropped here.
MSG_AT_ENC=$(printf '%s' "$MSG_AT" | sed 's/+/%2B/g')
fetch() { # $1 = hour number
    curl -sf -H "$AUTH" \
        "https://$REG/v2/$RPATH/referrers/$(anchor_digest "$1")?artifactType=$MSG_AT_ENC" \
        | jq -r 'def clean: tostring | gsub("\\p{Cc}"; "");
            def or_dash: if . == "" then "-" else . end;
            .manifests[]? | (.annotations // {}) as $a
            | [.digest, ($a["chat.ts"] // ""), ($a["chat.box"] // "-")]
              + (if $a["chat.box"] then ["-", "-"]
                 else [($a["chat.nick"] // "" | clean | or_dash),
                       ($a["chat.msg"] // "" | clean | or_dash)] end)
            | select((.[1] | test("^[0-9]{1,12}$"))
                and (.[2] | test("^(-|[0-9a-f]{32}\\.[A-Za-z0-9+/=]+\\.[0-9a-f]{64})$")))
            | @tsv'
}

# stdin: rows from fetch. stdout: digest<TAB>ts<TAB>nick<TAB>msg.
#  - An unencrypted message passes through. In a sealed session it is
#    flagged, since anyone could have posted it.
#  - A sealed message that opens with this session's key comes out in the
#    clear (control characters stripped).
#  - A sealed message that stays shut still comes out, as stars: you can
#    see that someone said something and when, and nothing else. The star
#    count follows the ciphertext length, which is all anyone without the
#    key has.
STARS='************************************************************'
open_rows() {
    while IFS="$(printf '\t')" read -r d ts box nick msg; do
        if [ "$box" = - ]; then
            [ -z "$ENC_KEY" ] || msg="$msg \\033[90m(not encrypted)\\033[0m"
            printf '%s\t%s\t%s\t%s\n' "$d" "$ts" "$nick" "$msg"
        elif [ -n "$ENC_KEY" ] && plain=$(unseal "$ts" "$box") && row=$(printf '%s' "$plain" \
            | jq -er --arg d "$d" --arg ts "$ts" \
                'def clean: tostring | gsub("\\p{Cc}"; "");
                 [$d, $ts, (.n | clean), (.m | clean)] | @tsv' 2>/dev/null); then
            printf '%s\n' "$row"
        else
            ct="${box#*.}"
            ct="${ct%.*}"
            n=$(( ${#ct} * 3 / 4 - 20 ))
            [ "$n" -ge 3 ] || n=3
            [ "$n" -le 60 ] || n=60
            printf '%s\t%s\t*****\t%s\n' "$d" "$ts" "$(printf '%s' "$STARS" | cut -c1-"$n")"
        fi
    done
}

# Each pass reads the hour before, the current hour and the hour after,
# which covers messages landing around the turn of the hour and clients
# whose clocks are a little off. The first pass also reads the earlier
# hours (HISTORY_HOURS of them) so there is history to replay.
poller() {
    first=1
    while :; do
        hour=$(( $(date +%s) / BUCKET_SECONDS ))
        : > "$STATE/now"
        if [ "$first" = 1 ]; then
            # All at once, so joining a quiet room is not a slow walk.
            h=$((hour + 1))
            while [ "$h" -ge $((hour - HISTORY_HOURS)) ]; do
                fetch "$h" > "$STATE/hour.$h" 2>/dev/null &
                h=$((h - 1))
            done
            wait
            cat "$STATE"/hour.* > "$STATE/now"
            rm -f "$STATE"/hour.*
        else
            for h in $((hour - 1)) "$hour" $((hour + 1)); do
                fetch "$h" >> "$STATE/now" || :
            done
        fi
        awk -F'\t' 'NR==FNR{seen[$1];next} !($1 in seen)' \
            "$STATE/seen" "$STATE/now" \
            | sort -t"$(printf '\t')" -k2,2n > "$STATE/new"
        if [ "$first" = 1 ]; then
            tail -n "$HISTORY" "$STATE/new" > "$STATE/replay"
            mv "$STATE/replay" "$STATE/new"
        fi
        # Only rows not shown before get here, so each message is
        # decrypted once.
        open_rows < "$STATE/new" > "$STATE/open"
        if [ -s "$STATE/open" ]; then
            clearline
            render < "$STATE/open"
            prompt
        fi
        first=0
        { cat "$STATE/seen"; cut -f1 "$STATE/now"; } | sort -u > "$STATE/seen.next"
        mv "$STATE/seen.next" "$STATE/seen"
        sleep "$POLL"
    done
}

# Joining creates the room if needed: the anchor push is idempotent.
ensure_empty_blob || { echo "cannot reach $REPO" >&2; exit 1; }
ensure_anchor "$(( $(date +%s) / BUCKET_SECONDS ))" || { echo "cannot create room in $REPO" >&2; exit 1; }

say "ocirc — room '$ROOM' on $REG as <$NICK>"
if [ -n "$ENC_KEY" ]; then
    say "messages are sealed with your passphrase and evaporate about a day after they are sent."
    say "anything sealed with a different passphrase shows up as stars."
else
    say "this session is not encrypted: what you say is public, and evaporates in about a day."
    say "messages sealed with a passphrase show up as stars."
fi
say "/quit leave · /help commands"
poller &
POLL_PID=$!

post ">> $NICK joined"
while prompt; IFS= read -r line; do
    case "$line" in
        "") continue ;;
        /quit) break ;;
        /oops)
            if [ -n "$LAST_DIGEST" ]; then
                unsend "$LAST_DIGEST"; LAST_DIGEST=""
            else
                say "nothing of yours to delete"
            fi ;;
        /del\ *) unsend "${line#/del }" ;;
        /help)
            say "/quit            leave"
            say "/oops            delete the last message you sent (if the registry allows deleting)"
            say "/del <digest>    delete any message by digest (run with SHOW_IDS=1 to see digests)"
            say "/who             why there is no roster" ;;
        /who|/names) say "(no roster — presence is just whoever is polling)" ;;
        /*) say "unknown command: $line" ;;
        *) post "$line" ;;
    esac
done
post "<< $NICK left"
