//  NtfyWireTests
//  What `NtfyProvider` actually puts on the wire: the request a phone's ntfy app receives.
//
//  The subscription and the routing are pinned elsewhere (`NotificationSinkTests`). These
//  read the outgoing `HTTPRequest` through a fake transport, because the headers ARE the
//  feature: ntfy reads `Title`, `Tags` and `Priority` off the request, and a header that is
//  misspelled or dropped is a notification that still arrives, as a bare line of text, with
//  nothing failing anywhere. No request leaves the process.

import BBCore
import BBHTTPClient
import BBTestCore
import Foundation
import Testing

@testable import BBEvents

@Suite("ntfy wire shape")
struct NtfyWireTests {

  /// Sends one event through a provider and returns the one request it made.
  private func request(
    for event: ServerEvent, target: NtfyTarget = NtfyTarget(topic: "bb-test-topic")
  ) async throws -> HTTPRequest {
    let transport = FakeHTTPTransport(status: 200)
    try await NtfyProvider(target: target, transport: transport).send(event)
    let requests = transport.requests
    try #require(requests.count == 1, "expected one POST, saw \(requests.count)")
    return requests[0]
  }

  private func event(_ name: EventName, priority: EventPriority = .normal) -> ServerEvent {
    ServerEvent(name: name, fullPayload: .object([:]), priority: priority)
  }

  // MARK: - Title and tags

  /// Every event the provider names, and one it does not, which falls back to its name made
  /// readable rather than to an empty header.
  @Test(
    "Each event's title and tags reach the request as ntfy's headers",
    arguments: [
      (EventName.newMessage, "New message", "speech_balloon"),
      (.updatedMessage, "Message updated", "bell"),
      (.messageSendError, "Message failed to send", "warning"),
      (.groupNameChange, "Group renamed", "bell"),
      (.participantAdded, "Participant added", "bell"),
      (.participantRemoved, "Participant removed", "bell"),
      (.participantLeft, "Participant left", "bell"),
      (.incomingFaceTime, "Incoming FaceTime call", "telephone"),
      (.serverUpdate, "Server update available", "arrow_up"),
      (.newServer, "Server address changed", "bell"),
      (.scheduledMessageError, "Scheduled message failed", "warning"),
      (.chatReadStatusChanged, "Chat Read Status Changed", "bell"),
    ])
  func titleAndTags(name: EventName, title: String, tags: String) async throws {
    let sent = try await request(for: event(name))
    #expect(sent.headers["Title"] == title)
    #expect(sent.headers["Tags"] == tags)
    #expect(sent.headers["Content-Type"] == "text/plain; charset=utf-8")
    #expect(sent.method == "POST")
  }

  // MARK: - Priority

  /// ntfy's own words, `high` and `default`: anything else it does not recognize is refused
  /// or ignored, and a high-priority message then arrives silently.
  @Test("A high-priority event is sent as ntfy's high, anything else as its default")
  func priorityMapping() async throws {
    let high = try await request(for: event(.newMessage, priority: .high))
    let normal = try await request(for: event(.newMessage, priority: .normal))
    #expect(high.headers["Priority"] == "high")
    #expect(normal.headers["Priority"] == "default")
  }

  // MARK: - The endpoint

  /// The topic is joined to the server with exactly one slash, whether or not the operator
  /// typed one. A doubled slash is a different topic on some relays, and a missing one is a
  /// different host.
  @Test(
    "The endpoint is the server and the topic joined by one slash",
    arguments: [
      ("https://ntfy.example.com", "https://ntfy.example.com/bb-test-topic"),
      ("https://ntfy.example.com/", "https://ntfy.example.com/bb-test-topic"),
      ("https://example.com/ntfy", "https://example.com/ntfy/bb-test-topic"),
      ("https://example.com/ntfy/", "https://example.com/ntfy/bb-test-topic"),
    ])
  func endpointJoin(server: String, expected: String) async throws {
    let sent = try await request(
      for: event(.newMessage), target: NtfyTarget(serverURL: server, topic: "bb-test-topic"))
    #expect(sent.url.absoluteString == expected)
  }

  /// The default server is the public relay, which is what a topic with no server names.
  @Test("A target with no server posts to the public relay")
  func defaultServer() async throws {
    let sent = try await request(for: event(.newMessage))
    #expect(sent.url.absoluteString == "https://ntfy.sh/bb-test-topic")
  }

  // MARK: - Authorization

  /// A protected topic is reached with the token as a bearer credential, and an open one is
  /// sent no Authorization header at all: an empty or stray one is refused by a server that
  /// checks it.
  @Test("A token is sent as a bearer header, and no token sends no header")
  func bearerHeader() async throws {
    let protected = try await request(
      for: event(.newMessage),
      target: NtfyTarget(topic: "bb-test-topic", accessToken: "tk_test0000000000"))
    #expect(protected.headers["Authorization"] == "Bearer tk_test0000000000")

    let open = try await request(for: event(.newMessage))
    #expect(open.headers["Authorization"] == nil)
    #expect(
      !open.headers.keys.contains { $0.caseInsensitiveCompare("Authorization") == .orderedSame })
  }

  // MARK: - Redirects

  /// The operator typed the relay's address, and the public relay redirects; see the
  /// provider's `send` for why this differs from a webhook's default.
  @Test("An ntfy POST follows redirects while dropping credentials off-origin")
  func followsRedirects() async throws {
    let sent = try await request(for: event(.newMessage))
    #expect(sent.redirects == .followDroppingCredentialsOffHost)
  }
}
