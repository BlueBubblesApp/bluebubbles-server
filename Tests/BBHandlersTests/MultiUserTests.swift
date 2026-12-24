//  MultiUserTests
//  Two macOS accounts, logged in at once, each running a server.
//
//  An ordinary setup with fast user switching, and it means two Messages.app processes, two
//  injected helpers and two servers on one machine. Everything keyed to a location or a port
//  has to be keyed per USER, or the two accounts fight over it, and the failures are not
//  loud. They look like "the Private API stopped working for one of us".
//
//  What is genuinely isolated by construction, and what is not, is worth pinning rather than
//  reasoning about each time it comes up.
//
//  Scope: only the per-USER half lives here. `SocketLocation`'s own properties (that the
//  path sits inside Messages' container, and that it fits in `sun_path`) are asserted in
//  `Tests/HelperTests/SocketLocationTests.swift`, which is where the reasoning for them is
//  written down. They were duplicated here verbatim, comments included, and both copies
//  called the same statics; re-adding them buys nothing.

import BBCore
import BBPrivateAPIContract
import BBSettings
import Foundation
import Testing

@testable import BBHTTPAPI
@testable import BBHTTPServer
@testable import BBHandlers
@testable import BBInterfaces

@Suite("Multiple macOS users")
struct MultiUserTests {

  // MARK: - Isolated by construction

  @Test("Each account gets its own Private API socket path")
  func socketPathIsPerUser() {
    // Derived from `getpwuid`, which is not container-redirected and is per user. Two
    // accounts land on two different homes, so two different containers, so two
    // different sockets: there is nothing to collide over.
    // With no override, which is the derivation this is about, whatever the shell running the
    // tests has set.
    let path = SocketLocation.privateAPISocket(for: .messages, environment: [:])
    #expect(path.hasPrefix(SocketLocation.realHomeDirectory))
    #expect(path.hasSuffix("/Library/Containers/com.apple.MobileSMS/Data/private-api.sock"))

    // And it is rooted at the real home, never a shared or temporary location: both of
    // which the sandbox refuses anyway.
    #expect(!path.hasPrefix("/tmp"))
    #expect(!path.hasPrefix("/Users/Shared"))
    #expect(!path.hasPrefix("/var"))
  }

  @Test("There is no TCP bridge left to collide over")
  func noTCPBridgeRemains() {
    // The loopback bridge is gone, and with it the uid-derived port that existed to keep
    // two accounts apart. Isolation now comes from the path, which is per-home: a
    // stronger property, since loopback has no user-based access control at all and one
    // account could reach another's port.
    #expect(!Settings.allKeys.contains("private_api_legacy_bridge"))
  }

  // MARK: - NOT isolated, and handled

  /// The one thing two accounts genuinely collide over.
  @Test("A port already in use is reported as such, not as errno 48")
  func portConflictIsDiagnosed() {
    // `socket_port` defaults to 1234 for everybody and binds 0.0.0.0, so the second
    // account's server cannot bind. That is unavoidable: it is one machine and one port,
    // so the job is to say so in terms that name the cause and the fix.
    struct AddressInUse: Error, CustomStringConvertible {
      var description: String { "bind failed: addressInUse(errno: 48)" }
    }

    let error = HTTPListener.bindError(AddressInUse(), port: 1234)
    guard case .portInUse(let port) = error else {
      Issue.record("an in-use port was not recognized: \(error)")
      return
    }
    #expect(port == 1234)
    // The remedy is in the message, because the cause is not guessable.
    #expect(error.description.contains("another macOS user"))
    #expect(error.description.contains("Local Port"))
  }

  @Test("Other bind failures are not mislabeled as a port conflict")
  func otherBindFailuresAreDistinct() {
    struct Denied: Error, CustomStringConvertible {
      var description: String { "permission denied" }
    }
    guard case .bindFailed = HTTPListener.bindError(Denied(), port: 1234) else {
      Issue.record("an unrelated failure was reported as a port conflict")
      return
    }
  }

  /// The shared `TimedOut` says a deadline passed; the listener is what knows it was the bind.
  @Test("A bind that never answers is named as the bind, not as a generic timeout")
  func bindDeadlineNamesTheBind() {
    let error = HTTPListener.bindError(TimedOut(after: .seconds(10)), port: 1234)
    guard case .bindFailed(let port, let reason) = error else {
      Issue.record("a bind deadline was not reported as a bind failure: \(error)")
      return
    }
    #expect(port == 1234)
    #expect(reason == "the listener did not bind in time")
  }

  /// Why readiness is the server's own signal rather than a probe.
  @Test("Binding waits for the server's own signal, not for the port to answer")
  func readinessIsNotInferredFromConnecting() async throws {
    // Probing the port by connecting cannot tell "I bound it" from "someone else has
    // it". With two accounts on the default port, the second server's bind fails, its
    // probe connects to the FIRST account's listener, and it reports itself as
    // listening while serving nothing at all.
    struct BindRefused: Error {}
    let signal = BindingSignal()
    await signal.fail(BindRefused())

    await #expect(throws: BindRefused.self) {
      try await signal.waitUntilBound(timeout: .seconds(1))
    }
  }

  @Test("A bound signal releases its waiter")
  func boundSignalReleases() async throws {
    let signal = BindingSignal()
    async let waiting: Void = signal.waitUntilBound(timeout: .seconds(5))
    await signal.markBound()
    try await waiting
  }

  @Test("A bind that never resolves times out rather than hanging startup")
  func bindTimesOut() async {
    // Otherwise a bind that neither succeeds nor reports a failure holds the whole
    // service graph forever, and the registry has nothing to time out against.
    let signal = BindingSignal()
    await #expect(throws: TimedOut(after: .milliseconds(50))) {
      try await signal.waitUntilBound(timeout: .milliseconds(50))
    }
  }
}
