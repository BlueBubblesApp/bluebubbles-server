//  LandingHandlers
//  `GET /`: what a request for the server's bare address gets.
//
//  The one route with no credential, so the one an internet-wide scanner reaches, and what it
//  answers is the operator's choice (`Settings.rootPathResponse`). By default it is the
//  router's own 404, the response a path this server does not have gets, so the root says
//  nothing about what is listening. No BlueBubbles client reads it. The page the Electron server
//  served here is not offered; see `RootPathResponse`.
//
//  A custom page is read on every request rather than cached: the route is hit by hand, a few
//  times, usually while someone is editing the file. Every way it cannot be served (unset, not
//  HTML, missing, a directory, a symbolic link, too large) answers the same 404, so the root
//  never tells a stranger that a page was meant to be there.
//
//  Unauthenticated, but behind the access-control stage like every route: a blocked address
//  is refused here too.
//
//  See `docs/agents/api.md`.

import BBHTTPAPI
import BBInterfaces
import BBSettings
import Foundation

package enum LandingHandlers {

  package static func register(
    into registry: inout HandlerRegistry, context: some SettingsProviding
  ) {
    registry.register(.uiIndex) { _ in
      let settings = context.settings
      return try page(
        for: await settings.get(Settings.rootPathResponse),
        customPath: await settings.get(Settings.landingPagePath))
    }
  }

  /// The whole decision, as a function of the two settings, so it is testable without an
  /// `AppContext`. Throws `RouterStatus` for every answer that is not a page.
  static func page(for response: RootPathResponse, customPath: String) throws -> RouteResult {
    switch response {
    case .notFound:
      throw RouterStatus.notFound
    case .forbidden:
      throw RouterStatus.forbidden
    case .customPage:
      let path = customPath.trimmingCharacters(in: .whitespacesAndNewlines)
      guard let data = customPage(at: path) else { throw RouterStatus.notFound }
      // A page that is not UTF-8 is served as its own bytes with no charset asserted, so its
      // `<meta charset>` decides: a header claiming UTF-8 would override that tag.
      guard String(data: data, encoding: .utf8) != nil else {
        return .bytes(data, contentType: "text/html")
      }
      return .bytes(data, contentType: "text/html; charset=utf-8")
    }
  }

  /// The bytes of the page at `path`, or nil when `LandingPageFile` refuses the path or the
  /// file is not a regular file of at most `LandingPageFile.maximumBytes`.
  ///
  /// Opened with `O_NOFOLLOW` and checked through the open descriptor, so a symbolic link is
  /// refused and the file checked is the file read: a check by path and a read by path have a
  /// window between them in which the path can be pointed somewhere else.
  static func customPage(at path: String) -> Data? {
    guard !path.isEmpty, LandingPageFile.refusal(forPath: path) == nil else { return nil }
    let descriptor = open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
    guard descriptor >= 0 else { return nil }
    let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
    var status = stat()
    guard fstat(descriptor, &status) == 0, status.st_mode & S_IFMT == S_IFREG,
      status.st_size <= LandingPageFile.maximumBytes
    else { return nil }
    // `try?`: an unreadable file is the same answer as a missing one, the 404 the caller
    // gives; a read error carries nothing a stranger at the root should be told.
    guard let data = try? handle.read(upToCount: LandingPageFile.maximumBytes + 1),
      data.count <= LandingPageFile.maximumBytes
    else { return nil }
    return data
  }
}
