//  SocketTransport+Accepting
//  Who may connect, and how that is decided: the peer's audit token read from the kernel,
//  checked against a code-signing requirement before any frame is read. The validator
//  types live here beside `accept`, the one place they are applied.
//
//  One slice of `SocketTransport`; the type, its stored state and the subscriber streams are
//  in `SocketTransport.swift`.

import BBCore
import BBPrivateAPIContract
import Darwin
import Foundation
import Logging
import NIOCore
import Security

package enum PeerValidationError: BBError, Equatable {
  case peerIdentityUnavailable
  case peerUserMismatch(pid: pid_t, expected: uid_t, actual: uid_t)
  case codeObjectUnavailable(pid: pid_t, status: OSStatus)
  case requirementNotMet(pid: pid_t, status: OSStatus)
  case invalidRequirement(String)
}

/// A connecting process's identity, as the kernel recorded it at connect time.
///
/// Carries the full `audit_token_t` rather than just a pid, and that distinction is the point;
/// see `CodeSignaturePeerValidator.validate`.
package struct PeerIdentity: Sendable {
  package let auditToken: audit_token_t
  package init(auditToken: audit_token_t) { self.auditToken = auditToken }

  /// Word 1 of the audit token: the connecting process's effective UID at connect time.
  package var effectiveUID: uid_t {
    withUnsafeBytes(of: auditToken) {
      uid_t($0.load(fromByteOffset: 4, as: UInt32.self))
    }
  }

  /// Word 5 of the token. Useful for logging; NOT what identity is checked against.
  package var pid: pid_t {
    withUnsafeBytes(of: auditToken) {
      pid_t(bitPattern: $0.load(fromByteOffset: 20, as: UInt32.self))
    }
  }
}

/// Decides whether a connecting process may drive the Private API.
package protocol PeerValidating: Sendable {
  func validate(_ peer: PeerIdentity) throws
  /// Validates `peer` for a listener dedicated to `host`, or nil on a shared/override socket.
  func validate(_ peer: PeerIdentity, for host: HelperHost?) throws
}

extension PeerValidating {
  package func validate(_ peer: PeerIdentity, for host: HelperHost?) throws {
    try validate(peer)
  }
}

