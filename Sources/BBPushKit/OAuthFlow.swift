//  OAuthFlow
//  The browser hand-off that gets a Google token for provisioning.
//
//  The port number is not adjustable and the path is not ours to rename: `http://localhost:8641
//  /oauth/callback` is the redirect URI registered against the OAuth client in Google's
//  console, and Google rejects any redirect that does not match exactly. Changing either
//  would break setup for everyone until the client registration was updated, which is outside
//  this repository.
//
//  See `docs/EVENTS.md`.

import BBCore
import BBHTTPClient
import Foundation
import Logging
import NIOCore
import NIOHTTP1
import NIOPosix

package enum OAuthFlowError: BBError, Equatable {
  case portUnavailable(port: Int)
  /// Not `TimedOut`: its sentence is about the sign-in window, and its code is `oauth.`'s.
  case timedOut
}

package enum OAuthPurpose: String, Sendable {
  /// Creating and configuring a Firebase project. The only purpose there is.
  ///
  /// There is deliberately no Google contacts purpose. `ContactsIngestor` runs an unfiltered
  /// `CNContactFetchRequest` over the whole store, which includes every account configured
  /// in Contacts, CardDAV ones included; a read that enumerated containers instead would miss
  /// them, because `containersMatchingPredicate:nil` does not reliably list CardDAV accounts.
  /// Asking Google for contacts the address book already hands over would mean a second
  /// OAuth consent, a second copy of every contact, and two sources to disagree.
  case firebase

  var scopes: [String] {
    switch self {
    case .firebase:
      [
        "https://www.googleapis.com/auth/cloudplatformprojects",
        "https://www.googleapis.com/auth/service.management",
        "https://www.googleapis.com/auth/firebase",
        "https://www.googleapis.com/auth/datastore",
        "https://www.googleapis.com/auth/iam",
      ]
    }
  }
}

package struct OAuthConfiguration: Sendable {
  /// The public OAuth client. Not a secret: it identifies the application to Google, and
  /// it is embedded in every distributed copy of the application.
  package let clientId: String
  /// Fixed: it is what the redirect URI is registered as.
  package let port: Int

  package init(
    clientId: String = "500464701389-os4g4b8mfoj86vujg4i61dmh9827qbrv.apps.googleusercontent.com",
    port: Int = 8641
  ) {
    self.clientId = clientId
    self.port = port
  }

  package var redirectURI: String { "http://localhost:\(port)/oauth/callback" }

  /// The value carried in `state`, and checked when the token comes back.
  ///
  /// A constant `state` that is set and never verified leaves the callback accepting any
  /// body containing an `access_token` from any local origin, for the five minutes the
  /// listener is up. The landing page posts with no content type,
  /// so a cross-origin `fetch` is a CORS-simple request needing no preflight — meaning any
  /// page open in the operator's browser, or any local process, could inject a token of its
  /// choosing and have Firebase provisioning run against the ATTACKER's project, routing the
  /// operator's notification payloads through infrastructure they do not control.
  ///
  /// A random nonce makes the callback answerable only by the flow that started it. Google
  /// returns `state` in the fragment for the implicit flow, so it arrives in the same body
  /// the token does, with nothing extra asked of the page.
  package func state(for purpose: OAuthPurpose, nonce: String) -> String {
    "\(purpose.rawValue).\(nonce)"
  }

  /// A fresh nonce. 128 bits from the system generator; this only has to be unguessable
  /// within a five-minute window.
  package static func makeNonce() -> String {
    (0..<16).map { _ in UInt8.random(in: 0...255) }.hexString()
  }

  /// The URL the user is sent to.
  ///
  /// The implicit flow (`response_type=token`), because the OAuth client registration decides
  /// which flows are permitted, and that registration lives in a Google console outside this
  /// repository. The authorization-code flow with PKCE is the better flow; moving to it needs
  /// the registration changed first. No BlueBubbles client can see this exchange.
  package func authorizationURL(for purpose: OAuthPurpose, nonce: String) -> URL {
    var components = URLComponents(string: "https://accounts.google.com/o/oauth2/v2/auth")!
    components.queryItems = [
      URLQueryItem(name: "client_id", value: clientId),
      URLQueryItem(name: "redirect_uri", value: redirectURI),
      URLQueryItem(name: "response_type", value: "token"),
      URLQueryItem(name: "scope", value: purpose.scopes.joined(separator: " ")),
      URLQueryItem(name: "include_granted_scopes", value: "true"),
      // Carried through the redirect so the landing page knows which flow finished.
      URLQueryItem(name: "state", value: state(for: purpose, nonce: nonce)),
    ]
    return components.url!
  }
}

