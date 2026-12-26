//  LandingPageTests
//  `GET /` answers what the operator chose, and by default answers as though nothing were there.
//
//  Two halves. The mounting half runs a real Hummingbird listener, because the property being
//  held is a fact about the wire: the root's 404 is the SAME response as a path the server does
//  not have, which no handler-level test can see. The selection half is a pure function, so
//  each choice and each way a custom file is refused is asserted without an `AppContext`.

import BBAuth
import BBHTTPAPI
import BBSerialization
import BBSettings
import BBTestHTTP
import Foundation
import Hummingbird
import Testing

@testable import BBHandlers
@testable import BBInterfaces

@Suite("Landing page")
struct LandingPageTests {

  // MARK: - Which answer

  @Test("By default the root is not found")
  func defaultIsNotFound() {
    #expect(Settings.rootPathResponse.defaultValue == .notFound)
    #expect(Self.refusal(.notFound, path: "") == 404)
  }

  @Test("Forbidden answers 403")
  func forbidden() {
    #expect(Self.refusal(.forbidden, path: "") == 403)
  }

  /// A path set while the root is not on Custom Page serves nothing: the choice is the
  /// switch, and the path alone is not.
  @Test("A configured page is served only when Custom Page is chosen")
  func pathAloneServesNothing() throws {
    let url = try Self.writeTemporaryFile("<html><body>Mine</body></html>")
    defer { try? FileManager.default.removeItem(at: url) }
    #expect(Self.refusal(.notFound, path: url.path) == 404)
    #expect(Self.refusal(.forbidden, path: url.path) == 403)
  }

  @Test("A custom page is served as HTML")
  func customPageIsServed() throws {
    let custom = "<html><body><h1>My Server</h1></body></html>"
    let url = try Self.writeTemporaryFile(custom)
    defer { try? FileManager.default.removeItem(at: url) }

    let result = try LandingHandlers.page(for: .customPage, customPath: url.path)

    #expect(Self.data(of: result) == Data(custom.utf8))
    #expect(Self.contentType(of: result) == "text/html; charset=utf-8")
  }

  /// A page that is not UTF-8 keeps its bytes and asserts no charset, so its own
  /// `<meta charset>` decides; a `charset=utf-8` header would override that tag.
  @Test("A non-UTF-8 page is served as its own bytes with no charset claimed")
  func nonUTF8KeepsItsBytes() throws {
    // Latin-1 "Café": 0xE9 is a valid Latin-1 é and an invalid UTF-8 sequence.
    var bytes = Data("<html><body>Caf".utf8)
    bytes.append(0xE9)
    bytes.append(contentsOf: Data("</body></html>".utf8))
    let url = try Self.writeTemporaryFile(bytes)
    defer { try? FileManager.default.removeItem(at: url) }

    let result = try LandingHandlers.page(for: .customPage, customPath: url.path)

    #expect(Self.contentType(of: result) == "text/html")
    #expect(Self.data(of: result) == bytes)
  }

  /// Every way a custom page cannot be served answers the same 404 as no page at all, so the
  /// root never tells a stranger that something was meant to be there. Each is also a way the
  /// unauthenticated route could otherwise read a file other than a web page.
  @Test("A custom page that cannot be served is not found, whatever the reason")
  func unservablePagesAreNotFound() throws {
    let directory = FileManager.default.temporaryDirectory
      .appendingPathComponent("bb-landing-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }

    let secret = directory.appendingPathComponent("secret.db")
    try Data("not a page".utf8).write(to: secret)
    let page = directory.appendingPathComponent("page.html")
    try Data("<html></html>".utf8).write(to: page)
    let link = directory.appendingPathComponent("link.html")
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: secret)
    let folder = directory.appendingPathComponent("folder.html")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
    let large = directory.appendingPathComponent("large.html")
    try Data(repeating: 0x20, count: LandingPageFile.maximumBytes + 1).write(to: large)

    let refused = [
      "", "   ",
      secret.path,  // not HTML
      "page.html",  // relative
      link.path,  // a symbolic link, here to a file that is not HTML
      folder.path,  // a directory
      large.path,  // over the size limit
      directory.appendingPathComponent("missing.html").path,
    ]
    for path in refused {
      #expect(Self.refusal(.customPage, path: path) == 404, "served \(path)")
    }
    // The control: the same directory's real page is served.
    #expect(Self.refusal(.customPage, path: page.path) == nil)
  }

  @Test("A landing page path must name an .html or .htm file by absolute path")
  func pathRule() {
    #expect(LandingPageFile.refusal(forPath: "/Users/someone/Sites/index.html") == nil)
    #expect(LandingPageFile.refusal(forPath: "/Users/someone/Sites/INDEX.HTM") == nil)
    #expect(LandingPageFile.refusal(forPath: "/Users/someone/Library/Messages/chat.db") != nil)
    #expect(LandingPageFile.refusal(forPath: "/etc/passwd") != nil)
    #expect(LandingPageFile.refusal(forPath: "Sites/index.html") != nil)
    #expect(LandingPageFile.refusal(forPath: "/Users/someone/index.html.bak") != nil)
  }

  /// The write half: the config file, a stored row and an imported archive all go through
  /// the setting's validation, so none of them can name a file that is not a page.
  @Test("The setting refuses a path that is not a page, and accepts clearing it")
  func settingValidates() throws {
    let validate = try #require(Settings.landingPagePath.validate)
    #expect(throws: (any Error).self) { try validate("/Users/someone/Library/Messages/chat.db") }
    try validate("")
    try validate("/Users/someone/Sites/index.html")
  }