/// Checks the peer against a code-signing designated requirement and the server's own UID.
package struct CodeSignaturePeerValidator: PeerValidating {

  /// The requirement the peer must satisfy when no per-host requirement applies.
  ///
  /// In development the helper is ad-hoc signed and cannot satisfy a team-identifier
  /// requirement, so the shipping default is supplied by the caller rather than hardcoded
  /// here: a wrong default would either lock out real users or accept anyone.
  package let requirement: String
  /// Effective UID required on the peer's kernel audit token, preventing cross-user peers
  /// (such as another Fast User Switching session's Messages.app) from connecting.
  package let expectedUID: uid_t?
  /// Per-listener requirements when one validator serves separate per-app sockets.
  private let hostRequirements: [HelperHost: String]
  private let logger: Logger

  package init(
    requirement: String,
    expectedUID: uid_t? = getuid(),
    hostRequirements: [HelperHost: String] = [:],
    logger: Logger = Logger(label: "bluebubbles.privateapi.peer")
  ) {
    self.requirement = requirement
    self.expectedUID = expectedUID
    self.hostRequirements = hostRequirements
    self.logger = logger
  }

  /// The Apple-anchored designated requirement matching a single helper host app.
  package static func requirement(for host: HelperHost) -> String {
    "anchor apple and identifier \"\(host.bundleIdentifier)\""
  }

  /// Matches the apps a helper is injected into: Messages on the Messages listener and
  /// FaceTime on the FaceTime listener, both Apple-anchored and owned by this user.
  ///
  /// When a socket is dedicated to one `HelperHost`, `validate(_:for:)` enforces ONLY that
  /// app's bundle identifier; on a shared override socket (`host == nil`), either Apple-signed
  /// host app is accepted. Apple-anchored is the load-bearing half: a random app named
  /// `com.apple.FaceTime` cannot forge Apple's anchor.
  package static func messagesApp(
    expectedUID: uid_t? = getuid(),
    logger: Logger = Logger(label: "bluebubbles.privateapi.peer")
  ) -> CodeSignaturePeerValidator {
    let perHost = Dictionary(
      uniqueKeysWithValues: HelperHost.allCases.map { ($0, requirement(for: $0)) })
    return CodeSignaturePeerValidator(
      requirement: "anchor apple and "
        + "(identifier \"com.apple.MobileSMS\" or identifier \"com.apple.FaceTime\")",
      expectedUID: expectedUID,
      hostRequirements: perHost,
      logger: logger
    )
  }

  /// The designated requirement applied to a connection arriving on a listener for `host`.
  package func effectiveRequirement(for host: HelperHost?) -> String {
    if let host, let specific = hostRequirements[host] { return specific }
    return requirement
  }

  /// Checks the peer by AUDIT TOKEN, never by pid.
  ///
  /// A pid is not a stable identity. Between reading one and asking the Security framework
  /// about it, the process can exit and the kernel can reuse the number for a different
  /// one, so a check that passes may describe a process that no longer exists, and the
  /// connection now belongs to whatever took its place. That is a real
  /// time-of-check/time-of-use race, and it is the standard way peer validation is got
  /// wrong.
  ///
  /// An `audit_token_t` carries the pid *generation* alongside the pid and effective UID, so
  /// a recycled number does not match. `kSecGuestAttributeAudit` takes the whole token, which
  /// is why the socket reads `LOCAL_PEERTOKEN` rather than `LOCAL_PEERPID`.
  package func validate(_ peer: PeerIdentity) throws {
    try validate(peer, for: nil)
  }

  package func validate(_ peer: PeerIdentity, for host: HelperHost?) throws {
    let activeRequirement = effectiveRequirement(for: host)
    var requirementRef: SecRequirement?
    let requirementStatus = SecRequirementCreateWithString(
      activeRequirement as CFString, [], &requirementRef
    )
    guard requirementStatus == errSecSuccess, let requirementRef else {
      throw PeerValidationError.invalidRequirement(activeRequirement)
    }

    if let expectedUID, peer.effectiveUID != expectedUID {
      logger.warning(
        "Rejected a peer from a different user account",
        metadata: [
          "pid": .stringConvertible(peer.pid),
          "expectedUID": .stringConvertible(expectedUID),
          "actualUID": .stringConvertible(peer.effectiveUID),
        ])
      throw PeerValidationError.peerUserMismatch(
        pid: peer.pid, expected: expectedUID, actual: peer.effectiveUID)
    }

    var code: SecCode?
    let token = withUnsafeBytes(of: peer.auditToken) { Data($0) } as CFData
    let attributes = [kSecGuestAttributeAudit: token] as CFDictionary
    let codeStatus = SecCodeCopyGuestWithAttributes(nil, attributes, [], &code)
    guard codeStatus == errSecSuccess, let code else {
      throw PeerValidationError.codeObjectUnavailable(pid: peer.pid, status: codeStatus)
    }

    let validity = SecCodeCheckValidity(code, [], requirementRef)
    guard validity == errSecSuccess else {
      // WHO was refused, not only that someone was. A pid alone is a number that has
      // usually been reused by the time anyone reads the log; the path and the signing
      // identifier say whether this was a child that inherited the injection, a tool of
      // the user's own, or something worth worrying about.
      let identity = Self.describe(code)
      logger.warning(
        "Rejected a peer that failed code-signature validation",
        metadata: [
          "pid": .stringConvertible(peer.pid),
          "status": .stringConvertible(validity),
          "path": .string(identity.path ?? "-"),
          "identifier": .string(identity.identifier ?? "-"),
          "team": .string(identity.team ?? "-"),
        ])
      throw PeerValidationError.requirementNotMet(pid: peer.pid, status: validity)
    }
  }

  /// The executable path and signing identity of a code object, for the log.
  ///
  /// Read from the STATIC code (the file on disk) because that is where the signature
  /// lives; the dynamic object is the running process. Each field is optional: an unsigned
  /// binary has a path and nothing else, and a process that exited mid-check has neither.
  static func describe(_ code: SecCode) -> (path: String?, identifier: String?, team: String?) {
    var staticCode: SecStaticCode?
    guard SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode
    else { return (nil, nil, nil) }

    var url: CFURL?
    let path =
      SecCodeCopyPath(staticCode, [], &url) == errSecSuccess ? (url as URL?)?.path : nil

    var info: CFDictionary?
    let flags = SecCSFlags(rawValue: kSecCSSigningInformation)
    guard SecCodeCopySigningInformation(staticCode, flags, &info) == errSecSuccess,
      let details = info as? [String: Any]
    else { return (path, nil, nil) }

    return (
      path,
      details[kSecCodeInfoIdentifier as String] as? String,
      details[kSecCodeInfoTeamIdentifier as String] as? String
    )
  }
}

