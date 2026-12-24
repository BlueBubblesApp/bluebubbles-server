# BBHandlers

The HTTP controllers, and the capability protocols that say what one may reach.

Full context: [`../../docs/agents/architecture.md`](../../docs/agents/architecture.md).

## Handlers are thin

Read the request, call one interface method, serialize, return. **Reading is not mapping**: a body
becomes a typed request through the mapper beside the type in `BBInterfaces`
(`MessageSender.SendTextRequest(v1:)`, `AppBalloonInterface.SendRequest(v1:payload:)`), which
refuses with `InterfaceError`; the handler hands it `request.values()` and calls. See "Wire
adaptation lives here" in `../BBInterfaces/AGENTS.md`. Anything resembling a decision
belongs one level down, in `BBInterfaces`, and so does the projection: a handler CALLS a
serializer (`FaceTimeInterface.serialize(placed:link:)`, `record.json`) and declares none, which
`HandlerBoundaryPolicyTests` checks.

The test: *could the SwiftUI settings window call this without going through HTTP?* If not, it
is in the wrong place. That includes filesystem work (`UploadStore`, `AttachmentStaging`), process
control (`ApplicationRestartCoordinator`) and anything that outlives the request
(`FaceTimeCoordinator.beginHandOff`). A handler never spawns a `Task` that nothing owns: a
restart is `ServerControlling.scheduleRestart`, and `HandlerBoundaryPolicyTests` refuses one.

```swift
registry.register("server.info") { _ in try await serverInfo(context: context) }
```

The id must be the `handlerID` the route table (`Sources/BBHTTPAPI/RouteTable.swift`, or an
`AdditiveRoutes+<Family>.swift` file) declares.

A one-line body can stay inline. Anything longer is a named function beside the registration,
named after its `HandlerID` and taking only the capabilities it uses, so that the registration
function stays a list a reader can check against the route table. `WriteHandlers+Chats`,
`+ChatControls` and `+Mutation` have this shape. Most of the older groups still register
their handlers inline; convert one when you are already changing it.

**Do not grep to find out whether a handler exists.** Several are registered from a loop over
tuples, so a search for `registry.register("chat.pin")` finds nothing and reports a working
route as missing. `HandlerRegistry.missing(for:)` is the authoritative answer.

**A handler imports no infrastructure it is not already listed for.** `BBMedia`,
`BBIMessage`, `BBPersistence`, `BBAppStore`, `BBPrivateAPI`, `BBFaceTime`, `BBPushKit` and
`BBContacts` are imported only by the files in `HandlerBoundaryPolicyTests.infrastructureImports`,
and that list only shrinks: a rule that needs one of them is a rule for an interface (the
attachment download is `AttachmentInterface.download(guid:options:)`, the chunked upload
`ChunkedAttachmentUpload`, the sticker reads `StickerInterface.library(shelves:limit:offset:)`
and its siblings). What is left is the two error translations and `UploadedFileBody`, and
`Package.swift` gives this target no edge to the other six. The inline `.object([`
projections left in handlers are counted against a ceiling that only comes down.

**Every send route is one call.** A route that takes a `tempGuid` sends through
`WriteHandlers.send(claiming:on:interfaces:reply:_:)` (or, where the answer is not the sent
message, `WriteHandlers.claiming(_:on:_:)`: `chat/new` claims only when it carries a first
message, because only then does it send), which claims the id in the
`SendCache`, runs the send, releases the claim however it ends and answers with the row, shaped
by a `SendReply` the route names: whether `tempGuid` is echoed, and whether a row Messages failed
becomes a 500 (only `text` and `multipart`). Nothing else in this directory reaches
`sendCache`; `HandlerBoundaryPolicyTests` refuses it, because a route that echoes a `tempGuid`
without claiming it can send twice.

The claim is a `SendClaim`: the id and the request it arrived in, built from the fields the
route read (`SendClaim(tempGUID, for: request, fields: values)`). The fields matter as much as
the id. The same request again waits for a send still running and ends as it ends, and after
the send answered it is given that answer for ten minutes, so the client sees an error only
when the send truly failed. A different request under a running id is refused; under a
finished one it sends.
Build the claim from the values the handler actually read, so a retry matches only the request
that sent.

## Take capabilities, not the container

A handler group declares what it needs by composing the protocols in
`../BBInterfaces/Capabilities.swift`:

```swift
static func register(
  into registry: inout HandlerRegistry,
  context: some AlertProviding & InterfaceProviding
)
```

That composition IS the dependency list, and it is what lets a test stand the group up against
a two-field struct instead of a running server. Taking `AppContext` instead would say
"everything" and mean nothing.

**No capability hands over the secret store.** A route that serves a Keychain item composes the
store for that item (`PushCredentialProviding` for the Firebase client configuration), because
the secret store is every secret the server keeps; `HandlerBoundaryPolicyTests` refuses
`SecretStore` in this directory.

