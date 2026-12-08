#!/bin/sh
# Spawn a brand-new ocirc room and print a digest-pinned invite to share.
#
#   ./newroom.sh                    # encrypted, random uuid room
#   ./newroom.sh my-room            # encrypted, named room
#   ./newroom.sh --plain            # unencrypted room
#   ./newroom.sh --plain my-room
#
# An encrypted room asks everyone for a passphrase when they join. A
# --plain room bakes OCIRC_PLAIN=1 into the image so nobody is asked and
# the invite alone is enough.
#
# By default the client image is copied from ghcr.io. To use your own
# build with no other registry involved, hand over a saved image:
#
#   docker build -t ocirc . && docker save ocirc | ./newroom.sh --from -
#
# --from takes a tarball, - for stdin, or an unpacked directory, in OCI
# layout (what `docker save` writes since Docker 25, and what
# `docker buildx build -o type=oci` writes).
#
# The room repo on the ephemeral registry holds everything: the client
# image and the messages. Nothing in it is tagged. On the ephemeral
# registry a tag is what decides how long content lives, and a tag that
# is not a duration (like a per-platform :amd64) can outlive the room. So
# every manifest here, the image included, is pushed by digest and the
# registry's default expiry applies to all of it.
#
# The repo path is baked into the image env (OCIRC_REPO) so the invite
# needs no env vars: running the image drops you straight into the room.
# A running container can't see its own image reference, so the repo has
# to be baked in. That means rewriting each platform's config blob, its
# manifest, and the index on top, which is done here with curl and jq
# against the Distribution API. No crane, no docker.
#
# The printed @sha256 digest is the only way to address the image, and it
# pins the invite to these exact bytes.
set -eu

SRC="${OCIRC_IMAGE:-ghcr.io/jdolitsky/ocirc:latest}"
REG="${OCIRC_REGISTRY:-tmp.cgruser.dev}"
PLATFORMS="${OCIRC_PLATFORMS:-linux/amd64 linux/arm64}"

rand_hex() { od -An -tx1 -N"$1" /dev/urandom | tr -d ' \n'; }

if command -v uuidgen >/dev/null 2>&1; then
    DEFAULT_ROOM=$(uuidgen | tr '[:upper:]' '[:lower:]')
else
    DEFAULT_ROOM=$(rand_hex 16)
fi
usage() { echo "usage: newroom [--plain] [--from <oci tarball | dir | ->] [room-name]" >&2; exit 1; }

PLAIN=""
FROM=""
ROOM=""
while [ $# -gt 0 ]; do
    case "$1" in
        --plain) PLAIN=1 ;;
        --from) [ $# -ge 2 ] || usage; FROM="$2"; shift ;;
        -*) usage ;;
        *) ROOM="$1" ;;
    esac
    shift
done
ROOM="${ROOM:-$DEFAULT_ROOM}"
DST="$REG/$ROOM"

SRC_REG="${SRC%%/*}"
rest="${SRC#*/}"
case "$rest" in
    *@*) SRC_REPO="${rest%%@*}"; SRC_REF="${rest#*@}" ;;
    *:*) SRC_REPO="${rest%:*}"; SRC_REF="${rest##*:}" ;;
    *) SRC_REPO="$rest"; SRC_REF=latest ;;
esac

INDEX_MT='application/vnd.oci.image.index.v1+json'
ACCEPT='Accept: application/vnd.oci.image.index.v1+json, application/vnd.docker.distribution.manifest.list.v2+json, application/vnd.oci.image.manifest.v1+json, application/vnd.docker.distribution.manifest.v2+json'

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT INT TERM

die() { echo "newroom: $1" >&2; exit 1; }

# Every call here is safe to repeat, so ride out registry hiccups.
req() { curl -sf --retry 3 --retry-delay 1 --retry-all-errors "$@"; }

sha() {
    if command -v sha256sum >/dev/null 2>&1; then
        sha256sum "$1" | cut -d' ' -f1
    else
        shasum -a 256 "$1" | cut -d' ' -f1
    fi
}
size() { wc -c < "$1" | tr -d ' '; }

