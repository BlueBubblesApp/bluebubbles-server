//  HelperVocabularyTests
//  The parts of the helper command vocabulary the compiler cannot check.
//
//  Most of it now checks itself. Each dispatch switches exhaustively over its own enum, so
//  adding a command that no helper implements does not compile: that property is verified by
//  the build, not here, and a test asserting it could never fail. That each line of the switch
//  names the request type of the action it is listed under is `HelperRequestRoundTripTests`'.
//
//  What is left over is what this file covers:
//
//    * The two vocabularies must stay disjoint, but for the liveness probe. They address
//      different processes on different sockets, and the typed transport picks the target from
//      the action's TYPE alone. A name appearing in both enums would compile and route by
//      whichever overload the call site happened to resolve; `heartbeat` is in both on
//      purpose, because every helper answers it and the server asks each one by name.
//    * Raw values are the wire, and keep one shape: lower-case kebab.
//    * The client must keep originating commands as request types, not strings. Nothing stops
//      someone reaching for `request(action: "send-message", …)` again: the string form is
//      still there, because a test spells the wire out through it.
//    * A request's fields are written and read in ONE place, its `HelperRequest` type, and a
//      reply's in one place, its reply type. Neither the client nor either helper's dispatch
//      builds or reads a payload by hand, which is what lets `HelperRequestRoundTripTests`
//      speak for every action.
//
//  NO REAL ADDRESSES; see CONTRIBUTING.md.

import BBPrivateAPIContract
import BBTestCore
import Foundation
import Testing

@Suite("Helper vocabulary")
struct HelperVocabularyTests {

