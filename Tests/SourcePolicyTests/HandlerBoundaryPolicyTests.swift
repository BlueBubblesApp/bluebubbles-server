//  HandlerBoundaryPolicyTests
//  A handler parses, calls one interface, and serializes. It does not reach the helper.
//
//  The architecture's test for where logic belongs is "could the SwiftUI window call this
//  without going through HTTP?" A handler that takes the Private API client itself, or the
//  FaceTime coordinator, or the FindMy runtime, fails that test: the FaceTime dial handler
//  grew a pre-flight, a dial, a link, a ledger write and a hand-off before anything noticed,
//  and the app could reach none of it. `FaceTimeInterface` and `FindMyInterface` hold those
//  now, and this scan keeps them there, in the shape of `SettingKeyLiteralTests`.
//
//  There is no allowlist, and the scan has a second reason to exist: a call made from a
//  handler also skips `throughMessages`, so a Messages refusal reaches the client as a
//  generic `Server Error` rather than the `iMessage Error` it branches on.
//
//  A function signature is only the shape of the rule, so two checks hold its EFFECT. A
//  handler may not import an infrastructure module (the media and upload store, the chat.db
//  repositories, the app database, the helper runtime) outside the files that still do,
//  and those files may only leave the list: a domain rule that needs one of them belongs on
//  an interface. And the inline `.object([` projections still in handlers are counted, with
//  a ceiling that only comes down.

import BBTestCore
import Foundation
import Testing

@Suite("Handlers stay on their side of the interface boundary")
struct HandlerBoundaryPolicyTests {

