//  GuidanceModel
//  What the Guides page reads about this Mac, off the view.
//
//  Five answers from four places (the contact count, the Contacts switch, the Private API
//  switch, whether the helper is connected, whether push is set up), assembled into one
//  `GuidanceStatus` or into nothing. The order matters in one place: the Private API switch is
//  the read that can say "no server", and a page that assembled a status around a failed
//  read would tell someone the Private API is off on a server that has stopped. That sat on
//  `GuidesView` as a `private func` making four server calls; `GuidanceModelTests` drives it.
//
//  The doors are handed over so a test supplies them. What the page says about a status is
//  `GuidanceStatus`'s.

import Observation

@MainActor
@Observable
package final class GuidanceModel {

  package struct Doors {
    /// Whether there is a server to read from at all.
    package let isAvailable: @MainActor () -> Bool
    /// How many contacts are indexed; nil with no contact index. Throws when it cannot read.
    package let contactCount: @MainActor () async throws -> Int?
    /// Whether the Contacts integration is switched on.
    package let contactsEnabled: @MainActor () -> Bool
    /// Whether the Private API switch is on. Throws `ServerNotRunning` with no server.
    package let privateAPIEnabled: @MainActor () async throws -> Bool
    /// Whether the injected helper is connected.
    package let helperConnected: @MainActor () async -> Bool
    /// Whether Firebase is set up for push.
    package let pushConfigured: @MainActor () async -> Bool

    package init(
      isAvailable: @escaping @MainActor () -> Bool,
      contactCount: @escaping @MainActor () async throws -> Int?,
      contactsEnabled: @escaping @MainActor () -> Bool,
      privateAPIEnabled: @escaping @MainActor () async throws -> Bool,
      helperConnected: @escaping @MainActor () async -> Bool,
      pushConfigured: @escaping @MainActor () async -> Bool
    ) {
      self.isAvailable = isAvailable
      self.contactCount = contactCount
      self.contactsEnabled = contactsEnabled
      self.privateAPIEnabled = privateAPIEnabled
      self.helperConnected = helperConnected
      self.pushConfigured = pushConfigured
    }
  }

  private let doors: Doors

  /// Nil until the first read, and again once there is no server to read from. Recomputed
  /// rather than held across visits: a cached answer would confidently tell a user the
  /// Private API is off seconds after they turned it on.
  package private(set) var status: GuidanceStatus?

  package init(doors: Doors) {
    self.doors = doors
  }

  package func reload() async {
    // No server is "not known", which the page draws as its stopped card.
    guard doors.isAvailable() else {
      status = nil
      return
    }
    // `try?` collapses "no server" and "the read failed" into nil, and both genuinely mean
    // "not known" here; the distinction that matters is against ZERO, which means the
    // address book was read and is empty. See `GuidanceStatus.contactsIndexed`.
    let contacts = try? await doors.contactCount()
    let contactsEnabled = doors.contactsEnabled()

    let privateAPI: Bool
    do {
      privateAPI = try await doors.privateAPIEnabled()
    } catch {
      // The server stopped between the guard and the read: "not known", as above.
      status = nil
      return
    }
    status = GuidanceStatus(
      privateAPI: privateAPI,
      helperConnected: await doors.helperConnected(),
      pushConfigured: await doors.pushConfigured(),
      contactsIndexed: contacts,
      contactsEnabled: contactsEnabled
    )
  }
}
