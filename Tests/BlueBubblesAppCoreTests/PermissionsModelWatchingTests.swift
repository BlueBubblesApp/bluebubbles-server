//  PermissionsModelWatchingTests
//  Whether a page is watching reaches the permissions service in the order the pages came and
//  went, and the model's detach does not return before it has said nobody is.
//
//  Each toggle used to start a task of its own, so a page leaving as another arrived could land
//  out of order and leave the service on the wrong cadence, and `detach()` fired its last word
//  without waiting for it. A stop waits for what it stops.

import Foundation
import Testing

@testable import BBSystem
@testable import BlueBubblesAppCore

/// Grants everything, so the monitor loop has nothing to report and nothing to prompt.
private struct GrantingProbe: PermissionProbing {
  func fullDiskAccess() async -> PermissionStatus { .granted }
  func automation(bundleIdentifier: String) async -> PermissionStatus { .granted }
  func contacts() async -> PermissionStatus { .granted }
  func notifications() async -> PermissionStatus { .granted }
  func systemIntegrityConfiguration() async -> SIPConfiguration? { .fullyDisabled }
}

@Suite("Permissions model watching")
@MainActor
struct PermissionsModelWatchingTests {

  @Test("Quick toggles land in order, the last one last")
  func togglesLandInOrder() async {
    let service = PermissionsService(probe: GrantingProbe())
    let model = PermissionsModel()
    model.attach(service) { true }

    // One page leaves as another arrives.
    let first = UUID()
    let second = UUID()
    model.beginWatching(first)
    model.endWatching(first)
    model.beginWatching(second)
    await model.watchingWriter.settled()

    #expect(await service.isWatching, "a page is on screen and the service thinks none is")
    await model.detach()
  }

  @Test("Detach returns only once the service has been told nobody is watching")
  func detachAwaitsTheLastWord() async {
    let service = PermissionsService(probe: GrantingProbe())
    let model = PermissionsModel()
    model.attach(service) { true }
    model.beginWatching(UUID())

    await model.detach()

    #expect(await !service.isWatching, "detach returned before its last write landed")
  }
}