# Standard registry token dance: ask /v2/ where the token service is,
# then ask it for a token scoped to one repo. Echoes an auth header.
auth_header() { # $1 = registry, $2 = repo, $3 = actions
    chal=$(curl -s -o /dev/null -D - "https://$1/v2/" | tr -d '\r' \
        | awk 'tolower($1)=="www-authenticate:"')
    realm=$(printf '%s' "$chal" | sed -n 's/.*realm="\([^"]*\)".*/\1/p')
    service=$(printf '%s' "$chal" | sed -n 's/.*service="\([^"]*\)".*/\1/p')
    tok=""
    if [ -n "$realm" ]; then
        tok=$(req "$realm?service=$service&scope=repository:$2:$3" \
            | jq -r '.token // .access_token // empty')
    fi
    if [ -n "$tok" ]; then
        echo "Authorization: Bearer $tok"
    else
        echo "X-Ocirc-Auth: none"
    fi
}

# The client image comes from a registry, or from an OCI layout on disk
# when --from is given.
LAYOUT=""
SRC_AUTH=""
if [ -n "$FROM" ]; then
    if [ -d "$FROM" ]; then
        LAYOUT="$FROM"
    else
        LAYOUT="$TMP/layout"
        mkdir "$LAYOUT"
        if [ "$FROM" = - ]; then
            tar -xf - -C "$LAYOUT" || die "cannot unpack the image on stdin"
        else
            tar -xf "$FROM" -C "$LAYOUT" || die "cannot unpack $FROM"
        fi
    fi
    [ -f "$LAYOUT/index.json" ] && [ -d "$LAYOUT/blobs/sha256" ] \
        || die "--from needs an OCI layout (docker save on Docker 25+, or buildx -o type=oci)"
    SRC="the saved image"
    SRC_REF=$(jq -r '.manifests[0].digest' "$LAYOUT/index.json")
else
    SRC_AUTH=$(auth_header "$SRC_REG" "$SRC_REPO" pull)
fi
DST_AUTH=$(auth_header "$REG" "$ROOM" pull,push)

layout_blob() { # $1 = digest, $2 = output file
    cp "$LAYOUT/blobs/sha256/${1#sha256:}" "$2" 2>/dev/null \
        || die "the saved image is missing $1"
}

src_manifest() { # $1 = tag or digest, $2 = output file
    if [ -n "$LAYOUT" ]; then layout_blob "$1" "$2"; return; fi
    req -L -H "$SRC_AUTH" -H "$ACCEPT" -o "$2" \
        "https://$SRC_REG/v2/$SRC_REPO/manifests/$1" \
        || die "cannot fetch $SRC_REG/$SRC_REPO manifest $1"
}

src_blob() { # $1 = digest, $2 = output file
    if [ -n "$LAYOUT" ]; then
        layout_blob "$1" "$2"
    else
        req -L -H "$SRC_AUTH" -o "$2" \
            "https://$SRC_REG/v2/$SRC_REPO/blobs/$1" \
            || die "cannot fetch blob $1"
    fi
    [ "sha256:$(sha "$2")" = "$1" ] || die "blob $1 failed its digest check"
}

