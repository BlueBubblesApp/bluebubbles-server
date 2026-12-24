//  ResponseDiff
//  The strict two-way diff, shared by the fixture harness and the live side-by-side runner.
//
//  Extracted into a library because Phase 12 needs it twice: `Tests/CompatibilityTests` replays
//  recorded fixtures, and `bb-parity` drives two live servers. Two copies of a comparison
//  this specific would drift, and the drift would be invisible: a live run reporting "no
//  differences" because its copy stopped checking something the fixture copy still checks.
//
//  **Both directions, for two different reasons.** A MISSING key is the compatibility break:
//  every field the reference sends has to be in ours. An ADDED key is tolerable to a client,
//  and is reported anyway as a drift check, so a field that replaced another cannot pass as an
//  addition; one we chose is declared in `acceptedDifferences`.
//
//  See `docs/agents/decisions/compatibility.md`.

import Foundation

/// Fields that legitimately vary between two runs of the same request.
///
/// Compared for PRESENCE and TYPE, not value. A timestamp that differs between two servers
/// asked the same question at different moments is not a compatibility break; a timestamp
/// that vanished, or turned into a string, is.
/// Fields compared by PRESENCE and TYPE rather than by value.
///
/// Keep this list as short as it can be. Every entry is a value nobody is checking, and the
/// blind spot is real: an entry for `os_version` would let `"Version 26.5.2 (Build 25F84)"`
/// pass against the reference's `"26.5.2"`, because both are strings.
///
/// The test for membership is "could these two servers legitimately disagree while both being
/// correct?", and the parity harness runs BOTH SERVERS ON ONE MAC, which rules out most
/// candidates. `computer_id`, `os_version` and the interface lists describe the machine, so
/// they must match exactly and are not here.
package let volatileFields: Set<String> = [
  // Timestamps: the two servers read different rows and answer at different instants.
  "created", "updated", "dateCreated", "dateRead", "dateDelivered", "datePlayed",
  "dateEdited", "dateRetracted", "timeExpressiveSendPlayed",
  // A live sntp measurement. Two consecutive calls disagree.
  "macos_time_sync",
  // Genuinely different by construction: a dev build against a release, and two servers
  // deliberately configured onto different ports and connection methods.
  "server_version", "proxy_service", "server_address",
]

/// Differences that are REAL, understood, and deliberate.
///
/// Separate from `volatileFields` on purpose. Volatile means "nobody can predict this value";
/// this means "we know exactly what the difference is and we chose it". Collapsing the two
/// would let a decision hide among the noise.
///
/// Each entry has to say what the difference IS, so that reading this list is enough to judge
/// whether the decision still holds.
///
/// **The key is a PATH, not a field name, and that distinction is the point.** A bare leaf
/// name, matched against whatever key the diff happens to be looking at, at any depth of any
/// response, makes `install` for the one object on `GET /server/update/check` also accept an
/// `install` key appearing on a message, on a chat, on a handle, inside an attachment, on
/// every route in the API. An exception written for one field on one route silently becomes
/// a hole across the whole surface, and nothing in the entry says so.
///
/// A key is the full path the diff reports, with array indices erased: `data.local_ipv6s`
/// accepts that field on the server-info envelope and nowhere else. A field that genuinely
/// IS everywhere, because it comes from a serializer that many routes embed, is written
/// `**.name` and says so out loud. The default is narrow; breadth is declared.
package let acceptedDifferences: [String: String] = [

  // The reference publishes link-local IPv6 (`fe80::…`) because Node's `internal` flag does
  // not catch it. A bare link-local address cannot be dialed without a zone index, and this
  // field feeds the "how do I reach my server" setup screen, so publishing them is noise a
  // client cannot act on. Confirmed as a deliberate keep.
  "data.local_ipv6s": "link-local addresses are dropped; the reference publishes them",

  // `GET /server/info`: which API versions this server serves, and its own build version, so
  // a client can tell it from the Electron server without reading `server_version`, which is
  // a feature level pinned to an Electron release. See `ServerVersion.identification`.
  "data.api_versions": "the API versions served; the reference serves v1 only and says nothing",
  "data.server_build_version":
    "this build's own version; `server_version` is the v1 feature level, not this",

  // An emoji tapback's emoji. The reference serializes the row without it, so a client saw
  // `associatedMessageType: "2006"` and nothing else; present only on rows that have one.
  "**.associatedMessageEmoji":
    "the emoji of an emoji tapback; the reference never read the column",

  // Send Later. Present only on scheduled rows; without them a scheduled message looks sent.
  "**.scheduleType": "Send Later state; the reference never read the column",
  "**.scheduleState": "Send Later state; the reference never read the column",

  // `GET /webhook`, and the create/update responses. Whether delivery may follow a 3xx.
  // Per-target, because the URL is the whole of what an operator approved and `URLSession`
  // follows redirects by default. The reference has no such column and no such behavior to
  // report; a client that does not know the key ignores it.
  "**.followRedirects": "the webhook's redirect policy; the reference has no such setting",
  // The same three responses. Whether deliveries are HMAC-signed; never the secret.
  "**.hasSigningSecret": "whether the webhook signs its deliveries; the reference has no signing",

  // Every chat object outside a notification, from the shared serializer. A client restoring
  // read state after a sync has no other way to learn it: `chat-read-status-changed` is only
  // for a client connected when the read happened. That event carries it too, on every sink
  // and FCM included, so a push says when the chat was read; null on `read: false`.
  "**.lastReadMessageTimestamp":
    "when the chat was last read; the reference reads the column and never sends it",

  // `GET /server/update/check`. What the app is doing about an update it already found
  // (downloading, scheduled for the install hour, installing), so a client that asked for
  // the install sees progress rather than "available" again. Null when nothing is pending.
  // The reference had no updater state to report.
  "data.install": "pending-install state on the update check; the reference had none",

  // Every message object that is an iMessage-app balloon (Game Pigeon, Polls, any
  // `MSMessageExtensionBalloonPlugin` row), from the one projection
  // `MessageReader.withAppPayload` makes. On reads only for `?with=appPayload`; always on
  // the socket's full event payload and the send reply, never on a notification. It is the
  // archive in `payloadData`, decoded, so a client need not walk an NSKeyedArchiver graph to
  // find the session and the URL an app such as Game Pigeon is opened with.
  "**.appPayload": "an app balloon's payload, decoded; the reference sends only the raw archive",

  // Every attachment object outside a notification that is a sticker placed on a message part,
  // from `AttachmentSerializer`. The geometry in `sticker_user_info`, under the names
  // `message/sticker` takes it, so a client can draw a received sticker where it was dropped.
  "**.stickerPlacement": "a placed sticker's position; the reference never read the column",
]