  static let typedCommands = PolicyRule(
    rule: "The client originates every helper command as a case of its action enum, never as a "
      + "string literal.",
    fix: "Build the action's `HelperRequest` type and send it with `perform(_:)`.",
    home: #"docs/TESTING.md, "Source-scanning policy tests read through one scanner""#)

  static let requestsInTheContract = PolicyRule(
    rule: "A request payload is encoded and decoded only by its `HelperRequest` type, and a "
      + "reply only by its reply type; neither the client nor a dispatch reads or builds one by "
      + "hand.",
    fix: "Add or change the field in `Requests.swift` or `Replies.swift`, and pass the typed "
      + "value through.",
    home: #"Helper/AGENTS.md, "Order of work""#)

  static let typedKeys = PolicyRule(
    rule: "A wire field is a case on `WireKey`, never a string literal on either side of the "
      + "helper socket.",
    fix: "Add the field to `WireKey` and use the case in place of the literal key or subscript.",
    home: #"docs/TESTING.md, "Source-scanning policy tests read through one scanner""#)

  private static var messages: Set<String> {
    Set(MessagesHelperAction.allCases.map(\.rawValue))
  }
  private static var faceTime: Set<String> {
    Set(FaceTimeHelperAction.allCases.map(\.rawValue))
  }

  /// The two helpers are separate processes on separate sockets. An action that existed in
  /// both enums would make the typed routing ambiguous at the call site.
  @Test("The two vocabularies share no command but the liveness probe")
  func vocabulariesAreDisjoint() {
    let shared = Self.messages.intersection(Self.faceTime)
    #expect(
      shared == [MessagesHelperAction.heartbeat.rawValue], "a command cannot belong to both helpers"
    )
    #expect(MessagesHelperAction.heartbeat.rawValue == FaceTimeHelperAction.heartbeat.rawValue)
  }

  /// `allCases` collapses duplicates silently if two cases carry the same raw value, and a
  /// duplicate would mean one of them is unreachable over the wire.
  @Test("Every command has a distinct raw value")
  func rawValuesAreUnique() {
    #expect(Self.messages.count == MessagesHelperAction.allCases.count)
    #expect(Self.faceTime.count == FaceTimeHelperAction.allCases.count)
  }

  /// The raw values are the protocol, and one spelling convention keeps a typo visible; the
  /// case names are free to change.
  @Test("Commands are lower-case kebab, as the wire has always spelled them")
  func rawValuesAreKebabCase() {
    let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyz-")
    for raw in Self.messages.union(Self.faceTime) {
      #expect(
        raw.unicodeScalars.allSatisfy(allowed.contains),
        "\(raw) is not lower-case kebab"
      )
      #expect(!raw.hasPrefix("-") && !raw.hasSuffix("-"), "\(raw) has a stray dash")
    }
  }

  /// The string overloads on the transport cannot be removed: the frame decoder deals in raw
  /// names, so nothing but this stops a new command being sent as a literal again.
  ///
  /// The client is one type split by role across `PrivateAPIClient+*.swift`, so the whole
  /// family is read: a literal in a role file is as much a regression as one in the primary.
  @Test("The client originates no command as a raw string")
  func clientUsesTheTypedVocabulary() throws {
    let files = try SourceScanner.family("Sources/BBPrivateAPI/PrivateAPIClient.swift")
    #expect(files.count > 1, "the client's role files were not found")
    let source = files.code

    let literals = source.ranges(of: try SourceScanner.regex(#"action: "[a-z][a-z0-9-]*""#))
    #expect(
      literals.isEmpty,
      Self.typedCommands.comment(literals.map { "PrivateAPIClient: \(source[$0])" }))
  }

  /// The files on either side of the socket that build or read a payload. Anything else
  /// that touches the wire does so through these. Each is read with its `Name+*.swift`
  /// extension files, so a type split by role is scanned whole.
  private static let wireSources = [
    "Sources/BBPrivateAPI/PrivateAPIClient.swift",
    "Sources/BBPrivateAPI/HelperEventDecoder.swift",
    "Sources/BBPrivateAPI/PrivateAPITransport.swift",
    "Helper/BlueBubblesHelper/EventObservation.swift",
    "Helper/BlueBubblesFaceTimeHelper/FaceTimeDispatch.swift",
    "Helper/BlueBubblesFaceTimeHelper/FaceTimeHelperBridge.swift",
    "Helper/HelperShared/HelperSocketClient.swift",
    "Helper/HelperShared/HelperEventEmitter.swift",
    "Helper/HelperShared/HelperRoute.swift",
    // The contract codecs: both sides' encoding and decoding of each request and reply type.
    "Helper/BBPrivateAPIContract/Requests.swift",
    "Helper/BBPrivateAPIContract/Replies.swift",
    "Helper/BBPrivateAPIContract/HelperEvents.swift",
    "Helper/BBPrivateAPIContract/HelperRequest.swift",
    "Helper/BBPrivateAPIContract/HelperProtocol.swift",
    "Helper/BBPrivateAPIContract/WireCodec.swift",
    "Helper/BBPrivateAPIContract/WireCodecs.swift",
  ]

  /// The Messages dispatch is found rather than listed, so a file split off it later is
  /// scanned without anyone remembering to add it here.
  private static func dispatchSources() throws -> [SourceFile] {
    try SourceScanner.files(under: ["Helper/BlueBubblesHelper"], recursive: false)
      .filter { $0.name.hasPrefix("HelperDispatch") }
  }

  /// Both dispatches and the client hand typed values across; only the contract touches the
  /// payload. A dispatch that read `request.data` itself or built a reply object, or a client
  /// method that built a `.object([...])` payload or read a reply field, would be a second
  /// spelling of a request or a reply the round-trip test cannot see.
  @Test("No request payload is built or read outside the contract")
  func requestsLiveInTheContract() throws {
    let dispatch =
      try Self.dispatchSources()
      + SourceScanner.family("Helper/BlueBubblesFaceTimeHelper/FaceTimeDispatch.swift")
    #expect(dispatch.count >= 2, "the dispatch files were not found")
    let readsPayload = SourceScanner.offenses(in: dispatch) { _, line in
      let code = line.code
      return code.contains("request.data?") || code.contains("request.data[")
        || code.contains("WireReader(") || code.contains(".stringValue")
        || code.contains(".arrayValue") || code.contains(".intValue")
        || code.contains(".boolValue") || code.contains(".doubleValue")
        || code.contains("WireObject(") || code.contains(": WireObject =")
    }
    #expect(readsPayload.isEmpty, Self.requestsInTheContract.comment(readsPayload))

    let client = try SourceScanner.family("Sources/BBPrivateAPI/PrivateAPIClient.swift")
    let buildsPayload = SourceScanner.offenses(in: client) { _, line in
      let code = line.code
      return code.contains("data: .object(") || code.contains("WireJSON.object(")
        || code.contains("data: .emptyObject") || code.contains("WireReader(")
        || code.contains(".stringValue") || code.contains(".boolValue")
        || code.contains(".intValue") || code.contains(".arrayValue")
    }
    #expect(buildsPayload.isEmpty, Self.requestsInTheContract.comment(buildsPayload))
  }

  /// `WireKey` is the field vocabulary the way the action enums are the command vocabulary,
  /// and for the same reason: a key spelled as a literal on one side compiles against
  /// nothing on the other. The string subscript and the string-keyed `object` case still
  /// exist: the frame decoder needs them, and tests that spell the wire out on purpose use
  /// them, so this is what keeps production code off them.
  ///
  /// Two shapes are caught: a dictionary-literal key (`"chatGuid": …`) and a subscript
  /// (`["chatGuid"]`). Comments are skipped, because the file headers quote the wire
  /// when explaining it, and so are log calls, whose `metadata:` dictionary is keyed for
  /// the log reader rather than the helper.
  @Test("No wire key is spelled as a literal on either side of the socket")
  func wireKeysAreTyped() throws {
    let literalKey = try SourceScanner.regex(#""[A-Za-z_][A-Za-z0-9_]*"\s*:"#)
    let subscriptKey = try SourceScanner.regex(#"\["[A-Za-z_][A-Za-z0-9_]*"\]"#)

    let dispatch = try Self.dispatchSources()
    #expect(!dispatch.isEmpty, "the dispatch files were not found")
    let files = try Self.wireSources.flatMap(SourceScanner.family) + dispatch
    let offenses = SourceScanner.offenses(in: files) { _, line in
      let code = line.code
      guard !code.contains("metadata:") else { return false }
      return code.contains(literalKey) || code.contains(subscriptKey)
    }
    #expect(offenses.isEmpty, Self.typedKeys.comment(offenses))
  }
}
