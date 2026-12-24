# Events, sinks and payload codecs

The delivery layer: what the server emits, where it goes, and how it is encoded.
Module: `Sources/BBEvents`. Agent-facing rules: [`../docs/agents/architecture.md`](agents/architecture.md).

---

## Where a size limit lives

**In the transport, never above it.** FCM's 4096 bytes is Google's number and lives in
`FCMSender`, next to Google's own rejection: it measures the `data` map that actually goes on
the wire and sheds `chats[].participants` if it must, sending what fits rather than refusing
the lot. ntfy's `message-size-limit` is whatever the operator configured: its docs warn that
over 4 KB is "not recommended, and largely untested", and a UnifiedPush endpoint's belongs to
a distributor this server cannot see. A webhook has none.

It is not a single cap inside `MessageSerializer`, applied to the projection that push,
webhooks and ntfy all consume. One number is wrong for every transport including FCM: it
weighs the message object and guesses at a wrapper it cannot see, and in that projection, which
sets `loadChatParticipants: false`, it has nothing left to drop.

## One sink, many providers

`NotificationSink` holds every notification transport and is routed `.push`. Firebase and ntfy
are `NotificationProvider`s attached to it as their services start.

Nothing above a provider decides which events it gets: the bus offers every event to the sink,
and each provider declares an `EventSubscription`. A provider owns **everything about its own
transport**: which events it takes, encoding, credentials, retries, and its size limit. The
payload codecs (`legacy-v1`, `reference-v2`, `sealed-v2`) moved down with it: they describe
what the BlueBubbles client app can parse, which is nothing to do with ntfy.

`.all` means every event that reaches the sink; `.allExcept([…])` is Firebase's shipping
default, the reference's two suppressions; `.only([…])` narrows to a list and does not pick up
an event type added later.

**Each provider has its own lane** (`DeliveryLane`): a serial, bounded queue inside the sink.
Called one after the other per event, an FCM request that took its whole timeout would hold every
ntfy notification behind it; on separate lanes, neither waits for the other.

**ntfy routes with push now, not with webhooks.** It is a Firebase replacement: someone
configuring it is leaving Google, not subscribing a URL. It still receives
`typing-indicator` and `new-findmy-location`, as it did under v1 where it is a webhook: those
two are declined by **`FirebaseProvider.referenceSubscription`**, not by the bus.

That distinction is the whole reason subscriptions exist. The reference passes
`sendFcmMessage: false` for exactly those two events, and that is a fact about Firebase: it
delivers both to webhooks quite happily. Applied at the bus, it read as a rule about
notifications in general and silently took them from every transport that later joined the
push lane. The bus has no class gates at all now: a per-class switch that every event left
open gated nothing, and read as though it did.

The move also removes a live inconsistency: the same ntfy topic used to get a different event
set depending on whether it was configured as a webhook or through its own settings.

## `ServerEvent`

One vocabulary, client-facing and wire-constrained: **every case exists because a client
consumes it.** `Sources/BBEvents/ServerEvent.swift`.

Socket.IO event names are `kebab-case` and **frozen**. Adding a case means adding a name clients
will see, so it is additive surface subject to the compatibility contract.

