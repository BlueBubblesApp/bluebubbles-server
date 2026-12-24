# The iMessage domain

Rules for working with `chat.db` data, GUIDs, blob columns and the send path. Storage mechanics
are in [`database.md`](database.md); the injected helper is in [`private-api.md`](private-api.md).

---

## Chat GUIDs: the single most dangerous thing in this codebase

A chat GUID has always been `<service>;<separator>;<address>`: `iMessage;-;+12025550143` for a
direct chat, `iMessage;+;chat…` for a group.

### 1. Chat GUIDs are NOT stable across servers

Two servers on the same iCloud/iMessage account produce **different chat GUIDs for the same
conversation**. A GUID identifies a chat *on one machine's `chat.db`*, and nothing more.

Consequences:

- **Never treat a chat GUID as a global identifier.** It cannot be used as a cross-server key,
  a cache key shared between installs, a migration key, or anything a user might carry from one
  server to another.
- **Never hard-code one, in a test, a fixture, a doc example or a default.** It will not match
  anywhere else, and a real one is personal data besides.
- A client that re-pairs to a different server must re-fetch chats. There is no mapping we can
  compute for it.

### 2. macOS 26 replaced the service prefix with the literal `any`

On macOS 26 **every `chat` row carries an `any;` prefix and none carries a legacy prefix**,
chats whose messages are years older than the release included. Historical rows were
**rewritten in place**: it is a migration, not a rule for new chats, so a migrated database has
no legacy GUID left to match.

Three consequences, all of which bite silently:

1. **Every GUID a client cached is stale.** A request for `iMessage;-;X` finds nothing because
   the row now reads `any;-;X`. The chat is right there; the lookup misses and the client sees
   an empty result rather than an error.
2. **The service left the GUID.** It lives in `chat.service_name`, which still reports
   `iMessage`/`SMS` correctly. Anything deriving a service from the prefix gets `"any"`.
3. **AppleScript is affected too, and harder.** `chat id "iMessage;-;X"` fails with **-1728**
   ("Can't get chat id") on macOS 26; only the `any` spelling resolves. This reaches the *send*
   path, not just queries.

On 26 and later an address therefore has **one** chat row whatever services its messages used:
`chat.guid` is `UNIQUE`, and on 27.0.1 no `chat_identifier` was seen on two rows. The service of
each message is in `message.service`.

### 3. Before macOS 26 the prefix is what separates two conversations

A Sonoma or Sequoia database holds `iMessage;-;X` and `SMS;-;X` as **two rows** for one address
when the person was reached on both services, each row with its own messages, its own handle
row and its own `service_name`. A client that asks for one of them asks for that one, and
reading or sending to both answers a question it did not ask.

IMCore does not keep them apart the same way. On 15.6.1 an `IMChat` carries a set of GUIDs
(`_guids`) and `IMChatRegistry` merges sibling chats, so the chat `existingChatWithGUID:` answers
for `SMS;-;X` can be one whose account is iMessage. AppleScript's `chat id` reaches the same
object: the Messages scripting dictionary maps its `chat` class to `IMChat` and `account` to the
chat's account. Finding the SMS row is therefore not proof that a send through it goes out
as SMS. The service a chat sends on is its account's.

### The rules

`ChatGUID` in [`Sources/BBCore/ChatGUID.swift`](../../Sources/BBCore/ChatGUID.swift) parses a
GUID, and its header states the rule in full. In short: **an observed prefix carries no
service; a requested one that names a service is an instruction.**

| Request | Matches | Send |
|---|---|---|
| `SMS;-;X` or `RCS;-;X` | that spelling, or `any;-;X` | only on that service; otherwise refused |
| `iMessage;-;X` | that spelling or `any;-;X`; the `SMS;`/`RCS;` rows only when neither exists | whatever service Messages holds the chat on |
| `any;-;X` | every spelling | whatever service Messages holds the chat on |

- **Never compare chat GUIDs with `==`.** Compare GUIDs this server observed with
  `ChatGUID.sameChat(_:_:)`.
- **Never derive a service from an observed prefix.** Read `chat.service_name`.
- **Resolve a request with `ChatGUID.matchPlan()`, never `ChatGUID.lookupCandidates()`**, which
  is every spelling whatever was asked. In SQL the one producer is
  `MessageQueryPlan.chatCondition`: a single clause, with the iMessage fallback as a
  `NOT EXISTS`, so a listing and its count cannot disagree about which rows a GUID named.
