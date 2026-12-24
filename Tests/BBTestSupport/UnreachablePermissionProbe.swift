//  UnreachablePermissionProbe
//  The permissions of the Mac a composed test server believes it is on: every one refused.
//
//  The real probe reads what the Mac running the suite has granted, so a test over it passes or
//  fails by who runs it, and it can ask: `contact/refresh` puts macOS's Contacts dialog up and
//  waits for a person. Refused rather than never asked, because only the latter is asked about;
//  a prompt reaching this fails the test all the same.

import BBServiceKit
import BBSystem
import Testing

package struct UnreachablePermissionProbe: PermissionProbing {

  package init() {}

  package func fullDiskAccess() async -> PermissionStatus { .denied }
  package func automation(bundleIdentifier: String) async -> PermissionStatus { .denied }
  package func contacts() async -> PermissionStatus { .denied }
  package func notifications() async -> PermissionStatus { .denied }
  package func systemIntegrityConfiguration() async -> SIPConfiguration? { nil }

  package func requestAccess(
    to id: PermissionID, bundleIdentifier: String
  ) async -> PermissionStatus? {
    Issue.record("a test asked macOS for a permission with no probe of its own: \(id)")
    return .denied
  }
}
