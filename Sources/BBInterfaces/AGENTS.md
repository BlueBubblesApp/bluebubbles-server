# BBInterfaces

The domain layer: what an operation MEANS. Shared verbatim by every way in:
the HTTP routes, the MCP tools and the SwiftUI app. A rule every one of them must keep
(a permission, a price, a limit on what is accepted) is enforced here, once.

**Media and the app database are not here.** `BBMedia` holds attachment conversion, the upload
store, blurhash and the transcript background; `BBAppStore` holds the `app.db` repositories and
the schema they contribute. Both are infrastructure the domain layer CALLS rather than domain
logic. Kept here, "the domain layer" would also mean "and media transcoding, and the app
database", the rule about where logic goes would stop guiding anything, and every module
downstream would take a transitive dependency on `BBSystem` and GRDB.

Each of them throws its own error type (`UploadError`, `StoreError`) for the reason the next
section gives: this module depends on them, so they cannot name `InterfaceError`. Their HTTP
translations sit beside `InterfaceError`'s in `BBHandlers`, and `SplitModuleWireShapeTests`
holds each one to the response the matching `InterfaceError` case produces.

Full context: [`../../docs/agents/architecture.md`](../../docs/agents/architecture.md).

## This target must not depend on the transport

`Package.swift` does not declare `BBHTTPAPI` here, and that absence is the reason this target
exists. A domain type that hands back a status code cannot be called by the app without an
HTTP envelope in the way.

**The compiler will not stop you**: Swift resolves transitively reachable modules, so an
undeclared `import BBHTTPAPI` compiles locally. `python3 Tools/package-graph/check.py` is what
catches it, and it runs in CI: an undeclared import is drift, and declaring the dependency, or
any path to `BBHTTPAPI`, `BBHandlers`, `BBSocketIO` or Hummingbird through another target,
breaks its `domain-below-transport` rule. Run it after touching any `import`.

## Errors: this layer has its own vocabulary

Throw **`InterfaceError`**, never `BadRequest` / `NotFound` / `ServiceUnavailable`:

```swift
throw InterfaceError.invalidRequest("`chatGuid` is required")
throw InterfaceError.notFound("no message with GUID \(guid)")
```

The projection onto status codes lives in `BBHandlers/InterfaceError+HTTP.swift`, the one file
that knows both vocabularies. If you need a status this layer cannot express, add a case there
rather than reaching for an HTTP type here.

## A paid operation asks the gate first

An interface that performs a paid feature takes a `SubscriptionGate` as the first argument of
its initializer, with no default, and the operation's first line asks it:

```swift
try await subscription.require(.polls)
```