  /// The chooser offers the files the rule accepts, and no folders, so the panel cannot hand
  /// the row a path its save would refuse.
  @Test("The setting's chooser offers only the extensions the rule accepts")
  func chooserMatchesTheRule() throws {
    let control = try #require(Settings.landingPagePath.presentation?.control)
    guard case .path(let fileExtensions) = control else {
      Issue.record("landing_page_path is not a path control")
      return
    }
    #expect(Set(fileExtensions) == LandingPageFile.extensions)
  }

  // MARK: - On the wire

  /// The property the default exists for: a scanner asking for `/` learns nothing it would
  /// not learn from a path this server does not have. Compared field by field, the date
  /// aside, so an envelope, a header or a body creeping into the root's answer fails here.
  @Test("The root's 404 is the same response as a path that does not exist")
  func notFoundMatchesAnUnmountedPath() async throws {
    let registry = TestHTTPServer.registry(.uiIndex) { _ in
      try LandingHandlers.page(for: .notFound, customPath: "")
    }
    try await TestHTTPServer.run(
      registry: registry, authentication: .password("hunter2hunter2")
    ) { port in
      let root = try await Self.fetch(port: port, path: "/")
      let unmounted = try await Self.fetch(port: port, path: "/no-such-path-4c1e")
      #expect(root.status == 404)
      #expect(root.status == unmounted.status)
      #expect(root.body == unmounted.body)
      #expect(root.headers == unmounted.headers)
    }
  }

  /// The server here has a REAL password scheme installed, and `ping` is asserted to 401 under
  /// it. That negative control is what makes "the page answered 200" mean something: with an
  /// empty scheme chain everything is open.
  @Test("A custom page needs no password, while the API still does")
  func customPageIsUnauthenticated() async throws {
    let url = try Self.writeTemporaryFile("<html><body>Mine</body></html>")
    defer { try? FileManager.default.removeItem(at: url) }
    let registry = TestHTTPServer.registry(.uiIndex) { _ in
      try LandingHandlers.page(for: .customPage, customPath: url.path)
    }
    try await TestHTTPServer.run(
      registry: registry, authentication: .password("hunter2hunter2")
    ) { port in
      let ping = try await Self.fetch(port: port, path: "/api/v1/ping")
      #expect(ping.status == 401)
      let root = try await Self.fetch(port: port, path: "/")
      #expect(root.status == 200)
      #expect(root.body == Data("<html><body>Mine</body></html>".utf8))
    }
  }

  /// Unauthenticated is not the same as unguarded: `admit` runs for every route, and only the
  /// credential half is skipped, so a blocked address cannot read a custom page either.
  @Test("A blocked address is refused at GET / as well")
  func rootIsBehindTheBlocklist() async throws {
    let url = try Self.writeTemporaryFile("<html></html>")
    defer { try? FileManager.default.removeItem(at: url) }
    let registry = TestHTTPServer.registry(.uiIndex) { _ in
      try LandingHandlers.page(for: .customPage, customPath: url.path)
    }
    // Trusting nothing, so the loopback test client resolves as an ordinary address and can
    // actually be blocked; the shipped policy permanently allowlists 127.0.0.1.
    let access = AccessControlService(
      trust: ProxyTrustPolicy(
        trustedProxies: [], permanentAllowlist: [], honorForwardedFor: false
      )
    )
    try await TestHTTPServer.run(
      registry: registry, authentication: .password("hunter2hunter2", accessControl: access)
    ) { port in
      // The control: served while unblocked, so the refusal below is the block.
      let before = try await Self.fetch(port: port, path: "/")
      #expect(before.status == 200)
      await access.blockPermanently(address: "127.0.0.1", reason: "test")
      let blocked = try await Self.fetch(port: port, path: "/")
      #expect(blocked.status == 401)
      await access.unblock(address: "127.0.0.1")
      let after = try await Self.fetch(port: port, path: "/")
      #expect(after.status == 200)
    }
  }

  // MARK: - Helpers

  private struct Fetched {
    let status: Int
    let headers: [String: String]
    let body: Data
  }

  private static func fetch(port: Int, path: String) async throws -> Fetched {
    let url = try #require(URL(string: "http://127.0.0.1:\(port)\(path)"))
    let (data, response) = try await URLSession.shared.data(from: url)
    let http = try #require(response as? HTTPURLResponse)
    var headers: [String: String] = [:]
    for (name, value) in http.allHeaderFields {
      guard let name = name as? String, name.lowercased() != "date" else { continue }
      headers[name.lowercased()] = value as? String
    }
    return Fetched(status: http.statusCode, headers: headers, body: data)
  }

  /// The status a choice answers with instead of a page, or nil when it serves one.
  private static func refusal(_ response: RootPathResponse, path: String) -> Int? {
    do {
      _ = try LandingHandlers.page(for: response, customPath: path)
      return nil
    } catch let answer as RouterStatus {
      return answer.code
    } catch {
      return -1
    }
  }

  private static func data(of result: RouteResult) -> Data? {
    guard case .bytes(let data, _) = result else { return nil }
    return data
  }

  private static func contentType(of result: RouteResult) -> String? {
    guard case .bytes(_, let contentType) = result else { return nil }
    return contentType
  }

  private static func writeTemporaryFile(_ contents: String) throws -> URL {
    try writeTemporaryFile(Data(contents.utf8))
  }

  private static func writeTemporaryFile(_ contents: Data) throws -> URL {
    let url = URL(fileURLWithPath: NSTemporaryDirectory())
      .appendingPathComponent("bb-landing-\(UUID().uuidString).html")
    try contents.write(to: url)
    return url
  }
}
