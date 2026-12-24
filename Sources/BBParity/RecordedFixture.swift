//  RecordedFixture
//  One recorded request/response pair, and the corpus of them.
//
//  The corpus under `Fixtures/http` is written by `Tools/conformance-recorder`. This
//  type is the decode half, and the only thing besides the recorder that pins its format;
//  `FixtureReplay` is the drive half.
//
//  See `docs/TESTING.md` § "The parity harness".

import Foundation

/// A recorded HTTP exchange.
///
/// Decoded by hand rather than through `Codable`, because the body is a tagged union whose
/// `value` is arbitrary JSON, and arbitrary JSON is exactly what `Codable` cannot hold
/// without a second `JSONValue`-shaped type that this module would then have to keep in step
/// with `BBCore`'s.
package struct RecordedFixture: Sendable {

  package enum Body: Sendable, Equatable {
    case empty
    case json(String)  // Re-encoded, because `[String: Any]` is not Sendable.
    case text(String)
    /// The recorder stores a length and a digest for binary responses, never the bytes.
    case binary(byteLength: Int, sha256: String)

    /// The JSON object, decoded fresh. Nil for every other kind.
    package var jsonObject: [String: Any]? {
      guard case .json(let encoded) = self else { return nil }
      return (try? JSONSerialization.jsonObject(with: Data(encoded.utf8))) as? [String: Any]
    }
  }

  package struct Request: Sendable {
    package let method: String
    /// As recorded, including the query string, whose `password` the recorder redacted.
    package let path: String
    package let headers: [String: String]
    package let body: Body

    /// The path with no query string.
    package var routePath: String {
      String(path.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false)[0])
    }

    /// The query string with the redacted password removed.
    ///
    /// The recorder writes `password=__REDACTED__`, which would authenticate against
    /// nothing. The replay supplies the server-under-test's own credential instead, and
    /// leaving the placeholder in would produce a corpus-wide 401 that looks like an auth
    /// regression rather than a harness detail.
    package var queryItemsWithoutPassword: [URLQueryItem] {
      let parts = path.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false)
      guard parts.count == 2 else { return [] }
      return (URLComponents(string: "?" + parts[1])?.queryItems ?? [])
        .filter { $0.name != "password" }
    }
  }

  package struct Response: Sendable {
    package let status: Int
    package let body: Body
  }

  /// The file's basename, which is how every report names it.
  package let name: String
  package let request: Request
  package let response: Response

  /// Which server answered, as the file's `recordedFrom` says.
  ///
  /// This is not a curiosity. A fixture recorded from the Swift server is a photograph of the
  /// candidate, and replaying it proves only that the server still agrees with itself, so
  /// the replay must be able to tell the two apart, and `CorpusProvenanceTests` must be able
  /// to fail when a v1 route's only reference is one of these.
  ///
  /// Read from the file, never inferred from a header: the recorder writes it from its
  /// required `--from`, and refuses a response whose own `server` header contradicts that.
  /// A file without it is malformed, so a fixture added by hand cannot pass as either.
  package enum RecordedFrom: String, Sendable {
    case node
    case swift
  }

  package let recordedFrom: RecordedFrom

  package var isV1: Bool { request.routePath.hasPrefix("/api/v1/") }

  /// The same fixture, asking about a different entity.
  ///
  /// A recorded single-entity request names a GUID from the Mac it was recorded on, and the
  /// replay runs against a synthetic database of three chats and seven messages, so
  /// `GET /message/<a real Mac's GUID>` is a 404 here against the reference's 200. The diff
  /// then compares two ERROR envelopes and the entity shape — the whole point of the fixture
  /// — is never looked at. Six fixtures sat in the baseline for exactly this, including both
  /// recordings of `GET /message/:guid`.
  ///
  /// Substituting an identifier that DOES exist is sound because the response shape does not
  /// depend on which row was found: the same serializer runs either way. The VALUES cannot
  /// agree and are not asked to — `.shape` drops them — so what this recovers is precisely
  /// the part the diff can still judge.
  ///
  /// Deliberately a path rewrite rather than a fixture edit: the recorded file stays the
  /// reference's own answer, and the substitution is visible at the call site as a decision
  /// rather than baked into the corpus.
  package func asking(about path: String) -> RecordedFixture {
    let query = self.path.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false)
    let rewritten = query.count == 2 ? "\(path)?\(query[1])" : path
    return RecordedFixture(
      name: name,
      request: Request(
        method: request.method, path: rewritten,
        headers: request.headers, body: request.body),
      response: response,
      recordedFrom: recordedFrom
    )
  }

  /// The recorded path, so a caller can key a substitution off it.
  private var path: String { request.path }
}

