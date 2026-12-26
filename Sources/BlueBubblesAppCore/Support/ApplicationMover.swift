//  ApplicationMover
//  Copies a copy of the app that runs from a disk image or a translocated path into
//  Applications, so the copy that opens next is one that lasts.
//
//  `AppLocation` says why a location is temporary. This is what the app offers about it,
//  before the server starts: a server that came up from the image first would have its
//  launch at login refused and its updates impossible, and say so only on a settings row.
//
//  **A copy, not a move.** The source is either a read-only image or a translocated mirror of
//  one, neither of which can be moved out of. The copy is made from the running bundle, which
//  is readable in both cases, so the private call that finds a translocated bundle's original
//  path is not needed.
//
//  **The copy loses `com.apple.quarantine`, and has to.** macOS skips translocation for a
//  quarantined app only when a person moved it in Finder, which marks it as moved; a copy a
//  program makes carries the attribute unmarked and would be translocated again from
//  Applications, which is the failure this exists to end. Gatekeeper has already assessed
//  this bundle, because it is running. The attribute is removed from the copy, never from the
//  source, as `Unpacking.removeQuarantine` does for a downloaded tool.
//
//  **A copy already in Applications goes to the Trash, not away**, so replacing it can be
//  undone. It is refused while that copy is running: replacing a running bundle under its own
//  process is how an app crashes on its next page fault into a file that changed.
//
//  **The swap is staged.** The new bundle is copied beside the destination under a hidden
//  name first, then renamed into place, so a copy that fails halfway leaves the old install
//  as it was. A rename that fails after the old copy went to the Trash puts it back.

import BBCore
import BBSystem
import BBTooling
import Foundation

package struct ApplicationMover: Sendable {

  /// What a move would do, decided before anything is touched.
  package struct Plan: Sendable, Equatable {
    /// The bundle that runs now.
    package let source: URL
    /// Where it goes: the Applications folder, under the bundle's own name.
    package let destination: URL
    /// The copy already at `destination`, or nil when there is none.
    package let replacing: InstalledCopy?
  }

  /// A copy of the app already at the destination.
  package struct InstalledCopy: Sendable, Equatable {
    /// Its `CFBundleShortVersionString`, or nil when it carries none.
    package let version: String?

    package init(version: String?) { self.version = version }
  }

  package enum MoveError: BBError, Equatable {
    /// The copy in Applications is running; it has to quit before it can be replaced.
    case installedCopyIsRunning
    /// The bundle could not be copied into Applications. Usually a folder this account may
    /// not write.
    case copyFailed(String)
    /// The copy already in Applications could not be moved to the Trash.
    case couldNotReplace(String)

    package var code: String {
      switch self {
      case .installedCopyIsRunning: "app.move.installed_copy_running"
      case .copyFailed: "app.move.copy_failed"
      case .couldNotReplace: "app.move.could_not_replace"
      }
    }
    package var domain: Subsystem { .appAlerts }
    package var title: String { MoveToApplicationsOffer.failureTitle }
    package var body: String {
      switch self {
      case .installedCopyIsRunning:
        "The copy of BlueBubbles already in Applications is running. Quit it, then open "
          + "this one again."
      case .copyFailed(let reason):
        "It could not be copied there (\(reason)). Drag BlueBubbles to the Applications "
          + "folder in Finder instead."
      case .couldNotReplace(let reason):
        "The copy already in Applications could not be moved to the Trash (\(reason)). "
          + "Remove it, or drag this one over it in Finder."
      }
    }
  }

  /// The Applications folder the copy goes into. `/Applications`, but a parameter, so a test
  /// moves into a temporary directory.
  let applications: URL
  /// Whether an app is running from the bundle at this URL.
  let isRunning: @Sendable (URL) -> Bool
  /// Moves an item to the Trash and returns where it went, so a failed swap can put it back.
  let trash: @Sendable (URL) throws -> URL

  package init(
    applications: URL = URL(fileURLWithPath: "/Applications", isDirectory: true),
    isRunning: @escaping @Sendable (URL) -> Bool,
    trash: @escaping @Sendable (URL) throws -> URL = ApplicationMover.moveToTrash
  ) {
    self.applications = applications
    self.isRunning = isRunning
    self.trash = trash
  }

  /// What moving `source` would do.
  package func plan(source: URL) -> Plan {
    let destination = applications.appendingPathComponent(source.lastPathComponent)
    var replacing: InstalledCopy?
    if FileManager.default.fileExists(atPath: destination.path) {
      replacing = InstalledCopy(version: AppVersion.version(ofBundleAt: destination))
    }
    return Plan(source: source, destination: destination, replacing: replacing)
  }

  /// Copies the bundle into place and returns where it is now.
  package func move(_ plan: Plan) throws -> URL {
    let files = FileManager.default
    if files.fileExists(atPath: plan.destination.path), isRunning(plan.destination) {
      throw MoveError.installedCopyIsRunning
    }

    let staging = applications.appendingPathComponent(
      ".\(plan.destination.lastPathComponent).moving-\(UUID().uuidString)")
    do {
      try files.copyItem(at: plan.source, to: staging)
    } catch {
      try? files.removeItem(at: staging)  // Partial copy; the error below is the report.
      throw MoveError.copyFailed(DiagnosticText.sentence(for: error))
    }
    Unpacking.removeQuarantine(staging)

    var trashed: URL?
    if files.fileExists(atPath: plan.destination.path) {
      do {
        trashed = try trash(plan.destination)
      } catch {
        try? files.removeItem(at: staging)  // Unused copy; the error below is the report.
        throw MoveError.couldNotReplace(DiagnosticText.sentence(for: error))
      }
    }
    do {
      try files.moveItem(at: staging, to: plan.destination)
    } catch {
      // Put the old install back, so a failed swap costs nothing. Its own failure is the
      // rarer case of the two and is reported by the error below, which names the copy.
      if let trashed { try? files.moveItem(at: trashed, to: plan.destination) }
      try? files.removeItem(at: staging)
      throw MoveError.copyFailed(DiagnosticText.sentence(for: error))
    }
    return plan.destination
  }

  /// The Trash, through `FileManager`, which picks the right Trash for the volume.
  package static func moveToTrash(_ url: URL) throws -> URL {
    var resulting: NSURL?
    try FileManager.default.trashItem(at: url, resultingItemURL: &resulting)
    return (resulting as URL?) ?? url
  }
}
