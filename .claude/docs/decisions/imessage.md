# Decisions: chats, services and the Private API

How a chat GUID selects a conversation and a service, how availability and links are answered,
and how per-release Private API facts are documented. The working reference is
[`imessage.md`](../imessage.md) and [`private-api.md`](../private-api.md).

The index, and how a superseded decision is marked, is [`decisions.md`](../decisions.md).

## A requested `SMS;` GUID is an instruction (2026-11-26)

Reported from macOS 15: with an `iMessage;-;X` and an `SMS;-;X` chat for one address, a request
for either chat answered with the messages of both, and a send to the SMS GUID went out as an
iMessage. The owner approved narrowing `CLAUDE.md` rule 3 to fix it.

**What was wrong.** Rule 3 said a chat GUID's prefix is never compared, and every read resolved
a GUID through `ChatGUID.lookupCandidates()`: `c.guid IN (<own>, any, iMessage, SMS, RCS)`. That
is right for macOS 26 and later, where the migration left one `any;` row per address, and wrong
before it, where the prefix is the only thing separating two conversations. Every reader that
takes a chat GUID shared the one clause, so all of them merged: `GET /chat/:guid` (which, with
`ORDER BY c.ROWID DESC LIMIT 1`, could answer the SMS request with the iMessage row), the chat
transcript and `/message/query` with `chatGuid`, their totals, the count routes, the media
count, the `chat.guid` `where` filter, and the participants an event payload carries (a
participant in both rows was listed twice). Chat listing never de-duplicated and was not
affected. `RequestedServiceReadTests` reproduces each against a fixture with both rows, and
fails on every one of them with the old clause put back.

The AppleScript send tried every spelling in turn, so `SMS;-;X` with no SMS chat went on to
`iMessage;-;X` and sent. The Private API passed the GUID to `existingChatWithGUID:` unchanged,
and IMCore can hold an address's two conversations as one `IMChat` (on 15.6.1 it carries a set
of GUIDs and the registry merges siblings), whose account decides the service whichever GUID
found it.

**What the reference does on the wire**, read from its bundle: every chat and message read
matches `chat.guid = :guid` exactly, so a v1 client on Sequoia was always given only the chat it
named. Its AppleScript send addresses `chat id "<guid>"` exactly and, when that fails, sends to
the participant through the account the prefix names (`SMS` for an `SMS;` GUID, iMessage for
`any`). So this server merging the two was a divergence from the reference, and the fix moves
back towards it. No recorded fixture holds a database with both rows, so no parity test pins it.

**The rule now.** An observed prefix carries no service, as before. A requested `SMS;` or `RCS;`
prefix matches its own spelling or `any;` and nothing else; `iMessage;` matches its own spelling
or `any;`, and the `SMS;`/`RCS;` rows only when neither exists, which is the fallback Messages
makes itself and which every read gave before. `ChatGUID.matchPlan()` states it;
`MessageQueryPlan.chatCondition` renders it as one clause, the fallback as a `NOT EXISTS`, so
that a listing and its count agree. On a migrated database every spelling still reads the one
row, which is the case `RequestedServiceReadTests.migratedDatabase` pins.

**Sends.** Both backends check the service of the chat Messages resolved before sending: the
script compares `service type of account` (error 7001), the helper compares the chat's
`account.serviceName`. A mismatch is refused with the 500 `iMessage Error` a failed send already
is, which v1 clients surface by showing the message's error; a 404 would read to the client as
an outdated server address. Neither backend switches a conversation to SMS, so on a Mac where
Messages holds the merged chat on iMessage an SMS request is refused, not delivered. IMCore has
the selectors a switch would use (`_targetToService:newComposition:`, `updateShouldForceToSMS:`,
on 14.6.1 through 27.0.1), but a switch changes the person's conversation in Messages, and
nothing shows that it survives the service refresh `sendMessage:` makes; a switch that did not
hold would send the iMessage the refusal exists to prevent. This
applies on 26 and later too: an `SMS;` send to an `any;` chat on iMessage is refused, where it
went out as iMessage before. An iMessage request is unchecked, and an AppleScript send's row is
looked for across the whole conversation, because Messages may deliver it by its own fallback
into the address's SMS row.

**A new one-to-one chat** (`POST /chat/new` without the Private API) is found by its participant
set, which both of an address's rows match; `ChatInterface.chosenChat(_:for:)` takes the row on
the requested service.

**Not verified on 14 or 15**, because no Mac on 26 can hold two rows: what `chat id "SMS;-;X"`
and `existingChatWithGUID:` answer for a merged conversation there, and so whether an SMS send
is delivered or refused. The script's check was measured on 27.0.1 read-only: a chat on
iMessage answers false for SMS and RCS, true for iMessage, and a GUID Messages lacks fails with
-1728. [`docs/SMS_IMESSAGE_SPLIT.md`](../../../docs/SMS_IMESSAGE_SPLIT.md) is the procedure for a
tester who can see it.