The protocols live in `BBInterfaces` because the composition root and the SwiftUI app compose
them too; the `extension AppContext: …Providing {}` conformances live in the composition root.
The exception is `HandlerCapabilities.swift` in this module: `AccessControlProviding`,
`TokenAuthProviding`, `MCPEndpointProviding` and `UpdateInstallerProviding` are composed by
handlers alone, so they live with their composers rather than making the domain layer import auth and updates.
The "no helper connected" refusal is the interfaces layer's (`MessagesDoor`); do not write a
private copy.

**A handler does not take the helper.** The Private API client, the FaceTime coordinator and
the FindMy runtime are reached through an interface (`FaceTimeInterface`, `FindMyInterface`)
never from a handler closure. Logic in a handler is logic the app cannot call: a dial handler
that holds the helper accretes a pre-flight, a dial, a link, a ledger write and a hand-off, none
of it reachable without HTTP.
`HandlerBoundaryPolicyTests` scans this directory and fails the build on `requirePrivateAPI(`,
`privateAPIClient()`, `.faceTime()` or `.findMy`, with no allowlist. The boundary is also
what keeps a helper call inside `withMessages`: a one-line call made from a handler reports
every Messages refusal as a generic `Server Error`. A helper-only operation with no chat.db
behind it gets an interface built per call over the connected helper, vended by a capability
(`AccountInterface` through `AccountProviding`, `StickerInterface` through
`StickerLibraryProviding`, the `FindMyInterface` shape).

**A capability vends an interface, never a repository.** A capability that hands out the raw
chat.db repository invites every handler that takes it to read rows and serialize them inline
rather than call the layer built for that. None is left, and a SwiftLint rule in
`.swiftlint.yml` bans the shape in the three capability files: the call log is
`FaceTimeInterface.recents`, the sticker store `StickerInterface`, a device registration
`DeviceDirectory.register(name:identifier:)`.
If a handler needs data, the answer is a method on an interface.

## A handler that reads `chat.db` is handed the interfaces

`registry.register(.chatQuery, reading: context) { request, interfaces in … }`, never a
`try await context.requireInterfaces()` at the top of the handler, and its route declares
`requires: .chatDatabase` in the route table. The router's `ChatDatabaseStage` refuses an
unreadable database right before the handler would have, after the body and its validation, so
the order of refusals is the one the handlers had; the refusal is `InterfaceError.unavailable`,
whose projection is the 503 envelope these routes always sent (`ChatDatabaseRequirementTests`).
`ShippingHandlerRegistryTests` fails a handler registered `reading:` on a route that does not
declare it. The one route that asks for itself is the chunked upload, which reads the database
only on its final request.

A contact handler reads no chat.db and is registered `register(_:contacts:_:)`, which hands it
the one `ContactInterface` and relies on nothing; whether its route still answers 503 without
Full Disk Access is the route table's call (the v1 group keeps `.chatDatabase`).

## A handler group is split by role, not by size

`WriteHandlers.register` does nothing but call `registerSending`, `registerMultipart`,
`registerMutation`, `registerScheduling`, `registerAppMessages`, `registerChatAdministration`
and `registerChatControls`, each in a `WriteHandlers+<Role>.swift` with the helpers only it
uses (`sendResult` in Sending, `muteExpiry` in ChatControls). A new route joins the role it
belongs to; a new role is a new file and one more line in `register`. A single `register` grows
by accretion, one route at a time, each "just one more case", until it is hundreds of lines
nobody reads whole. Split when a role appears, not when a line count is reached.

## Reading a request

