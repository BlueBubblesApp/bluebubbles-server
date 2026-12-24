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
//  **The reference is read, not remembered.** The strings are scanned out of the reference's
//  v1 router sources at test time, which is the point of calling it independent: a
//  transcription checked against a second transcription proves only that the same person
//  typed the same thing twice. That tree is committed in this repository as the frozen
//  reference, so this needs nothing a checkout does not have.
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

  /// The reference's v1 routers, relative to the repository root.
  private static let routers = "electron/packages/server/src/server/api/http/api/v1/routers"

  /// The reference's router directory, for the messages that say where it was looked for.
  private static var routerDirectory: URL { Repository.url(routers) }

  /// Every string the reference passes to `new Success(…)`.
  ///
  /// Scanned rather than parsed. A TypeScript parser would be the precise tool and is far
  /// more than this needs: the call is always `new Success(ctx, { … message: "…" … })`, and
  /// taking the window between the call and its closing brace catches both the single-line
  /// and wrapped forms the formatter produces.
  private static func referenceStrings() throws -> Set<String> {
    // Read whole: the lexer's idea of a comment is Swift's, not TypeScript's, and a message
    // is matched inside a `new Success(` call rather than wherever it is written.
    let files = try SourceScanner.files(under: [routers], extensions: ["ts"], recursive: false)

    // ALL THREE quote styles. TypeScript takes any of them and the reference uses all
    // three: thirty-six double-quoted, four single-quoted, eleven in backticks.
    //
    // The single-quote case was added after a double-quote-only scan made five strings
    // invisible and reported a correctly transcribed one as a string "no BlueBubbles client
    // has ever received". **Backticks were the same bug, still present**, and they hid four
    // static strings — the two typing routes and the two on delete/leave. The typing pair
    // reached a client as the default "Success" for exactly as long, because this scan is
    // the forward check and the fixture replay denied every helper-backed route.
    //
    // An INTERPOLATED template is deliberately not collected: ``No chat found with GUID:
    // ${chatGuid}`` is not a string this table could hold, and the seven of them belong to
    // handlers that build their own message. `[^`$]` excludes any `$` rather than matching
    // `${` precisely, which is the conservative direction — a static message containing a
    // dollar sign would be missed, and there are none, whereas a loose match would admit a
    // half-interpolated string into the set of strings we are allowed to send.
    let message = try SourceScanner.regex(#"message:\s*(?:"([^"]*)"|'([^']*)'|`([^`$]*)`)"#)
    var found: Set<String> = []
    for file in files {
      let source = file.text
      var index = source.startIndex
      while let call = source.range(of: "new Success(", range: index..<source.endIndex) {
        // The object literal ends at the first `})` after the call; a message never
        // contains one, and neither does anything between it and the call.
        let tail = source[call.upperBound...]
        let end = tail.range(of: "})")?.lowerBound ?? tail.endIndex
        for match in tail[tail.startIndex..<end].matches(of: message) {
          // Whichever alternative matched; the other capture is nil.
          let captured =
            match.output[1].substring ?? match.output[2].substring ?? match.output[3].substring
          if let value = captured {
            found.insert(String(value))
          }
        }
        index = call.upperBound
      }
    }
    return found
  }

  @Test("The reference tree is present and was actually read")
  func referenceIsReadable() throws {
    #expect(
      FileManager.default.fileExists(atPath: Self.routerDirectory.path),
      """
      the reference routers are not at \(Self.routerDirectory.path). This suite checks our \
      strings against theirs; without that tree it checks nothing, and a silent skip here \
      is the failure mode it was written to end.
      """)
    let strings = try Self.referenceStrings()
    // Measured: the seventeen routers carry well over fifty distinct success strings. A
    // floor rather than an exact count, so adding a route to the reference does not fail
    // this, while a scan that stopped matching does.
    #expect(
      strings.count >= 40,
      "the scan found only \(strings.count) success strings in the reference; it has stopped matching"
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