- **Every send checks the service of the chat it resolved.** AppleScript's `bbSendToChat`
  compares the chat's `service type of account` before sending (error 7001 on a mismatch,
  `MessageSendError.serviceUnavailable`); the helper's `IMChatRegistry.requireChat(forSending:)`
  compares `account.serviceName` (`ChatIdentifier.refusal(sendingOn:)`). Neither switches a
  conversation's service. Both refusals reach a v1 client as the 500 `iMessage Error` a failed
  send already is.
- The AppleScript send tries the plan's spellings in order and treats "not permitted",
  "Messages isn't running", a timeout and a service mismatch as **terminal**; only a missing
  chat (-1728) moves on.
- **Message and attachment GUIDs are unaffected**: opaque UUIDs, no service prefix. Compare
  those normally.

`ChatGUIDClausePolicyTests` fails the build on a hand-built clause, on `lookupCandidates()`
anywhere outside `ChatGUID`, and on a helper send that resolves its chat without the check.
`RequestedServiceReadTests` and `RequestedServiceTests` drive every read on both database
shapes; [`docs/SMS_IMESSAGE_SPLIT.md`](../SMS_IMESSAGE_SPLIT.md) is how a tester on 14 or
15 checks what no Mac on 26 can show.

---

## attributedBody and typedstream

**A message archive is read as data, never by an unarchiver that instantiates classes.** What
`attributedBody`, `payload_data` and the nested values of `message_summary_info` hold is what a
message's sender put there, so it is hostile input.

- **`typedstream` → `TypedStreamReader` and `TypedStreamFoundation`** (`BBIMessageModel`). The
  reader parses the bytes into objects-as-data (a class chain and typed groups, each prefixed
  with its own type encoding, so any archive can be walked to its end without knowing its
  classes). The Foundation layer reads the dozen classes a body is made of (`NSAttributedString`,
  `NSString`, `NSDictionary`, `NSArray`, `NSNumber`, `NSData`, `NSURL`, `NSNull` and their
  mutable forms) and reports any other by its archived name as `.unsupported`. Nesting is
  capped, every length is checked against the bytes that remain, and every failure is a thrown
  `TypedStreamError`: a torn row is an error, not a crash, with no Objective-C barrier.
- **Never `NSUnarchiver`.** It has no secure mode: it instantiates whatever class an archive
  names and runs that class's `initWithCoder:` on the bytes. `BBTypedStreamShim`, the
  `@try/@catch` barrier around it, is now the tests' REFERENCE and nothing ships it
  (`nothing-ships-nsunarchiver` in the package-graph check; `UnarchivePolicyTests` refuses the
  name in `Sources/` and `Helper/`).
- **Ventura+ `NSKeyedArchiver` binary plists → `NSKeyedUnarchiver` with secure coding ON** and an
  allowlist, the only mode in which an allowlist binds. **Routed by magic bytes, never by OS
  version**: a restored database can carry either format regardless of the running system.

**The reader is held to `NSUnarchiver`, not to intuition.** `TypedStreamReaderTests` decodes
archives `NSArchiver` wrote both ways and requires one answer; `TypedStreamCensusTests`
(`BB_TYPEDSTREAM_CENSUS=1`) does the same over the whole `chat.db` of the Mac it
runs on. Run it after a change to the reader: every body and nested value has to be identical, with
none read by only one side.

Three things the format does that a reading of it misses, each measured from `NSArchiver`:

- Every integer is written in its shortest SIGNED form, so `UInt64.max` is the one byte `0xFF`
  and reads back as -1 through `int64Value`. An unsigned type is read signed and cut to width.
- A value past 32 bits uses tag `0x87` and eight bytes, a tag `node-typedstream` does not know.
- An attributed string's runs are (attribute-set number, length) pairs, with the set's
  dictionary written only the first time its number appears; `enumerateAttributes` merges
  adjacent runs whose attributes are equal, so the reader does too.

**A reader that SCANS for strings cannot work.** An earlier Swift reader collected `tagNew`
length-prefixed strings and got no text right: in a real archive those strings are the class names
and attribute keys, and the message text is a typed value inside a group. Follow the structure.

### The three blob columns go on the wire DECODED