Still merging, deliberately: the Home screen's busiest and new conversations group an address's
rows on `ChatGUID.identityKey`, because that list is about people and nothing on it names a
service. Mark-read and mark-unread pass the GUID to the helper unchanged and get whatever IMCore
does for the merged chat.

## Availability asks IDS; a cached status is not an answer

`GET /handle/availability/imessage` and `…/facetime` exist so a client can decide, before it
creates a conversation, whether to send over iMessage or SMS. Every answer the server can give
without a round trip to Apple's IDS is wrong in the same direction: IDS caches a status per
address, the cache holds 0 (unknown) for anyone nothing has looked up recently, and a client
treats anything other than "available" as SMS. `IMHandle.IDStatus` is such a cache, and so is
`currentIDStatusForDestinations:…` on `IDSIDQueryController`, which answers from the same
store in about 10 ms with no error anywhere. Measured on macOS 27.0.1 with four addresses that
are on iMessage: three were reported unavailable through the cache read and available through
`forceRefreshIDStatusForDestinations:…`, which takes about 300 ms because it asks.

**So the IDS query ladder holds only selectors that ask**: the forced refresh first, present
on every release this server supports (`docs/headers/<release>/IDSIDQueryController.h` on
14.6.1, 15.6.1, 26.6.2 and 27.0.1 alike), then the plain refresh, which consults IDS once its
cache has expired. A release with neither throws, and the route reports the Private API as
unavailable, which a client shows as an error; a cache read as the floor would instead answer
"not reachable" for everyone, silently, which is the failure this section exists to prevent.
The ladder is `IMCoreQueries.idsStatusSelectors`, and `IMCoreSelectorTests` pins both its
first rung and the exclusion of every `currentIDStatus…` spelling, so neither can drift back.

## A link is sent the way Messages sends it, and the server fetches no preview

`ddScan` asks for a link to go out as a link: a rich-link balloon, not plain text. The helper
does that by sending the text as a ChatKit composition (`CKConversation`'s
`messagesFromComposition:` and `sendMessage:newComposition:`), the path Messages.app's own
compose field takes, and doing nothing else to it. It runs no data detector of its own and
fetches no preview. What a recipient sees is what Messages on that release produces.

The alternative is the server driving the preview itself: fetching the page with
LinkPresentation, flattening it into a `RichLink` payload, and handing ChatKit a ready-made
balloon. That works where Messages' own path does not fetch, and it is a second implementation
of something Apple owns: its timeout, its image handling and its payload shape have to be kept
in step with Messages on every release, and a difference shows up only on a recipient's phone.
It also covered one shape of message, a link on its own, so words around a link still went out
as Messages left them. **So where Messages sends a placeholder, the server sends the
placeholder.** On macOS 27.0.1 the ChatKit send was measured producing a complete preview for
all three shapes clients send. On 15.7.9 it produced one for all three too, filled in after the
send, with an occasional empty balloon that two runs could not attribute to the path; Sonoma
and Tahoe are not measured yet. The selectors and
the measurement are [`docs/PRIVATE_API_SURFACE.md`](../../../docs/PRIVATE_API_SURFACE.md#link-previews-ddscan-is-a-chatkit-send).

## A release gets a page of its own only when a matrix row cannot explain it

`docs/SEQUOIA_COMPATIBILITY.md` was deleted. Everything operative in it is already a row in
`docs/MACOS_COMPATIBILITY.md`: its six absent classes are §3a, its four ladders and the four
questions the 15.6.1 dump settled are §3b, and its scoreboard is one `compare-releases.py`
invocation. Of its two open items, one pointed back at the matrix and the other — exercise
the ladders on the Sequoia VM — was already in `TODO.md`. What remained unique to it was
twenty lines apologizing for its own previous version, which `docs/headers/README.md`
"All three are runtime dumps" records properly, with the numbers.

**A second page holding the same facts is a second place for them to go stale, and this one
had.** Five comments in `Helper/` and `Tools/private-api/` cited §5.1, §5.2, §5.4 and §5.5 —
sections the page's own rewrite had deleted, leaving a §5 of two checkboxes. A reader
following one of those citations arrived somewhere that did not answer the question and had
no way to tell whether the claim above the citation was still true. Two of them were not:
`EventObservation` said `isIncomingTypingMessage` "exists on NO macOS this project has a dump
for", when `IMMessageItem.h` carries it on 14.6.1 and 15.6.1 and only 26.5.2 lacks it, which
is the whole reason the OR below it works. Those citations now point at the matrix section
that owns the ladder, or at the header that carries the evidence.

The asymmetry with Sonoma is the decision, not an oversight. macOS 14 diverges far enough —
36 regressions and 13 absent classes, against Sequoia's 16 and six — that a page earns its
keep, and it carries two things no matrix row can: the load-failure audit, which is the one
way this whole exercise produces a confident wrong answer (a framework that fails to `dlopen`
reports every one of its classes as absent, indistinguishable from a removal), cited by
`TODO.md`; and §7's correction, cited by `CapabilityCatalogTests`. Sequoia had neither, because
Sequoia is close to Tahoe. **The test for a per-release page is whether its divergences need
more than a table row to explain**, not whether the release exists.
