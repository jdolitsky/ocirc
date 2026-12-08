# ocirc

IRC-style chat with no chat server. Clients talk to an anonymous, ephemeral
OCI registry
([`tmp.cgruser.dev`](https://edu.chainguard.dev/chainguard/containers/registry/temporary-registry/))
and nothing else. There is no websocket, no broker, and no database. All
state is ordinary registry content: a room is a repo, a message is an OCI
1.1 referrer artifact, an hour of history is one call to the referrers
API, and retention is handled by the registry's TTL. Nothing in a room is tagged,
not even the client image. Rooms can be encrypted: messages are sealed on
the client with a room passphrase, so the registry (and anyone who finds
the room) holds only ciphertext. Clients never connect to each other, and the client
itself is a shell script that speaks the Distribution API over curl.

```
  alice ──┐                          ┌── bob
          │   push message manifest  │
          ├────────────────────────► │
          │                          │
          │   tmp.cgruser.dev/<room> │
          │                          │
          ◄──── poll referrers ──────┤
          │     (one GET, inline     │
  carol ──┘      annotations)        └── dave
```

## Create a room and invite friends

A room is a repo on the ephemeral registry, and that one repo holds
everything: the client image and the messages. Creating one takes nothing
but docker. Pick one:

**Encrypted room** (everyone types a shared passphrase when they join):

```sh
docker run --rm ghcr.io/jdolitsky/ocirc newroom
```

```
room is ready. a passphrase nobody has used yet: 1dab8f-726ff3-5f2c78-abce72
share the passphrase somewhere other than where you share this:
docker run -it --rm tmp.cgruser.dev/9f1c2ab4-71d2-4f05-9e57-0c2b9a6f3d11@sha256:ab12...ef90
```

Send the `docker run` line to your friends, and send the passphrase some
other way.

**Unencrypted room** (the invite is all anyone needs, and anyone who finds
the room can read it):

```sh
docker run --rm ghcr.io/jdolitsky/ocirc newroom --plain
```

```
room is ready. it is not encrypted: anyone with this line can read it.
docker run -it --rm tmp.cgruser.dev/9f1c2ab4-71d2-4f05-9e57-0c2b9a6f3d11@sha256:ab12...ef90
```

Either command takes a room name as a last argument if you don't want a
random uuid. From a checkout, `./newroom.sh` and `./newroom.sh --plain` do
the same and need only `curl` and `jq`.

**Optional: no ghcr at all.** The commands above copy the published client
image from ghcr.io into the room. If you would rather not depend on that,
build the client from this repo and make the room from your own build:

```sh
git clone https://github.com/jdolitsky/ocirc && cd ocirc
docker build -t ocirc . && docker save ocirc | ./newroom.sh --from -
```

Add `--plain` for an unencrypted room. Only the person creating the room
needs the checkout. Friends still run the printed `docker run` line and
pull from `tmp.cgruser.dev` alone. The room image is built for your
machine's architecture, so a friend on a different one runs it emulated.
This needs Docker 25 or newer, which is when `docker save` started writing
an OCI layout.

Or skip room creation and jump straight into a named room under
`tmp.cgruser.dev/chat/`:

```sh
# encrypted: prompts for the passphrase
docker run -it --rm -e ROOM=my-room ghcr.io/jdolitsky/ocirc

# unencrypted: no prompt
docker run -it --rm -e ROOM=my-room -e OCIRC_PLAIN=1 ghcr.io/jdolitsky/ocirc
```

There are no accounts, no tokens, and no server to stand up. The pieces of
an invite:

1. **The repo is the room.** The client image is copied into
   `tmp.cgruser.dev/<room>`, and messages live in the same repo the image
   came from. The repo path rides along inside the image env
   (`OCIRC_REPO`), because a running container can't see its own image
   reference. Baking an env var means rewriting each platform's config
   blob, then its manifest, then the index that points at them.
   `newroom.sh` does that with curl and jq against the Distribution API.
2. **No tags, anywhere.** On the ephemeral registry a tag decides how long
   content is served, and a stray tag (an earlier version left `:amd64`
   and `:arm64` behind) can keep a room around after it should be gone.
   So the image index, both platform images, and every message are pushed
   by digest. The room's tag list is always empty and nothing in it has a
   name to hang on to.
3. **A uuid room name.** Rooms have no access control. The repo name gets
   you in the door, so it should be unguessable.
4. **A digest is the only address.** With no tag there is nothing for
   someone else to re-push. The `@sha256:...` in the invite makes Docker
   verify that your friends run exactly the image you created.
5. **A passphrase, shared separately (encrypted rooms).** The invite gets
   someone to the room. The passphrase is what lets them read it. Anyone
   holding only the invite sees a room full of stars. The passphrase
   `newroom` prints is a suggestion: any phrase works, as long as everyone
   types the same one. A `--plain` room has `OCIRC_PLAIN=1` baked into its
   image next to `OCIRC_REPO`, so the client never asks.

You can also run `ghcr.io/jdolitsky/ocirc:latest` directly. Messages never
go to ghcr: with no `OCIRC_REPO` set, the client falls back to the shared
`lobby` room at `tmp.cgruser.dev/chat/lobby` (or any `-e ROOM=` you pass).
Type a passphrase at the prompt and you are in that passphrase's corner of
the lobby; press enter for none and you are in the open one.

## Encryption

Encryption is optional and decided per session. The client asks for the
room passphrase at startup, with echo off. Press enter (or run a `--plain`
room, or set `OCIRC_PLAIN=1`) and the session is unencrypted: nick and
text go into the manifest as readable annotations, the way ocirc
originally worked. Type a passphrase and everything below applies. From
it the client derives the session keys, then forgets the passphrase. The keys
live only in the memory of that container. They are never written to disk
and never sent anywhere.

| step | how |
|---|---|
| key derivation | Argon2id (64 MiB, 3 passes) over the passphrase, salted with the room's repo path, producing 64 bytes |
| keys | first 32 bytes encrypt, last 32 bytes authenticate |
| encryption | AES-256-CTR with a fresh random 128-bit IV per message |
| authentication | HMAC-SHA256 over timestamp, IV and ciphertext (encrypt-then-MAC) |
| what is sealed | the nick and the text, together, as one small JSON object |
| what is not | the timestamp (the registry knows when you pushed anyway) and the ciphertext length |

Argon2id is memory-hard, so someone who scrapes a room and tries to guess
the passphrase offline pays 64 MiB and real CPU time per guess. The salt
is the repo path, so the same passphrase in a different room is a
different key.

On receipt the client recomputes the tag before it decrypts anything. A
message that passes is shown in the clear. A message that fails was sealed
with a different passphrase, or was tampered with, and is shown as stars:

```
[18:59:04] <alice> hello from alice
[18:59:08] <bob> bob here
[18:59:10] <*****> **********************************************
```

So a room is visible but not legible. Anyone who finds it can tell that a
conversation is happening, how many messages there are, when they were
sent and roughly how long they are. That much is in the referrers listing
no matter what. Who is talking and what they say stays sealed until you
have the passphrase. Two groups with two passphrases can even share one
room and see each other only as stars.

Sessions can mix. Someone without a passphrase sees sealed messages as
stars and can still post in the open. Someone with a passphrase sees
those open messages flagged `(not encrypted)`, because anyone could have
written them.

Bots and pipes pass the passphrase as `-e OCIRC_SECRET=...` instead of
typing it. With no passphrase and no terminal to ask on, a piped session
is unencrypted.

## Design

The OCI Distribution Spec (1.1) provides a small set of operations: push a
blob, push or delete a manifest by digest, and list the referrers of a
manifest. That set is sufficient for a basic message bus, with no tags
involved at all:

| chat concept | OCI concept |
|---|---|
| room | repository: `tmp.cgruser.dev/<room>` (client image + messages) |
| client image | untagged image index, pulled by digest |
| room anchor | one deterministic, untagged artifact manifest per clock hour |
| message | untagged artifact manifest with `subject` = the current hour's anchor |
| message body & nick | manifest **annotations**: one encrypted box, or plain nick and text |
| send | `PUT /v2/<room>/manifests/<digest>` |
| receive | `GET /v2/<room>/referrers/<hour anchor>` (annotations come inline) |
| delete a message | `DELETE /v2/<room>/manifests/<digest>` |
| ordering | `chat.ts` annotation, sorted client-side |
| room creation | implicit: the anchor push is idempotent |
| retention / GC | the registry's own TTL, one hour of conversation at a time |

### The room anchor

Referrers attach to a subject manifest, so messages need a manifest to
point at. The anchor is an empty artifact whose bytes are a fixed template
with one variable: the hour number (unix time divided by 3600). Every
client computes the same anchor digest for the same hour with no
coordination, in every room. A client pushes the hour's anchor the first
time it posts in that hour; since the content is byte-identical, repeats
are harmless. Whoever joins first creates the room.

Why one anchor per hour and not one per room: a registry is free to keep a
subject and everything attached to it alive as one group. With a single
anchor, a room that never goes quiet could keep its entire history alive
for as long as people keep talking. With hourly anchors each hour of
conversation is its own small group. Once the hour is over nothing new is
added to it, so it ages out on schedule no matter how busy the room is
later.

### Message format

A message is an empty artifact manifest (config and single layer are the
standard 2-byte empty descriptor) with the payload in annotations and the
anchor as its `subject`:

```json
{
  "schemaVersion": 2,
  "mediaType": "application/vnd.oci.image.manifest.v1+json",
  "artifactType": "application/vnd.ocirc.msg.v2+json",
  "config":  { "...": "empty descriptor" },
  "layers": [{ "...": "empty descriptor" }],
  "subject": { "digest": "sha256:<this hour's anchor>", "...": "" },
  "annotations": {
    "chat.ts":  "1792702161",
    "chat.box": "<iv hex>.<ciphertext base64>.<hmac hex>"
  }
}
```

Decrypted, `chat.box` is `{"n": "alice", "m": "hello world"}`. An
unencrypted message carries `chat.nick`, `chat.msg` and a random `chat.id`
in place of `chat.box`. The
manifest is pushed **by digest**, not by tag, so messages never appear in
the tag listing. The random IV (or `chat.id`) means two messages with identical
text still produce distinct digests, which keeps digest-level operations (like
deletion) scoped to one message.

### Receiving

The referrers API returns each referrer's annotations inline, so one GET
yields every message in an hour of the room, sealed body included, with no
per-message fetches:

```sh
curl -s -H 'Authorization: Bearer anonymous' \
  "https://tmp.cgruser.dev/v2/<room>/referrers/<hour-anchor-digest>" \
  | jq -r '.manifests[].annotations["chat.box"]'
```

For an encrypted room that is everything an outsider can get: timestamps
and ciphertext. For an unencrypted one, swap `chat.box` for `chat.msg` and
read along.

Each client keeps one piece of state, in a tmpfs file that dies with the
container: the set of message digests it has already displayed. Every 2
seconds it fetches the referrers of three anchors (the previous hour, this
hour and the next, which covers the turn of the hour and clocks that are a
little off), decrypts and renders the digests it hasn't seen (sorted by
`chat.ts`), and updates the set. There are no cursors, offsets,
or acks, so any number of clients can join and leave without a handshake.
On join, the client reads the last 24 hours of anchors in parallel and
renders the most recent 20 messages as history.

### Deleting messages

A message is deleted by deleting its manifest, which removes it from the
referrers listing:

```sh
curl -s -X DELETE -H 'Authorization: Bearer anonymous' \
  "https://tmp.cgruser.dev/v2/<room>/manifests/sha256:<message-digest>"
```

In the client: `/oops` deletes your most recent message, and
`/del <digest>` deletes any message (run with `-e SHOW_IDS=1` to see
digests inline). Deletion only affects clients that have not yet seen the
message. Clients that already rendered it keep it on screen.

Deletion is up to the registry. `tmp.cgruser.dev` refuses deletes for
everyone, so there the client says so and the message simply ages out
with the rest of the room.

### Behavior inherited from the registry

- **Retention.** `tmp.cgruser.dev` expires content automatically, about
  24 hours after it was last written. Nothing in a room is tagged, so no
  tag can keep anything around longer, and the hourly anchors mean a busy
  room cannot keep old hours alive either. A message is gone roughly a
  day after the hour it was sent in. The room's client image is written
  once, so the invite stops working about a day after the room was made.
  The registry's shorter tag lifetimes (`:1h` and so on) only apply to
  tags, so they don't apply here: a day is the one lifetime untagged
  content gets.
- **Presence.** There is no roster. "Who's here" means "whoever is
  polling". Join and leave notices are ordinary messages posted by the
  client.
- **Operations.** Durability, consistency of the referrers index, fan-out
  to N readers, and rate limiting are all the registry's job. The client
  is one POSIX shell script.

## Threat model

- **The room is public. The conversation is too, unless you encrypt
  it.** Anyone who knows or guesses a room name can list every message
  within the TTL window and post to it. In an unencrypted room they read
  everything. In an encrypted one, without the passphrase, all they get is
  timestamps, sizes and ciphertext.
- **The passphrase is the whole secret.** Everyone who has it can read
  everything and post as anyone. A weak passphrase can be guessed offline
  by someone who saved the ciphertext; Argon2id makes each guess
  expensive, not impossible. There is no forward secrecy: a passphrase
  that leaks later opens anything captured earlier.
- **Nicks are unauthenticated.** Anyone with the passphrase can post
  under any nick. Anyone without it can add stars or unencrypted
  messages, which sealed sessions flag as `(not encrypted)`.
- **Deletion is not yours to control.** On a registry that allows
  anonymous manifest deletion, anyone can delete anything. On
  `tmp.cgruser.dev` nobody can.
- **Pin digests.** The invite is a digest and nothing else, so the client
  image can't be swapped out from under your friends.
- **The key is in the container.** It sits in the client's memory and in
  the arguments of the `openssl` calls it makes. Anyone who can inspect
  your running container can read your room.
- Unencrypted, don't say anything you wouldn't put on a billboard with a
  24-hour lease. Encrypted, pick a passphrase you would not mind
  defending for that long.

## Client commands & knobs

| command | |
|---|---|
| `/quit` | leave (posts a departure message) |
| `/help` | list the commands |
| `/oops` | delete the last message you sent (if the registry allows deleting) |
| `/del <digest>` | delete any message by digest (if the registry allows deleting) |
| `/who` | explains why there's no roster |

| env | default | |
|---|---|---|
| `OCIRC_REPO` | baked into room images | full repo holding the room (image + messages) |
| `ROOM` | `lobby` | fallback room under `<registry>/chat/` for direct runs; overrides `OCIRC_REPO` if set |
| `NICK` | prompt, or `anon-<rand>` | display name |
| `OCIRC_SECRET` | prompt | room passphrase, for bots and pipes |
| `OCIRC_PLAIN` | unset, or baked into `--plain` rooms | set to `1` to skip the passphrase prompt and chat unencrypted |
| `SHOW_IDS` | unset | set to `1` to show each message's digest (for `/del`) |
| `POLL_SECONDS` | `2` | poll interval |
| `HISTORY` | `20` | messages replayed on join |
| `HISTORY_HOURS` | `24` | how many hours back to look for that history |
| `CHAT_REGISTRY` | `tmp.cgruser.dev` | any OCI-1.1 registry allowing anonymous push works |

Interactive sessions are wrapped in `rlwrap`, so incoming messages redraw
your half-typed line instead of clobbering it, and you get readline editing
plus input history. Piped stdin skips all prompts and rlwrap, so
`echo hi | docker run --rm -i -e NICK=bot ...` works for bots (add
`-e OCIRC_SECRET=...` for an encrypted room). rlwrap notices the passphrase prompt has echo off and keeps the
passphrase off the screen and out of the input history.

## Build it yourself

Nothing here requires the published image:

```sh
git clone https://github.com/jdolitsky/ocirc && cd ocirc
docker build -t ocirc .
docker run -it --rm ocirc
```

The image is `cgr.dev/chainguard/wolfi-base` plus `curl`, `jq`,
`coreutils`, `rlwrap`, and `openssl`, and the shell scripts in this repo,
squashed to a single layer via a multi-stage build. Neither the client nor
`newroom.sh` needs any registry tooling. To make rooms from your own build,
pipe `docker save` into `./newroom.sh --from -` (see above), or push the
build somewhere and set `OCIRC_IMAGE`. A GitHub
Action publishes `ghcr.io/jdolitsky/ocirc:latest` (linux/amd64 + arm64) on
every push to `main`.

## Tests

`test/smoke.sh` runs the whole thing against the live registry: it makes
rooms from a local build, checks they have no tags, and has clients with
and without the passphrase talk to each other.

```sh
docker build -t ocirc . && test/smoke.sh
```

A GitHub Action runs it, plus `shellcheck`, on every pull request.

## FAQ

**Is this serious?** The chat, no. The underlying point, yes: an OCI
registry is a content-addressed, globally distributed key-value store with
a standardized API, and it can host more kinds of data than images.

**Why referrers instead of tags?** An earlier version stored each message
as a tag. The referrers API is cleaner on every axis: the room's tag
listing stays empty, reading the whole room is one GET instead of a tag
list plus a manifest fetch per message, and the response carries the
annotations inline. It also exercises an OCI 1.1 feature the way it was
meant to be used: artifacts attached to a subject.

**Why doesn't the client need oras or crane?** Everything the client does
is three kinds of HTTP call: PUT a manifest by digest, GET a referrers
list, and DELETE a manifest. curl, jq, and sha256sum cover that, and openssl does
the encryption. The empty config
blob is uploaded once per room through the standard two-step blob upload.

**Why not AES-GCM?** The `openssl` command line can't do AEAD ciphers, and
the client is a shell script. AES-CTR with HMAC-SHA256 in
encrypt-then-MAC order gives the same guarantees from parts the CLI does
have.

**What's the message size limit?** Whatever the registry accepts as a
manifest (annotation values are strings in that JSON). Plenty for chat.

**Can I run a room on a different registry?** Yes. `CHAT_REGISTRY` points
anywhere that implements OCI 1.1 referrers and allows anonymous (or
docker-login'd) push and manifest delete. On registries that don't expire
content, you lose the automatic TTL.