`attributedBody`, `messageSummaryInfo` and `payloadData` are decoded structures on the wire, not
base64. **Emitting base64 for any of them breaks every client**, because clients index into the
object: `messageSummaryInfo?.[0]?.retractedParts` is a real client-side access.

`attributedBody`'s shape is `[{ string, runs: [{ range: [loc, len], attributes }] }]`. **The
array wrapper is load-bearing**: client text extraction walks it for the first element with a
non-empty `string`.

`string` is the **raw** archived string, placeholders included, while the message `text` field is
sanitized (U+FFFC stripped, trimmed). **Do not sanitize `string`**: it would put every run range
out of alignment with the text it describes.

### `legacy` vs `extended` attribute values

`NSUnarchiver` recovers strictly more than the wire format exposes, and that is a compatibility
question rather than a free win. `NSData`- and `NSURL`-valued attributes are **absent from the
wire contract**, so decoding them successfully does not mean emitting them.

- **`legacy` (default)** omits them, matching the contract. Verified structurally identical
  over live rows.
- **`extended`** adds `__kIMDataDetectedAttributeName`, `__kIMCalendarEventAttributeName`,
  `__kIMPhoneNumberAttributeName`, `__kIMAddressAttributeName` as base64, plus real URLs for
  `__kIMLinkAttributeName`.

`extended` is additive, so a new key is a parity diff. **It belongs behind per-device capability
negotiation, not switched on globally.**

---

## Sending: two backends, and one of them is much smaller

Without the Private API (which requires the user to disable SIP) **the server can only do what
AppleScript can do, and AppleScript can do three things**: send text, send an attachment, and start
a **one-to-one** chat. Everything interactive is Private-API-only.

**An attachment is copied into Messages' container before either backend sends it**
(`AttachmentStaging`). Messages is sandboxed, and an AppleScript send is Messages reading the
path it was handed: given a file from the upload store it writes the message row with error 34
and sends nothing, while the route answers 200. Measured on macOS 27.0.1 against a real send,
which is the only way to see it; `SendReadBackTests` holds the copy.

**AppleScript cannot create a group chat on any supported macOS.** `make new chat` has been a stub
since Big Sur (macOS 11) (three releases below the macOS 14 floor) so this is not a Tahoe
regression to work around but a permanent absence. The reference says so outright and refuses
the call before making it: an AppleScript create with more than one address on Big Sur or later
throws "Cannot create group chats on macOS Big Sur or newer!".

Independently measured on macOS 26.5.2: `make new chat` fails with **-10000 even with no properties
at all**, so it never reaches participant handling. Nine spellings were tried, including `at end of
chats`, `with data`, the pre-Big-Sur `make new text chat` (-1728, the class is gone) and the JXA
`chats.push()` form. The `sdef` agrees: every `chat` element is `access="r"` and the class declares
no `responds-to` for `make`.

The one-to-one case still works because it creates nothing explicitly: sending to a participant
with no conversation makes Messages open one. That is the whole difference.

### Group creation goes through a Shortcut

Full findings, including everything measured and every constraint the CLI imposes, are in
[`docs/SHORTCUTS.md`](../SHORTCUTS.md).

`is.workflow.actions.sendmessage` is the **only** messaging action on the system: verified against
all 402 `is.workflow.actions.*` identifiers in the dyld shared cache and all 571
`Metadata.appintents` bundles; Messages itself contributes one AppIntent, a Focus filter. Sending
to two or more recipients resolves to an existing conversation with that exact participant set, or
creates a group when there is none.

**This closes one gap and is not a general substitute for the helper.** There is no rename-chat,
add-participant, leave-chat or tapback action anywhere in Shortcuts.

Three constraints shape [`BBShortcuts`](../../Sources/BBShortcuts):

1. **Installing and removing are user gestures.** The CLI has `list`, `run` and `sign`: no `add`,
   no `delete`. The server generates and signs the workflow and hands it to `open`; a person
   confirms a sheet. Removal is a person in the Shortcuts app, and the UI says so.
2. **The first run blocks on an approval sheet**: measured at 63 seconds before the CLI gave up.
   Choosing **Always Allow** writes a durable `ActionWildcard` grant covering any recipient; a
   one-time *Allow* fails afterwards with no prompt and no diagnostic. The settings page's test
   send exists to create that grant.