extension RecordedFixture {

  /// Decodes one recorded file.
  package static func load(from url: URL) throws -> RecordedFixture {
    let data = try Data(contentsOf: url)
    guard
      let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
      let request = root["request"] as? [String: Any],
      let response = root["response"] as? [String: Any],
      let method = request["method"] as? String,
      let path = request["path"] as? String,
      let status = response["status"] as? Int
    else {
      throw CorpusError.malformed(url.lastPathComponent)
    }
    let source = root["recordedFrom"] as? String
    guard let recordedFrom = source.flatMap(RecordedFrom.init(rawValue:)) else {
      throw CorpusError.unknownSource(source ?? "nothing", url.lastPathComponent)
    }

    return RecordedFixture(
      name: url.lastPathComponent,
      request: Request(
        method: method,
        path: path,
        headers: lowercasedHeaders(request["headers"]),
        body: try body(from: request["body"], in: url.lastPathComponent)
      ),
      response: Response(
        status: status,
        body: try body(from: response["body"], in: url.lastPathComponent)
      ),
      recordedFrom: recordedFrom
    )
  }

  /// Every fixture in a directory, ordered by name so a report is stable across runs.
  package static func loadAll(from directory: URL) throws -> [RecordedFixture] {
    let files = try FileManager.default
      .contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
      .filter { $0.pathExtension == "json" }
      .sorted { $0.lastPathComponent < $1.lastPathComponent }
    return try files.map(load(from:))
  }

  private static func lowercasedHeaders(_ raw: Any?) -> [String: String] {
    guard let dictionary = raw as? [String: Any] else { return [:] }
    var result: [String: String] = [:]
    for (key, value) in dictionary {
      result[key.lowercased()] = String(describing: value)
    }
    return result
  }

  private static func body(from raw: Any?, in file: String) throws -> Body {
    guard let object = raw as? [String: Any], let kind = object["kind"] as? String else {
      return .empty
    }
    switch kind {
    case "empty":
      return .empty
    case "json":
      let value = object["value"] ?? [:]
      let encoded = try JSONSerialization.data(
        withJSONObject: value, options: [.fragmentsAllowed]
      )
      return .json(String(decoding: encoded, as: UTF8.self))
    case "text":
      return .text(object["value"] as? String ?? "")
    case "binary":
      return .binary(
        byteLength: object["byteLength"] as? Int ?? 0,
        sha256: object["sha256"] as? String ?? ""
      )
    default:
      throw CorpusError.unknownBodyKind(kind, file)
    }
  }

  package enum CorpusError: Error, CustomStringConvertible {
    case malformed(String)
    case unknownBodyKind(String, String)
    /// `recordedFrom` is missing or names neither server.
    case unknownSource(String, String)

    package var description: String {
      switch self {
      case .malformed(let file): "\(file) is not a recorded fixture"
      case .unknownBodyKind(let kind, let file): "\(file) has an unknown body kind '\(kind)'"
      case .unknownSource(let source, let file):
        "\(file) says it was recorded from \(source); `recordedFrom` must be node or swift"
      }
    }
  }
}
