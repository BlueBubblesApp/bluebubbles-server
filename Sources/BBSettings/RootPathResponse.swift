//  RootPathResponse
//  What `GET /` answers, and what a custom page served there may be.
//
//  The root is the one route that needs no credential, so it is what an internet-wide scanner
//  reaches. A page saying "BlueBubbles Server" tells it what is listening, which software to
//  try and that a Mac with Full Disk Access is behind it. No client reads the root: every
//  request a BlueBubbles client makes goes under `/api/v1`, `/api/v2` or the socket. So the
//  default is `notFound`, which `LandingHandlers` answers with the router's own 404, the
//  same response as a path that does not exist, and the root gives away nothing a random path
//  would not.
//
//  The page the Electron server served is not offered. It answered nobody's question but a
//  person's in a browser checking their tunnel, and that person gets the same answer from
//  `/api/v1/ping`, which needs the password they already have.

import Foundation

/// What a request for the server's bare address gets.
package enum RootPathResponse: String, SettingValue, CaseIterable, Sendable {
  /// The router's own 404: indistinguishable from a path this server does not have.
  case notFound = "not-found"
  /// The router's own 403, with no body.
  case forbidden
  /// The HTML file `landing_page_path` names, under `LandingPageFile`'s rules; a 404 when
  /// that file cannot be served.
  case customPage = "custom-page"

  package static var typeTag: String { "string" }

  package var label: String {
    switch self {
    case .notFound: "Not Found (404)"
    case .forbidden: "Forbidden (403)"
    case .customPage: "Custom Page"
    }
  }
}

/// What a custom landing page may be.
///
/// The page is served to anyone who asks, without a password, by a process that can read the
/// Messages database. A path setting is writable by the config file in the home directory, a
/// stored row and an imported archive, so the rule is what keeps it from naming any other file:
/// an absolute path to an `.html` or `.htm` file. `LandingHandlers` adds what can only be
/// checked when the file is read: a regular file, not a symbolic link, at most
/// `maximumBytes`.
package enum LandingPageFile {

  package static let extensions: Set<String> = ["html", "htm"]

  /// Larger than any landing page, and small enough that no request to the unauthenticated
  /// route makes the server read something large.
  package static let maximumBytes = 1 << 20

  /// Why `path` cannot be a landing page, or nil when it can.
  package static func refusal(forPath path: String) -> String? {
    guard path.hasPrefix("/") else { return "must be an absolute path" }
    let pathExtension = URL(fileURLWithPath: path).pathExtension.lowercased()
    guard extensions.contains(pathExtension) else { return "must be an .html or .htm file" }
    return nil
  }
}