3. **The send action returns nothing at all**: no GUID, no output. The new chat is found
   afterwards in `chat.db` by its participant set, which is what
   `ChatReads.chats(matchingParticipants:normalize:)` is for.

**Every failure reports the same string, `"An unknown error occurred."`**: a missing grant, a
malformed parameter, and a recipient set Messages refused are indistinguishable, and nothing
appears in `log stream`. Do not try to classify a failure from it.

**Every route that needs the helper says `requires: .privateAPI` in the route table
(`RouteTable.swift` and the `AdditiveRoutes` family), and that table is the list.**
Whole feature areas are unreachable without it: all of FaceTime, Find My friends, chat pinning,
chat controls, iCloud account, and most of the `chat` routes.

| Capability | With Private API | Without (SIP enabled) |
|---|---|---|
| Send text / attachment | Private API | **AppleScript** |
| Start chat: **1:1** | Private API | **AppleScript** |
| Start chat: **group** | Private API | **Shortcut**, once the user installs it |
| Read messages, chats, handles, attachments | direct DB | **direct DB: identical** |
| Socket / webhook / ntfy / FCM events | full | **full: delivery is unaffected** |
| Reactions, edit, unsend, typing, mark read | Private API | **unavailable** |
| Group management: rename, add/remove participant, icon | Private API | **unavailable** |
| FaceTime, Find My friends, chat pinning, chat controls | Private API | **unavailable** |

**Reading is completely unaffected**, and so is event delivery: those go through `chat.db` and
the event bus, neither of which involves the helper. The limitation is specifically about *acting
on* iMessage.

### Both configurations are supported; only one is capable

These are separate statements and both matter:

- **A large share of users will never disable SIP.** The non-helper install is a first-class
  supported configuration, not a broken one. It must not warn, must not nag, and must not present
  itself as degraded.
- **It is nonetheless substantially limited**, and the server's job is to say so *up front* rather
  than accept a request and fail on it. `MessageSender` selects a backend per operation and
  **reports capability rather than failing late**.

When you add a feature that needs the helper, both halves apply: gate the route with
`requires: .privateAPI`, and make sure the capability is discoverable before a client tries.

`GET /api/v1/server/info` advertises `private_api` and `helper_connected` so clients can gate their
UI, and the capability set is surfaced in the app so users can see exactly what they have. **Do not
remove or change those fields**: they are how every client decides what to show.

### AppleScript is `OSAKit`, not a shell-out

Compiled-and-cached scripts invoked with `NSAppleEventDescriptor` **parameters**, not string
interpolation. That removes the `escapeOsaExp`/`escapeDoubleQuote` layer entirely, which
escaped for the shell *and* the AppleScript parser at once (hence four backslashes), and which
every message containing a quote, backslash or newline depended on being exactly right. As
parameters they are simply strings. **Never interpolate a value into a script body.**

**Three constraints, each of which cost a debugging session:**

1. **It must run on the main thread, and the host must pump a main run loop.** AppleScript's
   remote send waits on the *Carbon* event loop and the reply arrives through the process's main
   event loop. Executing on a private run-loop thread compiles, looks correct, and **blocks
   forever**.
2. **Never block an async caller waiting for it.** `performSelector:onThread:waitUntilDone:YES`
   from a Swift concurrency task parks a cooperative-pool thread for the length of a send. Post
   with `waitUntilDone: NO` and bridge with `withCheckedContinuation`.
3. **The end-to-end check is opt-in, because a `swift test` host really sends.** `LiveSendTests`
   runs only with `BB_LIVE_SEND_GUID` set, and confirms the row in `chat.db`. `Tools/send-probe`
   does the same send from a plain executable. Both take the GUID at run time so no real address
   is ever committed. Everything below the Apple Event boundary is unit-tested against a stub.

A related trap already fixed, worth not reintroducing: `NSAppleScript` pumps a **nested run
loop** while waiting for Messages, which re-enters the executor on the same thread. The
compiled-script cache was passed `inout`, so the second entry took exclusive access again and the
Swift runtime trapped: on the ordinary path of a non-SIP user sending two messages close
together.

### Version-gate on the live dictionary, not the OS version