/// The FIELD names in `acceptedDifferences`, without their paths.
///
/// For the checks that ask "is this added field declared anywhere?" rather than "is it
/// accepted here?". `SendShapeTests` is the caller: it compares two field sets and has no
/// path to match against.
package let acceptedFieldNames: Set<String> = Set(
  acceptedDifferences.keys.map { key in
    String(key.split(separator: ".").last ?? "")
  })

package struct Difference: Sendable, Equatable, CustomStringConvertible {
  package enum Kind: String, Sendable {
    case missingKey = "missing"
    case unexpectedKey = "unexpected"
    case valueDiffers = "value"
    case typeDiffers = "type"
    case arrayLength = "length"
    /// One side had no elements, so what is inside them was never checked. A gap in
    /// coverage, reported rather than scored as agreement.
    case notCompared = "unverified"
  }

  package let kind: Kind
  package let path: String
  package let detail: String

  package var description: String {
    detail.isEmpty ? "\(kind.rawValue) at \(path)" : "\(kind.rawValue) at \(path): \(detail)"
  }
}

/// How hard the diff compares.
///
/// `.strict` is the original and the one that means the most: two servers, one Mac, one
/// database, so every value should agree and any that does not is a finding.
///
/// `.shape` exists because the recorded corpus cannot be replayed that way. The fixtures were
/// captured against a real Mac holding real conversations; a replay runs against a synthetic
/// `chat.db` with seven messages in it. Every count, GUID, address and body text differs by
/// construction, and comparing them would produce a wall of noise with the real findings
/// buried in it.
///
/// So `.shape` drops scalar VALUES and keeps everything that is actually the contract: which
/// keys exist, what type each one is, and the handful of literals that are themselves the
/// contract: the envelope's `status` and `error.type`. Those are what a client branches on
/// before it looks at anyone's data. The envelope's `message` and `error.message` are
/// present-and-a-string in BOTH modes; see `wordingPaths`.
package enum DiffMode: Sendable {
  case strict
  case shape

  /// Keys whose literal value is part of the contract even in `.shape`.
  ///
  /// `status` and `error.type` are the contract: a client branches on both.
  static let contractualScalars: Set<String> = ["status", "type"]

  /// The envelope's human-readable strings, by PATH: compared for presence and for being a
  /// string, never for their words, in either mode.
  ///
  /// v1 is frozen in its structure, not its prose: these may be reworded or made more
  /// specific to the request (`docs/agents/decisions/compatibility.md`, "Messages are ours to word").
  /// Still required, and still a string: a client reads the key, and `null` or a number in
  /// its place is a break even though `.shape` lets a null pass anywhere else.
  ///
  /// Paths rather than key names, because the rule is about the ENVELOPE. A field called
  /// `message` inside `data` (a scheduled message's text) is content, and content values
  /// are compared as strictly as ever.
  static let wordingPaths: Set<String> = ["message", "error.message"]
}