/// Accepts any local peer. For development only.
package struct PermissivePeerValidator: PeerValidating {
  package init() {}
  package func validate(_ peer: PeerIdentity) throws {}
}

extension SocketTransport {

  func accept(_ channel: any Channel, servingHost host: HelperHost?) async throws {
    let peer = try await peerIdentity(of: channel)
    do {
      try validator.validate(peer, for: host)
    } catch {
      logger.warning(
        "Rejected an untrusted peer",
        metadata: [
          "pid": .stringConvertible(peer.pid)
        ])
      throw PrivateAPIError.untrustedPeer(pid: peer.pid)
    }

    // Opened here rather than in `start()` because this is the only place a frame handler is
    // installed, so the lane cannot be missing when the first frame arrives.
    let lane = openFrameLane()

    // Recorded BEFORE the handler is installed: installing it suspends, and a registration
    // ping handled in that window must already be checked against the socket.
    let key = ObjectIdentifier(channel)
    connections.bind(key, to: host)

    do {
      // Built and installed on the channel's own event loop, where NIO will call it, so the
      // handler never crosses a thread and needs no `Sendable`.
      try await channel.eventLoop.submit { [logger] in
        try channel.pipeline.syncOperations.addHandler(
          LengthPrefixedFrameHandler(
            onFrame: { frame, channel in
              // Yielded, not spawned. `yield` is synchronous and thread-safe, so the event
              // loop is not blocked and the order it delivered frames in is the order they
              // are handled in. See `frames`.
              lane.yield(.frame(frame, from: channel))
            },
            onClose: { channel in
              // The same lane, so the close is handled behind the frames that preceded it.
              lane.yield(.closed(channel))
            },
            logger: logger
          )
        )
      }.get()
    } catch {
      // The binding goes with the connection that never was: an identifier can be reused.
      _ = connections.remove(key)
      throw error
    }
    // A reconnect supersedes the connection before it when it registers; see `write`.
    connections.add(channel, as: key)
    logger.info(
      "Verified helper connected",
      metadata: [
        "pid": .stringConvertible(peer.pid),
        "connections": .stringConvertible(connections.count),
      ])
  }

  /// Asks the kernel who is on the other end.
  ///
  /// `LOCAL_PEERTOKEN` on the accepted socket, never anything the peer tells us. The kernel
  /// recorded this at connect time, and unlike `LOCAL_PEERPID` the audit token includes the
  /// pid generation, so it still identifies the right process after the number has been
  /// recycled. See `CodeSignaturePeerValidator.validate`.
  private func peerIdentity(of channel: any Channel) async throws -> PeerIdentity {
    guard let provider = channel as? any SocketOptionProvider else {
      throw PeerValidationError.peerIdentityUnavailable
    }
    do {
      let token: audit_token_t = try await provider.unsafeGetSocketOption(
        level: NIOBSDSocket.OptionLevel(rawValue: SOL_LOCAL),
        name: NIOBSDSocket.Option(rawValue: LOCAL_PEERTOKEN)
      ).get()
      return PeerIdentity(auditToken: token)
    } catch {
      throw PeerValidationError.peerIdentityUnavailable
    }
  }
}

extension PeerValidationError {
  package var code: String {
    switch self {
    case .peerIdentityUnavailable: "private_api.peer_identity_unavailable"
    case .peerUserMismatch: "private_api.peer_user_mismatch"
    case .codeObjectUnavailable: "private_api.code_object_unavailable"
    case .requirementNotMet: "private_api.requirement_not_met"
    case .invalidRequirement: "private_api.invalid_requirement"
    }
  }

  package var domain: Subsystem { .privateAPI }

  package var severity: Severity { .critical }

  package var title: String { "A helper connection was refused" }

  package var body: String {
    switch self {
    case .peerIdentityUnavailable: "The connecting process could not be identified."
    case .peerUserMismatch(let pid, let expected, let actual):
      "Process \(pid) belongs to user \(actual), not \(expected)."
    case .codeObjectUnavailable(let pid, let status):
      "Process \(pid) has no verifiable code signature (status \(status))."
    case .requirementNotMet(let pid, let status):
      "Process \(pid) did not meet the code requirement (status \(status))."
    case .invalidRequirement(let detail): detail
    }
  }
}
