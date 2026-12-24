# The API

`/api/v1` is a contract with shipped clients we do not control. `/api/v2` is ours, mounted for
everyone, with a few groups gated (see "v1 vs v2"). Prose: [`docs/api/README.md`](../api/README.md).
Machine-readable: `docs/api/openapi.json` (**generated; never hand-edit**).

---

## The envelope

Every JSON response, success or failure, has the same outer shape:

```json
{ "status": 200, "message": "Ping received!", "data": { }, "metadata": { } }
```

- `status` mirrors the HTTP status code.
- `message` is **not** uniform. A route that carries its own string declares it on the route
  (`message:` in the route table), and `SuccessMessages` reads them off the table; the rest
  fall through to `"Success"`.
- **The KEYS are frozen; the WORDING is not.** `message`, `error.message` and any other
  human-readable string may be reworded or made more specific to the request. Every key the
  reference sends stays, at the same path and type, and the status and `error.type` never move
  with a rewording. **Content values are not wording**: a GUID, a date, a count, a column's
  value matches what the reference would send, type included. The one exception is the
  contact `id`, a string where the reference sends an integer for a contact created through
  `POST /contact`. See
  [`decisions/compatibility.md#messages-are-ours-to-word`](decisions/compatibility.md#messages-are-ours-to-word).
- **`data` and `metadata` are omitted when absent, never emitted as null.** Null and absent are
  different to a strict parser and clients depend on the distinction.

Failures add an `error` object and keep the outer shape. `error.type` comes from a fixed
vocabulary: `Server Error`, `Database Error`, `iMessage Error`, `Socket Error`,
`Validation Error`, `Authentication Error`, `Gateway Timeout`, and — **on a v2 route that
declares a subscription tier and nowhere else** — `Payment Required`.

### 402 is the one error with a typed `data`, and it is documented per route

A route with a paid `feature` answers **402** without a subscription, and the OpenAPI document
says so on each of them: the operation carries a `402` response, an `x-minimum-tier` extension
naming the tier, and a `SubscriptionRefusal` schema for `error.data`. `SubscriptionSchemaTests`
holds the published enum to the one `LicenseRefusal` can actually produce, and pins that **no
v1 operation documents a 402** — a client that has only ever called the frozen surface must
never be told it can start being refused.

The field that decides what a client SHOWS is `error.data.reason`, and the distinction it
carries is the point of the whole design: `no_license` (never had one) and `license_expired`
(had one, it ended, `subscription_ended_at` says when) are both different from
`validation_unavailable`, which means the license service could not be reached. A client that
collapses the third into the second tells somebody their subscription expired when nothing is
known to be wrong with it. `data` carries no license key, no customer id and no token: whoever
can read a 402 is not necessarily the person who paid.

### On an error, `message` is a SENTENCE and `error.message` is the detail

```json
{
  "status": 404,
  "message": "The requested resource was not found",
  "error": { "type": "Database Error", "message": "Chat does not exist!" }
}
```

Not the other way round: the short `"Not Found"` / `"Bad Request"` / `"Server Error"` is the
reference's DEFAULT for `error.message`, never the `message`. The sentences per status live on the
error types in
`Sources/BBHTTPAPI/HTTPErrors.swift`; the details the reference sends per route are transcribed
in `Sources/BBSerialization/ReferenceMessages.swift`.

Those transcriptions are where a sentence STARTS. What is fixed is which slot carries which
kind of string: a sentence in `message`, the detail in `error.message`. The words in either may
be more specific than the reference's (naming the field, the GUID, the reason) whenever that
helps the person reading them.

Three consequences worth knowing before writing a handler:

- An exception that reaches the renderer **without** being an `HTTPError` gets
  `"An unhandled error has occurred!"`, not `ServerError`'s own sentence. That difference is how
  a client tells "this route decided to fail" from "this server fell over"; see
  `ServerError.unhandled`.
- A required field that is absent answers `"The <field> field is required."`: validatorjs's
  own wording, which is what the reference generates from a `required` rule; see § Request
  validation.
- The Private API gate puts its long sentence in `message` and which half failed in
  `error.message`, and sends **no `data`**.

Two pairings look like bugs and are **not**:

- **A 404 reports `Database Error`, not `Not Found`.**
- **A failed send returns HTTP 500 with the serialized message in `data`.** Clients read that
  payload; it is the most depended-on error response in the API. See below; a send answers
  with the message either way, and the status is decided by the row's `error` column.

### Request validation

`Sources/BBHTTPAPI/RequestValidation.swift` is the engine and `ValidationRules.swift` is the
per-route table, read off each route's declared input (§ Route inputs), run from `HTTPAPIBuilder.dispatch` after the body is collected and before the
handler — the same place the reference's validator middleware sits, so a refusal never reaches
a handler and never touches Messages.

**The rules are a transcription of the reference's validators**, keyed by `HandlerID` so that routes
sharing a controller share their validator exactly as the reference's do. Only the FIRST
failure is reported, in declaration order (fields in the order the reference lists them, then
that field's rules in order), because that is what `getFirstError` does and the sentence a
client is shown depends on it. `ValidationRuleParityTests` diffs the table against
`Tests/CompatibilityTests/Fixtures/node-validation-rules.json`, generated by
`Tools/validation-rules/extract.py`; regenerate it when the Node validators change.

**This layer can only break a client by being too STRICT**, which is the whole of its design
constraint: a rule that is too lax preserves today's behavior, while one that is too strict
turns a working request into a 400. validatorjs is far laxer than it looks, and each of these
is load-bearing rather than a curiosity:

- A non-implicit rule **does not run at all** unless the value would pass `required`, so `""`,
  `"   "`, `null` and an absent key satisfy `string`, `numeric`, `boolean`, `in` and
  `min`/`max` by never reaching them. `{"limit": ""}` is a 200.
- `numeric` is `Number()` coercion, not a type check: `"100"` passes. This is the same property
  `RequestValues`' leniency exists for, and the one a "sensible" reimplementation breaks first.
- `in` passes for any falsy value: `sort: ""` satisfies `in:ASC,DESC`.
- `required` tests `String(val)` with whitespace stripped, so `0` and `false` pass and an empty
  ARRAY fails.
- `min`/`max` measure the NUMBER for a numeric field, the LENGTH for an array and the CHARACTER
  COUNT otherwise — one rule, three meanings, and the message changes with it.

`RequestValidationTests` pins each of those as an ACCEPTED input rather than a refused one, for
the same reason. Behind the gate, `RequestValues` stays as lenient.

One field is knowingly not reproduced. The reference's webhook rules declare
`id: "number"`, which is not a validatorjs rule, and an unregistered rule throws — so the
reference answers **500** for any request that actually sends `id`. Transcribing that would be
transcribing a crash. It is declared in `ValidationRuleParityTests.knowinglyDivergent`, and a
divergence that is not on that list fails the build.

### Route inputs

A route declares what it reads from its request ONCE, as a `RouteInput` on its
`RouteDefinition` (`input:`), in `Sources/BBRouteContract/Inputs/`. Nothing keeps a separate
hand-written table keyed by handler; each of these is read off that declaration:

| Read off the input | By |
|---|---|
| The v1 rule set, fields and rules in the reference's order | `ValidationRules.ruleSet(for:)`, which the validation stage runs |
| The query parameters the document lists | `QueryParameters.byHandler` |
| The JSON request body the document describes, or why there is none | `RequestBodies.byHandler`, `RequestBodies.bodyless` |
| Which names the reference reads that this route must declare | `RequestParameterParityTests` |
| Which documented v2 inputs the handler must read | `V2ParameterParityTests` |

The success `message` is declared on the route too (`message:`), and `SuccessMessages` reads
it off the table.

**One enum per route, one `static let` per field, under its wire name.**

```swift
package enum GenmojiCreateInput {
  package static let description = InputField.string("description")
    .described("What the Genmoji should show, in words, …").required()
  package static let count = InputField.integer("count", .deliverable)
    .described("How many variations to draw, 1 to 4. Default 1. …")

  package static let input = RouteInput(
    Self.self, body: .json("Draws a Genmoji …", example: .obj([…])), [description, count])
}
```

The handler, or the request mapper in BBInterfaces, reads the value THROUGH the field:
`values.require(GenmojiCreateInput.description)`, `request.read(GenmojiLibraryInput.limit)`.
The parity suites find the read by that qualified name (`DeclaredInputReads`), so the Swift
name has to be the wire name and the read has to spell the enum out; a string literal at the
call site is not what they look for. A body is parsed once (`request.values()`) and
read field by field from that; `request.read` is for the query and the path.

**Leniency is chosen per field and named.** `IntegerReading` is the whole of it for integers:
`.parseInt` (the reference's `Number.parseInt`, every listing's paging), `.wholeJSON` (a JSON
whole number; a quoted one is absent), `.deliverable` (refused when it cannot survive the trip
to the helper; `partIndex`), `.positive` (the reference's `numeric|min:1` on a query, both
halves). `BooleanReading` is `.typed` or `.truthy` (`isTruthyBool`; a bare `?flag` is true).

**Order is the contract where the reference validates.** Only the first failure is reported,
so a v1 route's entries are listed in the reference's order and the document lists them in
the same order. A rule on a path that is not one field (`where.*.statement`) is an
`InputDescriptor.rule`, validated and never read or documented on its own. `validates:` names
the part of the request the reference's validator reads; nil means it validates nothing,
which is not the same as an empty rule set. No v2 route has one (`RouteInputTests`).

**A handler keeps its refusal order.** Where a route read one field before another, the reads
stay in that order: the first sentence a client meets is part of what it sees.

**A field a client sends that changes nothing here is declared `inert(_:)`**, with the
reason: validated and documented, and not asked for by the parity suites
(`AttachmentBlurhashInput.quality`, `ChatCreateInput.method`). Only for a field that changes
nothing a client can observe; a field that should change something and does not is a defect.

**There is no hand-written remainder**: every write route declares its input
(`RouteInputCoverageTests`). A file upload is `body: .form(…)`, its file parts declared with
the body and its text parts the route's `.body` fields, so the rules decide which are
required; a file's own bytes is `body: .raw(…)`. `MultipartBodies`, `RawBodies` and
`ValidationRules.table` are views read off the route table.

### v2 response shapes

A v2 route's `data` is a TYPE: a `ResponseShape` (`Sources/BBRouteContract/Responses/`),
declared on the route as `response: .genmojiStatus` (a `ResponseDeclaration`, `.object` or
`.list`); **every v2 route declares one** (`ResponseBodyTests`). The handler answers
`.encoded(shape)`, or `.page(shapes, …)`/`.encodedList(shapes)` for rows. One encoder (`ResponseEncoding`) turns a value into the `JSONValue` the route sends
and the type's `example` into the schema and example the document emits, so a field cannot
be documented and not sent, or sent and not documented, and an optional cannot be documented
as absent while the route sends it as `null`. What stays by hand is a sentence per field
(`fieldDescriptions`), held to the encoded keys at every depth by `ResponseShapeTests`.

The encoding is the v2 convention: `snake_case` keys, a nil optional as `null` (never an
absent key), an integer as a JSON integer; a field `example` sends as `null` is typed from
`otherExamples`. Two departures are declared where they apply: `keyCasing = .asDeclared` for
a shape extending a v1 entity (the v2 contact list keeps `camelCase`), and `@OmittedWhenNil`
for a field a route LEAVES OUT (the chat presentation state, a FaceTime link). `ResponseMap`
is an object whose keys are data (`additionalProperties`); `FreeFormJSON` is somebody else's
document passed through whole (an app balloon's `payload_json`). The interface builds the shape
(`GenmojiInterface.serialize(_:)`), the handler answers `.encoded(shape)`, and a DEBUG build
refuses any other answer (`ResponseDeclarationCheck`), row by row for a `.list`, including the
envelope on a route declared `.bytes` or `.noContent`. A route that degrades declares each
shape it can answer with (`.oneOf`, `sticker.save`, the chat background's info).

No fields of its own is declared too: `.empty`, and `.entity`/`.entityList` for the v1 row
the shared serializer builds, documented with that row's recorded schema. **A declaration
wins over a recording**, which is checked against it instead
([`decisions/api.md`](decisions/api.md#a-v2-routes-declared-shape-is-its-documentation-and-a-recording-is-held-to-it)).
v1 never declares a shape: its payloads stay `JSONValue`, held by the parity harness.

### Text formatting on the sends and the edits

`/message/text` and `/message/multipart` both take `textFormatting`, an array of
`{start, length, styles, effect}`: on the text route over `message`, on the multipart route
inside each part over that part's `text`.
`start` and `length` are UTF-16 code units (what JavaScript and Dart indices are; an emoji is
two). `styles` is any of `bold`, `italic`, `underline`, `strikethrough`; `effect` is one of
`big`, `small`, `shake`, `nod`, `explode`, `ripple`, `bloom`, `jitter`. A range needs at
least one of the two. Private API only, macOS 15 and later; the refusals are the reference's
sentences (`textFormatting[0] range exceeds message length`, and so on).

The shape and the style names are the reference's `textFormatting`, which it validated and never forwarded to its helper; `effect` is this server's addition. On
the read side the attributes come back as they are stored: `__kIMTextBoldAttributeName: 1`,
`__kIMTextEffectAttributeName: 12`, in `attributedBody` runs; the number-to-name table is
`TextEffect` in the contract. Measured 2 September 2026: `docs/agents/imessage.md` § Text
formatting.

`POST /message/:guid/edit` takes the same field over `editedMessage`, and
`PUT /api/v2/message/send-later/:guid` over `message`. On both it is the WHOLE formatting of the
new text: an edit replaces the attributed text, so one without it leaves the message plain,
whatever it was before. The reference's edit has no such field, so it is an addition of ours, and
`ValidationRules` gives it no rule: `TextFormattingBody` and the send's own gate
(`MessageSender.checkFormatting`) refuse what cannot be applied. On the Send Later route it is
refused without `message`, which is the text it styles.

### Sticker tapbacks: `tapback: true` on `/api/v2/message/sticker`

The sticker route's normal mode places a sticker on the bubble
(`associatedMessageType` `"sticker"`, IMCore type 1000) wherever the placement fields say.
`tapback: true` sends the same image as a sticker TAPBACK instead (type `"2007"`): Messages
snaps it to the tapback position and it replaces this account's previous one rather than
stacking, so the placement fields are ignored. `remove: true` alongside it takes one back
(3007). Everything else about the request is unchanged.

Either mode takes an optional `tempGuid`, claimed and echoed as on the attachment route:
refused while a send under it is in flight, returned on the reply, and carried by the matched
`new-message`. `react` takes none; the sticker route does because it uploads a file, which
makes it the send a client is likeliest to time out on and repeat.

### Emoji reactions on `/message/react`

`reaction: "emoji"` or `"-emoji"` plus an `emoji` field (`"🔥"`). Additive on the existing
route rather than a new one: a reaction is a reaction, the client already has this call, and
the reference validator's `in:` list is the only thing that changes, gaining `emoji`. IMCore
types 2006 / 3006.
**macOS 15 and later only**: below it the route answers 400 with "Emoji reactions are only
supported on macOS Sequoia (15) and newer", before the helper is asked.

On the read side the row's type is still the reference's numeric string (`"2006"`); v1 is
frozen; and the emoji itself is `associatedMessageEmoji`, a field of ours declared in
`acceptedDifferences`, present only on rows that have one. Sending a second reaction to the
same message replaces the first, and removing one deletes its row, which is Messages'
own behavior.

### Send Later: `POST /api/v2/message/send-later`

Full reference, including the client notes: [`docs/SEND_LATER.md`](../SEND_LATER.md).

Apple's own scheduling, not this server's. `/message/schedule` (v1) is a SERVER timer: it holds
the message and sends it when this Mac is awake and the server is running. Send Later hands the
message to iMessage already scheduled, and it goes out whether or not this Mac is on.

`POST` takes `/message/text`'s body plus `scheduledFor`, epoch MILLISECONDS in the future, and
answers with the message row like every other send. `PUT …/:guid` changes the text, the time or
both; `POST …/:guid/send-now` releases one, after which it is an ordinary message; `GET` lists
what is pending, soonest first, read from `chat.db` with no helper; `DELETE …/:guid` cancels
one by DELETING its row, which clients are told as an `updated-message` with `dateDeleted`. Each
change is answered from `chat.db` once Apple's servers have accepted it, and a refusal is a 400
with a `data.reason`. Private
API only, macOS 15 and newer, except the listing.

Two things a client must know when it reads a scheduled row back:

- `dateCreated` is the DELIVERY time, not the time it was composed: `date` holds the scheduled
  instant. Sorting a transcript by it puts the message in the future, which is where Messages
  itself shows it.
- `scheduleType` and `scheduleState` are ours, present only on scheduled rows (`acceptedDifferences`).
  Type 2 is Send Later; state 1 is "accepted" and 2 is "scheduled and waiting". A row with
  neither key is an ordinary message. Without them a pending message looks identical to a sent
  one: `isSent` is 1 the moment Messages accepts it.

### The sticker library: `/api/v2/sticker`

`docs/STICKER_LIBRARY.md` is the reference. The routes read `stickers.stickerdb`, the Core Data
store under `~/Library/Group Containers/com.apple.stickersd.group/`, whose rows hold the image
bytes INLINE, through a read-only SQLite handle: the reads need Full Disk Access and no helper.
`ZTYPE` is the shelf (0 `recent`, 1 `saved`) and `ZEXTERNALURI` the origin, reported parsed as
`kind`.

`GET sticker/:id/image` converts by default, decided from the bytes: a HEIC with transparency
becomes PNG and an animated HEICS a GIF, because Android's platform HEIF decoder corrupts memory
on some devices with exactly these images; `?format=original` serves the stored bytes. `?size=`
rather than a role is the documented way to ask for a thumbnail, because which renditions a
sticker has is Apple's to change. `StickerInterface+Images.swift` holds the selection and the
conversion.

The writes go through the helper, because the store's container is entitled to the app group
and the server is not. `POST sticker` donates to RECENTS, the one write
`_STKMessagesObjCStoreFacade` exposes, and says `"shelf": "recent"` rather than implying
otherwise. `DELETE sticker/:id` takes a saved sticker's recent copies with it and answers once
the store stops listing them, or 400 `not_removed` (`StickerInterface.delete(identifier:)`). The
two traps the store sets for a writer are in the reference.

### Genmoji: `/api/v2/genmoji`

Two routes, no helper. `GET genmoji/status` says whether `POST genmoji` would work on this Mac
and how: `available`, a stable `reason` (`available`, `release_too_old`, `needs_app`,
`withdrawn`, `apple_intelligence_unavailable`, `device_not_eligible`, `unsupported_language`,
`undetermined`), `detail` (the sentence for the person), `method` (`image_creator` or
`playground_sheet`) and `maximum_description_length`. It is never refused: it is the call a
client makes before offering the feature.

`POST genmoji` takes `description` (required, at most 500 characters after trimming) and
`count` (1 to 4, default 1), and answers with each image twice: `data` is the PNG inline,
base64, because the client's next step is to show it; `file_path` is the same bytes in the
upload store, in the `<uuid>/<file>` form `POST message/sticker` and `POST message/attachment`
take as `filePath`. It is generated in THIS process: Apple's headless creator on macOS 15.4
through 26, and on 27, where the creator is withdrawn, the Image Playground sheet in a window
nobody sees, which needs the server to be hosted by the BlueBubbles app (its `--headless`
launch included) rather than the CLI. About ten seconds an image; the route allows five
minutes. A revision is a new request with the amended description.

Every refusal reaches the client as a **400** in the standard envelope, saying why twice:
the sentence for the person in `error.message`, and a stable word for the client in
`data.reason`, which is the status route's `reason` vocabulary plus `creation_failed` (Image
Playground's own refusal, or a cancel), `no_answer` (the sheet never answered within 45
seconds, which is how a declined description shows itself: reword it) and `no_image`. The input
checks, an empty or over-long `description` or a `count` outside 1 to 4, are plain 400s with no
`reason`. Nothing here answers 503, on purpose: a tunnel or proxy in front of the server answers
5xx when the server itself is unreachable, and retry policies retry a 503 by default, which
would run a model again unasked. The one 5xx is this server's own fault, an image it could not
encode, as the generic 500. `InterfaceError.declined` is the case; the client has no 503
handling, only a single retry of a 502 on a Cloudflare quick tunnel.

A sheet that is structurally broken on a future release (no connection, or the confirmation
gone) is remembered for the life of the process, so `GET status` turns to `withdrawn` instead
of offering what the create route cannot do. What comes back is a sticker-shaped PNG, not the
adaptive image glyph Messages sends inline; sending one inline is not built. The measurements
are `docs/MACOS_COMPATIBILITY.md` §3d.

**The library: `GET genmoji/library`, `GET genmoji/library/:id/image`, `POST
genmoji/library/images`.** The Genmoji the person already has, read from the sticker store
(`GenmojiLibraryInterface`), so Full Disk Access and no helper, and the same tier as the rest of
the group, image routes included. The listing is metadata only, newest first, paged with
`limit`/`offset`; each entry's `identifier` is the content identifier a sent Genmoji carries in
chat.db, and `sizes` are the stored sizes. It is empty with `metadata.reason` when the store
cannot be read or the release keeps no Genmoji (Sonoma). The single-image route serves
`?size=` (1 to 1024, default 320) as PNG, or `?format=heic` for the stored bytes. The batch
route takes up to 50 `identifiers` at a `size` up to 320 and answers them inline, with the ones
that name nothing in `missing` rather than as a 400. `DELETE genmoji/library/:id` removes a
Genmoji, every store row behind it, from this Mac and through iCloud from every device on the
account. It is the one library route that needs the helper (`requires: .privateAPI`), because
`stickersd` removes rows only for Messages, and it answers once the store stops listing the
Genmoji, or 400 `not_removed` if it never does.

These, `GET sticker/:id/image` and the v2 contact reads
([`docs/CONTACTS_API.md`](../CONTACTS_API.md)) are the only routes that answer
`If-None-Match`: every response carries a weak `ETag`, a
`private` `Cache-Control` and `nosniff` (`CacheValidation`), so a repeat with the tag is a 304
with no body. The listing's tag is a revision of its rows and says `no-cache`; an image's names
the stored rendition, size and format and is `immutable`, and a current one is answered before
any image bytes are read. A client syncs by listing when the menu opens, fetching only the
identifiers it does not hold through the batch route, and caching each image by identifier.

### iMessage app balloons: `/api/v2/message/app`, and Game Pigeon

`docs/GAME_PIGEON.md` is the reference. `GET app/:guid` decodes any iMessage APP balloon (bundle
id, app name, session, caption, payload) and adds a `game_pigeon` block when the message is
one; Apple's built-in balloon providers (rich links, handwriting, Digital Touch) are not apps
and are refused with a sentence naming the alternative route. `POST app` sends any app's
balloon from `json`, `fields` or a raw `url`, so a client never base64s or percent-encodes by
hand, and `POST game-pigeon` adds Game Pigeon's own scramble.

**`POST app` refuses the Polls bundle id**, even for a well-formed poll, with a 400 naming
`POST /api/v2/message/poll`: the generic encoder writes `MSMessageTemplateLayout`, and a poll
sent that way arrives as "Sent a poll" with no options.

**A Game Pigeon invite needs a COMPLETE field set.** A short one is delivered, renders, and then
tells the recipient to update GamePigeon (measured: a full Cup Pong invite played, a minimal
8 Ball invite produced the update message). `POST game-pigeon` FORCES `sender` and
`player<N>`, which have one correct value the client cannot know, and FILLS `version`, `tver`
and `ios` when absent, keeping a caller's own. The sender is DERIVED from the Mac's
`IOPlatformUUID`: stable per machine, distinct between machines, nothing stored.
`sendAppMessage` attaches the balloon artwork (`ai`) from the most recent message that app sent
this Mac, best effort, because a Mac has no iOS-only extension to ask.

**A move cannot be composed server-side.** A move's `replay` carries `balls:`, the
AUTHORITATIVE post-shot state computed by the sender; the shot parameters only drive the
animation, and a move sent with another table's state showed a wrong table. Composing a move
means simulating the game, so a client that wants to play models it; the server carries the
payload as an ordered name/value list, threads the session and fills in identity. The envelope
is built server-side, because ChatKit refuses to compose for an extension the Mac does not have
installed.

### Polls: `/api/v2/message/poll`

`docs/POLLS.md` is the reference. Three routes, macOS 26 only: `GET poll/:guid` assembles a
poll from its message thread (options from the latest state, one newest vote per participant),
`POST poll` creates one (`chatGuid`, `options`, and a `title` that Messages 26 neither shows
nor keeps (write-only until a later release uses it), `POST poll/:guid/vote` casts the
voter's complete selection (`chatGuid`, `optionIds`), `POST poll/:guid/option` adds a choice
(`chatGuid`, `text`). The server keeps no poll state; each route reads the thread from
chat.db when called. A poll or vote row is recognized by its
`balloonBundleId`; the read side needed no new fields.

### Messages in iCloud: `/api/v2/icloud/sync`

`GET sync` reads whether Messages in iCloud is on, whether a sync is running and when the last
one finished; `POST sync` asks for one now, which is the Sync Now button in Messages' iMessage
settings, and answers the same object. Both need the Private API: the request is
`-[IMCloudKitHooks startUserInitiatedSync]`, never AppleScript against the settings window,
which needs a logged-in screen and cannot say whether anything happened
(`docs/PRIVATE_API_SURFACE.md` §3c). The POST usually answers `syncing: false`, because the
daemon starts the sync a moment later; a client polls `GET sync` to watch it run. With Messages
in iCloud off, the POST is a 500 `iMessage Error` naming the switch to turn on. Free at every
tier: it is how a Mac whose `chat.db` stopped catching up is brought back.

### `where` on `POST /message/query`: a typed allowlist, not SQL

The reference splices the client's own `statement` into its WHERE with bound arguments, so a
`where` clause is arbitrary SQL from an authenticated client. We accept the same requests and
run none of that SQL: `MessageFilter` (`Sources/BBIMessageModel/`) parses each `{statement, args}`
pair into one of eight typed cases and `MessageQueryPlan.predicate(for:)` renders it.

The eight are every statement the BlueBubbles client sends, transcribed from it: row-id `>`
and `<=` (incremental sync), `text LIKE … COLLATE NOCASE`, `associated_message_guid IS NULL`,
`chat.guid =`, `is_from_me =`, `handle.id =` (search) and `guid IN (:...guids)` (notification
hydration). Matching is on SHAPE — placeholders normalize to `?` — so a client naming its
bound value differently still works.

**All eight are in the OpenAPI document, one named sample per job**, because `where` is the
one field on this route a client author cannot discover by trying, and an inferred body
describes only what one recording sent. `RequestBodies.byHandler[.messageQuery]` declares the
whole body with its named samples, and `QueryExampleTests` runs each one through
`MessageReader.Query.parse` so a statement that would be refused cannot reach the document.

**A statement outside the set is a 400 naming it, never a silent pass.** A `where` accepted,
parsed by nobody and applied to neither the rows nor `metadata.total` answers "messages after
ROWID n" with the newest `limit` messages and a total counting the whole database. The app's
incremental sync then turns a five-message delta into a read of every message there is and times
out, and search breaks the same way.

**`total` is counted under the same predicate as the page.** `MessageQueryPlan` is shared by
the listing and the count precisely so they cannot drift; a filtered page beside an
unfiltered total is a pagination bug that reads as a hang.

**Only `/message/query` takes filters, and `/chat/query` deliberately does not.** The reference's
`getChats` **does** take a `where`, but only its internal `ChatChangePoller` passes one (on
`chat.last_read_message_timestamp`); nothing client-facing does.

The route reads `guid`, `sort`, `with`, `offset` and `limit` and nothing else, and its
validator declares no `where` rule; the socket's two `where` handlers are both MESSAGE queries.
So a chat filter would be a v1 parameter the reference never had, which belongs under
`/api/v2` if anywhere. A `where` sent to `/chat/query` is dropped by BOTH servers, so there is
no divergence to close.

### The LAN is not trusted by default, and the switch is about LOCKOUT, not authentication

`trust_local_network` defaults OFF (`ForwardedChurnTests` asserts it). It never bypasses the
password: `AuthenticationStage` runs `admit` (blocklist and rate limiter) then
`verifyCredential`, and the allowlist is read only by `AccessControl.evaluate` and
`recordFailure` — nothing in the credential chain consults the client address. All it removes,
when on, is the automatic lockout for RFC1918 peers.

Off, because an allowlisted address is never counted and never blocked: on by default, the
failure budget of anything that has merely joined the Wi-Fi was unlimited. What turning it on
buys is invisible. Loopback can never be blocked (`ProxyTrustPolicy.permanentAllowlist`), so a
phone on the same desk locks itself out after ten bad passwords while `curl` on the Mac keeps
working, and a blocked caller gets a **401 deliberately identical to a wrong password**:
reproduced, ten wrong passwords from the LAN address, then the CORRECT password answered 401
from the LAN and 200 from loopback. The reference has no rate limiter and no blocklist, so an
install with the switch on is still more hardened than any v1 server, which is why it is a
plain toggle on the Security page.

### Every v1 parameter is applied or refused, and `RequestParameterParityTests` checks it

**A v1 parameter the reference reads is applied here or refused, never accepted and
ignored.** An ignored one answers 200 with the wrong rows, and the client cannot tell: the
app's full sync once imported no edits because three `with` values on `GET /chat/:guid/message`
were parsed by nobody. `RequestParameterParityTests` fails the build on a v1 parameter this
server names nowhere. The audit that found the set is
[what the parameter audit found](decisions/audit-passes.md#the-parameter-audit-every-v1-parameter-the-reference-reads).

Two things the audit also settled, both in the reference's favor:

- **`after`/`before` are INCLUSIVE.** The reference compares `>=` and `<=`; this compared `>`
  and `<`, so a message whose timestamp is exactly the boundary was dropped — and the
  incremental sync passes its last sync time as `after`, which makes that the message never
  sent and never asked for again.
- **`/message/count/updated` really does require `after`.** The reference's message validator
  declares `after: "required|numeric|min:0"`, and the recorded fixture
  `get_api_v1_message_count_updated-5baa61-400.json` holds the 400. **Read the validators as
  well as the routers**: a router that destructures a parameter without checking it may still
  have a validator that requires it.

**One parameter is knowingly inert, and says so where it lands.** `quality` on the blurhash
route selects Electron's resize filter, which has no Core Graphics counterpart. It is listed in
`RequestParameterParityTests.knowinglyInert` with the reason, and the test still requires the
name to appear in the sources so a reader finds the explanation rather than an absence.

**`convertAttachments` decides what an attachment's `mimeType` and `transferName` describe.**
Under the default `true` they describe the file the download serves: a HEIC on disk is
`image/jpeg` named `X.heic.jpeg`, a HEIC with transparency `image/png`, an animated HEICS
`image/gif`, a CAF `audio/x-m4a`. Under `false` they are the row as stored. `AttachmentDelivery`
is the one decision the serializer and the download both ask, so a client is handed what it was
told; `uti` is never rewritten. The reasoning and the measurements are in
[`decisions/media.md`](decisions/media.md#an-attachments-metadata-describes-the-bytes-the-download-serves).

**A literal in a serializer is invisible to the parity diff**, which compares keys and types:
`metadata` as a literal `{}` and `height: 0` passed every check. A constant in a response either
IS the contract (and says so, with a citation) or is a stub with a test asserting the real
value. A parameter no call site passes, as `AttachmentSerializer`'s `dimensions` was, is the
same bug.

### `messageSummaryInfo` and `payloadData` are TRANSFORMED, not passed through

Both columns are binary plists, with one exception: Digital Touch and Handwriting balloons store a
protobuf in `payload_data`, which the reference refuses and answers `null` for, and so does
`PropertyListWire`. The reference runs the plists through `node-typedstream`'s `BPlistReader`,
which does four things `PropertyListSerialization` does not:

1. renames the short Apple keys — `ec`→`editedContent`, `ep`→`editedParts`, `otr`→
   `originalTextRange`, `t`→`text`, `d`→`date`, `euh`→`editingUserHandle`, `amc`/`ams`/`bcg`;
2. typedstream-DECODES every nested blob, so an edit's history is `{encodings, values}` with
   real attributed strings rather than base64;
3. collapses a dictionary whose only key is `"0"` to its value, so a single-part message's
   `editedContent` is a bare array;
4. collapses `{lo, le}` to `[location, length]`.

`rp` is deliberately NOT renamed, and the client reads `json["retractedParts"] ?? json["rp"]`
because of it. That asymmetry is diagnostic: without the transformation unsends work and edits
do not, because the client's `editedParts` parses as `[]` and an edited message renders as if
it had never been edited.

The expectations in `MessageSummaryInfoWireTests` were produced by running
`node-typedstream@1.4.0` over a real row and transcribing its output, not derived from our
code. The parity corpus cannot catch this: its eight non-null `messageSummaryInfo` values
contain no edited message, because the recorded `message/:id/edit` response is `[{"ust":
true}]` — captured before Messages had written the history.

**Plist UIDs are `{"UID": n}`.** A keyed-archiver UID has no Swift or Objective-C surface —
it answers no selector, bridges to no `NSNumber`, and `CFKeyedArchiverUIDGetValue` is
CoreFoundation SPI. `PropertyListWire.uidValue` reads it by re-encoding the lone object as a
one-object binary plist and taking the value out of the bytes, which is public API over a
documented format and handles the two-byte UIDs past 255 that a naive reader truncates.
Serializing them as `null`, as this did, does not lose a value: in an `NSKeyedArchiver`
archive every reference between objects is a UID, so it loses the whole object graph, and a
rich-link `payloadData` arrives as a flat pile of strings.

**One known divergence, deliberate.** The reference decodes a NESTED attributed string with
`BinaryDecoding.all`, so an attribute whose value is undecodable `NSData` survives as a bare
array of octets; the top-level `attributedBody` uses `.decodable` and drops it, which is what
`AttributedBodyWireFormat.legacy` reproduces. We apply the caller's format in both places, so
such an attribute inside an edit is dropped too. Measured over sixty live rows carrying one
blob or the other: that accounts for the only difference in the set, on one message, in
`__kIMCalendarEventAttributeName` — a data-detector attribute the client never reads
(`Attributes.fromMap` names four keys and this is not one). Matching would mean emitting a
byte array, a shape this server produces nowhere else. Pinned by
`MessageSummaryInfoWireTests`.

### `server_version` is a FEATURE LEVEL, not this build's version

Clients fold it into `major * 100 + minor * 21 + patch` and gate features on thresholds of
that integer. This server's own version scores below every one of them, so reporting it would
tell a client it can use none of what this server implements: no edit or unsend, no scheduled
messages, no handle sync, no group management, and the oldest incremental-sync algorithm.

So `GET /server/info` reports `ServerVersion.advertised`: the version of the Electron server
whose behavior this one implements (`1.9.9`, scoring 298). `ServerVersion.current` stays the
real bundle version and is what `UpdateChecker` compares against the appcast — conflating the
two would break updates in both directions. `ServerVersionAdvertisementTests` holds the
advertised value against the client's gate table, so a new gate above 298 fails the build
rather than shipping dark.

`2.0.0` does not change that: it scores **200**, because a minor weighs 21, and still loses
every gate from scheduled messages (205) up. The release number goes out as
`server_build_version`; `server_version` stays the feature level.

What identifies this server is two other keys on the same response, `api_versions` and
`server_build_version` (`ServerVersion.identification`), merged in by the handler and declared
in `acceptedDifferences`. `ServerInfoResponse` itself stays Node's field set exactly, so
`ServerInfoParityTests` keeps meaning what it says.

### Eight routes answer with the MESSAGE, not with an identifier

`POST /message/text`, `/attachment`, `/attachment/chunk`, `/multipart`, `/react`,
`/:guid/edit`, `/:guid/unsend` and `/:guid/notify` all return the serialized row, under `.full`
(blob columns parsed, participants not loaded), plus `tempGuid` on the two routes that echo it.
Not `{guid, chatGuid}` and not `data: null`: a client reads back the text, date, handle and
chats of what it just did. `SendShapeTests` diffs all eight against their recorded fixtures.

Messages writes asynchronously, so `SentMessages` waits, and **what it waits for differs by
kind**:

| | Waits for | Ceiling |
|---|---|---|
| text / attachment / multipart / chunk / react | the row to APPEAR, by GUID | 60 s |
| edit / unsend | `dateEdited` to move past what it was | 30 s |
| notify | `didNotifyRecipient` to become true | 30 s |

An AppleScript send has no GUID, so it matches on chat plus text inside a ten-second window:
comparing `universalText()`, **not** the `text` column, which Messages leaves NULL on a send and
never fills in. Backoff throughout is the reference's: 250 ms × 1.5.

The wait is for the row **and its `chat_message_join`**. Messages writes the row first and joins
it to the chat a moment later, so stopping at "the row exists" answers `chats: []`, which is
where a client places the message it just sent. Both of these were found by sending real
messages; neither is reproducible against a fixture database, where `text` is populated and the
joins are already written.

A mutation waits for the column to CHANGE rather than for the row to exist, and that distinction
is load-bearing: the row is already there, so a wait for existence returns instantly with the
pre-edit text, which a client then displays as the result. An unsend watches `dateEdited`, not
`dateRetracted`, because Messages records an unsend as an edit that empties the part.

**A timeout answers 200 with the identifiers rather than failing**: the operation already
happened, and a 500 would invite the client to repeat it.

Only `text` and `multipart` turn a non-zero `error` on the row into a 500 carrying that message.
`attachment`, `chunk`, `react` and the rest answer 200 and let the client read `error` itself.
It reads like something that should be uniform; it is transcribed, not tidied.

`react` answers with the tapback's OWN message. A tapback is an ordinary message carrying an
association, so Messages assigns it a GUID, which is why `PrivateAPI.react` returns a
`SentMessage` rather than nothing.

The four message-action routes refuse an unknown GUID with **400 "Selected message does not
exist!"**, and a message in no chat with 400 "Associated chat not found!". Both are 400s in the
reference, not 404s.

There is no `backend` key: no client reads which send path ran, and a request for a subject,
effect or reply that only one path can serve is refused rather than quietly downgraded.
`SendOutcome.backend` records it for the log.

### Anything Messages refuses is an `iMessage Error`

Not just sends. Every interface operation carried out by Messages rather than by this server
(sending, chat administration, availability lookups, an iCloud attachment download) reports a
backend failure as `InterfaceError.messagesFailed`, which projects to a 500 `iMessage Error`.
Untranslated, AppleScript's `MessageSendError` and the helper's `PrivateAPIError` would be a
generic 500 `Server Error`, and a client could not tell "Messages refused this" from "the
server is broken".

The translation lives on `MessagesBackedInterface` (`Sources/BBInterfaces/`), which every
interface that reaches Messages conforms to. **Every call that reaches Messages is made inside
`withMessages(for:) { api in … }`**, the only way to the helper, whose stored reference is
`private` to `MessagesDoor`; AppleScript goes through `throughMessages { … }`. See
[the module guide](../../Sources/BBInterfaces/AGENTS.md).

Two things pass through it untranslated, and both matter:

- **An error already in the domain vocabulary.** An `.invalidRequest` for a malformed request
  stays a 400; wrapping it would blame the server for the caller's mistake and invite a client
  to retry something that can never succeed.
- **The door's refusal** (`.helperUnavailable`), whose projection carries the fixed
  helper-unavailable sentence in the envelope's `message` and no `data` at all: a
  `data.feature` there would be an added key, so the feature name goes in the log instead.
  `.capabilityUnavailable` still carries `data.feature`, because the reference has no Shortcut
  path and so never produces that response.

`AttachmentInterface` is the one deliberate exception to the second point: with no helper it
answers a purged attachment with a **404 explaining it was offloaded to iCloud**, because the
caller's problem is a missing file rather than a missing feature. Do not collapse that into the
shared helper for consistency.

### What happens to an error that is not an `HTTPError`

`ErrorRenderer` matches `HTTPError` first, and anything else becomes a 500 `Server Error`. What
it takes from a `BBError` on the way is the **message**: `body` is used verbatim, because the
protocol already requires it to be a sentence a person can act on, and `String(describing:)` on
an enum renders the case name (`scriptFailed(number: -1728, …)`) straight to the client.

**The status is deliberately not derived from `severity`.** Severity says how bad something is,
not whose fault it is, and guessing would silently move responses clients read as 500s. An
error that needs a different status conforms to `HTTPError` too.

`code`, `domain`, `severity` and the redaction-aware `context` go to the **log**, not the wire:
the `error` object is `{type, message}`. An added key there is not a break, but the parity diff
reports it, and it would need a declaration and a consumer to stay.

---

## The route table

`Sources/BBHTTPAPI/RouteTable.swift` declares v1, and `AdditiveRoutes+<Family>.swift` the
rest, in the types `RouteModel.swift` defines. What a route's group adds to it (requirements,
gates, tier floor, timeouts) is merged once, by `ResolvedRoute`, for router and document alike. The parity harness diffs it
against the reference route table **in both directions**: an added route fails exactly like a
missing one.

```swift
.init(.get, "info", "server.info")
.init(.post, "update/install", "server.installUpdate",
      scope: .serverAdmin, responseTimeout: .seconds(1800))
.init(.get, "account", "icloud.accountInfo", requires: .privateAPI)
```

Three properties are load-bearing and look like mistakes:

1. **Order matters.** Routes register in declaration order and first match wins, so a `:guid`
   catch-all placed before a literal sibling swallows it. `PUT /contact/:id` must precede
   `GET /contact/external/:externalId`, and every group's `:guid` routes come last.
   **Reordering this file for tidiness breaks routing.**
2. **Duplicate handlers are intentional.** `POST :guid/participant` and
   `POST :guid/participant/add` both add a participant; `PUT /contact` and `PUT /contact/:id`
   are both update. Different client versions call different ones.
3. **Per-route timeouts differ by orders of magnitude.** Attachment download 30 min,
   force-download 60 min, update install 30 min, the `mac` group 30 s. One default breaks large
   transfers on slow tunnels.

### `groups` vs `alwaysMounted` vs `AdditiveRoutes`

- `RouteTable.groups`: the versioned API surface. **This is what the parity test diffs.**
- `RouteTable.alwaysMounted`: `groups` plus the landing page.
- `AdditiveRoutes` (a file per family): routes that are not in the reference table.
  `AdditiveRoutes.all` (`RouteMounting.swift`) lists every one with its `MountCondition`, in
  mount order; `ServerComposition.routeGroups` mounts from it and `RouteCatalog` documents
  from it, so there is no second list.

**Mounting is for what only a restart changes; a live switch is a `RouteGate`.** A mount
condition is read once, at assembly, and may read only settings declared
`application: .composition` (`MountDecisionTests` flips every other one and fails if the
mounted groups move). The FaceTime groups are therefore mounted on every server and closed
per request by `requiring: [.faceTime]`: the switch injects the helper the moment it is
turned on, and a group mounted on it would 404 until a restart.

**A route absent from the reference table fails the parity test if you put it in `groups`. The fix
is to move it to `AdditiveRoutes`, never to edit the fixture.** Regenerate the fixture only when
the reference table itself changes:

```bash
python3 Tools/route-table/extract.py
```

### `RouteRequirements`

| Flag | Meaning |
|---|---|
| `.privateAPI` | Needs the helper connected. Fails **500 with the helper-unavailable message**: not 503, which would be more correct but is not what clients see |
| `.unauthenticated` | Only the UI index route |
| `.optionalAuthentication` | Authenticates *if* a credential is offered and proceeds either way |

`.optionalAuthentication` exists for enrollment, which an unenrolled caller must be able to
reach and which accepts either the server password or a one-time code. Marking it
`.unauthenticated` made the password half unreachable: the router only populates `principal`
when it authenticates, so `auth.register` saw `nil` every time and demanded a code that nothing
issues, which made the entire token-auth surface unreachable. **A failed credential is not an
error on this path.**

---

## Middleware order

`HTTPAPIBuilder.dispatch` runs every request through the stages in `Stages.swift`:

```
admit -> authenticate -> authorize (scope) -> license -> [Private API] -> route gates
      -> read body -> validate -> chat database -> handler
```

**Every refusal is rendered by `ErrorRenderer`, around all of it, on purpose:** an auth
rejection has to come back as the JSON envelope, not as a framework-generated 401 body,
because clients parse the envelope. The request's trace (metrics, the access line) is
finished on every way out.

Access control **wraps** auth rather than replacing it: a blocked client is rejected before the
password comparison runs, so a brute-force attempt costs nothing after the block lands.

`APIRequestContext` (`Sources/BBHTTPAPI/APIRequestContext.swift`) is transport-agnostic so the socket
handshake can reuse these stages without pulling in Hummingbird types.

**Both transports run one sequence, `AuthenticationGate` (`Sources/BBAuth`)**: identify →
admit → verify → settle, against the same `AccessControlService` instance. `AuthenticationStage`
is its HTTP caller; `EngineIOServer` calls it at both of its authentication points, the query
handshake and the deferred socket.io v4 CONNECT. One controller across both transports is the
property that matters, because two would mean two counters and twice the guesses. What the
transports count and record DIFFERENTLY (a missing credential is a probe on HTTP and a counted
refusal on the socket) is `AttemptRules`, pinned by `AttemptRulesTests`; how each refuses (a
401 envelope, a silent close) stays with the transport.

The gap this closes is invisible: a socket whose wrong password writes a log line and nothing
else counts no failure, computes no block and raises no alert naming the address, so a client
blocked on HTTP can keep guessing on the socket indefinitely. `SocketAccessControlTests` covers both paths, including that a refusal
for being blocked is indistinguishable from a wrong password, and that a shared tunnel cannot
be locked out by one bad client behind it; `SocketAccessControlWiringTests` asserts the
composition root still passes the controller, because its absence fails no other test.

**An unauthenticated session is cheap and short-lived.** The deferred path has to create a
session before any credential is seen, so two limits bound what that is worth to an attacker:
`maximumAwaitingAuth` (32) caps how many may exist at once, and `authGraceTimeout` (10s) is how
long one may sit before its CONNECT. Both are on `EngineIOServer.Configuration`. The grace is
deliberately unrelated to the ping window, `pingInterval + pingTimeout` (25 s + 20 s), which
governs an ESTABLISHED session that may legitimately go quiet; an unauthenticated one has no
such claim. Expired waiters are swept on
the way IN as well as on the maintenance tick, which is what keeps the cap from refusing a real
client on an attacker's behalf, and a refusal at the cap is byte-identical to a wrong password.
`UnauthenticatedSessionTests` covers both properties.

A body is **collected into memory**, under `maximumBodySize` (100 MB), on every route but the
six that take a file. Those are declared `body: .file` in the route table, and a
`multipart/form-data` body on one is read as it arrives: `UploadReceiver` writes each file part
to a file in the uploads directory and keeps the text fields in memory, so the handler is given
a path and a large upload costs one network buffer of memory. The files of one request may
total `maximumUploadSize` (1 GiB), which is what the reference accepts for an uploaded file;
its 100 MB limit is on JSON and text bodies. Past either ceiling the answer is a 413, and for
an upload it comes as the bytes arrive, with nothing kept.

Handlers read a form through `APIRequestContext.multipartForm()`, which answers for a
collected body too. A file part is on disk as `.file`, and belongs to the request: whatever
the handler does not move into the upload store is deleted when the response is sent, a
refusal and a timeout included. A JSON body on one of the six routes (the `filePath` shape) is
collected as on any other. See
[Uploads are written to disk as they arrive](decisions/media.md#uploads-are-written-to-disk-as-they-arrive).

The body ceiling bounds ONE request, which is not the same as bounding an upload. The chunked
route (`POST /message/attachment/chunk`) stores request after request as one transfer, so it
carries its own ceiling: `UploadStore.defaultMaximumTransferBytes`, 1 GB across every chunk
held, past which the transfer is refused with a 413 and its chunks deleted. It is the same size
one whole-file upload may be, and no shipped client can reach it.

---

### CORS

`Access-Control-Allow-Origin` is `*` by default — what the reference sends, and what every
client has seen — and `cors_allowed_origin` narrows it. A comma-separated list is accepted even
though the header carries at most one origin: several are expressed by echoing the request's own
when it matches, which is why a narrowed policy also sends `Vary: Origin`.

**Narrowing it cannot refuse a non-browser client.** CORS is enforced by browsers and nothing
else: the app, `curl`, another server, anything behind any tunnel neither sends `Origin` nor
reads the answer. What the default grants is that any page the user happens to have open may
call their server from their browser and READ the response — and v1 puts the password in the
query string, so it is routinely in the browser's own history.

The socket is on the same listener and gets the SAME policy, wired by the composition root
(`HTTPService.socketCORSHeaders`). It is not a separate decision: an operator who narrowed the
origin and found the event stream still answering every page would be right to call that a bug.

`Access-Control-Allow-Headers` is a separate policy and always applies (`CORSHeaderPolicy`): the
reflected set is what the preflight asked for minus the forwarding headers, because loopback is
a trusted proxy by default and a browser must not be able to choose which address its failures
are counted against. Both transports refuse the same set, read from one list beside the proxy
trust it protects (`ForwardingHeaders`, in BBAuth, which both of them link);
`SocketCORSPolicyTests` asserts the two answers agree.

## Authentication

One shared secret, accepted five ways: query first, then the header:

`?password=`, `?guid=`, `?token=`, `Authorization: Bearer <secret>`,
`Authorization: Basic <base64 of anything:secret>`.

The credential is trimmed of surrounding whitespace before comparison, because clients have
shipped trailing newlines. Comparison is constant-time against a `SecureString`.

Each route declares a scope (`messages:read`, `messages:write`, `chats:write`,
`attachments:read`, `server:admin`, `contacts:read`), and **nothing can fail the check** outside the MCP route, whose tokens are scoped and which has a stage of its own (`.mcpToken`, [`docs/AUTH.md`](../AUTH.md#mcp-access-tokens)). `authorize` is called
for every authenticated route from the dispatch path, so it is not dead code — but no principal
that lacks a scope can exist: the password scheme hard-codes `Scope.all`, and the only other
producer reads a device row written once by `DeviceRegistry.register`, whose one caller never
narrows it. There is no update path. So the `Forbidden` branch is unreachable under **every**
`auth_mode`, not just the default, because enrollment cannot ask for less than everything.

**The emitted document therefore says nothing about scopes**, and `OpenAPIDocumentTests` fails
the build if one reaches an operation description or an `x-required-scope` returns. Do not
"fix" a scope by changing the default, and do not re-add the note before a credential can
actually be issued with fewer scopes than another.

Rate limiting counts **authentication failures only**, never successful requests. A client that
polls hard with correct credentials is completely unaffected: some do. Sustained failures raise
a `UserAlert` naming the source IP.

---

## v1 vs v2

| | v1 | v2 |
|---|---|---|
| Casing | Whatever Node emitted, in four conventions | `snake_case` for our own fields |
| Enforced by | The parity harness | `NamingConventionTests` |
| Reachable by default | Yes | Yes |

**v2 is mounted for everyone**, with no setting to turn it on or off. v1 being frozen is what
protects an existing client, and v2 is a prefix no v1 client asks for.

Some of it is still gated, each for a reason of its own rather than because it is v2. FindMy is
behind a feature flag and is not mounted without it; FaceTime is mounted and refuses with a 403
naming the switch until it is on (both are capabilities a user opts into). The token-auth and
hydration groups are only mounted under a non-default `auth_mode` or codec. `server/security/*`
plus the FaceTime diagnostics are `#if DEBUG`, compiled out of a shipped binary, because a
runtime switch over who may talk to the server can be flipped by anyone holding an admin token.
The OpenAPI document records each operation's switch as `x-availability`.

Embedded iMessage entities inside a v2 response come out of the **same serializer v1 uses** and
therefore keep v1's `camelCase`. That sharing is the point: there is one definition of what a
message looks like.

`auth/*` is `snake_case` by RFC 6749 (`access_token`, `expires_in`, `client_id`); those are not
ours to restyle.

**A bug fix belongs in v1. A naming preference does not.**

---

## Sockets

`Sources/BBSocketIO/` is a native Engine.IO / Socket.IO server, not a wrapper. Socket.IO event
names are `kebab-case` and **frozen**.

`SocketSink` is the only route many desktop (Linux/Windows) clients have, so it is never
optional.

Sequence numbers and replay exist but are **strictly opt-in**: a client sends `replay=1` in the
handshake to receive `seq`, and when its own queue overflows its next delivery opens with a
`resync-required` event (`{"dropped": n}`). A client reconnecting with `since=<seq>` gets its
CONNECT, then the events it missed that its incremental sync will not fetch (`EventReplay`),
then the live stream, or `resync-required` (`{"since": n}`) when the ring cannot answer.
**For every client that does not ask, broadcast payloads and the CONNECT are byte-identical to
what they receive without it**, and an overflow drops its oldest frames with no marker, as it
always has. The details are [`docs/EVENTS.md`](../EVENTS.md#replay-is-strictly-opt-in).

---

## Generated artifacts: CI checks all three

```bash
swift run bb-openapi infer-schemas --check   # schemas match the recorded corpus
swift run bb-openapi emit --check            # openapi.json is current
swift run bb-openapi coverage --check        # fixture ratchet
```

Drop `--check` to regenerate. Order matters: schemas are inferred from the corpus and the
document is built from the schemas, so infer first.

**All three run in DEBUG.** `AdditiveRoutes.security` and the FaceTime diagnostics are
`#if DEBUG`, so a release build legitimately emits fewer routes and checking one against a
debug-generated document fails for reasons unrelated to your change.

`docs/api/uncovered-routes.txt` is a **ratchet**: the list may only shrink. Coverage fails when
a route without a fixture is not on it, when a listed route has since been covered, or when an
entry names a route that no longer exists.

---

## Adding a route: the checklist

1. Add it to `RouteTable.groups` **only if Node has it**; otherwise `AdditiveRoutes`.
2. Give it a scope, a `responseTimeout` if it is not the group default, and `requires:` flags.
3. Put it in the right position: after literal siblings, before nothing that a `:guid` would
   swallow.
4. Register the handler in `Sources/BBHandlers/`
   (`registry.register("server.info") { ... }`). Keep it thin.
5. Put the logic in `Sources/BBInterfaces/`. If it touches chat GUIDs, read
   [`imessage.md`](imessage.md) first.
6. Declare `message:` on the route only if it needs a non-default `message`.
7. **On v2, declare its response** (§ v2 response shapes): `response:` on the route, or the
   build fails. `.object`/`.list` for a payload only this route produces, `.oneOf` when it
   DEGRADES, `.empty` for no `data`, `.entity`/`.entityList` for a v1 row (every v2 send is
   `.entity(.message)`), `.bytes`, and `.noContent` for no body and a status other than 200.

   **Converting a hand-built payload to a shape changes nothing a client reads, and a test
   says so.** Pin the exact tree the route sends today first, with every optional present and
   every optional absent, in a form that tells `int` from `double` and `null` from absent
   (`V2ResponsePinTests`, `V2RouteResponsePinTests`), then convert and keep the pin green.
8. **Declare its input** (§ Route inputs): a `RouteInput` with a field per query parameter
   and body property, each described, and a `body:` that is `.json(summary, example:)` with
   an `example` a client can copy, or, if it takes no body, `.none("why")` — that reason is
   emitted into the operation's description, as "Takes no request body. …".
   `RequestBodyTests` fails the build for ANY write route, v1 or v2, that says neither. A
   declaration for a route that *does* have a fixture must be a superset of the inferred
   schema. A file upload is `.form(FormDocumentation(…))`: its summary, its file parts, and a
   sample of its text parts, which are the route's `.body` fields; a route declared
   `body: .file` that does not declare a form fails `RouteInputCoverageTests`. A body that is
   a file's own bytes is `.raw(…)`.

   **An inferred body is not a substitute.** Inference answers the shape and nothing else:
   it names the fields one recording happened to carry, types them, and says nothing about
   what any of them mean, which value to send, or which decide what comes back — and a
   recording is not an example. That is why every write route is declared even where a
   fixture exists.

   **A body may be an ARRAY.** `Body` takes `batch: true` for the three contact write
   routes, whose recorded bodies are arrays: the properties then describe one entry and the
   sample is an array of them. Declaring one of those as an object would win over the
   recorded array schema and describe a body no client sends.

   **Several samples where one cannot show the route.** `Body` takes `examples:` — named
   `Example` values, emitted as the media type's `examples` map — for a body whose useful
   requests are different shapes rather than different values. `POST /message/query` is the
   case that earned it: four unrelated jobs behind one `where`. Reach for it only there; a
   send is a send, and a single `example:` still emits the singular `example` key.
9. Regenerate the OpenAPI document and update the coverage list.
10. `swift test --filter CompatibilityTests` and `--filter BBOpenAPITests`.