/// Serves the landing page Google redirects to.
///
/// With the implicit flow the token arrives in the URL FRAGMENT, which a browser never sends
/// to the server, so this page cannot read it directly. A small script reads it client-side
/// and posts it back. That shape is forced by the fragment, not copied: a server cannot read
/// what a browser never sends it.
package actor OAuthCallbackServer {

  private let configuration: OAuthConfiguration
  private let logger: Logger
  private let group: any EventLoopGroup
  private let ownsGroup: Bool
  private var groupShutDown = false
  private var channel: (any Channel)?
  private var waiters: [OnceContinuation<String>] = []
  /// Buffered token when the callback POST lands before `awaitToken()` registers a waiter.
  private var deliveredToken: String?

  package init(
    configuration: OAuthConfiguration = OAuthConfiguration(),
    group: (any EventLoopGroup)? = nil,
    logger: Logger = Logger(label: "bluebubbles.push.oauth")
  ) {
    self.configuration = configuration
    self.logger = logger
    if let group {
      self.group = group
      self.ownsGroup = false
    } else {
      self.group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
      self.ownsGroup = true
    }
  }

  /// The nonce this server will accept, generated when it is constructed so the URL the
  /// caller opens and the body this listener accepts cannot disagree.
  package let nonce = OAuthConfiguration.makeNonce()

  package func authorizationURL(for purpose: OAuthPurpose) -> URL {
    configuration.authorizationURL(for: purpose, nonce: nonce)
  }

  /// - Parameter purpose: which flow this listener is answering. It is part of the `state`
  ///   the callback must echo, so the listener and the URL cannot disagree about it.
  package func start(for purpose: OAuthPurpose) async throws {
    guard channel == nil else { return }
    // Bound out of the actor before the closure, for the same reason `deliver` is: the
    // bootstrap's handler closure is `@Sendable` and cannot reach actor state.
    let expectedState = configuration.state(for: purpose, nonce: nonce)
    do {
      // Bound before the closure: capturing `self` inside a @Sendable initializer while
      // still inside the actor's own init path is what the concurrency checker rejects.
      let deliver: @Sendable (String) -> Void = { [weak self] token in
        Task { await self?.deliver(token: token) }
      }
      channel = try await ServerBootstrap(group: group)
        .serverChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
        .childChannelInitializer { channel in
          // On the channel's own event loop, so the handler is built and installed where it
          // will run and never crosses a thread: what lets it go without `Sendable`.
          channel.eventLoop.makeCompletedFuture {
            try channel.pipeline.syncOperations.configureHTTPServerPipeline()
            try channel.pipeline.syncOperations.addHandler(
              CallbackHandler(onToken: deliver, expectedState: expectedState))
          }
        }
        // localhost only: the redirect comes from the user's own browser, and binding
        // more widely would expose the token-receiving endpoint to the network.
        .bind(host: "127.0.0.1", port: configuration.port)
        .get()
    } catch {
      await shutdownOwnedGroupIfNeeded()
      throw OAuthFlowError.portUnavailable(port: configuration.port)
    }
    logger.info(
      "OAuth callback server listening",
      metadata: [
        "port": .stringConvertible(configuration.port)
      ])
  }

  package func stop() async {
    for waiter in waiters { waiter.resume(throwing: OAuthFlowError.timedOut) }
    waiters.removeAll()
    deliveredToken = nil
    if let channel {
      try? await channel.close().get()
      self.channel = nil
    }
    await shutdownOwnedGroupIfNeeded()
  }

  private func shutdownOwnedGroupIfNeeded() async {
    guard ownsGroup, !groupShutDown else { return }
    groupShutDown = true
    // Best-effort teardown of the private event loop group; any bind/timeout error is
    // already surfaced to the caller.
    try? await group.shutdownGracefully()
  }

  /// Waits for the browser to hand back a token.
  ///
  /// `awaitContinuation` resumes the waiter itself when the deadline passes, so a user who
  /// closes the browser tab is told the sign-in timed out, rather than the caller waiting
  /// forever with the callback listener still bound.
  package func awaitToken(timeout: Duration = .seconds(300)) async throws -> String {
    if let token = deliveredToken {
      deliveredToken = nil
      return token
    }
    return try await awaitContinuation(
      timeout: timeout,
      timeoutError: { OAuthFlowError.timedOut },
      register: { await self.enqueue($0) },
      abandon: { await self.dequeue($0) }
    )
  }

  private func enqueue(_ waiter: OnceContinuation<String>) {
    guard !waiter.isResolved else { return }
    if let token = deliveredToken {
      deliveredToken = nil
      waiter.resume(returning: token)
      return
    }
    waiters.append(waiter)
  }

  private func dequeue(_ waiter: OnceContinuation<String>) {
    waiters.removeAll { $0 === waiter }
  }

  private func deliver(token: String) {
    if waiters.isEmpty {
      if deliveredToken == nil { deliveredToken = token }
      return
    }
    for waiter in waiters { waiter.resume(returning: token) }
    waiters.removeAll()
  }
}