**`imessage-aliases-removed` is declared, routed and never sent.** The name, its decoder and its
translation are in place, but no helper emits the `aliases-removed` frame behind it: the
reference obtains it by swizzling, which the Swift helper does not do, and the notification that
might replace the swizzle has not been measured on removal. A client subscribed to it receives
nothing. See [`OBSERVATION_LADDER.md`](OBSERVATION_LADDER.md#where-the-swift-helper-stands).

### Where suppression lives

**Not on the bus.** `EventBus` offers every event to every registered sink; the only per-event
rule it applies is pacing (`EventPacing.minimumInterval(for:)`, below). The events kept off
Firebase each have a reason that is not obvious, declared beside them in
`FirebaseProvider.suppressed`:

<!-- BEGIN GENERATED: firebase-suppression (swift run bb-docs emit) -->

| Event | Socket | Firebase | ntfy | Webhooks | Why |
|---|---|---|---|---|---|
| `typing-indicator` | yes | **no** | yes | yes | An indicator delivered through push arrives *after* the message it was announcing, which is worse than not sending it |
| `new-findmy-location` | yes | **no** | yes | yes | Location updates arrive in bursts and would burn FCM quota |
| everything else | yes | yes | yes | yes |  |

<!-- END GENERATED: firebase-suppression -->

The **no** is `FirebaseProvider.referenceSubscription`, Firebase's own `EventSubscription`. An
ntfy topic declines only what its own event list leaves out, and **webhooks have no suppression
at all**: every event reaches the webhooks subscribed to it.

### Rate limiting coalesces; it does not drop

`new-findmy-location` is paced at 250 ms (`EventPacing`). Its body is ONE friend in the same
frozen `FindMyLocationItem` shape that `GET icloud/findmy/friends` lists (`FindMyInterface.serialize(v1:name:)`),
because the Flutter client parses the event and the route with one decoder. It is emitted when
the helper's pushed position changed `FindMyFriendsCache`, and not otherwise: a refresh only
asks Apple, and this event is how the answers reach a client, one device at a time. Two
properties matter:

- **Coalescing, not dropping.** Keeping the first event in a window and discarding the rest is
  right for a counter and wrong for state: a FindMy batch covering forty devices would deliver one
  position and lose thirty-nine, and the survivors would be the *oldest*. Keyed per device, the
  newest position for each is delivered, spaced.
- **Keyed per device, by the event's `handle`.** The reference emits every item of a batch that
  updated its cache, paced 250 ms apart. One key shared by
  every device let a burst of N positions through as two. The limit is on delivery to clients;
  nothing on this path reaches Apple.

The 250 ms spacing is expressed as policy rather than a `sleep` in the emit loop. A sleep blocks
the whole handler, so a 40-device batch stalls processing for ten seconds.

---

## Sinks

```swift
package protocol EventSink: Sendable {
    var id: SinkID { get }
    func accepts(_ event: ServerEvent) async -> Bool   // where a sink declines an event
    func deliver(_ event: ServerEvent) async throws
    func settle() async          // default: nothing to wait for; a sink with its own lanes waits for them
    var backlog: Int { get async }   // default 0; what a bounded shutdown reports as abandoned
}
```

**Every sink is independently optional, and there is no primary delivery route.** A socket-only
install, a webhook-only install and a full FCM install are all first-class, and none of them
should warn about the sinks it does not have.

| Sink | Enabled by | Notes |
|---|---|---|
| socket | always | The only route many desktop (Linux/Windows) clients use |
| push | a Firebase config being present | **Optional.** No config means the sink is simply not registered: not a degraded state |
| `WebhookSink` | any configured webhook | Per-webhook event subscription |
| `MCPEventSink` | the MCP Server service running | New messages, reactions, poll votes and failed sends, kept as ids for assistants that poll ([`MCP.md`](MCP.md#events)) |
| `NtfyProvider` | a configured ntfy target | Maps the event onto ntfy's actual header protocol: title, body, priority, tags, click action, auth token, self-hosted server URL |

### A webhook's redirect policy is per-target and off by default

A followed redirect means the URL an operator registered is not the only address that can
receive their messages: a `302` from an approved endpoint
re-points the POST — message content and all — at anything this server can reach, loopback
included. A webhook is registrable by anything holding the server password, so that is a
decision worth making explicitly.

`webhook.follow_redirects` is the column, `followRedirects` the wire key (on the create and
update bodies and on every webhook in the list), and a switch beside the URL in the settings
window. Three rules:

- **A new webhook is `false`.** A redirect is reported as a failed delivery — `HTTP 302` in the
  webhook's row — rather than followed, which names the endpoint and the fix at once.
- **A webhook that predates the column is `true`**, backfilled by the migration's DDL default.
  Those endpoints have been following redirects for as long as they have existed and an upgrade
  is not the place to change what a working integration does.
- **Absent means "leave it".** `createWebhook` upserts on the URL, so a v1 client
  re-registering after a reinstall sends the two fields it has always sent; reading that as
  `false` would disarm the switch through a request that was not about redirects.

ntfy is `true` and has no switch: its endpoint is typed into the settings window by the
operator, ntfy.sh redirects by design, and there is no per-target row to hang a toggle on.

### Signed webhooks

A webhook may carry a signing secret. Each POST to it then has two more headers:

```
x-bluebubbles-timestamp: <unix seconds>
x-bluebubbles-signature: sha256=<lowercase hex HMAC-SHA256(secret, "<timestamp>.<raw body>")>
```

The body is serialized once and those bytes are both signed and sent, so a receiver verifies
against the raw request body, never a re-encoding of the parsed JSON. Checking the timestamp
for staleness is the receiver's job: it is inside the signed bytes so that a replay can be
refused. `WebhookSignature` is the implementation; the header names and canonicalization match
the Electron server's signing proposal, so a receiver verifies against either.

- **The secret is a Keychain item, never a column.** `webhook.signing_secret_ref` holds a random
  reference to it (`WebhookSigningKeyring`). Not the row id: SQLite reuses those.
- **Wire:** `signing_secret` (or `signingSecret`) on create and update. Absent leaves it, for
  the reason absent leaves `followRedirects`; a string sets it; `null` or `""` removes it.
  Responses carry `hasSigningSecret` and never the secret.
- **Fail closed.** A webhook whose secret cannot be read is not posted unsigned: the delivery
  fails, and the webhook's row says why.
- **Export:** the secrets travel in their own sealed section, `webhookSigningSecrets`, off by
  default. Restoring `webhooks` without it leaves signed rows whose deliveries fail until a new
  secret is generated.

The settings window generates the secret (256 bits, hex), shows it once before saving, and
never displays a stored one again.

**Registration is the on-switch.** `EventBus.register(_:)` is what makes a sink active; an
unconfigured sink is *not registered*, never registered-and-disabled. That distinction is what
keeps "no Firebase" a valid deployment rather than a warning state.

Setup and health checks must have a **no-push-provider path**: a socket-only or webhook-only
install completes setup with no Firebase prompt and no warning banner.

### `emit` never waits for delivery

Each sink has its own lane (`DeliveryLane`): a serial queue with a per-event timeout (30 s
default), so the caller returns once the event is queued, order is kept per sink, and a slow
sink delays only itself. A lane holds at most `EventBus.laneCapacity` (512) events and drops
the OLDEST beyond that, logging once when a sink starts losing events and once, with the count,
when it catches up. Delivery latency is a sink's problem, never the detector's.

**A sink with several destinations gives each one a lane of its own.** `WebhookSink` queues each
event on every matching webhook's lane and returns; `NotificationSink` does the same per
provider. A webhook sink that awaited every webhook per event put them all back on one lane, so
one URL that never answered cost every other webhook its 15-second timeout on every event, and
once the bus lane filled, healthy webhooks lost events too. Per webhook, order is kept, the body
and its signature are exactly what the test send posts, and nothing one endpoint does reaches
another. There is no shared cap on concurrent posts: one request per webhook at a time is the
bound, and a cap would put endpoints behind each other again.

Tests that need to observe delivery call `bus.settle()`, which waits for the bus's lanes and
each sink's own (`EventSink.settle()`).

### Shutdown waits for delivery, within a deadline

`RunningServer.stop()` calls `flushPending(within:)` before the services stop: it delivers
what the rate limiter is holding (a FindMy position held for its interval is the newest one
there is), then waits for the lanes to drain **for at most three seconds**. An unbounded wait is
not bounded by the per-event timeout: it waits for every queued event on every lane, and a few
hundred events in front of an endpoint that never answers is hours. What is still queued at the
deadline is abandoned, and the log says how many.

Both binaries then bound the whole stop by `RunningServer.shutdownDeadline` (8 s) through
`abandoning(after:interruptible:operation:)`. In the CLI a second stop signal ends the wait at
once, unless it arrives within a second of the first: a terminal's SIGINT and a supervisor's
SIGTERM come as a pair, and are one request (`StopRequests`).

### A webhook that keeps failing is paused

After **ten** consecutive failures, the count the alert fires on, a webhook is paused: events
that arrive while it is paused are not sent, and are counted. The first event after the pause is
a probe. A probe that fails pauses it again for twice as long, from 30 seconds up to 10 minutes;
one that succeeds closes the pause and logs how many events were skipped
(`WebhookBreaker`). Events in a pause are discarded rather than held: an event sent to an endpoint
that is down fails and is not retried either way, and a backlog of stale events delivered on
recovery is worse, for a consumer that acts on what it receives, than the gap.

The failure streak is the tracker's (`WebhookDeliveryTracker`), so the settings row, the alert
and the pause read one counter. A test send that succeeds resets it, and that ends the pause too.
The alert says what is true at the moment it is raised: this webhook is paused and retried at a
growing interval, and other webhooks are not affected.

Delivery failures are **logged, not raised**. One failed webhook POST is not worth interrupting
anyone over, and the sink itself raises once a failure becomes persistent: it is the only thing
that knows the difference.

### Following one message through the log

At `log_level = debug` a delivery reads as one line per stage, each carrying the event name
and the message GUID where it has one, so a support log answers "what happened to that
message" without a debugger:

```
[debug][bluebubbles.change-detector] chat.db changes detected {examined=41 new=1 pass=fast tick=212 updated=0}
[debug][bluebubbles] Announcing message change {attachments=false event=new-message fields= fromMe=false guid=… new=true chat=any;+;chat000000000000000001}
[debug][bluebubbles.events] Event dispatched {event=new-message lanes=3}
[debug][bluebubbles.socket] Broadcasting to sockets {connections=1 event=new-message seq=418}
[debug][bluebubbles.webhooks] Webhook delivered {event=new-message ms=143 url=https://hooks.example.com/bb?password=***}
[debug][bluebubbles.notifications] Notification handed to provider {event=new-message ms=310 provider=firebase}
```

`Event had no sink` (zero lanes) is the "events go nowhere" state; `Notification provider not
ready; skipping` and `No registered devices; not sending` are the two reasons push goes
quiet. The redaction rules for what those lines may carry are in
[`../docs/agents/architecture.md`](agents/architecture.md#diagnostics-logging-and-alerting-are-not-the-same-system).

### A message this server sent is announced twice, once with `tempGuid`

A client sending a message picks a `tempGuid` so it can recognize the row when it comes back.
The chat.db watcher announces every new row as a plain `new-message`, and that one carries no
`tempGuid`: the watcher cannot know which send a row belongs to. So the send itself announces
its row a second time, as `new-message` with `tempGuid` added, or as `message-send-error` with
it when the row records a failure (`SentMessages.announceMatch`). That is the reference's
message match (`emitMessageMatch` and `emitMessageError`), sent to the
socket, push and webhooks alike.

The watcher and the send take a message event's name, priority and both payloads from one
projection, `MessageAnnouncements`, by naming its kind (`newMessage`, `updatedMessage`,
`sendError`, `sendMatch`, `groupChange`), so a shape corrected for one caller cannot stay
wrong for the other. `MessageAnnouncementPinTests` holds every kind to payloads recorded from
the synthetic fixture.

Without it a client sees the plain event, has nothing to match it to, and draws the message a
second time when the HTTP reply lands outside its half-second match window. The match is
published before the HTTP reply returns, for text, attachment and multipart sends carrying a
`tempGuid`; the reference matches the first two only. A chunked attachment send
(`message/attachment/chunk`) is matched under its `attachmentGuid`, which the reference uses
as that send's `tempGuid`. A send whose row did not appear within
the hydration wait announces nothing extra, and its reply carries the identifiers.

A send is matched once, even when Messages writes it as two rows. Words around a link sent
with `ddScan` land as the words and then the link on its own, as a second message with a GUID
of its own; measured on macOS 27, the send answers with the first. The second row is
announced only by the watcher, without `tempGuid`, and the reference does the same: its send
resolves with one message and matches that one. Giving the second row the same `tempGuid`
would not help a client and can hurt one. Once the first match has renamed the client's
placeholder, the second finds nothing to match. If it arrives first, the client replaces its
placeholder with the link and then treats the words as a new message. A client draws an
outgoing `new-message` that carries no `tempGuid` as an ordinary message once its match window
passes, which is the right result for the link.

### An attachment's renaming is not announced

Messages renames an attachment after the send. A sticker's row is created under a fresh UUID,
and that is the `guid` its `new-message` carries; later Messages rewrites the column to
`at_<n>_<message guid>` and keeps the first value in `original_guid`. The change detector
fingerprints message columns, and an attachment's `guid` is not one of them, so no
`updated-message` is emitted for the rename itself. A client keeps the GUID it was first
told, and that is fine: `GET /attachment/:guid` and the routes under it resolve the current
`guid` and the `originalGuid` alike, every serialized attachment carries both, and the next
`updated-message` for the message (delivered, read) carries the current one. The reasoning,
and the measurement behind it, are in
[`../docs/agents/decisions/media.md`](agents/decisions/media.md#an-attachment-is-found-by-either-of-its-guids-and-its-renaming-is-not-announced).

### A Send Later message is followed to its end

A pending Send Later message is announced as a `new-message` with `scheduleType` 2, and every
later move is an `updated-message`: a new time, a refusal, being sent (the schedule fields go
and `dateCreated` becomes the real time), and being canceled.

Canceling is the one that needs more than a comparison, because Messages deletes the row. The
change detector keeps a copy of each pending message and the chats it is in
(`ChangeDetector.PendingScheduled`), and when a row goes it announces that copy with
`dateDeleted`. The copies are in memory, so a cancel while the server is down is not announced.
What a client does with each, and how it catches up, is in
[`SEND_LATER.md`](SEND_LATER.md#what-the-events-say).

### A group change is announced twice: as its event, then as a message

A row Messages writes for a group change has no text, and its `item_type` and
`group_action_type` say what changed. When one arrives, the change detector announces the
matching group event first, then the row's `new-message`. Both are sent, as the reference
sends both: the group event makes a client refile the chat, and the `new-message` is the line
in the transcript. `ChangeAnnouncements.groupEventName(for:)` holds the mapping.

| `item_type` | `group_action_type` | Event |
|---|---|---|
| 1 | 0 | `participant-added` |
| 1 | 1 | `participant-removed` |
| 2 | any | `group-name-change` |
| 3 | 0 | `participant-left` |
| 3 | 1 | `group-icon-changed` |
| 3 | 2 | `group-icon-removed` |

- **Once, when the row arrives.** A read receipt or a delivery flag that moves on the same
  row later is an `updated-message` and nothing else.
- **The socket gets the roster.** Its payload is `MessageSerializerConfig.groupEvent`: chats
  with their participants and no parsed blobs. Push and webhooks get `.notification`,
  except a rename, which gets `.notificationGroupRename` and leaves the participants out.
- **Normal priority, all six.**
- **`3/3` gets no group event.** It is the group's photo with no sender, and Messages writes
  it again, under the GUID it already has and dated now, when it resends that photo. A send
  into a group that has been quiet for a while can trigger the resend, so a client sees a
  `new-message` for a row it may already hold. The reference maps no event to `3/3` either.
  What the row is and when it reappears:
  [`docs/agents/imessage.md`](agents/imessage.md#group-change-rows-item_type-and-group_action_type).

`GroupEventTests` drives each pair through the real builder.

---

## Payload codecs

Encoding is the final stage of delivery, behind a protocol, so **no event producer changes when
the codec changes**:

```swift
package protocol EventPayloadCodec: Sendable {
    var identifier: CodecIdentifier { get }
    // `projection` decides full-vs-trimmed; the codec decides encoding. Keeping them apart
    // is what lets a sealed FCM payload and a plaintext socket frame carry the same event.
    func encode(
        _ event: ServerEvent,
        projection: PayloadProjection,
        capabilities: TargetCapabilities
    ) async throws -> EncodedPayload
}
```

### `legacy-v1`: the default

Full serialized objects. Push gets `{type, data: <stringified JSON>}`; the socket gets the raw
object, never envelope-wrapped. **This is the default for every target and does not move.**

### `reference-v2`: identifiers only, client hydrates

`{"v":2,"t":"new-message","g":"<guid>","c":"<chatGuid>","ts":1740000000}`

- Message content never transits Google's infrastructure, so there is **no key management problem
  to get wrong**.
- Fits under the 4096-byte FCM ceiling that otherwise forces participants to be stripped from
  notifications.
- Socket and push converge on one envelope, so the socket stops being a second serialization path.
- **Honest downsides:** the client cannot render a notification body without a round trip, so a
  notification arriving while the Mac is asleep or the tunnel is down shows nothing useful;
  latency grows by one request; Android background-fetch restrictions make hydration non-trivial.
- **It hides content, not metadata.** A chat GUID *is* the counterparty's address, and the client
  needs it to route the notification, so it cannot be withheld. Anyone who can read the push
  payload still learns **who you are talking to and when**: just not what was said. Say this
  plainly; "content never transits Google" is easy to hear as "nothing does".
- Mitigations: a configurable hint set (`.none` | `.senderOnly` | `.senderAndPreview`), and a
  batch `POST /api/v1/message/hydrate {guids: [...]}` so a burst of notifications costs one
  request.

### `sealed-v2`: full payload, end-to-end encrypted

Layered **on top of** the reference-v2 envelope rather than replacing it: routing metadata stays
plaintext, the body is sealed, and the two can mix. Hiding the metadata too is what this adds over
`reference-v2`: the whole body, chat GUID included, is inside the ciphertext and only the event
name stays visible.

- **X25519 key agreement + ChaCha20-Poly1305** via swift-crypto. The device generates a keypair at
  registration and submits its public key; **each message uses a fresh ephemeral server key**,
  giving per-message forward secrecy.
- Envelope: `{"v":2,"t":"new-message","alg":"x25519-chacha20poly1305","epk":"…","n":"…","ct":"…"}`.
- Devices registered without a public key transparently fall back to `reference-v2`.

### Negotiation is per-delivery-target, not a global flip

This is what makes an alternate codec deployable against a mixed fleet. It must not assume push
registration is where capability is declared: many installs have no push at all.

| Target | Declares capability via |
|---|---|
| Socket client | handshake query params `codecs=` and `publicKey=`, defaulting to `legacy-v1` with no key |
| Paired device | `supportedCodecs` + `publicKey` at enrollment: works with or without push |
| Push device | optional `supportedCodecs` + `publicKey` on `POST /api/v1/fcm/device`, stored on the device's row; a registration that carries neither keeps the earlier declaration |
| Webhook / ntfy target | a per-target column in its config row |

The socket, enrollment and push declarations go through one parser,
`TargetCapabilities.declared` (`Sources/BBEvents/CapabilityDeclaration.swift`): the list may be
a JSON array or a comma-separated string, `legacy-v1` is always in it, and the key is base64 of
exactly 32 bytes in either the standard or the URL-safe alphabet. A socket key travels in a
query string, where a standard `+` arrives as a space, so send it URL-safe or percent-encoded.
On `fcm/device` a malformed declaration degrades rather than refusing, because the reference
ignores both fields: an unknown codec name is dropped and a key of the wrong length is read as
no key.

Push sends one payload per group of devices that resolve to the same codec: under the default
ceiling every device is in one group and the send is the single multicast it always was. Each
`sealed-v2` device is a group of its own, because its payload is sealed to its key.

The server resolves `min(serverPreference, targetSupport)` at delivery time, so **one event can
produce a `legacy-v1` socket frame, a `sealed-v2` push payload and a `legacy-v1` webhook POST in
the same fan-out**. `event_payload_codec` is the server's *preference ceiling* and defaults to
`legacy-v1`. `GET /api/v1/server/info` advertises `supported_payload_codecs` and `payload_codec`.

Webhook and ntfy targets keep a per-target setting deliberately: a self-hosted consumer on the
same LAN has entirely different trust properties from Google's push infrastructure, so it can stay
on `legacy-v1` while push moves to `sealed-v2`.

`reference-v2`'s round-trip cost is also asymmetric: a desktop client on an open socket hydrates
instantly, while an Android device woken by a data-only push pays real latency and
background-execution cost. Per-target selection lets each pick what suits it.

**Both alternates are default-off and stay that way** until clients can decrypt or hydrate. See
[`../docs/agents/decisions/compatibility.md`](agents/decisions/compatibility.md).

---

## Socket delivery

`Sources/BBSocketIO` is a native Engine.IO / Socket.IO implementation, sharing the same NIO HTTP
server as the REST API.

**Must be exact:**

- Engine.IO handshake over **both** polling and websocket, with **EIO3 and EIO4**: the
  equivalent of `allowEIO3: true` is load-bearing for older Flutter clients.
- Transport upgrade (polling → websocket), `pingInterval: 60000`, `pingTimeout: 120000`,
  `upgradeTimeout: 30000`, and the advertised `maxPayload` of 100 MB. What a client may SEND is
  capped at 256 KB on both transports (`SocketIOTransport.maximumInbound`): the socket carries
  no client requests, only control packets and the client's heartbeat, so the reference's `maxHttpBufferSize` is not
  matched for inbound traffic.
- Handshake auth: `password` ?? `guid` from the query, decoded **exactly once**, constant-time
  compared; failure → **silent disconnect with no error event**.
- Packet encoding for `EVENT` (type 2) and `BINARY_EVENT`, default namespace `/`.
- Broadcast payloads under `legacy-v1` are the **raw object**, never envelope-wrapped.

**Nothing emits `encrypted` here.** The field exists on
`ResponseEnvelope`, defaults to nil, and is emitted only when set — and no production call site
sets it. The claim that socket response envelopes still carry `encrypted: false` "because client
parsers read the field" described a delivery this server does not make.

The reference does set it on every **ack response** to an inbound
socket COMMAND — the `response(callback, channel, data)` path that answers `get-chats`,
`send-message` and the rest. This server implements none of those (see the inbound-command note
below), so there is no ack envelope for the field to sit on. The heartbeat's pong is the one
ack this server sends, and it carries `encrypted: false` as a fixed value. Socket **broadcasts**, which is
what this server does send, go out as the raw object in both servers:
the reference's `socketServer.emit(type, data)` wraps nothing. HTTP responses carry no
`encrypted` in either server either.

So it is not a missing field today. It becomes one the moment the inbound command surface is
implemented, and that is the note to carry forward: whoever builds it must set
`encrypted: false` on every ack, because the reference does unconditionally.

### Replay is strictly opt-in

Every broadcast is numbered, and the server keeps a bounded in-memory ring of recent events
(500 events or 512 KB, whichever comes first).

Adding a `seq` field to broadcast payloads would alter every event body, so **it is not added by
default.** A client opts in with `replay=1` in the handshake, and only then receives `seq`.
**For every client that does not ask, broadcast payloads are byte-identical**, and so is its
CONNECT.

**A replay client's CONNECT says where it stands**: `40{"sid":"…","seq":1765700000123456}`,
the newest sequence it holds once the CONNECT is delivered, so a client that sees no event
before it next disconnects still has a `since` to send. EIO3's CONNECT is a bare `40` with no
payload, so an EIO3 client learns the sequence from its first event.

**The sequence starts from the clock** (microseconds since 1970), not from zero, so it rises
across restarts as well as within a run. A `since` from before the server last started is then
below anything this run has numbered, and is answered with a resync rather than with this
run's events as though nothing had happened in between. It stays below 2^53, so a client
reading it as a JSON double loses nothing.

#### Reconnecting with `since`

A client that reconnects with `since=<seq>` (the newest `seq` it holds; `since` implies
`replay=1`) is sent, in this order: its CONNECT, then every event after `since` that it is
owed, each with its `seq`, then the live stream. Nothing is lost or sent twice at the seam:
the session holds live frames while its history is assembled, and drops any the history
already carries (`EngineIOSession.deliverReplay`).

**Only events the client cannot get another way are replayed** (`EventReplay`):

| Policy | Events | Why |
|---|---|---|
| Covered by incremental sync | `new-message`, `updated-message`, and the six group events | Rows the client's sync fetches anyway: new rows by `ROWID`, then rows whose delivered, read, edited or retracted dates moved. Replaying them would send the largest events twice |
| Ephemeral | `typing-indicator`, `incoming-facetime`, `ft-call-status-changed`, `new-findmy-location`, `hello-world`, `server-update-downloading`, `server-update-installing` | True only when they happen; handed over late they are wrong. FindMy also for volume: one load pushes every friend |
| Replayed | everything else: `chat-read-status-changed`, `message-send-error`, the scheduled-message, settings-backup and theme-backup events, `imessage-aliases-removed`, `new-server`, `server-update` | Nothing else tells the client. `message-send-error` is here because a failure on a row the client already has moves none of the dates its sync asks about |

An event not in the table is replayed: a new event that was forgotten is then sent once more
than it needed to be, rather than silently missing from a history the client trusts.

Events left out still use up sequence numbers, so **a gap in `seq` is not a loss**; a loss is
always announced. When the ring no longer reaches back to `since`, when `since` is from an
earlier run or above the newest sequence, or when it is not a number, the client is sent
`42["resync-required",{"since":418}]` (`null` for one that was not a number) after its
CONNECT, in place of the history, then the live stream.

Each session queues at most 512 frames for a client that is not draining it, and drops the OLDEST
past that. A replay client is told: its next delivery, whether a poll, the websocket upgrade or
the close, opens with one `resync-required` event, `42["resync-required",{"dropped":16}]`,
naming how many frames it lost, so it falls back to a full fetch rather than trusting a `seq`
history with a hole in it. Said once per overflow. A client that did not ask gets no marker,
exactly as before (`EngineIOSession.takeQueued`).


### Inbound commands

Clients drive the server over HTTP; the socket is server→client events only. An unrecognized
inbound event is **ignored rather than answered**.

**One exception: `get-fcm-client` with an ack id is answered, with a pong.** The Flutter client
(2.1.2 and later) uses it as its liveness probe: every 30 seconds it emits the event with an ack,
waits 5 seconds, asks once more, and after a second miss tears the socket down and builds a new
one. A server that drops it costs every connected client a reconnect, and the catch-up query
after it, every 40 seconds. The answer is one argument,
`{"status":200,"message":"pong","data":null,"encrypted":false}`: the reference's ack envelope
with the FCM configuration left out, because the client never reads the argument and the
configuration stays behind the administrator-scoped `GET /api/v1/fcm/client`. A session still
waiting for its credential, and an event that asked for no ack, get nothing.
`EngineIOServer.heartbeatEvent` is where it lives, and `SocketTransportTests` pins both the
answer and the silence around it.

If the ~33 legacy inbound commands are ever needed, they adapt over the same interfaces the HTTP
handlers use: no business logic is duplicated. Quirks to preserve if so: `get-vcf` and
`check-for-server-update` both ack on channel **`save-vcf`**; `attachment-chunk` is never
encrypted; the presence of a client ack callback changes delivery from channel-emit to callback.

---

## Extending delivery

`EventSink` is the extension point. `WebhookSink` and `NotificationSink` are written against it
rather than being special-cased, which is what keeps the surface honest: if it cannot express the
built-ins, it is not good enough.

A new delivery route is a new sink: conform, declare a `SinkID`, and register it. Registration
is the on-switch, so a sink with no configuration is simply never registered. The sink is
offered every event and declines what it does not want in `accepts`; the bus has no per-class
rules for it to inherit. A sink that fans out to several destinations gives each a
`DeliveryLane` and implements `settle()` and `backlog`, so tests and a shutdown can see past
its hand-off.
