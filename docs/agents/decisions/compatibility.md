# Decisions: the compatibility contract

What a shipped client may rely on, what it may not, and how the parity harness holds the line.
How the contract is enforced mechanically is [`TESTING.md`](../../TESTING.md); the rules
for writing a route are [`api.md`](../api.md).

The index, and how a superseded decision is marked, is [`decisions.md`](../decisions.md).

## The compatibility contract

**Client compatibility outranks everything else, including security hardening.** An existing
client (any version, Android or desktop) must work against the Swift server with no update and
no user action.

| Change type | Allowed as default? |
|---|---|
| Server-internal: storage, crypto at rest, structure, performance | **Yes**: invisible to clients |
| Bounding abuse without changing the contract: rate limits, caps | **Yes**, if legitimate traffic is untouched |
| New endpoints, new optional request params, new response fields **behind an opt-in** | **Yes**: nothing existing changes |
| A field added to an existing response | **Tolerated**, declared and with a consumer: see below |
| Rewording a `message` or `error.message`, or making it more specific to the request | **Yes**: see [Messages are ours to word](#messages-are-ours-to-word) |
| Removing, renaming, moving or retyping a field of an existing response or event payload | **No**, ever |
| Changing a status code or an `error.type`, or an existing channel | **No**: opt-in only |
| Removing or restricting something a client uses today | **No**: deferred |
| An alternate mechanism for something clients already do (auth, payload format) | **No**: ships dormant and default-off, however good it is |

That last row governs the two largest new subsystems, and both are held to it:

- **`auth_mode` defaults to `password`**, with the token endpoints unregistered (they must 404,
  not 401; and a test enforces that).
- **`event_payload_codec` defaults to `legacy-v1`** for every delivery target.

They are built to be switchable by a setting, not switched.

This is enforced mechanically, not by intent: the parity harness replays recorded response
fixtures and diffs them. A missing key always fails; an added key fails unless it is declared,
which is a drift check rather than a second rule (see "The requirement" below).

**"Opt-in" means the client asked.** A field that appears because a `?fields=` or a `with` names
it is additive; a field that appears on every response is a change to the response, and the two
are easy to conflate when the field is a good idea.

### What the contract does NOT constrain

The table above is easy to read as "be the Electron server". It is not. **The v1 wire format is
the contract; the implementation behind it is ours.** This server is MODELED on the reference,
not transcribed from it, and internals should use whatever modern, standard Swift design is
best: service lifecycles, actors, GRDB, structured concurrency, a real migrator, regardless of
how the reference did the same job.

The test is a single question: **can a client observe it?**

| Observable to a client | Not observable |
|---|---|
| Status codes, `error.type`, `message` strings (the slot, not the wording) | Timeouts, backoff curves, retry budgets |
| Every content VALUE, and its type and encoding | |
| Envelope and payload keys, their presence and type | Storage layout, schema, migrations |
| Route paths, methods, mount order | Threading, actors, queues, caching |
| Socket frames, handshake values, event names | Validation strictness on files WE read |
| Anything a fixture records | Logging, metrics, internal error taxonomy |

For the left column, cite the reference: it is the contract, and rule 8 applies in full. For
the right column, **leave the reference out of it**: design on the merits, and say why the
design is good. "Matching the reference" is not a reason to keep an internal we would not
otherwise choose, and it is not a defense of one either.

**The evidence that this needs saying.** Every reference claim found false in this codebase has
been an appeal about the RIGHT column: never the left. The wire is diffed by the parity
harness; prose about internals is checked by nothing, so it drifts and nobody notices:

- `PasswordPolicy` claimed `generateRandomString` uses `Math.random`. It uses `randomBytes`.
  The security concern the comment raised did not exist.
- `ServiceAccount` justified requiring `client[]` in `google-services.json` by citing the
  reference's `isValidClientConfig`. There is no such function, and the reference's client
  loader does no validation at all: our rule is stricter by choice, which is the opposite of
  what the comment claimed.
- `MessageSending` attributed its 60-second hydration ceiling to `resultAwaiter`'s defaults. The
  default is `maxWaitMs = 30000`; the reference's send path overrides it to `60000`. Someone
  "restoring the default" would have halved the send wait on the authority of that sentence.

All three were decoration on decisions that stood perfectly well on their own merits. The
decoration is what was wrong, and writing it is what made it wrong.

### The requirement, and what the diff adds on top of it

**Every field the reference's v1 response carries must be present in ours.** That is the whole
contract. A missing field is the break: a client reads it and it is not there. An extra field
of ours is tolerable: clients ignore unknown keys.

The diff is nevertheless two-way, and that is a **drift check** rather than a second rule. One
-way it would pass a field that REPLACED another, and an internal value that leaked into a
response, because both look like an addition plus a removal and only the removal half would be
caught. So:

- A **missing** reference field fails, always, and no declaration can silence it.
- An **added** field fails unless it is declared in `acceptedDifferences`
  (`Sources/BBParity/ResponseDiff.swift`), whose entries have to say what the difference IS.

The list is meant to be short. There are five entries, of which `local_ipv6s` is the first: link-local addresses the
reference publishes and we drop, because a bare `fe80::…` cannot be dialed without a zone index
and the field feeds a "how do I reach my server" screen.

`backend` on `POST /api/v1/message/text` is the cautionary one. It named which send path ran, it
was declared here for a day, and it was deleted: nothing read it, no client had been told it
existed, and the comment justifying it said clients "read this to confirm it took", which they
cannot have, since the reference has never sent it. An addition needs a consumer, not a rationale.

Two things to weigh before adding one anyway: an unconditional field becomes a contract the
moment a client reads it, so taking it back later is the break the addition was supposed not to
be; and the **FCM payload is capped at 4096 bytes** (`FCMSender.maximumPayloadBytes`),
which is the one place an addition genuinely breaks something: a notification over the cap is
dropped.

Four additions were removed rather than declared, because nothing wanted them: `backend` on the
send routes, `data.feature` on the Private API gate, `complete` on the chunk route, and
`{restarting: true}` on the two restarts.

### Messages are ours to word

**v1 is frozen in its STRUCTURE, not its prose.** A client parses keys, types, the status and
`error.type`; it shows the sentences to a person. So the sentences may change:

- The envelope's `message`, the error's `error.message`, and any detail string a response
  carries may be reworded, and should be made **more specific to the request** wherever that
  helps whoever reads it: the field that was wrong, the GUID that matched nothing, which half of
  a gate failed, why a send was refused.
- What may NOT change with it: the key the string sits under (the sentence in `message`, the
  detail in `error.message`, the shape `api.md` describes), the status code, and `error.type`.
  A clearer sentence is never a reason to move a response from 400 to 404 or from
  `iMessage Error` to `Server Error`; those are what clients branch on.
- The reference's sentences, transcribed in `ReferenceMessages` and `SuccessMessages`, are
  where a string starts, not a constraint on where it ends. Citing one is right when it is the
  wording in use; it is not an argument against a better one.

What this does not loosen: **every field the reference's v1 response carries stays present,
at the same path, with the same type.** That is the compatibility floor for every shipped
client, and nothing above trades against it.

**And it is only the WORDING that is free, never the data.** A human-readable sentence is
shown to a person; a value is stored, compared and acted on by the client. So everything a
response carries as content (a message's text and its GUID, a date and its epoch encoding, a
count, a flag, an enum code, any value read from `chat.db` or `app.db`) has to match what the
reference would send for the same data, as closely as we can make it, type included. A value
that differs is a compatibility break even when the key is right, and the parity diff cannot
always see it: it compares keys and types, and literal values only in `.strict` mode.

**The one exception is the contact `id`.** It is a string for every contact on the contact
routes (`ContactInterface`'s projection). The reference sends the address-book identifier as a
string too, but for a contact created through `POST /contact` it sends its `contact` table's
integer primary key, and the recorded `POST`/`PUT /contact` fixtures carry an integer there. One table holds both sources
here, keyed by string. The client was confirmed to read the string correctly on
2026-10-13, so it stays. The replay does not catch it: the contact routes are app.db-backed and
are not compared, so this paragraph is the record. Any further exception needs the same two
things: the client checked, and the divergence written down here.

The parity diff holds this rule mechanically: the envelope's `message` and `error.message` are
compared for presence and for being a string, never for their words, in both modes
(`DiffMode.wordingPaths`). It is by PATH, so a field named `message` inside `data` is content
and is still compared as content.

### What the diff cannot see

It compares keys and types. Three classes of divergence pass it, and all three have been found
by hand or by a live run rather than by CI:

- **A placeholder with the right shape.** `metadata` was written as a literal `{}` and
  `height`/`width` as `0` for as long as they existed. The key set matched the fixture exactly.
- **A wrong value in a right-shaped field.** `os_version` sent `"Version 26.5.2 (Build 25F84)"`
  where the reference sends `"26.5.2"`: both strings, so the diff was satisfied.
- **Anything on a route the corpus does not cover**, which includes every sending route: they
  are deny-listed in the replay, because the harness drives a real server. Those are compared by
  serializing a row and diffing against the recorded fixture (`SendShapeTests`), and verified
  for real by sending.

### What this means for you

- A field the reference's response carries and ours lacks is a bug. Confirm it against the
  recorded fixture, then add it.
- "Cleaning up" a duplicate route, a weird status code, a key or an `error.type` is a breaking
  change. Rewording a `message` is not: the sentence is ours, the key it sits under is not.
- If a fix genuinely requires clients to change, it goes behind a setting or into the deferred
  list; it does not become the default.

## The parity harness counted "I could not check this" as agreement

`ResponseDiff` raises `.notCompared` when one side's array is empty, so the elements were
never compared, and its comment states exactly why the kind exists: "so a replay can count
what it could not see instead of scoring it as a pass: the failure this whole harness exists
to prevent is a check that silently stops checking."

`ReplayResult.isMatch` then scored it as a pass. The predicate was
`differences.allSatisfy { $0.kind == .notCompared }`, true of an EMPTY list and equally true
of a list made entirely of unverified entries. The two halves of the harness disagreed about
the one thing it was built to get right.

**It was worth six of the forty-four fixtures the corpus called matching** — measured before
changing anything, which is the only reason the number is trustworthy. Among them
`data.properties` on a chat and a whole `data` array on `/chat/:guid/message`. The properties
one matters beyond the diff: `groupPhotoGuid` lives in that blob, and a group icon is
resolved through it.

The fix is `differences.isEmpty`. What it revealed is six baseline entries under a new
UNVERIFIED kind, and the difference between the two states is the whole point: a gap that
reads as a gap versus a gap that reads as a pass. Four could clear by seeding the synthetic
database; two cannot at any effort, because the REFERENCE recorded the empty array and there
is no element shape on that side to compare against — only a re-recording fixes those.

Seeding was deliberately not done here. `liveEntities` already says app.db-backed rows "would
need the replay to seed rows before it starts, which is a larger change and is recorded in the
baseline rather than half-done", and the chat `properties` blob lives in a committed binary
fixture that five suites now mount. Changing a shared fixture to clear a baseline entry is its
own change with its own blast radius.

**The baseline ratchet now enforces the fix**, which is the part worth keeping: revert
`isMatch`, or stop raising `.notCompared` at all, and those six "start matching" and fail as
stale entries. `hasBodyDifferences`, which excluded `.notCompared` for a caller that no longer
exists, is deleted rather than corrected.

## Additions to a v1 response are drift until accepted

The contract is that every field the reference's v1 response carries is present in ours, at the
same path, with the same type. An extra field of ours is tolerable: clients ignore what they do
not know. The parity diff nevertheless reports additions, and that is a drift check rather than a
second rule. One-way, it would stop detecting a field that REPLACED another, or an internal value
that leaked into a response, because both look like an addition plus a removal and only the
removal half would be caught. So an addition you meant goes in `acceptedDifferences`
(`Sources/BBParity/ResponseDiff.swift`) with a line saying what it is, and one you did not mean
fails, which is the point.

Two things to know before accepting one. It becomes a contract as soon as a client reads it, so
taking it back later IS a break. And the FCM payload is capped at 4096 bytes
(`FCMSender.maximumPayloadBytes`), where an extra field can push a notification over and
`FCMSender` has to shed the chat roster to fit. The bar is real: `backend` on
`POST /message/text` was declared for a day and then deleted, because nothing read it and the
comment saying clients did was never true.

## The v1 contact routes keep their 503 without Full Disk Access

**Superseded (2026-11-28) by [The v1 contact routes answer without Full Disk Access](#the-v1-contact-routes-answer-without-full-disk-access-2026-11-28).**
The requirement was dropped, and the v1 group now answers as the reference does.

Contacts live in `app.db` and the address book, and since the contact interface left
`ServerInterfaces` (2026-11-28) no contact handler reads chat.db. The reference answers its
contact routes normally on a server without Full Disk Access; this server answers them 503,
because the v1 group in `RouteTable.swift` declares `.chatDatabase`. That requirement is kept,
deliberately: turning a 503 into a 200 is a status change on a frozen route, and nobody has
shown that no client observes it. Dropping it is a one-line change to the group, held by
`ContactRouteRequirementTests`, and it moves the v1 wire toward the reference, so it is the
candidate if it is ever wanted. The v2 list and picture routes, which have no shipped clients
to protect, declare nothing and answer without Full Disk Access, as does MCP's `find_contact`.

## The v1 contact routes answer without Full Disk Access (2026-11-28)

Supersedes [The v1 contact routes keep their 503 without Full Disk Access](#the-v1-contact-routes-keep-their-503-without-full-disk-access).

**The v1 contact group declares no `.chatDatabase`, so on a server without Full Disk Access
its routes answer as the reference's do: 200 with the contacts, not 503.** The handlers read
only `app.db` and the address book, so the 503 refused a read for a permission it did not
need, and it was a divergence from the reference on a frozen route rather than a part of the
contract. Moving the status toward the reference is the direction rule 1 allows; a client
that handled the 503 already had to handle the 200 the reference sends. What a Contacts
permission the Mac has not granted answers is unchanged: that is the contact interface's
refusal, not the route table's. `ContactRouteRequirementTests` holds both the declaration and
the 200 through a real router with no message database.

## The chat list is sorted before it is paged, unlike the reference's (2026-12-15)

**`POST /chat/query` orders every chat by its last message and then takes the page, where the
reference takes a page by creation order and sorts that page.** Both send the same chats; with
the default `limit` of 1000 they send them in the same order to anyone with fewer than 1000
chats. For a client that pages they divide the chats into pages differently, and
`{"sort": "lastmessage"}` without the relation is creation order there and last-message order
here. `QueryParseTableTests` pins which order each request gets.

Kept, after checking how the client uses it. The Flutter client pages through `chat/query`
only to sync: it counts the chats, fetches every page, and saves each chat by GUID, then sorts
its list from its own database, so the order within or across pages is not something it reads.
The one hazard of sorting by last message is a chat that receives a message mid-sync: it moves
to page one, and if its page had not been fetched yet the sync skips it. That chat is exactly
the one the client is told about over the socket, which is live during every sync, and the
client fetches and saves a chat it does not have when a message arrives for it; with the socket
down, the incremental sync on reconnect fetches the message and its chat. A stable creation
order for paged requests was written and dropped as guarding against what the client already
handles.
