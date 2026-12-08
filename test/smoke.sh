#!/bin/sh
# End-to-end check against the live registry. Builds nothing itself.
#
#   test/smoke.sh [image] [multi-platform-oci-tarball]
#
# image is a local docker image holding this checkout's client (default:
# ocirc). The optional tarball is a multi-platform build in OCI layout,
# used to check that newroom keeps every platform.
#
# What it proves:
#   - newroom --from makes a room with no tags
#   - two clients that share a passphrase read each other
#   - a client without the passphrase sees stars, never the text
#   - a --plain room does not ask for a passphrase
set -eu

IMAGE="${1:-ocirc}"
MULTI="${2:-}"
REG="${OCIRC_REGISTRY:-tmp.cgruser.dev}"
HERE=$(cd "$(dirname "$0")/.." && pwd)
OUT=$(mktemp -d)
trap 'rm -rf "$OUT"' EXIT INT TERM

fail() { echo "FAIL: $1" >&2; exit 1; }
pass() { echo "ok: $1"; }

# Strip colours so the assertions read plain text.
plain() { LC_ALL=C sed 's/'"$(printf '\033')"'\[[0-9;]*m//g' "$1"; }
has() { plain "$1" | LC_ALL=C grep -qF -- "$2"; }

invite_of() { grep '^docker run' "$1" | sed 's/^docker run -it --rm //'; }

tags_of() { # $1 = invite
    repo="${1%@*}"
    curl -sf --retry 3 --retry-all-errors -H 'Authorization: Bearer anonymous' \
        "https://$REG/v2/${repo#*/}/tags/list" | jq -c '.tags // []'
}

echo "== encrypted room from a local build"
docker save "$IMAGE" | "$HERE/newroom.sh" --from - > "$OUT/enc" 2>"$OUT/enc.err" \
    || { cat "$OUT/enc.err" >&2; fail "newroom --from failed"; }
ENC=$(invite_of "$OUT/enc")
[ -n "$ENC" ] || fail "newroom printed no invite"
grep -q 'passphrase' "$OUT/enc.err" || fail "encrypted room did not suggest a passphrase"
[ "$(tags_of "$ENC")" = "[]" ] || fail "room has tags: $(tags_of "$ENC")"
pass "room created with no tags"

docker pull -q "$ENC" >/dev/null || fail "invite image does not pull"
pass "invite pulls by digest"

client() { # $1 = output file, then docker args; stdin = what to say
    out="$1"; shift
    docker run --rm -i -e POLL_SECONDS=1 "$@" "$ENC" > "$out" 2>&1
}
(sleep 5; echo "hello from alice"; sleep 20) | client "$OUT/alice" -e NICK=alice -e OCIRC_SECRET=smoke-pw &
(sleep 10; echo "hello from bob"; sleep 15) | client "$OUT/bob" -e NICK=bob -e OCIRC_SECRET=smoke-pw &
(sleep 15; echo "hello from lurker"; sleep 10) | client "$OUT/lurker" -e NICK=lurker &
wait

has "$OUT/bob" '<alice> hello from alice' || fail "bob did not read alice"
has "$OUT/alice" '<bob> hello from bob' || fail "alice did not read bob"
pass "clients sharing a passphrase read each other"

has "$OUT/lurker" '<*****>' || fail "lurker saw no stars"
if has "$OUT/lurker" 'hello from alice' || has "$OUT/lurker" 'hello from bob' \
    || has "$OUT/lurker" '<alice>' || has "$OUT/lurker" '<bob>'; then
    fail "lurker read sealed content"
fi
pass "a client without the passphrase sees only stars"

has "$OUT/alice" '<lurker> hello from lurker (not encrypted)' \
    || fail "sealed client did not flag the unencrypted message"
pass "unencrypted messages are flagged in a sealed session"

echo "== unencrypted room"
docker save "$IMAGE" | "$HERE/newroom.sh" --plain --from - > "$OUT/pl" 2>"$OUT/pl.err" \
    || { cat "$OUT/pl.err" >&2; fail "newroom --plain failed"; }
PL=$(invite_of "$OUT/pl")
[ "$(tags_of "$PL")" = "[]" ] || fail "plain room has tags"
(sleep 6) | docker run --rm -i -e NICK=solo -e POLL_SECONDS=1 "$PL" > "$OUT/solo" 2>&1
has "$OUT/solo" 'not encrypted' || fail "plain room did not start an unencrypted session"
has "$OUT/solo" '<solo> >> solo joined' || fail "plain room did not show the join"
pass "--plain room chats with no passphrase"

if [ -n "$MULTI" ]; then
    echo "== multi-platform source"
    "$HERE/newroom.sh" --from "$MULTI" > "$OUT/multi" 2>"$OUT/multi.err" \
        || { cat "$OUT/multi.err" >&2; fail "newroom --from <multi> failed"; }
    M=$(invite_of "$OUT/multi")
    repo="${M%@*}"
    archs=$(curl -sf --retry 3 --retry-all-errors -H 'Authorization: Bearer anonymous' \
        -H 'Accept: application/vnd.oci.image.index.v1+json' \
        "https://$REG/v2/${repo#*/}/manifests/${M#*@}" \
        | jq -c '[.manifests[].platform.architecture] | sort')
    [ "$archs" = '["amd64","arm64"]' ] || fail "expected amd64+arm64, got $archs"
    [ "$(tags_of "$M")" = "[]" ] || fail "multi-platform room has tags"
    docker pull -q "$M" >/dev/null || fail "multi-platform invite does not pull"
    pass "multi-platform source keeps both platforms"
fi

echo "all good"