**A route's fields are read through its declared input.** Every query and body field a route
takes is a `static let` on its `<Handler>Input` enum (`Sources/BBRouteContract/Inputs/`), and
the handler reads it there: `values.read(ChatCreateInput.service)`,
`request.read(GenmojiLibraryInput.limit)`, `request.require(MessageFindInput.guid)`. That one
declaration is also the route's v1 rules and its documentation, and the parity suites find the
read by the qualified name, so spell the enum out. The by-name accessors below remain for a
value no route declares (a form part `UploadedFileBody` reads for every upload) and keep their
readings: each integer one calls the `IntegerReading` it names. See
[`../../docs/agents/api.md`](../../docs/agents/api.md#route-inputs).

Every request-reading helper, body values, path parameters, query parameters (`integer`,
`decimal`, `enumeration`, `relations`), lives in `RequestValues.swift`. Do not write a private
`pathParameter`/`intQuery` in a handler file, and never read `request.pathParameters[…]`
directly: `pathParameter(_:)` and `requirePathParameter(_:)` percent-decode, the dictionary
does not.

`try request.values()` parses the body once and hands back `RequestValues`. Use
`requireString(_:)` rather than writing the guard; pass `message:` where the route's refusal
has its own sentence. A file upload is `UploadedFileBody.parse`, the one multipart reader,
with `missingFile:` for a route whose reference has its own refusal. Its route is declared
`body: .file`, so the file is already on disk when the handler runs and is MOVED into the
upload store, never written from bytes; a handler that needs the form itself asks
`request.multipartForm()` and never parses `request.body`.

`with` is `RequestedRelations` (`../BBInterfaces/RequestedRelations.swift`), from the body or
from `request.relations()`. The spellings of each message relation live there; which ones a
route honors stays the route's decision, because the reference's routes differ.

A listing answers with `.page(rows, window, total:)`, never a hand-built metadata object:
`Page` (BBCore) is the clamp and the four metadata keys.

**A route behind a switch declares it in the route table, never in its handler.**
`requiring: [.faceTime]` on the route (or its group) names a `RouteGate`; `RouteGates.swift`
says what each one means (a setting or flag through `requireOn`, or a capability such as Send
Later) and the router checks it after the Private API stage, before the body is read. A new
gate is a case on `RouteGate` and a line in that switch. `RouteGatePolicyTests` fails the build
on a `requireOn(` anywhere else in this directory and holds each FaceTime and Send Later route
to its declaration.

**Never `try?` a body read.** An absent body is already lenient: `values()` turns it into an
empty object, so the only thing `(try? request.jsonBody()) ?? nil` adds is reading a body
that is not JSON as no body, and running the route with every argument defaulted: a FaceTime
link minted with nobody invited, every link invalidated instead of the ones named.
`RequestBodyPolicyTests` scans this directory and fails the build on the pattern.

**The optional accessors are lenient on purpose**: a field of the wrong type reads as absent so
the route's default applies. That is why this is not `Codable`: clients have been sending
numbers as strings for years, and strict decoding would start rejecting requests that have
always worked. `RequestValuesTests` pins this. A boolean is `values.bool(_:)` (or
`values.truthy(_:)` where the reference coerces with `isTruthyBool`), never
`values["x"]?.boolValue`, which ignores a form's strings; `RequestValuePolicyTests` refuses it.
A field the reference reads with `parseInt` (every listing's `limit` and `offset`) is
`values.parsedInteger(_:)`, and a query parameter is `request.integer(_:)`, which reads the
same way. Never `values["x"]?.intValue`: it answers nil for `"25"` and `25.0`, both of which
the validator passes, and the route serves its default page with a 200.
`RequestValuePolicyTests` refuses that too, here and in the query parsers in `BBInterfaces`.

**Leniency is not the same as accepting anything.** A value that falls back to a default is
fine; a value that reaches arithmetic that TRAPS is not. Unchecked, `?quality=inf` parses as a
`Double`, survives every numeric guard short of `isFinite`, reaches `Int(quality * 100)` and
stops the process; `?count=-1` reaches `Array.suffix`, which preconditions on a non-negative
length. Either is reachable by any authenticated client, which under the default password mode
is every client. So:

- `decimal` rejects non-finite values outright. Lenient means "use the default", never "accept
  a value nothing downstream can survive".
- Where the value has a meaningful range, clamp it (`server/logs` count) or validate it
  (`attachment/:guid/download`). **Which of the two depends on the reference**: clamping is
  always safe, and a 400 is only safe where the reference also returns one.
- `enumeration(_:as:rejection:)` and `positiveInteger(_:)` are the validating accessors, for
  the parameters the reference's own `validators/` directory checks. Read those validators
  before adding a rejection: `quality` is `in:good,better,best` and `width`/`height` are
  `numeric|min:1`, so a 400 there is what a client has always been given. A 400 where the
  reference returned 200 is a v1 break, however wrong the input looks.

`QueryValidationTests` covers both accessors, including every spelling the reference accepts
and the non-finite values that would otherwise crash the process.

## The MCP route passes its request on whole

`MCPHandlers` is the one controller that answers outside the envelope (`RouteResult.raw`) and
calls no interface. The route speaks JSON-RPC, and the protocol layer may not reach a
transport, so this module declares the seam (`MCPEndpointServing`, with its request, caller
and response) and the composition root adapts the protocol layer to it. The controller hands
over the request without its `Authorization` header and the caller the router established:
the principal, the token's row id, the resolved address, the request's `MCPReach` and its
audit context. It parses nothing. Whether the service is running is `RouteGate.mcp`, asked
through `MCPEndpointProviding`: `MCPService` publishes the adapted endpoint
(`MCPEndpointAdapter`) on start and withdraws it on stop. What the route serves is
[`docs/MCP.md`](../../docs/MCP.md).

## Errors

Handlers are above the boundary and may throw HTTP types directly. `InterfaceError+HTTP.swift`
is the only file that maps the domain vocabulary onto statuses: the pairings there are the
client contract, including the two that look wrong (404 reports "Database Error"; a Messages
failure is a 500).