push_blob() { # $1 = file, $2 = digest
    req -o /dev/null -I -H "$DST_AUTH" \
        "https://$REG/v2/$ROOM/blobs/$2" && return 0
    loc=$(req -D - -o /dev/null -X POST -H "$DST_AUTH" \
        "https://$REG/v2/$ROOM/blobs/uploads/" \
        | tr -d '\r' | awk -F': ' 'tolower($1)=="location"{print $2}')
    [ -n "$loc" ] || die "cannot start an upload to $DST"
    case "$loc" in /*) loc="https://$REG$loc" ;; esac
    case "$loc" in *\?*) sep='&' ;; *) sep='?' ;; esac
    req -o /dev/null -T "$1" -H "$DST_AUTH" \
        -H 'Content-Type: application/octet-stream' \
        "$loc${sep}digest=$2" || die "cannot upload blob $2 to $DST"
}

# Push by digest, never by tag. Echoes the digest.
push_manifest() { # $1 = file, $2 = media type
    d="sha256:$(sha "$1")"
    req -o /dev/null -X PUT -H "$DST_AUTH" -H "Content-Type: $2" \
        --data-binary "@$1" "https://$REG/v2/$ROOM/manifests/$d" \
        || die "cannot push manifest $d to $DST"
    echo "$d"
}

# Copy one platform image into the room with OCIRC_REPO baked into its
# config. Echoes the new manifest's digest.
room_image() { # $1 = source manifest file, $2 = work dir
    cfg=$(jq -r '.config.digest' "$1")
    src_blob "$cfg" "$2/config.src"
    jq -c --arg repo "OCIRC_REPO=$DST" --arg plain "$PLAIN" \
        '.config.Env = ((.config.Env // [])
            | map(select(test("^OCIRC_(REPO|PLAIN)=") | not))
            + [$repo] + (if $plain == "" then [] else ["OCIRC_PLAIN=1"] end))' \
        "$2/config.src" > "$2/config"
    newcfg="sha256:$(sha "$2/config")"
    push_blob "$2/config" "$newcfg"

    for layer in $(jq -r '.layers[].digest' "$1"); do
        src_blob "$layer" "$2/layer"
        push_blob "$2/layer" "$layer"
    done

    jq -c --arg d "$newcfg" --argjson s "$(size "$2/config")" \
        '.config.digest = $d | .config.size = $s' "$1" > "$2/manifest"
    push_manifest "$2/manifest" "$(jq -r '.mediaType' "$1")"
}

src_manifest "$SRC_REF" "$TMP/top"

case "$(jq -r '.mediaType // ""' "$TMP/top")" in
    *index*|*manifest.list*)
        # A local build usually holds one platform, so platforms the
        # source doesn't have are skipped, not fatal.
        : > "$TMP/entries"
        for platform in $PLATFORMS; do
            os="${platform%%/*}"
            arch="${platform#*/}"
            entry=$(jq -c --arg os "$os" --arg arch "$arch" \
                'first(.manifests[] | select(.platform.os == $os
                    and .platform.architecture == $arch))' "$TMP/top")
            if [ -z "$entry" ]; then
                echo "skipping $platform: $SRC has no image for it" >&2
                continue
            fi
            echo "building $platform room image for $DST ..." >&2
            work="$TMP/$os-$arch"
            mkdir -p "$work"
            src_manifest "$(printf '%s' "$entry" | jq -r '.digest')" "$work/manifest.src"
            digest=$(room_image "$work/manifest.src" "$work")
            printf '%s' "$entry" | jq -c --arg d "$digest" \
                --argjson s "$(size "$work/manifest")" \
                '{mediaType, digest: $d, size: $s, platform}' >> "$TMP/entries"
        done
        case "$(grep -c . "$TMP/entries" || :)" in
            0) die "$SRC has no image for any of: $PLATFORMS" ;;
            # One platform: invite the image itself. With no index in the
            # way, docker on another architecture can still run it
            # (emulated) where an index would refuse.
            1) INVITE=$(jq -r '.digest' "$TMP/entries") ;;
            *)
                jq -sc --arg mt "$INDEX_MT" \
                    '{schemaVersion: 2, mediaType: $mt, manifests: .}' \
                    "$TMP/entries" > "$TMP/index"
                INVITE=$(push_manifest "$TMP/index" "$INDEX_MT")
                ;;
        esac
        ;;
    *)
        echo "building room image for $DST ..." >&2
        INVITE=$(room_image "$TMP/top" "$TMP")
        ;;
esac

if [ -n "$PLAIN" ]; then
    echo "room is ready. it is not encrypted: anyone with this line can read it." >&2
else
    # The invite gets people to the room; the passphrase lets them read
    # it. Send them through different channels.
    PHRASE="$(rand_hex 3)-$(rand_hex 3)-$(rand_hex 3)-$(rand_hex 3)"
    echo "room is ready. a passphrase nobody has used yet: $PHRASE" >&2
    echo "share the passphrase somewhere other than where you share this:" >&2
fi
echo "docker run -it --rm $DST@$INVITE"
