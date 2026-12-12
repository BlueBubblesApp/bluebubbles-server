//  AlertIdentity
//  The two alert identity types, and the subsystem names and dedupe keys that more than one
//  module shares, each spelled once.
//
//  Both reach clients. `UserAlert.source` and `dedupeKey` are fields of the v2 alert, the
//  domain is a line of the diagnostic report the v2 alert carries, and a dedupe key is also
//  stored in `app.db`, where a raise after a restart coalesces onto the row a key names. A
//  spelling typed at each raise site had already split one subsystem three ways ("Webhooks",
//  "webhook", "Webhook"), and a client filtering alerts by source saw two names for one thing.
//
//  **The values are frozen as they are, splits included.** Where two spellings of one
//  subsystem both reach a client, each is its own constant with a comment saying where it
//  goes: renaming one changes what a client filtering on it sees, and changing a key orphans
//  every stored alert that carried the old one. A new constant chooses its spelling once, and
//  the capitalized domain spelling is the one to follow.
//
//  **Where a constant lives.** Here only when modules with nothing but BBCore in common raise
//  it. One that a single module and those above it raise is declared in that module's own
//  identity file, named for it (`AlertIdentity+Proxy.swift`, for one), so adding one rebuilds
//  that module rather than every target, all of which link this one. Moving a constant between
//  these files changes no value.
//
//  Neither type is `ExpressibleByStringLiteral`, so a literal at a raise site does not
//  compile; `AlertIdentityPolicyTests` refuses the remaining way round it, a value built from
//  a raw string anywhere but these files and the stored-row reader.

import Foundation

/// Where an alert or an error comes from: `BBError.domain` and `UserAlert.source`.
package struct Subsystem: RawRepresentable, Hashable, Sendable, CustomStringConvertible {
  package let rawValue: String

  /// For a value read back from storage only; a new spelling is a constant.
  package init(rawValue: String) { self.rawValue = rawValue }

  package var description: String { rawValue }
}

/// What repeated alerts coalesce on, and what a withdrawal matches as a prefix.
package struct AlertKey: RawRepresentable, Hashable, Sendable, CustomStringConvertible {
  package let rawValue: String

  /// For a value read back from storage only; a new key is a constant or a factory.
  package init(rawValue: String) { self.rawValue = rawValue }

  package var description: String { rawValue }

  package func hasPrefix(_ prefix: AlertKey) -> Bool { rawValue.hasPrefix(prefix.rawValue) }
}

// MARK: - Subsystems

extension Subsystem {
  // The domains errors are declared under. Capitalized; a new one follows suit.
  package static let app = Subsystem(rawValue: "App")
  package static let contacts = Subsystem(rawValue: "Contacts")
  package static let core = Subsystem(rawValue: "Core")
  package static let events = Subsystem(rawValue: "Events")
  package static let findMy = Subsystem(rawValue: "FindMy")
  package static let http = Subsystem(rawValue: "HTTP")
  package static let iMessage = Subsystem(rawValue: "iMessage")
  package static let messaging = Subsystem(rawValue: "Messaging")
  /// An outbound request that got no answer (`HTTPTransportError`).
  package static let network = Subsystem(rawValue: "Network")
  package static let privateAPI = Subsystem(rawValue: "PrivateAPI")
  package static let push = Subsystem(rawValue: "Push")
  package static let request = Subsystem(rawValue: "Request")
  package static let serialization = Subsystem(rawValue: "Serialization")
  package static let services = Subsystem(rawValue: "Services")
  package static let subprocess = Subsystem(rawValue: "Subprocess")
  package static let system = Subsystem(rawValue: "System")
  package static let tokens = Subsystem(rawValue: "Tokens")

  // Alert sources with no error domain of the same name: what the drawer groups by.
  package static let chat = Subsystem(rawValue: "Chat")
  package static let connection = Subsystem(rawValue: "Connection")
}

// MARK: - Alert keys

extension AlertKey {
  /// What an error's alert coalesces on when it names no subject: its code.
  package static func code(_ code: String) -> AlertKey { AlertKey(rawValue: code) }

  // The Private API. Raised by the composition root, and the example key of the v2 alert
  // response declared in BBRouteContract, which links nothing but this module.
  package static let privateAPIInjection = AlertKey(rawValue: "private-api.injection")
}