// MARK: - HTTP

/// Answers the redirect, and accepts the token the page posts back.
///
/// Not `Sendable`, and not needing to be: the initializer builds it on its channel's event
/// loop and NIO calls it only there.
private final class CallbackHandler: ChannelInboundHandler {
  typealias InboundIn = HTTPServerRequestPart
  typealias OutboundOut = HTTPServerResponsePart

  /// Upper bound on a posted callback fragment; Google's token fragment is under 1 KiB.
  static let maximumBodyBytes = 16 * 1024

  private let onToken: @Sendable (String) -> Void
  /// The exact `state` this flow sent. A posted body whose state does not match it is not
  /// this flow's answer, whoever sent it.
  private let expectedState: String
  private var head: HTTPRequestHead?
  private var body = ByteBufferAllocator().buffer(capacity: 0)
  private var bodyTooLarge = false

  init(onToken: @escaping @Sendable (String) -> Void, expectedState: String) {
    self.onToken = onToken
    self.expectedState = expectedState
  }

  func channelRead(context: ChannelHandlerContext, data: NIOAny) {
    switch unwrapInboundIn(data) {
    case .head(let head):
      self.head = head
      body.clear()
      bodyTooLarge = false
    case .body(var buffer):
      if body.readableBytes + buffer.readableBytes > Self.maximumBodyBytes {
        bodyTooLarge = true
        body.clear()
      } else if !bodyTooLarge {
        body.writeBuffer(&buffer)
      }
    case .end:
      respond(context: context)
    }
  }

  private func respond(context: ChannelHandlerContext) {
    guard let head else { return }
    if bodyTooLarge {
      write(
        context: context, status: .payloadTooLarge, body: "payload too large",
        contentType: "text/plain")
      return
    }
    let path = head.uri.split(separator: "?").first.map(String.init) ?? head.uri

    switch (head.method, path) {
    case (.GET, "/oauth/callback"):
      write(context: context, status: .ok, body: Self.landingPage, contentType: "text/html")

    case (.POST, "/oauth/token"):
      // The fragment, read by the page's script and posted back here.
      let text = body.getString(at: body.readerIndex, length: body.readableBytes) ?? ""
      // The nonce FIRST. A body that does not carry this flow's state is somebody else's,
      // and the token in it must not be looked at, let alone used. Compared in constant
      // time: the nonce is a secret for the life of the flow, and a timing oracle on a
      // loopback listener is cheap to exploit.
      guard let state = OAuthCallbackParsing.value(named: "state", inFragment: text),
        ConstantTime.equals(state, expectedState)
      else {
        write(
          context: context, status: .forbidden, body: "unexpected state",
          contentType: "text/plain")
        return
      }
      if let token = OAuthCallbackParsing.accessToken(inFragment: text) {
        onToken(token)
        write(context: context, status: .ok, body: "ok", contentType: "text/plain")
      } else {
        write(context: context, status: .badRequest, body: "no token", contentType: "text/plain")
      }

    default:
      write(context: context, status: .notFound, body: "Not found", contentType: "text/plain")
    }
  }

  private func write(
    context: ChannelHandlerContext,
    status: HTTPResponseStatus,
    body text: String,
    contentType: String
  ) {
    var headers = HTTPHeaders()
    headers.add(name: "Content-Type", value: contentType)
    headers.add(name: "Content-Length", value: String(text.utf8.count))
    // The page is served once to one browser and the server then stops; caching it would
    // only ever serve a stale hand-off.
    headers.add(name: "Cache-Control", value: "no-store")

    context.write(
      wrapOutboundOut(.head(HTTPResponseHead(version: .http1_1, status: status, headers: headers))),
      promise: nil
    )
    var buffer = context.channel.allocator.buffer(capacity: text.utf8.count)
    buffer.writeString(text)
    context.write(wrapOutboundOut(.body(.byteBuffer(buffer))), promise: nil)
    context.writeAndFlush(wrapOutboundOut(.end(nil)), promise: nil)
  }