It throws `SubscriptionRequired`, which each entrance words for its reader. Never check a
license in a handler or a tool, and never catch this error here. A new thing to sell is a line
in `Sources/BBLicenseModel/PaidFeature.swift`. `SubscriptionEnforcementTests` drives every paid
route's handler with no license and names the one that forgot. An operation v1 offers for free
through a paid interface has a named door of its own: `FaceTimeInterface.V1`. Why it sits here:
[`decisions/licensing.md`](../../docs/agents/decisions/licensing.md#the-interface-refuses-not-the-entrance-2026-12-23).

## Anything that reaches Messages goes through the door

An interface whose work is carried out by Messages (the injected helper, or AppleScript)
conforms to `MessagesBackedInterface`, and holds the helper only inside a `MessagesDoor`, whose
one stored reference to it is `private`. The helper is handed out inside `withMessages(for:)`
and nowhere else:

```swift
try requireHelper(for: "leaving a chat")          // where the refusal has always come
try await withMessages(for: "leaving a chat") { api in
  try await api.leaveChat(ChatIdentifier(guid))
}
```

**An unwrapped call does not compile.** No property hands out the helper, because one bound
to a local and called later reaches Messages without the translation, where only a text scan
could see it. `FailureTranslationCoverageTests` keeps the backstop: it refuses a closure that
hands the helper back out (`withMessages(for:) { $0 }`), and holds every operation that reaches
Messages to a failure-translation walk.

`withMessages` answers "no helper connected" with the one refusal every such route shares, a
500 `iMessage Error` with the setup sentence in `message`; `requireHelper(for:)` is the same
refusal without the call, for an operation that has always refused before validating. The
status and `error.type` are fixed; the wording may be made more specific (root `AGENTS.md`,
rule 1). Whatever the helper throws becomes `.messagesFailed` (or `.messagesUnsupported`, or
`.messagesUnconfirmed` when no answer came and Messages may have done it), each of
which projects to the 500 `iMessage Error` clients read for a failed send. Without it,
`MessageSendError` and `PrivateAPIError` reach the renderer as unrecognized errors and come back
as a generic `Server Error`: indistinguishable from the server having broken. The AppleScript
backend, which has no helper to hand out, goes through `throughMessages { … }` for the same
translation.

What may be asked without the wrapper is what cannot fail: `door.isAttached`,
`door.isConnected(to:)` and `door.reported(_:)`, the capability the helper measured when it
registered, which every version gate reads before the catalog's release number.

An `InterfaceError` you throw yourself passes through untouched, so validate freely.

The conformers are the message family's `MessageSender`, `MessageEditor`,
`SendLaterInterface`, `PollInterface` and `AppBalloonInterface`, and `Chat`, `Handle`,
`Attachment`, `Account`, `Sticker`, `FindMy` and `FaceTime`. Adding another means conforming
it, not copying the helpers: a copy, above all one under a different name, drifts from the
others unnoticed. An operation that needs the helper and no database (`Account`, `Sticker`,
`FindMy`) still gets an interface, built per call over the connected helper, so that a handler
never holds the client. The one place the helper leaves an
interface on purpose is a FaceTime hand-off, which outlives the request: it is handed to the
coordinator inside `withMessages`.

## Declare the helper roles you call, not the whole contract

`MessagesBackedInterface.Helper` is an associated type, and each interface names it as a
composition of roles from `BBPrivateAPIContract`: `HandleInterface` takes
`any HandleAvailability`, `MessageEditor` takes `any MessageMutation & MessageQuerying`.
`withMessages(for:)` hands the closure that type.

State the roles you actually call. The composed `PrivateAPI` refines every role, so a real client
satisfies any of them and the composition root passes what it always did: what the narrowing buys
is a test double sized to the interface instead of to the contract. It also makes an unused
dependency visible, because a role nobody calls has to be named to be passed.

An interface that needs another interface's read path HOLDS it rather than building one per
call: `ChatInterface.messageReader` is the bundle's `MessageReader`, because each instance
carries the attachment-metadata cache and a fresh one per call starts it empty.

## The message family is six interfaces over one reader

`MessageInterfaces` builds them from one set of dependencies, and `ServerInterfaces` carries
each flattened (`interfaces.sender`, `interfaces.polls`), with `interfaces.message` the reader:

| Interface | Does | Helper roles |
|---|---|---|
| `MessageReader` | listings, lookups, counts, hydration, every message projection | none |
| `MessageSender` | the backend choice, text, attachment, multipart, reactions, stickers | `PrivateAPIConnection & MessageSending` |
| `MessageEditor` | edit, unsend, notify anyway, embedded media | `MessageMutation & MessageQuerying` |
| `SendLaterInterface` | what Send Later holds, and changing it | `PrivateAPIConnection & ScheduledMessaging` |
| `PollInterface` | reading a poll from its thread, creating, voting, adding a choice | `PrivateAPIConnection & PollControl` |
| `AppBalloonInterface` | app balloons and Game Pigeon | `MessageSending` |

Each sending member's storage is `private`. The reader's chat.db readers (`messageReads`,
`chatReads` and the rest) are module-visible on purpose, because each other member runs the
queries only it needs through the reader it holds. What they share is the reader and
`SentMessages`, the wait for the row a send or an edit produced, which each sending member
builds over that reader. A test double for one member is sized to that member's roles; the family's convenience
initializer takes a helper satisfying all six only because every real client does. One type
per job is what lets `private` mean something: a type spread over six files by extension has to
leave its members `internal`, because `private` is file-scoped.

Adding a contract method means putting it on the role it belongs to, not on `PrivateAPI`: that
protocol declares no members of its own and must stay composition-only.

## Contacts are three interfaces over one index, and not in the bundle

`ContactInterface` holds `reader` (`ContactReader`: listings, search, lookups, names, the v1
inline pictures, the v2 list and picture reads), `writer` (`ContactWriter`: drafts, batches,
deletes, vCard import, uploaded pictures, which contacts are served) and `refresher`
(`ContactRefresher`: re-reading the address book). The wire projections are
`ContactInterface+Serialization` and the v1 body mappers `ContactInterface+V1`; a call names
its member (`contacts.writer.create(batch:)`).

**It is not in `ServerInterfaces`.** That bundle is nil without Full Disk Access, and contacts
live in `app.db` and the address book, so a contact reached through it was refused for a
permission it does not need. The composition root builds ONE instance
(`ContactInterfaceProviding`), and the contact routes, the MCP tools, FindMy's names and the
app's Contacts page all hold it; it asks for the published ingestor per call, so it never
goes stale. No contact ROUTE, v1 or v2, declares `.chatDatabase`, so every one answers
without Full Disk Access, as the reference's do (`ContactRouteRequirementTests`).

## Hold the chat.db readers you ask, not the database

An interface over chat.db takes the `ChatDatabase` in its initializer and stores the readers it
actually calls (`ChatReads`, `CountReads`, …; see `docs/agents/database.md`), the same way it
names its helper roles: `HandleInterface` holds three, `AdminInterface` only `CountReads`. The
SQL is BBIMessage's; a reader method is the whole of what this layer may ask of chat.db.

## A send takes a request, never loose parameters

Every send takes one nested request struct: `MessageSender.SendTextRequest`,
`SendAttachmentRequest`, `SendMultipartRequest` and `SendStickerRequest`,
`AppBalloonInterface.SendRequest` and `GamePigeonRequest`, and `PollInterface.CreateRequest`,
`VoteRequest` and `AddOptionRequest`. One operation family in one calling convention keeps the
validation in one shape: loose parameters are where it tangles, and a send with eleven of them
cannot be read against its siblings. A new send adds a request type.

The text, attachment and multipart requests carry the same five fields for the association a
send can have (`chatGUID`, `subject`, `effectID`, `replyToGUID`, `partIndex`) and
`SendAttachmentRequest.asMultipart` is the one place that says what carries over when a single-file send has to be promoted. The
helper's single-file action has nowhere to put an association, so a send that names one goes
through the multipart action instead; a field dropped in that promotion is a send that succeeds
and silently loses what the client asked for. `SendRequestTests` pins it.

**A text send's content rule is on the request.** `SendTextRequest.requireContent()` refuses a
send with nothing in it (text, or a subject on the Private API), and `sendText` applies it before
anything else, so the HTTP route, Send Later, the scheduler and the app are refused the same way.
A field only the HTTP body can see (`attributedBody`, a `ddScan` given at all) travels as
`impliesPrivateAPI`, which picks the sentence and nothing else.

`partIndex` is `Int` on text and `Int?` on the other two. That is deliberate and is not drift:
the contract's `replyPartIndex` is optional, so text always sends a value and the other two omit
it. Making them agree changes what goes over the wire for one of them.

## Interfaces return typed values; one `serialize` step projects them

`query(...)` hands back `[MessageProjection]`, `sendText` a `SendOutcome`, `webhooks()` a
`[Webhook]`; the handler calls `serialize(_:)` (or the record's `json`). Never return
`JSONValue` from an interface method: the app consumes this layer in-process, and every JSON
return grew a parallel `records()`/`…List()` twin the moment a view needed the value.

Absent-vs-null is not your problem here: `SchemaProfile` inside the serializer decides whether
a field appears, so moving a serialize call cannot change the bytes.

**One verb: `serialize` on an interface, `json` on a record, nothing else.** A projection
with no `MessageSerializer` behind it lives beside the type it projects, as a `static func
serialize(_:)` on the interface that vends the value (`FaceTimeInterface+Serialization`,
`FindMyInterface+Serialization`, `StickerInterface+Serialization`,
`AccountInterface+Serialization`; on the value itself where no interface vends it,
`SubscriptionReport.serialize(_:)`), or as `json` on a v1 record (`Webhook`,
`ScheduledMessage`). For a v2 route `serialize` returns the route's `ResponseShape` and the
handler answers `.encoded(...)`; `.json` on the shape is the same tree as JSON. Where one type
has a v1 form beside its v2 one, the v1 form is labeled the way its reader is:
`serialize(v1:)` (an alert, a contact card, a Find My friend, an inherited FaceTime link). A
second v2 form is labeled for what it is (`serialize(handoff:)`, `serialize(listed:)`). An
acknowledgment built from the request alone (`FaceTimeAdmittedResponse(address:)`) is the
shape's initializer, called from the handler. No `response(_:)`, `…Payload`, `…Object` or
`…JSON` projection is left, and none is added. Never in the handler, where neither the app nor
a test can reach it without HTTP. A BBAppStore record's `json` is an extension HERE
(`Webhook+Serialization`, `ScheduledMessage+Serialization`), never in BBAppStore: storage
does not depend on BBSerialization, and a store failure names what is missing
(`StoreError.notFound(.webhook)`) while `StoreError+HTTP` supplies the sentence a client reads.

The other direction too: **an operation takes typed values, never a raw v1 body.**
`ScheduleInterface.create` takes a `NewMessage`, `ContactWriter.create` a `ContactDraft`;
a body the app had to build as JSON is how the schedule sheet came to omit a required field and
have every save refused. `InterfaceRequestTypePolicyTests` scans for a `JSONValue` parameter on
an operation; a stored client document (`saveBackup`) is the one exception.

## Wire adaptation lives here, beside the type, and speaks `InterfaceError`

**One home for both directions.** A v1 or v2 body becomes a typed request in this module, next
to the type it becomes, through an `init(v1:)` or a `static func …(v1:)`:
`MessageSender.SendTextRequest(v1:)`, `SendTextRequest.sendLater(v1:)`,
`SendMultipartRequest(v1:uploads:)`, `AppBalloonInterface.AppPayload(v1:)`,
`AdminInterface.webhookSigningSecret(v1:)`, `NewMessage(v1:)`, `ContactDraft(v1:)`. A file of
mappers for a type is `<Type>+V1.swift`. The serializers are already here (`serialize`, `json`).
**A handler reads the request and calls**: it parses the body once (`request.values()`), hands
it to the mapper, and calls the interface. It writes no field mapping of its own.

Every mapper reads through `RequestValues` (here, with the request-context half in
`BBHandlers`) and refuses with `InterfaceError.invalidRequest`, never `BadRequest`. The two
render as the same 400 envelope for the same sentence, so moving a mapper here changes nothing
on the wire; `RequestMapperRefusalTests` renders each moved refusal and compares it with the
handler's old one. **A mapper keeps its route's refusal order**: where a route read a field
before claiming its `tempGuid`, the handler still reads it first and hands it in
(`AppBalloonInterface.SendRequest(v1:payload:)`), so the first refusal a client meets is the one
it always met.

The rule exists because the text send is mapped from three places (the route, Send Later and
the scheduler), in two modules: three copies of the mapping drift apart, each a little
different, for no reason a client could see. The parameter-parity scans scope to the file that registers a route, and read
the mapper files it calls into as part of it (`RequestMapperSources`).

## Two chat identifier types, on purpose

`BBCore.ChatGUID` is the comparison type for values read from `chat.db` (`sameChat`) and the
resolver for a requested one (`matchPlan`). `BBPrivateAPIContract.ChatIdentifier` is the opaque handle the helper is
given. Convert at the call site with `ChatIdentifier(guid)`; never compare one with `==`.

## Capabilities live here (unless only a handler composes them)

`Capabilities.swift` holds the `…Providing` protocols the handlers, the composition root and
the app compose. Add a capability here, vend an interface (never a repository), and conform
`AppContext` in the composition root.

A capability that ONLY a handler group composes (access control, token auth, the update
installer) lives in `../BBHandlers/HandlerCapabilities.swift` instead, so this module does
not import the auth and update layers to name a protocol nothing here uses. The test for
where a new one goes: does the app or the root compose it? If not, it is a handler capability.

## What is not here

- **FaceTime** (`FaceTimeCoordinator`, `FaceTimeHandOff`, `FaceTimeCleanup`) is
  [`../BBFaceTime`](../BBFaceTime): a coordinator with its own state that needs the Private
  API runtime, not an interface over chat.db. `FaceTimeProviding` names it from here.
- **`FindMyRuntime`** is in `BBSystem`, beside `FindMyFriendsCache` and the FindMy types.

## Tests that will catch you

`FailureTranslationCoverageTests` holds every operation that reaches Messages to a walk, and
refuses a helper handed back out of the door. `ChatFailureTests` walks every chat operation and
fails if one is not wrapped.
`FailingPrivateAPI` is the fake for that walk; for a path where the helper has to SUCCEED, use a
role stub from `SucceedingHelpers.swift` instead. See [`../../docs/TESTING.md`](../../docs/TESTING.md).