  static let noHelperReach = PolicyRule(
    rule: "A handler never takes the Private API client, the FaceTime coordinator or the FindMy "
      + "runtime: logic behind a route lives on an interface.",
    fix: "Put the operation on an interface in `Sources/BBInterfaces/`, inside "
      + "`throughMessages { … }` where it reaches Messages, and call that from the handler.",
    home: #"Sources/BBHandlers/AGENTS.md, "A handler does not take the helper""#)

  static let noSerializers = PolicyRule(
    rule: "A handler declares no serializer: a projection lives beside the type it projects.",
    fix: "Move the function to a `static` on the interface or a `json` on the record, so the app "
      + "and a test reach the shape without HTTP.",
    home: #"Sources/BBHandlers/AGENTS.md, "Handlers are thin""#)

  static let noUnownedTasks = PolicyRule(
    rule: "A handler never spawns a task: work that outlives the request belongs to an owner "
      + "that can cancel it when the service behind it stops.",
    fix: "Hand the work to its owner, such as `ServerLifecycle.schedule` or a coordinator, "
      + "instead of a `Task`.",
    home: #"Sources/BBHandlers/AGENTS.md, "Handlers are thin""#)

  static let noInfrastructure = PolicyRule(
    rule: "A handler does not import an infrastructure module outside the files that still do, "
      + "and that list only shrinks.",
    fix: "Move the work onto an interface in `Sources/BBInterfaces/` and call it, or, if a file "
      + "stopped importing the module, delete it from `infrastructureImports`.",
    home: #"Sources/BBHandlers/AGENTS.md, "Handlers are thin""#)

  static let noSecretStore = PolicyRule(
    rule: "A handler never holds the secret store: it would read every secret the server "
      + "keeps to answer a route that needs one or two Keychain items.",
    fix: "Compose a capability vending the store for those items (`PushCredentialProviding` "
      + "for the Firebase documents) and read through it.",
    home: #"AGENTS.md, "a secret is never declarable""#)

  static let oneSendDoor = PolicyRule(
    rule: "Every send route claims its `tempGuid` through `WriteHandlers.send(claiming:...)`; no "
      + "other handler file reaches the send cache.",
    fix: "Wrap the send in `Self.send(claiming:on:interfaces:reply:_:)` (WriteHandlers+Sending) "
      + "instead of touching `sendCache`.",
    home: #"Sources/BBHandlers/AGENTS.md, "Handlers are thin""#)

  static let tempGUIDClaimed = PolicyRule(
    rule: "A route that reads a `tempGuid` and sends claims it, so a retry is refused rather "
      + "than sent twice.",
    fix: "Pass the `tempGuid` to `Self.send(claiming:on:interfaces:reply:_:)`, or to "
      + "`Self.claiming(_:on:_:)` for a route whose answer is not the sent message, within "
      + "a few lines of reading it.",
    home: #"Sources/BBHandlers/AGENTS.md, "Every send route is one call.""#)

  static let projectionCeiling = PolicyRule(
    rule: "The inline `.object([` projections in handlers only go down.",
    fix: "Build the value with a `static` serializer on the interface, or a `json` on the "
      + "record, and call that. If the count fell, lower `objectLiteralCeiling` to match.",
    home: #"Sources/BBInterfaces/AGENTS.md, "Interfaces return typed values""#)

  /// Which handler files may import each infrastructure module. A RATCHET: a file not listed
  /// fails, and a listed file that no longer imports the module fails too, so the entry is
  /// deleted rather than left as permission nobody uses. The error translations
  /// (`UploadError+HTTP`, `StoreError+HTTP`) are where they belong, and so is
  /// `UploadedFileBody`, the one multipart reader, which lands a form's file in the upload
  /// store. An empty entry is a module no handler imports, kept so one that starts to fails.
  static let infrastructureImports: [String: Set<String>] = [
    "BBMedia": ["UploadError+HTTP.swift", "UploadedFileBody.swift"],
    "BBIMessage": [],
    "BBPersistence": [],
    "BBAppStore": ["StoreError+HTTP.swift"],
    "BBPrivateAPI": [],
    "BBFaceTime": [],
    "BBPushKit": [],
    "BBContacts": [],
    "GRDB": [],
    // An audit record is made where the fact is known: an interface or a service, never a
    // handler, whose request context already names the client through `AuditContext`.
    "BBAudit": [],
  ]

  /// The `.object([` literals left in handler code. Lower it when the count falls.
  static let objectLiteralCeiling = 19

  @Test("No handler imports an infrastructure module it is not already listed for")
  func noNewInfrastructureImports() throws {
    let pattern = try SourceScanner.regex(#"^\s*(@testable\s+)?import\s+(\w+)"#)
    var offenses: [String] = []
    var seen: [String: Set<String>] = [:]
    for file in try Self.handlers() {
      let name = (file.path as NSString).lastPathComponent
      for line in file.lines {
        guard let match = line.code.firstMatch(of: pattern),
          let module = match.output[2].substring.map(String.init),
          let allowed = Self.infrastructureImports[module]
        else { continue }
        seen[module, default: []].insert(name)
        if !allowed.contains(name) {
          offenses.append("\(file.path):\(line.number): import \(module)")
        }
      }
    }
    for (module, files) in Self.infrastructureImports {
      for name in files.subtracting(seen[module] ?? []) {
        offenses.append("Sources/BBHandlers/\(name) no longer imports \(module): delete the entry")
      }
    }
    #expect(offenses.isEmpty, Self.noInfrastructure.comment(offenses))
  }

  @Test("Only the send combinator reaches the send cache")
  func oneDoorToTheSendCache() throws {
    let allowed: Set<String> = [
      "Sources/BBHandlers/WriteHandlers+Sending.swift",
      // The cache itself, and the capability that vends it.
      "Sources/BBHandlers/SendCache.swift",
    ]
    let files = try Self.handlers().filter { !allowed.contains($0.path) }
    let offenses = SourceScanner.offenses(in: files) { _, line in
      line.code.contains("sendCache")
    }
    #expect(offenses.isEmpty, Self.oneSendDoor.comment(offenses))
  }

  /// How far below a `tempGuid` read its claim may be: the read is the line before the
  /// claim in every send route, and a route that reads several fields first is a few more.
  static let claimDistance = 12

  /// Every `<Input>.tempGuid` read in a handler is followed by a claim. The send combinator
  /// is the door; a route that reads the id and sends around it can send twice, which is how
  /// Send Later and `chat/new` came to echo a `tempGuid` they never claimed.
  @Test("Every tempGuid a send route reads is claimed")
  func tempGUIDsAreClaimed() throws {
    var reads = 0
    var offenses: [Offense] = []
    for file in try Self.handlers() where file.text.contains(".tempGuid") {
      let lines = file.codeLines
      for (index, line) in lines.enumerated() where line.code.contains("Input.tempGuid") {
        reads += 1
        let window = lines[index..<min(lines.count, index + Self.claimDistance)]
        let claimed = window.contains {
          $0.code.contains("claiming:") || $0.code.contains("Self.claiming(")
        }
        if !claimed { offenses.append(Offense(file, line)) }
      }
    }
    #expect(reads >= 10, "only \(reads) tempGuid reads found; the scan is not reading")
    #expect(offenses.isEmpty, Self.tempGUIDClaimed.comment(offenses))
  }

  @Test("Inline JSON projections in handlers do not grow")
  func objectLiteralsOnlyShrink() throws {
    let offenses = SourceScanner.offenses(in: try Self.handlers()) { _, line in
      line.code.contains(".object([")
    }
    #expect(
      offenses.count <= Self.objectLiteralCeiling,
      Self.projectionCeiling.comment(offenses))
    #expect(
      offenses.count >= Self.objectLiteralCeiling,
      "\(offenses.count) left, under the ceiling of \(Self.objectLiteralCeiling): lower it.")
  }

  @Test("No handler takes the Private API client, the FaceTime coordinator or the FindMy runtime")
  func noDirectHelperReach() throws {
    let pattern = try SourceScanner.regex(
      #"requirePrivateAPI\(|privateAPIClient\(\)|\.faceTime\(\)|\.findMy\.|\.findMy\b(?!Interface)"#
    )
    // The capability protocols themselves are declared beside the handlers.
    let files = try Self.handlers()
      .filter { $0.path != "Sources/BBHandlers/HandlerCapabilities.swift" }
    let offenses = SourceScanner.offenses(in: files) { _, line in line.code.contains(pattern) }
    #expect(offenses.isEmpty, Self.noHelperReach.comment(offenses))
  }

  /// A route that serves a Keychain item composes the store for that item, never the secret
  /// store: the client configuration route needs one Firebase document, and the store would
  /// hand it the server password and every signing key beside it.
  @Test("No handler names or reaches the secret store")
  func noSecretStore() throws {
    let pattern = try SourceScanner.regex(#"SecretStore|\.secrets\b"#)
    let offenses = SourceScanner.offenses(in: try Self.handlers()) { _, line in
      line.code.contains(pattern)
    }
    #expect(offenses.isEmpty, Self.noSecretStore.comment(offenses))
  }

  /// Every handler source, with a floor so an empty directory cannot pass as a clean one.
  private static func handlers() throws -> [SourceFile] {
    try SourceScanner.swiftFiles(under: "Sources/BBHandlers", minimum: 11)
  }

  /// A handler declares no serializer. A projection lives beside the type it projects (a
  /// `static` on the interface, or `json` on the record) so the app and a test reach the shape
  /// the route sends without HTTP. Five handler groups held their own before they moved.
  ///
  /// `errorMetadata` is allowed: it builds the `metadata.errors` of a batch envelope out of
  /// the entries the HANDLER was sent, which is transport, not a projection of a domain type.
  @Test("No handler declares a function that builds a JSON value")
  func noHandlerSerializers() throws {
    let allowed: Set<String> = ["errorMetadata"]
    // A declaration whose return type is `JSONValue` or `[String: JSONValue]`, optional or
    // not, across a wrapped signature. `[JSONValue]` is a request read, not a projection.
    let pattern = try SourceScanner.regex(
      #"func (\w+)(<[^>]*>)?\([^)]*\)\s*(async\s+)?(throws\s+)?->\s*(JSONValue|\[String:\s*JSONValue\])\??\s*\{"#
    )

    var offenders: [String] = []
    for file in try Self.handlers() {
      for match in file.code.matches(of: pattern) {
        guard let name = match.output[1].substring.map(String.init) else { continue }
        if allowed.contains(name) { continue }
        offenders.append("\(file.path): \(name)")
      }
    }
    #expect(offenders.isEmpty, Self.noSerializers.comment(offenders))
  }

  /// A handler never spawns a task. Work that outlives the request belongs to an owner that
  /// can cancel it when the service behind it stops: `ServerLifecycle.schedule` for a
  /// restart, `ApplicationRestartCoordinator` for an app, `FaceTimeCoordinator` for a
  /// hand-off. The two server restarts were bare `Task { … }`s beside a coordinator that
  /// already did this properly.
  @Test("No handler spawns a task that nothing owns")
  func noUnownedTasks() throws {
    let pattern = try SourceScanner.regex(#"\bTask\s*(\{|\(|\.detached)"#)
    let offenses = SourceScanner.offenses(in: try Self.handlers()) { _, line in
      line.code.contains(pattern)
    }
    #expect(offenses.isEmpty, Self.noUnownedTasks.comment(offenses))
  }
}