The macOS 14 floor fixes the vocabulary: `account`, `participant`, `make new chat`, so no
branching is needed there. Script *structure* is still gated where it must be: **naming `RCS` on a
system whose dictionary lacks it is a compile failure that takes out sending entirely.** Read the
supported service list from the dictionary file inside Messages.app; never infer it from the OS
version, and never ask `/usr/bin/sdef`, which needs a full Xcode that almost no server has. A
dictionary that cannot be read leaves `RCS` out and logs one warning per process.

---

## Change detection

See [`database.md`](database.md#change-detection). Two signals: kqueue on `chat.db` and its
WAL as the primary, `PRAGMA data_version` every 30 seconds as the backup that queries only after
a commit (or when the seven-day pass is owed one already read), and four preserved behaviors (dual lookback, query-by-`date`, the >24h clamp,
watching the `-wal` sidecar). All of them exist because getting them wrong loses messages.

---

## Group-change rows: `item_type` and `group_action_type`

A change to a group is a row in `message` like any other, with no text and no attributed
body. Two columns say what changed:

| `item_type` | `group_action_type` | Meaning | Sender (`handle_id`) |
|---|---|---|---|
| 1 | 0 | A participant was added; `other_handle` is who | who added them |
| 1 | 1 | A participant was removed; `other_handle` is who | who removed them |
| 2 | 0 | The group was renamed; `group_title` is the new name, or NULL when removed | who renamed it |
| 3 | 0 | A participant left | who left |
| 3 | 1 | The group photo was changed | who changed it, or 0 when none was recorded |
| 3 | 2 | The group photo was removed | who removed it, or 0 when none was recorded |
| 3 | 3 | The group's current photo, as state, with the image attached | none: `handle_id` 0 and `is_from_me` 0 |

Each of the first six is announced as its own event as well as a `new-message`; the table of
events is in [`docs/EVENTS.md`](../EVENTS.md). `3/3` gets only the `new-message`.

### `3/3` is the group photo, and Messages writes it again

A `3/3` row carries the group's photo itself as its one attachment, and it names nobody: it is
the photo as part of the group's state, not a person's action. A group that has a photo
usually has one such row.

**Messages re-inserts that row.** The same GUID comes back as a NEW row: a new ROWID, and a
`date` of now. It happens at the moment the account sends something into the group, and it
has been seen on a tapback sent to an older message in a group that had been quiet for some
minutes. Our understanding of why, which nothing has confirmed: IMCore has a group-photo
resend path on `IMChat` (`resendGroupPhoto`, `retryGroupPhotoUploadIfNecessary`,
`sendGroupPhotoUpdate:`), and Messages' `CKChatController` has
`_retryGroupPhotoUploadIfNecessary`, on every release from 14 to 27. A send that finds the
photo in need of a retry resends it, and the resend is written as the group's `3/3` row.
What decides that a retry is needed, and whether there is a minimum interval, is not known.

What follows from it:

- **Messages draws nothing for it.** The transcript on the Mac shows no line, because
  nothing changed.
- **The change detector sees a new row** and announces a `new-message` dated now. A client
  that labels group events by `item_type` and `group_action_type` must give `3/3` a label of
  its own, or none, and must not treat the same GUID arriving again as a new event.
- **Another Mac on the same account may insert it and remove it again.** The row appears with
  a new ROWID and is later deleted, leaving a gap in the ROWIDs and nothing in
  `deleted_messages`. A watcher that reads it in between announces a row that is gone by the
  next read.

### Telling a resend from a change: the photo has its own GUID

The message GUID is not enough. A resend usually reuses the row's GUID, but two `3/3` rows
with different GUIDs can carry the same photo. **The photo's identity is the attachment GUID
on the row**, and the chat records the same value: `chat.properties` is a binary plist whose
`groupPhotoGuid` names the current photo's attachment. Every `3/3` row's attachment GUID is
its chat's `groupPhotoGuid`, and so is that of a `3/1` change that carried the photo.

- **A resend carries the photo the chat already names.** Same attachment GUID, same bytes.
- **A real change carries a new one**, and `groupPhotoGuid` moves to it.
- **A client compares against the photo it last showed, not against the chat.** Every chat
  object it fetches already reports the new `groupPhotoGuid`, often in the same sync or the
  same event as the row, so comparing the row with the chat it arrived with tells it nothing.
  It has to remember the last photo it accounted for, and update that only when it keeps a
  photo row.

Where a client finds it: every chat object except the push and webhook payloads carries
`properties`, the decoded plist, and `groupPhotoGuid` is in it for a group with a photo. A
`3/3` row's own `attachments` may be empty in a live event, because the row can be announced
before its attachment is linked. A push payload has neither, so a client that needs the photo
then reads `GET /chat/:guid`. The attachment GUID can also change form after the send:
Messages renames an attachment from a UUID to `at_<n>_<message guid>`, and a value compared
across that rename does not match. That costs a duplicate line, never a hidden change.

---

## Text formatting: five attributes on the attributed body

Since macOS 15 / iOS 18 a styled run is an attribute on the message's attributed text, and
nothing else: no balloon, no payload, no flag on the row. Read from real rows written by
Messages:

| Attribute | Value |
|---|---|
| `__kIMTextBoldAttributeName` | `1` |
| `__kIMTextItalicAttributeName` | `1` |
| `__kIMTextUnderlineAttributeName` | `1` |
| `__kIMTextStrikethroughAttributeName` | `1` |
| `__kIMTextEffectAttributeName` | an `IMTextEffectType`: ripple 4 (`bounce`), big 5, bloom 6, nod 8 (`shakeVertical`), shake 9 (`shakeHorizontal`), jitter 10, small 11, explode 12; scaleRipple 1, stretch 2, squish 3 and somersault 7 exist and are not on the menu |

**The menu's labels are not Apple's names, so the number for an effect is what Messages
stores when that effect is chosen from its own Format menu, never a name lookup.**
`IMTextEffectTypeFromName` on the framework's `IMTextEffectName*` constants gives the
type for each internal name, and the internal name that looks like the label can be the
wrong one: the menu's "Ripple" stores 4, which IMSharedUtilities calls `bounce`, and never
1, which it calls `scaleRipple`. Ripple and Nod were each chosen from the Format menu on
macOS 27.0.1 and read back from chat.db; big, small, shake, explode and bloom appear on
inbound rows sent from other devices. Jitter (10) is the one value no stored row has shown
yet, and rests on its internal name matching the label.

Both send paths carry the attributes unchanged: the IMCore initializer takes the
attributed string, and `compositionByAppendingText:` keeps its attributes. Verified by
sending bold, italic+underline, strikethrough and explode on `/message/text`, and
bold+shake on a multipart part, and reading the same runs back from chat.db after delivery.
`TextFormattingAttributes` in `Helper/HelperShared` writes them; `TextStyle`/`TextEffect` in
the contract name them.

**An edit replaces the formatting with the text.** `editMessageItem:` keeps the attributes of
the composition it is given and takes nothing from the message it replaces, so an edit made with
plain text loses the bold that was there. `CKCompositions.editedText` builds the new text with
its formatting and the part tag of the part being edited. Measured 23 December 2026 on macOS
27.0.1: bold, italic+underline, strikethrough and shake on a plain message, and bold on the
text after an attachment, came back from chat.db on the edited part alone, and Messages drew the
styles in the edited bubble. A Send Later edit takes another selector
(`editScheduledMessageItem:`) and keeps the formatting too: measured 24 December 2026 on macOS
27.0.1, the same styles were on the row after Apple delivered the message at its time.

**A multipart text run carries the message-part tag on every character or on none.** Every
attributed body Messages writes tags each character of a text part, spaces included, and
numbers the parts in order across text and attachments (an attachment then text is part 0 then
part 1). A client sends per-word formatting as one part per run (`"Hello"` bold, `" "`,
`"world"` bold), and `TextFormattingAttributes.apply` tags only parts that have formatting, so
`CKCompositions.segments(of:)` hands each joined run to `CKCompositions.tagWholeRun(_:partIndex:)`,
which tags the whole run when any of it is tagged, with the run's position as the index. A run
with no tag anywhere is left for ChatKit to number. Measured 14 November 2026 on macOS 27.0.1
against a real recipient, with bold `BB`, `" "`, bold `test` and a plain tail: before, the two
words carried part 0 and the space and the tail carried nothing; after, with an attachment
first, the whole run carried part 1. In both, the sending Mac's `text` column kept the spaces,
so on 27 the untagged space is not what loses them from `text`. In that message the attachment
character came out with no part tag, where rows whose text went in untagged have ChatKit tag the
attachment too; the message was delivered with its attachment, and whether a tagged run leaves
the attachment untagged without this change is not measured.