  /// The token lives in the fragment, so only the browser can see it. This reads it and
  /// hands it back, then clears it from the address bar so it does not sit in history.
  static let landingPage = """
    <!doctype html>
    <html><head><meta charset="utf-8"><title>BlueBubbles</title></head>
    <body style="font-family: -apple-system, sans-serif; padding: 3rem; text-align: center">
      <h2 id="status">Finishing sign-in…</h2>
      <p id="detail">You can close this window when it is done.</p>
      <script>
        (function () {
          var fragment = window.location.hash || "";
          if (!fragment) {
            document.getElementById("status").textContent = "No sign-in information was returned.";
            return;
          }
          fetch("/oauth/token", { method: "POST", body: fragment })
            .then(function (resp) {
              if (!resp.ok) { throw new Error("status " + resp.status); }
              document.getElementById("status").textContent = "Signed in.";
              document.getElementById("detail").textContent =
                "You can close this window and return to BlueBubbles.";
              // Keep the token out of browser history.
              history.replaceState(null, "", window.location.pathname);
            })
            .catch(function () {
              document.getElementById("status").textContent = "Could not complete sign-in.";
            });
        })();
      </script>
    </body></html>
    """
}

// MARK: - Test access

/// The pure parts of the callback handler, reachable by tests.
///
/// The handler itself stays private: it owns a channel pipeline and has no business being
/// constructed elsewhere, but fragment parsing and the landing page are worth pinning, and
/// both are pure.
enum CallbackHandlerAccess {
  static func accessToken(inFragment fragment: String) -> String? {
    OAuthCallbackParsing.accessToken(inFragment: fragment)
  }
  static var landingPage: String { CallbackHandler.landingPage }
}

// MARK: - Revocation

/// Hands a user access token back to Google once it has done its job.
///
/// The token from the provisioning flow carries `cloudplatformprojects` and `iam`: enough to
/// create projects and mint service-account keys on the user's whole Google Cloud account.
/// Provisioning needs it for a few minutes; nothing needs it afterwards, and it otherwise
/// stays valid for an hour. The reference server revokes it at the end of setup for exactly
/// this reason, and the port of that flow had dropped the step.
package enum GoogleTokenRevocation {

  /// Best-effort. A token that cannot be revoked is not a setup failure: it expires on its
  /// own within the hour, so this never throws over a provisioning run that succeeded.
  package static func revoke(
    _ token: String,
    using http: any HTTPTransport,
    logger: Logger = Logger(label: "bluebubbles.push.oauth")
  ) async {
    guard !token.isEmpty else { return }
    do {
      // Form-encoded, per RFC 7009 and Google's implementation of it.
      var encoded = URLComponents()
      encoded.queryItems = [URLQueryItem(name: "token", value: token)]
      let formBody = encoded.percentEncodedQuery ?? ""
      let status = try await http.google(
        method: "POST",
        url: "https://oauth2.googleapis.com/revoke",
        headers: ["Content-Type": "application/x-www-form-urlencoded"],
        body: Data(formBody.utf8)
      ).status
      if (200...299).contains(status) {
        logger.info("Revoked the Google sign-in token used for setup")
      } else {
        logger.debug(
          "Google declined to revoke the setup token",
          metadata: [
            "status": .stringConvertible(status)
          ])
      }
    } catch {
      logger.debug(
        "Could not reach Google to revoke the setup token",
        metadata: [
          "error": .string(String(describing: error))
        ])
    }
  }
}

extension OAuthFlowError {
  package var code: String {
    switch self {
    case .portUnavailable: "oauth.port_unavailable"
    case .timedOut: "oauth.timed_out"
    }
  }

  package var domain: Subsystem { .push }

  package var title: String { "Google sign-in did not complete" }

  package var body: String {
    switch self {
    case .portUnavailable(let port):
      "The server could not listen on port \(port) to receive the sign-in reply. Another "
        + "program is using it."
    case .timedOut:
      "The sign-in window was not completed in time. Starting it again is safe."
    }
  }
}

/// The callback's parsing and comparison, outside the private channel handler so it can be
/// tested without standing up a listener.
package enum OAuthCallbackParsing {
  /// Pulls one named value out of a URL fragment.
  package static func value(named name: String, inFragment fragment: String) -> String? {
    let trimmed = fragment.hasPrefix("#") ? String(fragment.dropFirst()) : fragment
    for pair in trimmed.split(separator: "&") {
      let parts = pair.split(separator: "=", maxSplits: 1)
      guard parts.count == 2, parts[0] == name else { continue }
      return String(parts[1]).removingPercentEncoding ?? String(parts[1])
    }
    return nil
  }

  /// Pulls `access_token` out of a URL fragment.
  package static func accessToken(inFragment fragment: String) -> String? {
    let trimmed = fragment.hasPrefix("#") ? String(fragment.dropFirst()) : fragment
    for pair in trimmed.split(separator: "&") {
      let parts = pair.split(separator: "=", maxSplits: 1)
      guard parts.count == 2, parts[0] == "access_token" else { continue }
      return String(parts[1]).removingPercentEncoding ?? String(parts[1])
    }
    return nil
  }
}
