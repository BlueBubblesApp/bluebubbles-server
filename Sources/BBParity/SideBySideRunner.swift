//  SideBySideRunner
//  Drives two servers with identical requests and diffs the answers.
//
//  The last check before cutover: both servers against the same Mac, same messages, same
//  questions. Recorded fixtures prove the Swift server matches what the Node server said at
//  recording time; this proves it matches what the Node server says NOW, against the same
//  live database.
//
//  See `docs/TESTING.md`.

import Foundation

package struct ServerEndpoint: Sendable {
  package let baseURL: String
  package let password: String

  package init(baseURL: String, password: String) {
    // Trailing slashes would produce `//api/v1/...`, which some routers accept and
    // others 404, an asymmetry that would look like a real difference.
    self.baseURL = baseURL.hasSuffix("/") ? String(baseURL.dropLast()) : baseURL
    self.password = password
  }
}

package struct ComparisonResult: Sendable {
  package let id: String
  package let referenceStatus: Int
  package let candidateStatus: Int
  package let differences: [Difference]
  package let error: String?

  package var isMatch: Bool {
    error == nil && referenceStatus == candidateStatus && differences.isEmpty
  }
}

package struct SideBySideRunner: Sendable {

  private let reference: ServerEndpoint
  private let candidate: ServerEndpoint
  private let session: URLSession

  package init(reference: ServerEndpoint, candidate: ServerEndpoint) {
    self.reference = reference
    self.candidate = candidate

    let configuration = URLSessionConfiguration.ephemeral
    configuration.timeoutIntervalForRequest = 30
    // No caching. A cached answer from one server compared against a live answer from
    // the other is not a comparison at all.
    configuration.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
    self.session = URLSession(configuration: configuration)
  }

  package func run(_ requests: [CorpusRequest]) async -> [ComparisonResult] {
    var results: [ComparisonResult] = []
    for request in requests {
      results.append(await compare(request))
    }
    return results
  }

  private func compare(_ request: CorpusRequest) async -> ComparisonResult {
    do {
      // Sequential, not concurrent. Both servers read the same live chat.db, and a
      // message arriving between two parallel requests would show up as a difference
      // in counts that is real but meaningless. Back to back is as close as this can
      // get, and the volatile-field rules absorb the rest.
      let left = try await fetch(request, from: reference)
      let right = try await fetch(request, from: candidate)

      return ComparisonResult(
        id: request.id,
        referenceStatus: left.status,
        candidateStatus: right.status,
        differences: ResponseDiff.compare(expected: left.json, actual: right.json),
        error: nil
      )
    } catch {
      return ComparisonResult(
        id: request.id, referenceStatus: 0, candidateStatus: 0,
        differences: [], error: String(describing: error)
      )
    }
  }

  private func fetch(
    _ request: CorpusRequest,
    from endpoint: ServerEndpoint
  ) async throws -> (status: Int, json: [String: Any]) {
    let (status, data) = try await ParityRequest(request).send(
      to: endpoint.baseURL, password: endpoint.password, session: session)

    // A non-JSON body is reported as one difference rather than throwing: an HTML error
    // page from a proxy in front of one server is a finding, not a crash.
    let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    return (status, object ?? ["__nonJSONBody": String(data: data, encoding: .utf8) ?? "<binary>"])
  }
}

extension Array where Element == ComparisonResult {

  /// A readable report. Matches are one line; differences are listed in full, because the
  /// moment this output matters is the moment something disagrees.
  ///
  /// - Parameter scope: Under `.failuresOnly`, only failures are listed, but the SUMMARY
  ///   still counts every result. Filtering the array before calling this would produce
  ///   "0/1 endpoints match" for a run where eighteen of nineteen matched, which reads as
  ///   total failure and is the opposite of what happened.
  package func report(_ scope: ReportScope = .everything) -> String {
    var lines: [String] = []
    let matched = filter(\.isMatch).count

    for result in self where scope == .everything || !result.isMatch {
      if let error = result.error {
        lines.append("✗ \(result.id): request failed: \(error)")
        continue
      }
      if result.referenceStatus != result.candidateStatus {
        lines.append(
          "✗ \(result.id): status \(result.referenceStatus) vs \(result.candidateStatus)"
        )
      }
      if result.differences.isEmpty {
        if result.referenceStatus == result.candidateStatus {
          lines.append("✓ \(result.id) (\(result.referenceStatus))")
        }
      } else {
        lines.append("✗ \(result.id): \(result.differences.count) difference(s):")
        for difference in result.differences.prefix(25) {
          lines.append("    \(difference)")
        }
        if result.differences.count > 25 {
          lines.append("    … and \(result.differences.count - 25) more")
        }
      }
    }

    lines.append("")
    lines.append("\(matched)/\(count) endpoints match.")
    return lines.joined(separator: "\n")
  }

  package var allMatch: Bool { allSatisfy(\.isMatch) }
}

/// Which results a parity report lists. The summary counts every result either way.
package enum ReportScope: Sendable, Equatable {
  case failuresOnly
  case everything
}
