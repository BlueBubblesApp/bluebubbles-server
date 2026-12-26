//  SuccessMessageTests
//  The envelope's `message` strings are the reference's, character for character.
//
//  `SuccessMessages.byHandler` is data transcribed out of another codebase: about fifty
//  strings spread across seventeen router files, none of them remarkable on its own. A typo
//  in one is invisible everywhere it matters. The shape is right, the type is right, the key
//  is right, and the parity diff compares keys and types, so `"Ping recieved!"` would pass
//  every other check this project has and reach every client that has ever talked to a
//  BlueBubbles server.
//
//  This suite is the independent transcription that three separate comments claimed existed.
//  It did not: `SuccessMessages.swift`, `SuccessMessageKeyTests.swift` and `docs/TESTING.md`
//  each said a `SuccessMessageTests` checked the strings, and no such file was ever written.
//  The key test's own scope was narrowed on the strength of that claim, so between them the
//  strings had no check at all.
//
//  **The reference is frozen, not remembered.** The strings were extracted mechanically from
//  the Node reference's v1 routers into `Tests/CompatibilityTests/Fixtures/node-success-messages.json`
//  alongside `node-route-table.json` and `node-validation-rules.json`, so this suite stays an
//  independent check against the frozen v1 contract without keeping the legacy Electron tree
//  checked out beside the Swift server.
//
//  What it asserts, and what it does not
//  ------------------------------------
//  FORWARD: every string this server sends is one the reference sends. That is the direction
//  that matters, because a string we invented is a divergence a client sees.
//
//  It does NOT assert the reverse, that every reference string appears here. A missing entry
//  degrades the route to `"Success"`, which is a real bug, but it is one `SuccessMessageKeyTests`
//  and the fixture replay are positioned to catch, and the reverse direction cannot be
//  asserted cleanly: the reference also carries conditional strings its handlers choose
//  between at runtime (`GET /backup/theme` answers "No theme found!" when `?name=` names
//  nothing and "Successfully fetched theme(s)!" otherwise), and those deliberately live on
//  the handler here rather than in the table.
//
//  NO REAL ADDRESSES; see CONTRIBUTING.md.

import BBHTTPAPI
import BBOpenAPI
import BBTestCore
import Foundation
import Testing

@Suite("Success message strings")
struct SuccessMessageTests {

  static let referenceMessages = PolicyRule(
    rule: "Every v1 envelope `message` this server sends is one the reference's routers pass to "
      + "`new Success(…)`, character for character.",
    fix: "Transcribe the string from the reference router that serves the route, or move the "
      + "route out of v1 if the reference has no such route.",
    home: #"AGENTS.md, "Client compatibility outranks everything""#)

  private struct Snapshot: Decodable {
    let messages: [String]
  }

  /// The frozen v1 reference message snapshot, relative to the repository root.
  private static let snapshotPath = "Tests/CompatibilityTests/Fixtures/node-success-messages.json"

  /// The snapshot URL, for the messages that say where it was looked for.
  private static var snapshotURL: URL { Repository.url(snapshotPath) }

  /// Every string the reference passes to `new Success(…)`, loaded from the frozen snapshot.
  private static func referenceStrings() throws -> Set<String> {
    let data = try Data(contentsOf: snapshotURL)
    let snapshot = try JSONDecoder().decode(Snapshot.self, from: data)
    return Set(snapshot.messages)
  }

  @Test("The reference snapshot is present and was actually read")
  func referenceIsReadable() throws {
    #expect(
      FileManager.default.fileExists(atPath: Self.snapshotURL.path),
      """
      the reference message snapshot is not at \(Self.snapshotURL.path). This suite checks our \
      strings against theirs; without that snapshot it checks nothing, and a silent skip here \
      is the failure mode it was written to end.
      """)
    let strings = try Self.referenceStrings()
    // Measured: the seventeen routers carried 49 distinct static success strings. A floor
    // catches a truncated or unreadable snapshot.
    #expect(
      strings.count >= 40,
      "the snapshot held only \(strings.count) success strings; it has been truncated"
    )
  }

  @Test("Every string this server sends is one the reference sends")
  func tableMatchesTheReference() throws {
    let reference = try Self.referenceStrings()

    // v1 ONLY. The table also carries the additive routes, whose messages are this server's
    // own because the reference has no such route to transcribe from: polls, app messages,
    // stickers, Send Later, scheduled messages, the webhook update. Holding those against
    // the reference would demand a string that cannot exist.
    let v1Handlers = Set(
      RouteCatalog.routes.filter { $0.group.apiVersion == 1 }.map(\.route.handlerID))

    var offenders: [String] = []
    var checked = 0
    for (handler, message) in SuccessMessages.byHandler.sorted(by: {
      $0.key.rawValue < $1.key.rawValue
    }) {
      guard v1Handlers.contains(handler) else { continue }
      checked += 1
      guard !reference.contains(message) else { continue }
      offenders.append("\(handler.rawValue): \"\(message)\"")
    }
    #expect(
      checked >= 30,
      "only \(checked) v1 entries were checked; the catalog lookup has stopped matching")
    #expect(offenders.isEmpty, Self.referenceMessages.comment(offenders))
  }
}
