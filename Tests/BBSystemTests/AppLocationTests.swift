//  AppLocationTests
//  Which locations are temporary, decided from a URL rather than a real launch.
//
//  A real translocation needs a quarantined download opened by a person, and a real disk image
//  needs one mounted, so the decision takes the volume's read-only flag as a parameter and is
//  tested here on paths. The one filesystem read is checked against a folder that is certainly
//  writable.

import BBSystem
import Foundation
import Testing

@Suite("Where the app runs from")
struct AppLocationTests {

  /// The path macOS gives a translocated launch: a random mirror under `AppTranslocation`.
  @Test("A translocated bundle is translocated, whatever its volume says")
  func translocated() {
    let bundle = URL(
      fileURLWithPath:
        "/private/var/folders/ab/cdefgh/T/AppTranslocation/0A1B2C3D-0000-0000-0000-000000000000/d/BlueBubbles.app"
    )
    for readOnly in [true, false] {
      #expect(AppLocation.unsuitable(bundle: bundle, isOnReadOnlyVolume: readOnly) == .translocated)
    }
  }

  @Test("A bundle on a read-only volume is on a read-only volume")
  func readOnlyVolume() {
    let bundle = URL(fileURLWithPath: "/Volumes/BlueBubbles/BlueBubbles.app")
    #expect(AppLocation.unsuitable(bundle: bundle, isOnReadOnlyVolume: true) == .readOnlyVolume)
  }

  /// A writable external drive included: see the file header of `AppLocation`.
  @Test("A bundle on a writable volume is fine where it is")
  func writable() {
    for path in ["/Applications/BlueBubbles.app", "/Volumes/External/BlueBubbles.app"] {
      #expect(
        AppLocation.unsuitable(bundle: URL(fileURLWithPath: path), isOnReadOnlyVolume: false)
          == nil)
    }
  }

  /// Matched on a whole path component, so a folder whose name only contains the word is not
  /// mistaken for the system's mirror.
  @Test("A folder that merely contains the word is not a translocation")
  func wordInAName() {
    let bundle = URL(fileURLWithPath: "/Users/someone/AppTranslocationNotes/BlueBubbles.app")
    #expect(AppLocation.unsuitable(bundle: bundle, isOnReadOnlyVolume: false) == nil)
  }

  @Test("A temporary folder on the startup disk is not read-only")
  func readsTheVolume() throws {
    let folder = FileManager.default.temporaryDirectory
      .appendingPathComponent("AppLocationTests-\(UUID().uuidString)/BlueBubbles.app")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder.deletingLastPathComponent()) }
    #expect(AppLocation.unsuitable(bundle: folder) == nil)
  }
}