package enum ResponseDiff {

  /// Compares two decoded JSON objects.
  ///
  /// - Parameter expected: The reference: a recorded fixture, or the Node server's answer.
  /// - Parameter actual: The Swift server's answer.
  package static func compare(
    expected: [String: Any],
    actual: [String: Any],
    path: String = "",
    mode: DiffMode = .strict,
    ignoring ignored: Set<String> = volatileFields,
    accepting accepted: [String: String] = acceptedDifferences
  ) -> [Difference] {
    var differences = keySetDifferences(
      expected: expected, actual: actual, path: path, accepting: accepted)

    for key in Set(expected.keys).intersection(actual.keys).sorted() {
      let childPath = "\(path)\(key)"
      let lhs = expected[key]!
      let rhs = actual[key]!

      // A difference we already understand and chose. Skipped entirely rather than
      // type-checked: the shapes legitimately differ (an empty array against a
      // populated one), which is the whole point of the entry.
      if isAccepted(childPath, by: accepted) { continue }

      if ignored.contains(key) {
        // Still type-checked. A volatile field that changed from a number to a
        // string, or to null, IS a break: only its value is allowed to move.
        if !sameShape(lhs, rhs) {
          differences.append(
            .init(
              kind: .typeDiffers, path: childPath,
              detail: "\(typeName(lhs)) vs \(typeName(rhs))"
            ))
        }
        continue
      }

      switch (lhs, rhs) {
      case (let left as [String: Any], let right as [String: Any]):
        differences.append(
          contentsOf: compare(
            expected: left, actual: right, path: "\(childPath).",
            mode: mode, ignoring: ignored, accepting: accepted
          ))

      case (let left as [Any], let right as [Any]):
        differences.append(
          contentsOf: compareArrays(
            left, right, at: childPath, mode: mode, ignoring: ignored, accepting: accepted))

      default:
        if let difference = scalarDifference(lhs, rhs, at: childPath, mode: mode, key: key) {
          differences.append(difference)
        }
      }
    }

    return differences
  }

  /// The keys one side has and the other does not.
  private static func keySetDifferences(
    expected: [String: Any], actual: [String: Any], path: String,
    accepting accepted: [String: String]
  ) -> [Difference] {
    var differences: [Difference] = []
    let expectedKeys = Set(expected.keys)
    let actualKeys = Set(actual.keys)

    // MISSING is the one that matters. The requirement this harness exists to enforce is
    // that every field the reference sends is present here; an extra field of ours is
    // tolerable, and clients ignore what they do not know.
    for key in expectedKeys.subtracting(actualKeys).sorted() {
      differences.append(.init(kind: .missingKey, path: "\(path)\(key)", detail: ""))
    }
    // UNEXPECTED is still reported, because one-way the diff stops being a drift check: a
    // field that REPLACED another, or an internal value that leaked into a response, both
    // look like an addition plus a removal and only the removal half would be caught.
    //
    // An addition we CHOSE is declared in `acceptedDifferences` and skipped here: here,
    // not only in the value check, or declaring an added key would do nothing.
    for key in actualKeys.subtracting(expectedKeys).sorted()
    where !isAccepted("\(path)\(key)", by: accepted) {
      differences.append(.init(kind: .unexpectedKey, path: "\(path)\(key)", detail: ""))
    }
    return differences
  }

  /// Two arrays at one path: their lengths, whether either side could be seen, and each
  /// pair of elements in order.
  private static func compareArrays(
    _ left: [Any], _ right: [Any], at childPath: String, mode: DiffMode,
    ignoring ignored: Set<String>, accepting accepted: [String: String]
  ) -> [Difference] {
    var differences: [Difference] = []
    // The length is reported and then the elements are compared ANYWAY.
    //
    // Stopping at the length would hide everything inside the array behind a number that
    // reads like an environment difference: on `contact`, an added key, two dropped
    // keys, a missing nested `id` and a null `displayName` all behind "552 vs 587".
    // Two servers holding identical data is the rare case, not the common one: a
    // length mismatch must never suppress what is inside the array.
    if left.count != right.count, mode == .strict {
      differences.append(
        .init(
          kind: .arrayLength, path: childPath,
          detail: "\(left.count) vs \(right.count)"
        ))
    }
    // One side empty means the element shape is UNVERIFIED, not equal. Reported as
    // its own kind so a replay can count what it could not see instead of scoring it
    // as a pass: the failure this whole harness exists to prevent is a check that
    // silently stops checking.
    if left.isEmpty != right.isEmpty {
      differences.append(
        .init(
          kind: .notCompared, path: childPath,
          detail: left.isEmpty
            ? "reference is empty; \(right.count) here" : "\(left.count) expected; empty here"
        ))
    }
    for (index, pair) in zip(left, right).enumerated() {
      if let leftObject = pair.0 as? [String: Any],
        let rightObject = pair.1 as? [String: Any]
      {
        differences.append(
          contentsOf: compare(
            expected: leftObject, actual: rightObject,
            path: "\(childPath)[\(index)].",
            mode: mode, ignoring: ignored, accepting: accepted
          ))
      } else if let difference = scalarDifference(
        pair.0, pair.1, at: "\(childPath)[\(index)]", mode: mode
      ) {
        differences.append(difference)
      }
    }
    return differences
  }

  /// Whether a reported path is one of the differences we chose.
  ///
  /// The path is normalized first: `data.messages[3].scheduleType` and
  /// `data.messages[7].scheduleType` are the same declaration, so the index is erased before
  /// matching. A `**.` pattern matches the last segment anywhere, which is what a field
  /// carried by a serializer many routes embed needs; anything else must match the whole
  /// path, which is what a field on one route gets.
  static func isAccepted(_ path: String, by accepted: [String: String]) -> Bool {
    let normalized = normalize(path)
    if accepted[normalized] != nil { return true }
    let leaf = String(normalized.split(separator: ".").last ?? "")
    return !leaf.isEmpty && accepted["**." + leaf] != nil
  }

  /// `data.messages[3].guid` -> `data.messages.guid`.
  static func normalize(_ path: String) -> String {
    var result = ""
    var depth = 0
    for character in path {
      if character == "[" { depth += 1 }
      if depth == 0 { result.append(character) }
      if character == "]" { depth -= 1 }
    }
    return result
  }

  /// One scalar against another, under the active mode.
  ///
  /// Type before value: "number vs string" is a more useful report than `1 vs "1"`, and the
  /// two are genuinely different breaks.
  ///
  /// In `.shape` the value check is dropped for everything but the contract literals, and the
  /// TYPE check is dropped when either side is null. That second exemption is not laxity:
  /// almost every entity field in this API is nullable (`subject`, `groupTitle`,
  /// `associatedMessageType`), so whether one is null is a fact about whose message was read,
  /// not about the response's shape. Asserting it against a different database would fail on
  /// every route while proving nothing.
  static func scalarDifference(
    _ lhs: Any, _ rhs: Any, at path: String, mode: DiffMode, key: String? = nil
  ) -> Difference? {
    if lhs is String, DiffMode.wordingPaths.contains(normalize(path)) {
      // Its words are free; that it is a string is not. Asked of OUR side on its own, so a
      // null cannot slip through as "either side is null" the way it may elsewhere.
      if rhs is String { return nil }
      return .init(
        kind: .typeDiffers, path: path, detail: "\(typeName(lhs)) vs \(typeName(rhs))")
    }

    let nullEither = lhs is NSNull || rhs is NSNull

    if !sameShape(lhs, rhs) {
      if mode == .shape, nullEither { return nil }
      return .init(
        kind: .typeDiffers, path: path, detail: "\(typeName(lhs)) vs \(typeName(rhs))"
      )
    }

    if mode == .shape {
      // The literals a client branches on, and nothing else.
      guard let key, DiffMode.contractualScalars.contains(key) else { return nil }
    }

    guard !equalScalars(lhs, rhs) else { return nil }
    return .init(kind: .valueDiffers, path: path, detail: "\(lhs) vs \(rhs)")
  }

  /// Whether two values are the same JSON kind.
  ///
  /// Bool is checked before number: `NSNumber` erases Bool, so `true` and `1` are the same
  /// object type to Foundation, and treating them as equal would hide a real break: a
  /// client parsing `true` from a field that started returning `1` fails.
  static func sameShape(_ lhs: Any, _ rhs: Any) -> Bool {
    typeName(lhs) == typeName(rhs)
  }

  static func typeName(_ value: Any) -> String {
    switch value {
    case is NSNull: return "null"
    case let number as NSNumber:
      return CFGetTypeID(number) == CFBooleanGetTypeID() ? "bool" : "number"
    case is String: return "string"
    case is [Any]: return "array"
    case is [String: Any]: return "object"
    default: return String(describing: type(of: value))
    }
  }

  static func equalScalars(_ lhs: Any, _ rhs: Any) -> Bool {
    switch (lhs, rhs) {
    case (is NSNull, is NSNull):
      return true
    case (let left as NSNumber, let right as NSNumber):
      return left == right
    case (let left as String, let right as String):
      return left == right
    default:
      return String(describing: lhs) == String(describing: rhs)
    }
  }
}
